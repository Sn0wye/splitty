using Amazon.S3;
using System.Globalization;
using System.Security.Claims;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Diagnostics.HealthChecks;
using Microsoft.AspNetCore.RateLimiting;
using System.Threading.RateLimiting;
using Splitty.API;
using Splitty.API.Controllers;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Diagnostics;
using Microsoft.Extensions.Options;
using Microsoft.IdentityModel.Tokens;
using Splitty.API.Middleware;
using Splitty.Background;
using Splitty.DTO.Response;
using Splitty.Infrastructure;
using Splitty.Repository;
using Splitty.Repository.Interfaces;
using Splitty.Seeder;
using Splitty.Service;
using Splitty.Service.Interfaces;
using Scalar.AspNetCore;

// The Docker HEALTHCHECK. The chiseled image has no shell or curl, so the probe is this
// assembly run a second time; it asks the running server and exits before building a host.
if (args is ["healthcheck"])
{
    using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(3) };
    try
    {
        using var response = await http.GetAsync("http://localhost:8080/healthz/livez");
        return response.IsSuccessStatusCode ? 0 : 1;
    }
    catch (Exception)
    {
        return 1;
    }
}

// Before CreateBuilder, so the file lands in the environment ahead of the configuration
// providers reading it. `docker compose` supplies the same values through `env_file`.
DotEnvFile.Load(Directory.GetCurrentDirectory());

var builder = WebApplication.CreateBuilder(args);
builder.Logging.AddConsole();

// Production only: Coolify sets Seq__ServerUrl and Seq__ApiKey there and nowhere else, so dev
// and the test host keep logging to the console alone.
if (!string.IsNullOrWhiteSpace(builder.Configuration["Seq:ServerUrl"]))
{
    builder.Logging.AddSeq(builder.Configuration.GetSection("Seq"));
}

// Add services to the container.
// Learn more about configuring OpenAPI at https://aka.ms/aspnet/openapi
builder.Services.AddOpenApi();
builder.Services.AddControllers(options =>
    {
        if (!builder.Environment.IsDevelopment())
        {
            options.Conventions.Add(new RemoveControllerConvention<DevAuthController>());
        }
    })
    .ConfigureApiBehaviorOptions(options => options.InvalidModelStateResponseFactory = InvalidRequest.Answer)
    .AddJsonOptions(options =>
    {
        options.JsonSerializerOptions.Converters.Add(
            new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower));
    });
// What WriteAsJsonAsync uses. Errors written outside a controller, like a version conflict and
// the row it carries, must name enums the way the controllers do.
builder.Services.ConfigureHttpJsonOptions(options =>
    options.SerializerOptions.Converters.Add(
        new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower)));
// Secrets arrive as Jwt__*, Google__* and R2__* from .env.
// Failing at startup beats minting tokens signed with "" or exchanging codes as an empty client.
//
// The signing key is validated in every environment, Development included: an empty key
// throws inside the JwtBearer handler, which runs per request, so skipping the check
// turns a config fault into a 400 on every route rather than a startup crash. It is bound
// rather than read here so that configuration added after this point (the test host's
// in-memory settings) is what gets validated and used.
builder.Services.AddOptions<JwtOptions>()
    .BindConfiguration(JwtOptions.SectionName)
    .ValidateDataAnnotations()
    .ValidateOnStart();

// Google and R2 credentials only matter to the real token exchanger and the real avatar
// storage, both of which the test suite replaces with fakes, so they are only required
// outside Development.
var googleOptions = builder.Services.AddOptions<GoogleOptions>()
    .BindConfiguration(GoogleOptions.SectionName);
var r2Options = builder.Services.AddOptions<R2Options>()
    .BindConfiguration(R2Options.SectionName);

if (!builder.Environment.IsDevelopment())
{
    googleOptions.ValidateDataAnnotations().ValidateOnStart();
    r2Options.ValidateDataAnnotations().ValidateOnStart();
}

// Resolved per context rather than read here, for the same reason as the options above.
builder.Services.AddDbContext<ApplicationDbContext>((services, options) =>
{
    var connectionString = services.GetRequiredService<IConfiguration>().GetConnectionString("DefaultConnection");

    if (string.IsNullOrWhiteSpace(connectionString))
    {
        throw new InvalidOperationException("Connection string 'DefaultConnection' is not configured.");
    }

    options.UseNpgsql(connectionString)
        .ConfigureWarnings(w => w.Ignore(RelationalEventId.PendingModelChangesWarning));
});

builder.Services.AddAuthentication(JwtBearerDefaults.AuthenticationScheme)
    .AddJwtBearer(opts =>
    {
        opts.Events = new JwtBearerEvents
        {
            // A JWT is valid until it expires, so a closed account would otherwise keep
            // working on every device. One lookup per request is the revocation: failing
            // here sends the request to OnChallenge, the same JSON 401 as no token at all.
            OnTokenValidated = async context =>
            {
                var userId = context.Principal?.FindFirstValue(ClaimTypes.NameIdentifier);
                var version = context.Principal?.FindFirstValue(JwtTokenIssuer.TokenVersionClaim);
                var users = context.HttpContext.RequestServices.GetRequiredService<IUserRepository>();

                if (!int.TryParse(userId, out var id)
                    || !await users.AcceptsTokenAsync(id, int.TryParse(version, out var v) ? v : 0))
                {
                    context.Fail("This session has ended.");
                }
            },
            OnChallenge = async context =>
            {
                // Suppress the default response
                context.HandleResponse();

                // Write custom 401 response
                context.Response.StatusCode = StatusCodes.Status401Unauthorized;
                context.Response.ContentType = "application/json";
                var response = new ErrorResponse
                {
                    StatusCode = StatusCodes.Status401Unauthorized,
                    Message = "You must be authenticated to access this resource.",
                };
                
                await context.Response.WriteAsJsonAsync(response);
            }
        };
    });

// Configured from the bound options, not builder.Configuration, for the same reason as above.
builder.Services.AddOptions<JwtBearerOptions>(JwtBearerDefaults.AuthenticationScheme)
    .Configure<IOptions<JwtOptions>>((opts, jwt) =>
    {
        opts.TokenValidationParameters = new TokenValidationParameters
        {
            ValidateIssuer = true,
            ValidIssuer = jwt.Value.Issuer,
            ValidateAudience = false,
            ValidateLifetime = true,
            // The 5-minute default would stretch a 15-minute access token to 20.
            ClockSkew = TimeSpan.FromSeconds(30),
            ValidateIssuerSigningKey = true,
            IssuerSigningKey = new SymmetricSecurityKey(Encoding.UTF8.GetBytes(jwt.Value.SecretKey))
        };
    });
    

// Rate limiting: guards invite-code guessing. Partitioned on the JWT subject claim,
// not User.Identity.Name, which holds the display name here and is not unique.
builder.Services.AddRateLimiter(options =>
{
    options.RejectionStatusCode = StatusCodes.Status429TooManyRequests;

    options.AddPolicy(RateLimitPolicies.InviteRedemption, context =>
        RateLimitPartition.GetFixedWindowLimiter(
            context.User.FindFirstValue(ClaimTypes.NameIdentifier) ?? "anonymous",
            _ => new FixedWindowRateLimiterOptions
            {
                PermitLimit = 10,
                Window = TimeSpan.FromMinutes(1),
                QueueLimit = 0
            }));

    // Behind Coolify's proxy every anonymous caller shares one address, so anonymous reports
    // share one bucket too. Enough for a crash wave to be seen, not enough to flood Seq.
    options.AddPolicy(RateLimitPolicies.ClientReports, context =>
        RateLimitPartition.GetFixedWindowLimiter(
            context.User.FindFirstValue(ClaimTypes.NameIdentifier) ?? "anonymous",
            _ => new FixedWindowRateLimiterOptions
            {
                PermitLimit = 30,
                Window = TimeSpan.FromMinutes(1),
                QueueLimit = 0
            }));

    options.OnRejected = async (context, cancellationToken) =>
    {
        if (context.Lease.TryGetMetadata(MetadataName.RetryAfter, out var retryAfter))
        {
            context.HttpContext.Response.Headers.RetryAfter =
                ((int)retryAfter.TotalSeconds).ToString(NumberFormatInfo.InvariantInfo);
        }

        context.HttpContext.Response.StatusCode = StatusCodes.Status429TooManyRequests;
        context.HttpContext.Response.ContentType = "application/json";

        await context.HttpContext.Response.WriteAsJsonAsync(new ErrorResponse
        {
            StatusCode = StatusCodes.Status429TooManyRequests,
            Message = "Too many attempts. Try again later."
        }, cancellationToken);
    };
});

// /healthz/livez answers without running any check; /healthz/readyz runs the "ready" ones.
builder.Services.AddHealthChecks()
    .AddDbContextCheck<ApplicationDbContext>("database", tags: ["ready"]);

// Repositories
builder.Services.AddScoped<IUserRepository, UserRepository>();
builder.Services.AddScoped<IGroupRepository, GroupRepository>();
builder.Services.AddScoped<IGroupMembershipRepository, GroupMembershipRepository>();
builder.Services.AddScoped<IExpenseRepository, ExpenseRepository>();
builder.Services.AddScoped<IBalanceRepository, BalanceRepository>();
builder.Services.AddScoped<IInviteRepository, InviteRepository>();
builder.Services.AddScoped<IOAuthAccountRepository, OAuthAccountRepository>();
builder.Services.AddScoped<IRefreshTokenRepository, RefreshTokenRepository>();
builder.Services.AddScoped<IRecurringExpenseRepository, RecurringExpenseRepository>();

// Services
builder.Services.AddScoped<IAuthService, AuthService>();
builder.Services.AddScoped<IGroupService, GroupService>();
builder.Services.AddScoped<IGroupReadModel, GroupReadModel>();
builder.Services.AddScoped<IExpenseService, ExpenseService>();
builder.Services.AddScoped<IBalanceService, BalanceService>();
builder.Services.AddScoped<IInviteService, InviteService>();
builder.Services.AddScoped<IOAuthService, OAuthService>();
builder.Services.AddScoped<IRefreshTokenService, RefreshTokenService>();
builder.Services.AddScoped<IProfileService, ProfileService>();
builder.Services.AddScoped<IGroupStatsService, GroupStatsService>();
builder.Services.AddScoped<IRecurringExpenseService, RecurringExpenseService>();

// Utils
// Read by recurring expense catch-up and nothing older; the test host replaces it.
builder.Services.AddSingleton(TimeProvider.System);
builder.Services.AddScoped<IJwtTokenIssuer, JwtTokenIssuer>();
builder.Services.AddScoped<IGoogleTokenExchanger, GoogleTokenExchanger>();
// The app waits 60 seconds for an answer and the default here is 100, so without this a Google
// that never answers would never become a 503.
builder.Services.AddHttpClient(nameof(GoogleTokenExchanger), http => http.Timeout = TimeSpan.FromSeconds(15));
builder.Services.AddSingleton(services => new Lazy<IAmazonS3>(() =>
    R2AvatarStorage.CreateClient(services.GetRequiredService<IOptions<R2Options>>().Value)));
builder.Services.AddScoped<IAvatarStorage, R2AvatarStorage>();
builder.Services.AddScoped<IAvatarResolver, AvatarResolver>();

// Background
builder.Services.AddGroupLedger();
builder.Services.AddSingleton<TransactionProcessedSignal>();
builder.Services.AddHostedService<TransactionBackgroundService>();

var app = builder.Build();

// Apply pending migrations on boot so a deploy against a fresh or lagging database
// self-heals; MigrateAsync is a no-op once the schema is current.
using (var scope = app.Services.CreateScope())
{
    var db = scope.ServiceProvider.GetRequiredService<ApplicationDbContext>();
    // Before the host starts, so the ledger's startup recovery sees backfilled pending flags.
    await db.Database.MigrateAsync();
}

// Configure the HTTP request pipeline.
if (app.Environment.IsDevelopment())
{
    app.MapOpenApi();
    app.MapScalarApiReference();
}

// Middleware
// First, so every response carries the id, including 401s, 429s and validation problems. It
// matches the RequestId scope on this request's log events in Seq.
app.Use((context, next) =>
{
    context.Response.Headers["X-Trace-Id"] = context.TraceIdentifier;
    return next(context);
});
app.UseMiddleware<GlobalExceptionHandlingMiddleware>();
app.UseAuthentication();
app.UseAuthorization();
// Must run after UseAuthentication, otherwise the partition key claim is null.
app.UseRateLimiter();

// app.UseHttpsRedirection();

app.MapControllers();

// Liveness restarts a wedged container (the Docker HEALTHCHECK); readiness also needs the
// database. Plain-text status only, so no exception or connection detail reaches the body.
var healthz = app.MapGroup("/healthz");
healthz.MapHealthChecks("/livez", new HealthCheckOptions { Predicate = _ => false });
healthz.MapHealthChecks("/readyz", new HealthCheckOptions { Predicate = check => check.Tags.Contains("ready") });

// The seed command runs the host: the recomputation it requests is performed by a hosted
// service, so seeding and returning would queue work no worker is there to do.
if (args.Contains("seed"))
{
    return await SeedCommand.RunAsync(app);
}

app.Run();

return 0;

public partial class Program;