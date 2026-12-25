using System.Net;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Splitty.Infrastructure;
using Splitty.Service;
using Splitty.Service.Interfaces;

namespace Splitty.API.Tests;

[Collection(nameof(ApiCollection))]
public sealed class OAuthSignInTests
{
    private static readonly JsonSerializerOptions Json = new() { PropertyNameCaseInsensitive = true };

    private readonly ApiFactory _factory;

    public OAuthSignInTests(ApiFactory factory)
    {
        _factory = factory;
    }

    [Fact]
    public async Task Verified_email_links_a_second_identity_to_one_user()
    {
        var email = Email();
        var client = ApiClient.Create(_factory);

        var first = await client.SignInResponseAsync(
            FakeGoogleTokenExchanger.Encode("sub-first", email, emailVerified: true, "Ada"));
        first.EnsureSuccessStatusCode();
        var userId = (await first.Content.ReadFromJsonAsync<JsonElement>(Json))
            .GetProperty("user").GetProperty("id").GetInt32();

        // Same person, same verified address, a subject the API has never seen.
        var second = await client.SignInResponseAsync(
            FakeGoogleTokenExchanger.Encode("sub-second", email, emailVerified: true, "Ada"));
        second.EnsureSuccessStatusCode();
        var linkedId = (await second.Content.ReadFromJsonAsync<JsonElement>(Json))
            .GetProperty("user").GetProperty("id").GetInt32();

        Assert.Equal(userId, linkedId);
        Assert.Equal(1, await CountUsersAsync(email));
        Assert.Equal(2, await CountAccountsAsync(userId));
    }

    /// The takeover case, and the reason the exchanger is a seam at all: an unverified
    /// address that happens to match an existing user must never reach that account.
    [Fact]
    public async Task Unverified_email_does_not_link_to_an_existing_user()
    {
        var email = Email();
        var client = ApiClient.Create(_factory);

        var first = await client.SignInResponseAsync(
            FakeGoogleTokenExchanger.Encode("sub-owner", email, emailVerified: true, "Ada"));
        first.EnsureSuccessStatusCode();
        var userId = (await first.Content.ReadFromJsonAsync<JsonElement>(Json))
            .GetProperty("user").GetProperty("id").GetInt32();

        var attacker = await client.SignInResponseAsync(
            FakeGoogleTokenExchanger.Encode("sub-attacker", email, emailVerified: false, "Mallory"));

        await ErrorResponseAssertions.AssertErrorAsync(attacker, HttpStatusCode.BadRequest);

        // The attacker's subject must not exist at all: not against the victim, and not
        // against any other user either. Asserting only "did not return 200" would pass
        // even if the row had been written.
        Assert.Equal(0, await CountBySubjectAsync("sub-attacker"));
        Assert.Equal(1, await CountAccountsAsync(userId));
        Assert.Equal(1, await CountUsersAsync(email));
    }

    [Fact]
    public async Task Rejected_code_is_401_not_500()
    {
        var response = await ApiClient.Create(_factory)
            .SignInResponseAsync(FakeGoogleTokenExchanger.RejectedCode);

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
    }

    /// The app tells the member Google turned them down on a 401, so an outage must not be one.
    [Theory]
    [InlineData("500")]
    [InlineData("503")]
    [InlineData("429")]
    [InlineData("unreachable")]
    [InlineData("timeout")]
    public async Task Google_failing_is_a_503_and_logged(string failure)
    {
        var logs = new CapturingLoggerProvider();
        await using var host = WithGoogle(_ => failure switch
        {
            "unreachable" => throw new HttpRequestException("Connection refused"),
            // What HttpClient throws when its own timeout runs out.
            "timeout" => throw new TaskCanceledException("Timed out", new TimeoutException()),
            _ => new HttpResponseMessage((HttpStatusCode)int.Parse(failure))
        }, logs);

        var response = await ApiClient.Create(host).SignInResponseAsync("one-time-code");

        Assert.Equal(HttpStatusCode.ServiceUnavailable, response.StatusCode);
        Assert.Equal("The service is temporarily unavailable. Try again later.",
            (await ErrorResponseAssertions.ReadErrorAsync(response)).Message);
        Assert.Single(logs.Errors, entry => entry.StartsWith("Unhandled exception on", StringComparison.Ordinal));
    }

    [Theory]
    [InlineData(HttpStatusCode.BadRequest, """{"error":"invalid_grant"}""")]
    [InlineData(HttpStatusCode.OK, "{}")]
    [InlineData(HttpStatusCode.OK, """{"id_token":"not-a-token"}""")]
    public async Task Google_refusing_the_code_is_a_401(HttpStatusCode status, string body)
    {
        await using var host = WithGoogle(_ => new HttpResponseMessage(status)
        {
            Content = new StringContent(body, Encoding.UTF8, "application/json")
        });

        var response = await ApiClient.Create(host).SignInResponseAsync("one-time-code");

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
        Assert.Equal("Google sign-in failed.", (await ErrorResponseAssertions.ReadErrorAsync(response)).Message);
    }

    /// The real exchanger, with <paramref name="answer"/> in Google's place.
    private WebApplicationFactory<Program> WithGoogle(
        Func<HttpRequestMessage, HttpResponseMessage> answer,
        CapturingLoggerProvider? logs = null) =>
        _factory.WithWebHostBuilder(builder => builder.ConfigureTestServices(services =>
        {
            services.AddScoped<IGoogleTokenExchanger, GoogleTokenExchanger>();
            services.AddHttpClient(nameof(GoogleTokenExchanger))
                .ConfigurePrimaryHttpMessageHandler(() => new StubHandler(answer));
            if (logs is not null) services.AddSingleton<ILoggerProvider>(logs);
        }));

    private sealed class StubHandler(Func<HttpRequestMessage, HttpResponseMessage> answer) : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request, CancellationToken cancellationToken)
        {
            await Task.Yield();
            return answer(request);
        }
    }

    /// Google supplies both, so the person signing up could not fix either. The name counts
    /// code points, like its column, and is not cut inside one.
    [Fact]
    public async Task Sign_up_shortens_a_name_too_long()
    {
        var name = string.Concat(Enumerable.Repeat("😀", 256));

        Assert.Equal(name[..^2], (await SignUpAsync(name)).GetProperty("name").GetString());
    }

    [Fact]
    public async Task Sign_up_drops_a_character_that_cannot_be_stored()
    {
        Assert.Equal("Ada", (await SignUpAsync("A\0da")).GetProperty("name").GetString());
    }

    [Theory]
    [InlineData(255, true)]
    [InlineData(256, false)]
    public async Task Sign_up_keeps_only_a_picture_that_fits(int length, bool kept)
    {
        var picture = "https://lh3.googleusercontent.com/".PadRight(length, 'a');

        var avatar = (await SignUpAsync("Ada", picture)).GetProperty("avatarUrl").GetString();

        if (kept) Assert.Equal(picture, avatar);
        else Assert.StartsWith("https://api.dicebear.com/", avatar);
    }

    /// The profile of someone who signs up with what Google sent, and signs in once more.
    private async Task<JsonElement> SignUpAsync(string name, string picture = "")
    {
        var client = ApiClient.Create(_factory);
        var (email, subject) = (Email(), Guid.NewGuid().ToString("N"));

        var user = await client.SignInAsync(email, name, subject, picture);
        Assert.Equal(user.Id, (await client.SignInAsync(email, name, subject, picture)).Id);

        var signedIn = ApiClient.Create(_factory, user.Token);
        return await signedIn.ReadJsonAsync(await signedIn.GetProfileAsync());
    }

    private static string Email() => $"{Guid.NewGuid():N}@splitty.test";

    private async Task<int> CountAccountsAsync(int userId)
    {
        using var scope = _factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<ApplicationDbContext>();

        return await db.OAuthAccount.CountAsync(a => a.UserId == userId);
    }

    private async Task<int> CountBySubjectAsync(string subject)
    {
        using var scope = _factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<ApplicationDbContext>();

        return await db.OAuthAccount.CountAsync(a => a.Subject == subject);
    }

    private async Task<int> CountUsersAsync(string email)
    {
        using var scope = _factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<ApplicationDbContext>();

        return await db.User.CountAsync(u => u.Email == email);
    }
}
