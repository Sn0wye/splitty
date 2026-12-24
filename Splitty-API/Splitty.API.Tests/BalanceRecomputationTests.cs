using System.Net;
using Microsoft.AspNetCore.TestHost;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace Splitty.API.Tests;

[Collection(nameof(ApiCollection))]
public sealed class BalanceRecomputationTests(ApiFactory factory)
{
    [Fact]
    public async Task Manual_refresh_updates_balances_once_the_worker_drains()
    {
        var group = await GroupFixture.CreateAsync(factory);

        // Write the expense straight to the database so the only thing that can produce a
        // balance for it is the recomputation the refresh request enqueues.
        await group.InsertExpenseDirectlyAsync(amount: 30m, share: 15m);

        Assert.Empty((await group.Owner.ReadSummaryAsync(group.Id)).SimplifiedDebts);

        (await group.Owner.RequestSummaryRefreshAsync(group.Id)).EnsureSuccessStatusCode();
        await factory.WaitForSettledAsync(group.Id);

        var summary = await group.Owner.ReadSummaryAsync(group.Id);
        Assert.Equal(15m, summary.AmountOwedBy(group.OwnerId, group.GuestId));
    }

    [Fact]
    public async Task A_failed_recomputation_is_logged_with_its_group_id_and_the_worker_keeps_serving()
    {
        var logs = new CapturingLoggerProvider();
        var poisonedGroup = new PoisonedGroup();

        await using var host = factory
            .WithReplay((groupId, replay) => groupId == poisonedGroup.Id
                ? Task.FromException(new InvalidOperationException("recompute failed"))
                : replay())
            .WithWebHostBuilder(builder =>
                builder.ConfigureTestServices(services => services.AddSingleton<ILoggerProvider>(logs)));

        var poisoned = await GroupFixture.CreateAsync(host);
        var healthy = await GroupFixture.CreateAsync(host);
        poisonedGroup.Id = poisoned.Id;

        await poisoned.CreateExpenseAsync(amount: 20m, share: 10m);
        await WorkerHarness.WaitUntilAsync(
            () => Task.FromResult(logs.Errors.Any(entry => entry.EndsWith($"group {poisoned.Id}"))),
            "the failed recomputation to be logged");

        // Nothing half-written: the failed group stays pending rather than serving new figures.
        Assert.True((await poisoned.Owner.ReadSummaryAsync(poisoned.Id)).BalancesPending);
        Assert.Empty((await poisoned.Owner.ReadSummaryAsync(poisoned.Id)).SimplifiedDebts);

        // The host is still up: another endpoint serves, and another group still recomputes.
        Assert.Equal(HttpStatusCode.OK, (await healthy.Owner.GetGroupAsync(healthy.Id)).StatusCode);

        await healthy.CreateExpenseAsync(amount: 40m, share: 20m);
        await host.WaitForSettledAsync(healthy.Id);

        Assert.Equal(20m, (await healthy.Owner.ReadSummaryAsync(healthy.Id))
            .AmountOwedBy(healthy.OwnerId, healthy.GuestId));

        // Clear the intentionally failed work before another host recovers pending groups.
        poisonedGroup.Id = 0;
        (await poisoned.Owner.RequestSummaryRefreshAsync(poisoned.Id)).EnsureSuccessStatusCode();
        await host.WaitForSettledAsync(poisoned.Id);
    }

    [Fact]
    public async Task Concurrent_mutations_and_refreshes_leave_one_balance_row_per_ordered_pair()
    {
        var group = await GroupFixture.CreateAsync(factory);

        const int rounds = 8;

        for (var i = 0; i < rounds; i++)
        {
            await Task.WhenAll(
                group.CreateExpenseAsync(amount: 10m, share: 5m),
                group.Owner.RequestSummaryRefreshAsync(group.Id));
        }

        await factory.WaitForSettledAsync(group.Id);

        var duplicated = await factory.UseDbAsync(db => db.Balance
            .Where(b => b.GroupId == group.Id)
            .GroupBy(b => new { b.UserId, b.PeerId })
            .Where(g => g.Count() > 1)
            .CountAsync());

        Assert.Equal(0, duplicated);
    }

    /// <summary>
    /// The group under test is chosen after the host is built, so the worker thread reads
    /// what the test thread wrote.
    /// </summary>
    private sealed class PoisonedGroup
    {
        private int _id;

        public int Id
        {
            get => Volatile.Read(ref _id);
            set => Volatile.Write(ref _id, value);
        }
    }
}
