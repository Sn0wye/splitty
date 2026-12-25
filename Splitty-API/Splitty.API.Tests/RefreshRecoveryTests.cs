using System.Data.Common;
using System.Net;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Diagnostics;
using Splitty.Domain.Entities;

namespace Splitty.API.Tests;

/// <summary>
/// A refresh whose answer was lost leaves the app holding a token that was already used. It may
/// send that token again and stay signed in, unless its replacement was used too. Whatever order
/// requests arrive in, a family never has two live tokens. See
/// docs/adr/0005-short-access-tokens-with-rotating-refresh-tokens.md.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class RefreshRecoveryTests(ApiFactory factory)
{
    private readonly ApiClient _client = ApiClient.Create(factory);

    [Fact]
    public async Task A_lost_answer_can_be_asked_for_again_however_often_it_is_lost()
    {
        var user = await _client.SignInAsync();
        for (var lost = 0; lost < 4; lost++) await RefreshAsync(user.RefreshToken);

        var heard = await RefreshAsync(user.RefreshToken);

        Assert.Equal(1, await LiveTokensAsync(user.Id));
        Assert.Equal(HttpStatusCode.OK,
            (await ApiClient.Create(factory, heard.Token).GetProfileAsync()).StatusCode);
        await RefreshAsync(heard.RefreshToken);
    }

    /// Someone replays a stolen token while the phone holds its replacement. The phone's next
    /// refresh ends the session for both.
    [Fact]
    public async Task The_replacement_a_recovery_dropped_still_counts_as_reuse()
    {
        var user = await _client.SignInAsync();
        var phone = await RefreshAsync(user.RefreshToken);
        var thief = await RefreshAsync(user.RefreshToken);

        await AssertEndedAsync(user.Id, phone.RefreshToken, thief.RefreshToken, user.RefreshToken);
    }

    [Fact]
    public async Task A_token_whose_replacement_was_used_still_counts_as_reuse()
    {
        var user = await _client.SignInAsync();
        var second = await RefreshAsync(user.RefreshToken);
        var third = await RefreshAsync(second.RefreshToken);

        await AssertEndedAsync(user.Id, user.RefreshToken, third.RefreshToken, second.RefreshToken);
    }

    /// Counted from the first answer that was lost, so asking again does not extend it.
    [Theory]
    [InlineData(29, true)]
    [InlineData(31, false)]
    public async Task A_lost_answer_can_be_asked_for_again_for_30_days(int days, bool recovers)
    {
        var user = await _client.SignInAsync();
        await RefreshAsync(user.RefreshToken);
        var unheard = await RefreshAsync(user.RefreshToken);
        await factory.UseDbAsync(db => db.RefreshToken
            .Where(t => t.UserId == user.Id && t.ReplacedById != null)
            .ExecuteUpdateAsync(s => s.SetProperty(t => t.RevokedAt, DateTime.UtcNow.AddDays(-days))));

        if (recovers) await RefreshAsync(user.RefreshToken);
        else await AssertEndedAsync(user.Id, user.RefreshToken, unheard.RefreshToken);
    }

    [Fact]
    public async Task An_expired_token_cannot_be_used_to_recover()
    {
        var user = await _client.SignInAsync();
        await RefreshAsync(user.RefreshToken);
        await factory.UseDbAsync(db => db.RefreshToken
            .Where(t => t.UserId == user.Id && t.ReplacedById != null)
            .ExecuteUpdateAsync(s => s.SetProperty(t => t.ExpiresAt, DateTime.UtcNow.AddMinutes(-1))));

        await AssertRefusedAsync(user.RefreshToken);
    }

    [Fact]
    public async Task Signing_out_with_the_old_token_ends_the_replacement_nobody_received()
    {
        var user = await _client.SignInAsync();
        var unheard = await RefreshAsync(user.RefreshToken);

        await _client.LogoutAsync(user.RefreshToken);

        await AssertEndedAsync(user.Id, user.RefreshToken, unheard.RefreshToken);
    }

    [Fact]
    public async Task Closing_the_account_leaves_nothing_to_recover_after_it_reopens()
    {
        var email = $"{Guid.NewGuid():N}@splitty.test";
        var phone = await _client.SignInAsync(email, subject: email);
        var unheard = await RefreshAsync(phone.RefreshToken);
        (await ApiClient.Create(factory, unheard.Token).DeactivateAccountAsync()).EnsureSuccessStatusCode();
        await AssertRefusedAsync(phone.RefreshToken);

        await _client.SignInAsync(email, subject: email);

        await AssertRefusedAsync(phone.RefreshToken);
        await AssertRefusedAsync(unheard.RefreshToken);
    }

    /// The replacement is not committed yet, so a statement that only looks for live rows
    /// misses it, and the old token would bring the session back.
    [Theory]
    [InlineData("logout")]
    [InlineData("deactivate")]
    public async Task Ending_the_session_while_a_refresh_commits_leaves_nothing_to_recover(string end)
    {
        var email = $"{Guid.NewGuid():N}@splitty.test";
        var user = await _client.SignInAsync(email, subject: email);
        var signedIn = ApiClient.Create(factory, user.Token);
        Task<HttpResponseMessage>? ending = null;
        await using var host = factory.WithInterceptor(new BeforeRefreshCommit(async () =>
        {
            ending = end == "logout" ? _client.LogoutAsync(user.RefreshToken) : signedIn.DeactivateAccountAsync();
            await WaitUntilBlockedAsync(ending);
        }));

        await ApiClient.Create(host).RefreshAsync(user.RefreshToken);
        (await ending!).EnsureSuccessStatusCode();

        Assert.Equal(0, await LiveTokensAsync(user.Id));
        if (end == "deactivate") await _client.SignInAsync(email, subject: email);
        await AssertRefusedAsync(user.RefreshToken);
    }

    /// The app gave up on the first request and sent the token again. Whichever commits first,
    /// the other changes nothing, so it cannot end the session the app has just been given.
    [Fact]
    public async Task Of_two_refreshes_with_one_token_the_later_one_changes_nothing()
    {
        var user = await _client.SignInAsync();

        var (late, first) = await OvertakeAsync(user.RefreshToken, user.RefreshToken);

        await AssertTryAgainAsync(late);
        Assert.Equal(1, await LiveTokensAsync(user.Id));
        await RefreshAsync(first.RefreshToken);
    }

    [Fact]
    public async Task The_refresh_that_came_second_can_be_sent_again()
    {
        var user = await _client.SignInAsync();
        var (late, first) = await OvertakeAsync(user.RefreshToken, user.RefreshToken);
        await AssertTryAgainAsync(late);

        var again = await RefreshAsync(user.RefreshToken);

        Assert.Equal(1, await LiveTokensAsync(user.Id));
        await AssertEndedAsync(user.Id, first.RefreshToken, again.RefreshToken);
    }

    [Fact]
    public async Task A_recovery_overtaken_by_the_first_use_of_the_replacement_changes_nothing()
    {
        var user = await _client.SignInAsync();
        var replacement = await RefreshAsync(user.RefreshToken);

        var (recovery, used) = await OvertakeAsync(user.RefreshToken, replacement.RefreshToken);

        await AssertTryAgainAsync(recovery);
        Assert.Equal(1, await LiveTokensAsync(user.Id));
        await AssertEndedAsync(user.Id, user.RefreshToken, used.RefreshToken);
    }

    [Fact]
    public async Task The_first_use_of_a_replacement_overtaken_by_a_recovery_gets_no_token()
    {
        var user = await _client.SignInAsync();
        var replacement = await RefreshAsync(user.RefreshToken);

        var (use, recovered) = await OvertakeAsync(replacement.RefreshToken, user.RefreshToken);

        await AssertTryAgainAsync(use);
        Assert.Equal(1, await LiveTokensAsync(user.Id));
        await AssertEndedAsync(user.Id, replacement.RefreshToken, recovered.RefreshToken);
    }

    [Fact]
    public async Task Many_refreshes_at_once_with_one_token_leave_one_live_token()
    {
        for (var round = 0; round < 5; round++)
        {
            var user = await _client.SignInAsync();

            var answers = await Task.WhenAll(Enumerable.Range(0, 10)
                .Select(_ => _client.RefreshAsync(user.RefreshToken)));

            Assert.All(answers, a => Assert.Contains(a.StatusCode,
                new[] { HttpStatusCode.OK, HttpStatusCode.ServiceUnavailable }));
            Assert.Equal(1, await LiveTokensAsync(user.Id));
            await RefreshAsync(user.RefreshToken);
        }
    }

    /// Holds a refresh with one token after it has read its rows, until a refresh with the
    /// other token has finished.
    private async Task<(HttpResponseMessage Late, (string Token, string RefreshToken) First)> OvertakeAsync(
        string late, string first)
    {
        (string, string) overtook = default;
        var interceptor = new CommandInterceptor();
        await using var host = factory.WithInterceptor(interceptor);
        var client = ApiClient.Create(host);
        interceptor.Before(
            command => command.CommandText.Contains("NO KEY UPDATE")
                || command.CommandText.StartsWith("INSERT INTO \"RefreshToken\"", StringComparison.Ordinal),
            async () => overtook = await RefreshAsync(first));

        var response = await client.RefreshAsync(late);
        Assert.True(overtook != default, "The late refresh never got as far as writing.");

        return (response, overtook);
    }

    private async Task<(string Token, string RefreshToken)> RefreshAsync(string refreshToken)
    {
        var body = await _client.ReadJsonAsync(await _client.RefreshAsync(refreshToken));

        return (body.GetProperty("token").GetString()!, body.GetProperty("refreshToken").GetString()!);
    }

    /// Presents a token that ends the session, then checks that none of the others works.
    private async Task AssertEndedAsync(int userId, string reused, params string[] others)
    {
        await AssertRefusedAsync(reused);
        Assert.Equal(0, await LiveTokensAsync(userId));
        foreach (var other in others) await AssertRefusedAsync(other);
    }

    private async Task AssertRefusedAsync(string refreshToken)
    {
        var response = await _client.RefreshAsync(refreshToken);

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
        Assert.Equal("The refresh token is invalid or has expired. Sign in again.",
            (await ErrorResponseAssertions.ReadErrorAsync(response)).Message);
    }

    /// A 5xx, because the app ends the session on a 401 and may drop a write on any other 4xx.
    private static Task AssertTryAgainAsync(HttpResponseMessage response) =>
        ErrorResponseAssertions.AssertErrorAsync(response, HttpStatusCode.ServiceUnavailable);

    private Task<int> LiveTokensAsync(int userId) => factory.UseDbAsync(db =>
        db.RefreshToken.CountAsync(t => t.UserId == userId && t.RevokedAt == null));

    /// Until the request waits for a lock another request holds.
    private async Task WaitUntilBlockedAsync(Task request)
    {
        for (var attempt = 0; attempt < 200; attempt++)
        {
            Assert.False(request.IsCompleted, "The request finished without waiting for the refresh.");
            if (await factory.UseDbAsync(db => db.Database.SqlQuery<int>(
                    $"""SELECT count(*)::int AS "Value" FROM pg_stat_activity WHERE wait_event_type = 'Lock'""")
                    .SingleAsync()) > 0) return;
            await Task.Delay(25);
        }

        Assert.Fail("The request never waited for the refresh.");
    }

    /// Runs once, when a refresh has written its rows and is about to commit them.
    private sealed class BeforeRefreshCommit(Func<Task> run) : DbTransactionInterceptor
    {
        private Func<Task>? _run = run;

        public override async ValueTask<InterceptionResult> TransactionCommittingAsync(
            DbTransaction transaction,
            TransactionEventData eventData,
            InterceptionResult result,
            CancellationToken cancellationToken = default)
        {
            if (eventData.Context!.ChangeTracker.Entries().Any(e => e.Entity is RefreshToken)
                && Interlocked.Exchange(ref _run, null) is { } hook) await hook();

            return result;
        }
    }
}
