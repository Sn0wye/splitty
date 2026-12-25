using System.Collections.Concurrent;
using System.Data.Common;
using System.Diagnostics;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.EntityFrameworkCore;
using Splitty.Domain.Entities;
using Splitty.Service;

namespace Splitty.API.Tests;

/// <summary>
/// The pending-generation protocol as a client and the database see it: how many replays a
/// burst costs, when settling opens again, and that the derived rows agree once drained.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class GroupLedgerTests(ApiFactory factory)
{
    private const int BurstSize = 3;

    [Fact]
    public async Task A_burst_of_writes_behind_a_held_replay_costs_one_further_replay()
    {
        var group = await SettledGroupAsync();
        using var gate = new RecomputeGate(group.Id);
        await using var gated = factory.WithGate(gate);
        var owner = ApiClient.Create(gated, group.OwnerToken);

        await HoldReplayThenBurstAsync(gate, owner, group);

        gate.Release();
        await gated.WaitForSettledAsync(group.Id);

        Assert.Equal(2, gate.Entries);
        var summary = await owner.ReadSummaryAsync(group.Id);
        Assert.False(summary.BalancesPending);
        Assert.Equal(10m * (2 + BurstSize), summary.AmountOwedBy(group.OwnerId, group.GuestId));
    }

    [Fact]
    public async Task Settlement_is_accepted_while_a_replay_is_held_and_the_last_replay_counts_it()
    {
        var group = await SettledGroupAsync();
        using var gate = new RecomputeGate(group.Id);
        await using var gated = factory.WithGate(gate);
        var owner = ApiClient.Create(gated, group.OwnerToken);
        var guest = ApiClient.Create(gated, group.GuestToken);

        await HoldReplayThenBurstAsync(gate, owner, group);
        gate.Release(1);
        await gate.WaitForEntryAsync(2);

        // The cap reads the rows (ADR 0009), so pending no longer refuses a settlement.
        Assert.True((await guest.ReadSummaryAsync(group.Id)).BalancesPending);
        (await guest.SettleUpAsync(group.Id, new { withUserId = group.OwnerId, amount = 1m }))
            .EnsureSuccessStatusCode();

        gate.Release();
        await gated.WaitForSettledAsync(group.Id);

        var summary = await owner.ReadSummaryAsync(group.Id);
        Assert.False(summary.BalancesPending);
        Assert.Equal(10m * (2 + BurstSize) - 1m, summary.AmountOwedBy(group.OwnerId, group.GuestId));
    }

    /// <summary>
    /// Fails the replay's last statement, the pending clear, after balances and simplified
    /// debts have been saved in the same transaction. None of it may survive the rollback. The
    /// retry is held at the same statement, so the figures are read before it commits.
    /// </summary>
    [Fact]
    public async Task A_replay_that_fails_mid_write_leaves_the_last_figures_and_the_group_pending()
    {
        var group = await SettledGroupAsync();
        var interceptor = new CommandInterceptor();
        await using var host = factory.WithInterceptor(interceptor);
        var owner = ApiClient.Create(host, group.OwnerToken);

        // Fired completes only when a hook returns, so this one reports that it ran itself.
        var failedWrite = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var retry = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        interceptor.Before(command => IsPendingClear(command, group.Id), () =>
        {
            interceptor.Before(command => IsPendingClear(command, group.Id), () => retry.Task);
            failedWrite.TrySetResult();
            throw new InvalidOperationException("fail mid-write");
        });

        (await owner.CreateExpenseAsync(group.Id, Dinner(group))).EnsureSuccessStatusCode();
        await failedWrite.Task.WaitAsync(TimeSpan.FromSeconds(30));

        var failed = await owner.ReadSummaryAsync(group.Id);
        Assert.True(failed.BalancesPending);
        Assert.Equal(10m, failed.AmountOwedBy(group.OwnerId, group.GuestId));
        Assert.Equal(-10m, await GuestNetAsync(host, group));

        retry.TrySetResult();
        await host.WaitForSettledAsync(group.Id);

        var recovered = await owner.ReadSummaryAsync(group.Id);
        Assert.False(recovered.BalancesPending);
        Assert.Equal(20m, recovered.AmountOwedBy(group.OwnerId, group.GuestId));
        Assert.Equal(-20m, await GuestNetAsync(host, group));
    }

    /// The failed request is retried on its own: nothing else is written to the group.
    [Fact]
    public async Task A_failed_replay_is_retried_until_it_succeeds()
    {
        var group = await SettledGroupAsync();
        var replays = 0;
        await using var host = factory.WithReplay((groupId, replay) =>
            groupId == group.Id && Interlocked.Increment(ref replays) <= 2
                ? Task.FromException(new InvalidOperationException("recompute failed"))
                : replay());

        (await ApiClient.Create(host, group.OwnerToken).CreateExpenseAsync(group.Id, Dinner(group))).EnsureSuccessStatusCode();
        await host.WaitForSettledAsync(group.Id);

        Assert.Equal(3, Volatile.Read(ref replays));
        Assert.Equal(20m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    [Fact]
    public void Retries_wait_twice_as_long_each_time_up_to_five_minutes()
    {
        Assert.Equal([1, 2, 4, 8], Enumerable.Range(1, 4).Select(n => GroupLedger.RetryDelay(n).TotalSeconds));
        Assert.Equal(TimeSpan.FromMinutes(5), GroupLedger.RetryDelay(10));
        Assert.Equal(TimeSpan.FromMinutes(5), GroupLedger.RetryDelay(int.MaxValue));
    }

    // Two hosts on one database, as during a deploy that starts the new one before stopping
    // the old one. Each has its own worker, so the queue alone does not keep them apart.

    /// <summary>
    /// The first host has read the rows when an expense lands on the second one. Its older
    /// figures must not end up over the second host's, which already cleared the flag.
    /// </summary>
    [Fact]
    public async Task A_replay_on_another_host_never_overwrites_newer_figures()
    {
        var group = await SettledGroupAsync();
        var interceptor = new CommandInterceptor();
        await using var slow = factory.WithInterceptor(interceptor);
        interceptor.Before(
            command => command.CommandText.Contains("DELETE FROM \"SimplifiedDebt\"") && IsFor(command, group.Id),
            async () =>
            {
                await group.CreateExpenseAsync(amount: 20m, share: 10m);
                await WaitForSettledOrBlockedAsync(group.Id);
            });

        (await ApiClient.Create(slow, group.OwnerToken).RequestSummaryRefreshAsync(group.Id)).EnsureSuccessStatusCode();
        await interceptor.Fired;
        await factory.WaitForSettledAsync(group.Id);
        await WaitForIdleAsync();

        var summary = await group.Owner.ReadSummaryAsync(group.Id);
        Assert.False(summary.BalancesPending);
        Assert.Equal(20m, summary.AmountOwedBy(group.OwnerId, group.GuestId));
    }

    /// <summary>
    /// Neither host finds the pair's rows, so both would insert them. With a debt, the
    /// simplified debts' key refuses the second. With none, nothing did.
    /// </summary>
    [Theory]
    [InlineData(10)]
    [InlineData(0)]
    public async Task Two_hosts_replaying_a_new_pair_leave_one_row_each_way(int owed)
    {
        var group = await GroupFixture.CreateAsync(factory);
        await group.InsertExpenseDirectlyAsync(amount: 20m, share: 10m);
        if (owed == 0) await InsertGuestExpenseAsync(group);

        var interceptor = new CommandInterceptor();
        await using var first = factory.WithInterceptor(interceptor);
        interceptor.Before(command => IsPendingClear(command, group.Id), async () =>
        {
            (await group.Owner.RequestSummaryRefreshAsync(group.Id)).EnsureSuccessStatusCode();
            await WaitForSettledOrBlockedAsync(group.Id);
        });

        (await ApiClient.Create(first, group.OwnerToken).RequestSummaryRefreshAsync(group.Id)).EnsureSuccessStatusCode();
        await interceptor.Fired;
        await factory.WaitForSettledAsync(group.Id);
        await WaitForIdleAsync();

        Assert.Equal(2, await factory.UseDbAsync(db => db.Balance.CountAsync(b => b.GroupId == group.Id)));
        Assert.Equal(owed, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    // A host that stops takes its queue and its retries with it.

    /// <summary>
    /// The second host is already running when the write lands on the first, so its startup
    /// recovery cannot have seen the group.
    /// </summary>
    [Fact]
    public async Task A_group_left_pending_by_a_host_that_stopped_is_replayed_by_another()
    {
        var group = await SettledGroupAsync();
        await using var running = factory.WithFastTimers();
        using var _ = running.CreateClient();

        var failed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        await using (var stopping = factory.WithReplay((groupId, replay) =>
                     {
                         if (groupId != group.Id) return replay();
                         failed.TrySetResult();
                         return Task.FromException(new InvalidOperationException("stopping"));
                     }))
        {
            (await ApiClient.Create(stopping, group.OwnerToken).CreateExpenseAsync(group.Id, Dinner(group))).EnsureSuccessStatusCode();
            await failed.Task.WaitAsync(TimeSpan.FromSeconds(30));
        }

        await factory.WaitForSettledAsync(group.Id);

        Assert.Equal(20m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    /// A request this host already holds, waiting for its retry, is not queued a second time.
    [Fact]
    public async Task A_failing_group_still_waits_for_its_retry()
    {
        var group = await SettledGroupAsync();
        var replays = new ConcurrentQueue<long>();
        await using var host = factory.WithReplay((groupId, replay) =>
        {
            if (groupId != group.Id) return replay();
            replays.Enqueue(Stopwatch.GetTimestamp());
            return replays.Count == 1 ? Task.FromException(new InvalidOperationException("recompute failed")) : replay();
        }).WithFastTimers();

        (await ApiClient.Create(host, group.OwnerToken).CreateExpenseAsync(group.Id, Dinner(group))).EnsureSuccessStatusCode();
        await host.WaitForSettledAsync(group.Id);

        Assert.Equal(2, replays.Count);
        // The first retry comes after a second, and many looks for pending groups fit in one.
        Assert.True(Stopwatch.GetElapsedTime(replays.First(), replays.Last()) > TimeSpan.FromSeconds(0.9));
    }

    /// The guest pays 20 split evenly, which evens out what they owed.
    private Task<int> InsertGuestExpenseAsync(GroupFixture group) => factory.UseDbAsync(db =>
    {
        db.Expense.Add(new Expense
        {
            GroupId = group.Id, Description = "Unreplayed", Amount = 20m, PaidBy = group.GuestId,
            Type = ExpenseType.Expense, SplitMode = SplitMode.Equal,
            Splits =
            [
                new ExpenseSplit { UserId = group.OwnerId, Amount = 10m },
                new ExpenseSplit { UserId = group.GuestId, Amount = 10m }
            ]
        });
        return db.SaveChangesAsync();
    });

    /// Until the other host has replayed the group, or is waiting for this one to.
    private Task WaitForSettledOrBlockedAsync(int groupId) => WorkerHarness.WaitUntilAsync(
        () => factory.UseDbAsync(async db =>
            !await db.Group.AnyAsync(g => g.Id == groupId && g.BalancesPending)
            || await db.Database.SqlQuery<bool>(
                $"SELECT EXISTS (SELECT 1 FROM pg_locks WHERE NOT granted) AS \"Value\"").SingleAsync()),
        "the other host to replay the group or wait for it");

    /// Until the held replay, whose clear is its last statement, has committed or rolled back.
    private Task WaitForIdleAsync() => WorkerHarness.WaitUntilAsync(
        () => factory.UseDbAsync(db => db.Database.SqlQuery<bool>($"""
            SELECT NOT EXISTS (
                SELECT 1 FROM pg_stat_activity
                WHERE datname = current_database() AND pid <> pg_backend_pid()
                  AND (state = 'active' OR state LIKE 'idle in transaction%')) AS "Value"
            """).SingleAsync()),
        "no replay to be open");

    private static bool IsFor(DbCommand command, int groupId) =>
        command.Parameters.Cast<DbParameter>().Any(p => p.ParameterName.Contains("groupId") && Equals(p.Value, groupId));

    // EF Core 10 sends the cleared value as a parameter, so the clear is told from the mark,
    // which sets TRUE inline, by what it does not say.
    // The group is matched too: this host also replays whatever other groups were pending
    // when it started, and theirs must not use up the hook.
    private static bool IsPendingClear(DbCommand command, int groupId) =>
        command.CommandText.Contains("UPDATE \"Group\"", StringComparison.Ordinal)
        && command.CommandText.Contains("\"BalancesPending\" = ", StringComparison.Ordinal)
        && !command.CommandText.Contains("\"BalancesPending\" = TRUE", StringComparison.Ordinal)
        && IsFor(command, groupId);

    private static Task<decimal> GuestNetAsync(WebApplicationFactory<Program> host, GroupFixture group) =>
        host.UseDbAsync(db => db.Balance
            .Where(b => b.GroupId == group.Id && b.UserId == group.GuestId)
            .SumAsync(b => b.Amount));

    /// The owner has paid 20 split evenly and it has been replayed: the guest owes 10.
    private async Task<GroupFixture> SettledGroupAsync()
    {
        var group = await GroupFixture.CreateAsync(factory);
        await group.CreateExpenseAsync(amount: 20m, share: 10m);
        await factory.WaitForSettledAsync(group.Id);
        return group;
    }

    /// <summary>
    /// One write whose replay is held open, then <see cref="BurstSize"/> more queued behind it,
    /// each adding 10 to what the guest owes.
    /// </summary>
    private static async Task HoldReplayThenBurstAsync(
        RecomputeGate gate,
        ApiClient owner,
        GroupFixture group)
    {
        (await owner.CreateExpenseAsync(group.Id, Dinner(group))).EnsureSuccessStatusCode();
        await gate.WaitForEntryAsync(1);

        for (var i = 0; i < BurstSize; i++)
            (await owner.CreateExpenseAsync(group.Id, Dinner(group))).EnsureSuccessStatusCode();
    }

    private static object Dinner(GroupFixture group) => new
    {
        paidBy = group.OwnerId,
        amount = 20m,
        description = "Dinner",
        splitMode = "equal",
        splits = new[]
        {
            new { userId = group.OwnerId, amount = 10m },
            new { userId = group.GuestId, amount = 10m }
        }
    };
}
