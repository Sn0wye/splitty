using System.Data.Common;
using System.Net;
using System.Text.Json;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Diagnostics;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Npgsql;
using Splitty.Domain.Entities;

namespace Splitty.API.Tests;

/// <summary>
/// A request the database failed is answered with a 5xx, never a 4xx: the app gives up an
/// offline write on a 400 and signs the member out on a 401. The 5xx promises that sending the
/// same write again is safe, whether or not its commit went through. See
/// docs/adr/0008-offline-writes.md.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class DatabaseFailureTests(ApiFactory factory)
{
    private const string Unavailable = "The service is temporarily unavailable. Try again later.";

    [Fact]
    public async Task Every_route_answers_503_while_the_database_is_unreachable()
    {
        var logs = new CapturingLoggerProvider();
        await using var host = factory.WithWebHostBuilder(builder =>
            builder.ConfigureTestServices(services => services.AddSingleton<ILoggerProvider>(logs)));
        var group = await GroupFixture.CreateAsync(host);
        var expenseId = await group.CreateExpenseAsync(amount: 20m, share: 10m);
        await host.WaitForSettledAsync(group.Id);
        var anonymous = ApiClient.Create(host);
        var refreshToken = (await anonymous.SignInAsync()).RefreshToken;

        // Read again for every context, so from here on no request reaches a database.
        host.Services.GetRequiredService<IConfiguration>()["ConnectionStrings:DefaultConnection"] =
            "Host=127.0.0.1;Port=1;Database=splitty;Username=splitty;Password=splitty";

        var requests = new Dictionary<string, Func<Task<HttpResponseMessage>>>
        {
            // The first four fail while the access token is being checked.
            ["read"] = () => group.Owner.GetGroupAsync(group.Id),
            ["create"] = () => group.Owner.CreateExpenseAsync(group.Id, Taxi(group, Guid.NewGuid())),
            ["edit"] = () => group.Owner.UpdateExpenseAsync(group.Id, expenseId, new { description = "Bus" }),
            ["profile"] = () => group.Owner.GetProfileAsync(),
            ["refresh"] = () => anonymous.RefreshAsync(refreshToken),
            ["google sign-in"] = () => anonymous.SignInResponseAsync(
                FakeGoogleTokenExchanger.Encode("subject", "ada@splitty.test", emailVerified: true, "Ada"))
        };

        foreach (var (name, send) in requests)
        {
            var logged = FaultsIn(logs);
            await AssertUnavailableAsync(await send(), name);
            Assert.True(FaultsIn(logs) == logged + 1, $"{name} was not logged as a fault");
        }
    }

    /// The connection is ended by the database as the commit is sent, so nothing is saved.
    [Theory]
    [InlineData("create")]
    [InlineData("edit")]
    [InlineData("settle")]
    public Task A_write_whose_commit_failed_is_applied_once_by_a_resend(string write) =>
        ResendAfterAsync(write, committed: false);

    /// The commit goes through and its answer is lost, so the client is told of a failure.
    [Theory]
    [InlineData("create")]
    [InlineData("edit")]
    [InlineData("settle")]
    public Task A_write_whose_commit_answer_was_lost_is_not_applied_again_by_a_resend(string write) =>
        ResendAfterAsync(write, committed: true);

    private async Task ResendAfterAsync(string write, bool committed)
    {
        var group = await GroupFixture.CreateAsync(factory);
        var expenseId = await group.CreateExpenseAsync(amount: 20m, share: 10m);
        await factory.WaitForSettledAsync(group.Id);

        var failure = new CommitFailure(factory, committed);
        await using var host = factory.WithInterceptor(failure).WithFastTimers();
        var guest = ApiClient.Create(host, group.GuestToken);
        var id = Guid.NewGuid();
        Func<Task<HttpResponseMessage>> send = write switch
        {
            "create" => () => guest.CreateExpenseAsync(group.Id, Taxi(group, id)),
            "edit" => () => guest.UpdateExpenseAsync(group.Id, expenseId,
                new { description = "Bus", baseVersion = 1, opId = id }),
            _ => () => guest.SettleUpAsync(group.Id, new { withUserId = group.OwnerId, amount = 4m, clientId = id })
        };

        failure.Arm();
        await AssertUnavailableAsync(await send(), write);
        Assert.True(failure.Fired);
        Assert.Equal(committed ? 1 : 0, await AppliedAsync());

        var resent = await guest.ReadJsonAsync(await send());
        var again = await guest.ReadJsonAsync(await send());

        Assert.Equal(resent.GetProperty("id").GetInt32(), again.GetProperty("id").GetInt32());
        Assert.Equal(1, await AppliedAsync());
        Assert.Equal(write == "edit" ? 2 : 1, again.GetProperty("version").GetInt32());
        // A resend that finds the row writes nothing, so the group must have been left pending.
        await factory.WaitForSettledAsync(group.Id);
        Assert.Equal(write switch { "create" => 15m, "edit" => 10m, _ => 6m },
            (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));

        Task<int> AppliedAsync() => factory.UseDbAsync(db => db.Expense.CountAsync(e =>
            e.GroupId == group.Id && (e.ClientId == id || e.LastOpId == id)));
    }

    /// Otherwise the resend would look like a stolen token and sign the member out.
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task A_refresh_whose_commit_failed_or_was_not_heard_can_be_sent_again(bool committed)
    {
        var failure = new CommitFailure(factory, committed);
        await using var host = factory.WithInterceptor(failure);
        var client = ApiClient.Create(host);
        var refreshToken = (await client.SignInAsync()).RefreshToken;

        failure.Arm();
        await AssertUnavailableAsync(await client.RefreshAsync(refreshToken), "refresh");
        Assert.True(failure.Fired);

        Assert.Equal(HttpStatusCode.OK, (await client.RefreshAsync(refreshToken)).StatusCode);
    }

    /// Entity Framework and .NET throw the same type for their own reasons, in words that mean
    /// nothing to a member.
    [Fact]
    public async Task An_invalid_operation_nobody_threw_on_purpose_is_a_500()
    {
        var interceptor = new CommandInterceptor();
        await using var host = factory.WithInterceptor(interceptor);
        var client = ApiClient.Create(host, (await ApiClient.Create(host).SignInAsync()).Token);
        interceptor.Before(command => command.CommandText.Contains("\"Email\""),
            () => throw new InvalidOperationException("Sequence contains no elements."));

        var response = await client.GetProfileAsync();

        Assert.Equal(HttpStatusCode.InternalServerError, response.StatusCode);
        Assert.Equal("An error occurred while processing your request.",
            (await ErrorResponseAssertions.ReadErrorAsync(response)).Message);
    }

    private static object Taxi(GroupFixture group, Guid clientId) => new
    {
        clientId,
        paidBy = group.OwnerId,
        amount = 10m,
        description = "Taxi",
        splitMode = "equal",
        splits = new[]
        {
            new { userId = group.OwnerId, amount = 5m },
            new { userId = group.GuestId, amount = 5m }
        }
    };

    private static int FaultsIn(CapturingLoggerProvider logs) =>
        logs.Errors.Count(entry => entry.StartsWith("Unhandled exception on", StringComparison.Ordinal));

    private static async Task AssertUnavailableAsync(HttpResponseMessage response, string request)
    {
        var error = JsonDocument.Parse(await response.Content.ReadAsStringAsync()).RootElement;
        Assert.True(response.StatusCode == HttpStatusCode.ServiceUnavailable,
            $"{request} answered {(int)response.StatusCode}: {error}");
        Assert.Equal(503, error.GetProperty("statusCode").GetInt32());
        Assert.Equal(Unavailable, error.GetProperty("message").GetString());
    }

    /// <summary>
    /// Fails the next commit of a request, once armed. The replay's transactions track neither
    /// of these rows, so the worker never uses it up.
    /// </summary>
    private sealed class CommitFailure(ApiFactory factory, bool committed) : DbTransactionInterceptor
    {
        private int _armed;

        public bool Fired { get; private set; }

        public void Arm() => _armed = 1;

        public override async ValueTask<InterceptionResult> TransactionCommittingAsync(
            DbTransaction transaction,
            TransactionEventData eventData,
            InterceptionResult result,
            CancellationToken cancellationToken = default)
        {
            if (!committed && Fires(eventData))
            {
                var pid = ((NpgsqlConnection)transaction.Connection!).ProcessID;
                Assert.True(await factory.UseDbAsync(db => db.Database
                    .SqlQuery<bool>($"SELECT pg_terminate_backend({pid}, 5000) AS \"Value\"").SingleAsync()));
            }

            return result;
        }

        public override Task TransactionCommittedAsync(
            DbTransaction transaction,
            TransactionEndEventData eventData,
            CancellationToken cancellationToken = default) =>
            committed && Fires(eventData)
                ? Task.FromException(new NpgsqlException("Exception while reading from stream", new IOException()))
                : Task.CompletedTask;

        private bool Fires(DbContextEventData eventData)
        {
            if (!eventData.Context!.ChangeTracker.Entries().Any(e => e.Entity is Expense or RefreshToken)) return false;
            if (Interlocked.Exchange(ref _armed, 0) == 0) return false;

            return Fired = true;
        }
    }
}
