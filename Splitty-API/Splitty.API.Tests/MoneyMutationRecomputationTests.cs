using System.Net;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Splitty.Domain.Entities;

namespace Splitty.API.Tests;

/// <summary>
/// Every money write owns its request to recompute. Each accepted mutation leaves the group
/// pending until the worker drains, then serves debts that follow from the saved rows; a
/// rejected one leaves the group settled.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class MoneyMutationRecomputationTests(ApiFactory factory)
{
    private static readonly DateTimeOffset Now = new(2030, 1, 15, 12, 0, 0, TimeSpan.Zero);

    /// The owner pays 20 split evenly and the guest settles 4, leaving the guest owing 6.
    private async Task<(GroupFixture Group, int ExpenseId, int SettlementId)> SettledAsync()
    {
        var group = await GroupFixture.CreateAsync(factory);

        var expenseId = await group.CreateExpenseAsync(amount: 20m, share: 10m);
        await factory.WaitForSettledAsync(group.Id);

        var settlementId = await group.SettleAsync(4m);
        await factory.WaitForSettledAsync(group.Id);

        return (group, expenseId, settlementId);
    }

    /// <summary>
    /// Runs <paramref name="mutate"/> as the token's member against a host whose worker is held open,
    /// asserting the group is pending while it is held and settled once it drains.
    /// </summary>
    private async Task MutateWhileGatedAsync(
        GroupFixture group,
        string token,
        Func<ApiClient, Task<HttpResponseMessage>> mutate)
    {
        using var gate = new RecomputeGate(group.Id);
        await using var gated = factory.WithGate(gate);

        (await mutate(ApiClient.Create(gated, token))).EnsureSuccessStatusCode();

        await gate.WaitForEntryAsync();
        Assert.True((await group.Owner.ReadSummaryAsync(group.Id)).BalancesPending);

        gate.Release();
        await gated.WaitForSettledAsync(group.Id);

        Assert.False((await group.Owner.ReadSummaryAsync(group.Id)).BalancesPending);
    }

    [Fact]
    public async Task Editing_an_expense_is_pending_until_the_worker_drains()
    {
        var (group, expenseId, _) = await SettledAsync();

        await MutateWhileGatedAsync(group, group.GuestToken, guest => guest.UpdateExpenseAsync(group.Id, expenseId, new
        {
            amount = 30m,
            splitMode = "equal",
            splits = new[]
            {
                new { userId = group.OwnerId, amount = 15m },
                new { userId = group.GuestId, amount = 15m }
            }
        }));

        Assert.Equal(11m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    [Fact]
    public async Task Deleting_a_settlement_is_pending_until_the_worker_drains()
    {
        var (group, _, settlementId) = await SettledAsync();

        // The guest recorded it; the owner can undo it too (invariant 2).
        await MutateWhileGatedAsync(group, group.OwnerToken, owner => owner.DeleteSettlementAsync(group.Id, settlementId));

        Assert.Equal(10m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    /// <summary>
    /// A write and its pending flag are saved together. A host that died between them would
    /// leave the old balances shown as current, with nothing to tell another host about it, and
    /// a client sending the write again would only be answered with the saved row. The mark
    /// failing stands in for the host dying at it.
    /// </summary>
    [Theory]
    [InlineData("create")]
    [InlineData("edit")]
    [InlineData("edit following")]
    [InlineData("delete")]
    [InlineData("delete following")]
    [InlineData("settle")]
    [InlineData("edit settlement")]
    [InlineData("delete settlement")]
    [InlineData("open")]
    public async Task A_write_whose_group_cannot_be_marked_is_not_saved(string write)
    {
        factory.Clock.Set(Now);
        try
        {
            var (group, expenseId, settlementId) = await SettledAsync();
            var recurringId = (await group.CreateRecurringAsync("weekly", Now.UtcDateTime)).GetProperty("id").GetInt32();
            await factory.WaitForSettledAsync(group.Id);
            var before = await ReadExpensesAsync(group);

            var interceptor = new CommandInterceptor();
            await using var host = factory.WithInterceptor(interceptor);
            var owner = ApiClient.Create(host, group.OwnerToken);
            // Only the open finds a repeat due.
            host.Services.GetRequiredService<TestClock>().Set(write == "open" ? Now.AddDays(7) : Now);
            interceptor.Before(
                command => command.CommandText.Contains("\"BalancesPending\" = TRUE"),
                () => throw new InvalidDataException("The host is gone."));
            var body = new { description = "Changed", clientId = Guid.NewGuid() };

            Task<HttpResponseMessage> SendAsync() => write switch
            {
                "create" => owner.CreateExpenseAsync(group.Id, group.RecurringBody(null, null, clientId: body.clientId)),
                "edit" => owner.UpdateExpenseAsync(group.Id, expenseId, body),
                "edit following" => owner.UpdateExpenseAsync(group.Id, recurringId, "following", body),
                "delete" => owner.DeleteExpenseAsync(group.Id, expenseId),
                "delete following" => owner.DeleteExpenseAsync(group.Id, recurringId, "following"),
                "settle" => owner.SettleUpAsync(group.Id,
                    new { fromUserId = group.GuestId, toUserId = group.OwnerId, amount = 1m, body.clientId }),
                "edit settlement" => owner.UpdateSettlementAsync(group.Id, settlementId, new { amount = 3m }),
                "delete settlement" => owner.DeleteSettlementAsync(group.Id, settlementId),
                _ => owner.GetGroupAsync(group.Id)
            };

            Assert.Equal(HttpStatusCode.InternalServerError, (await SendAsync()).StatusCode);
            Assert.Equal(before, await ReadExpensesAsync(group));

            // So sending it again does all of it.
            (await SendAsync()).EnsureSuccessStatusCode();
            await host.WaitForSettledAsync(group.Id);
            Assert.NotEqual(before, await ReadExpensesAsync(group));
            Assert.Equal(
                await OwedByRowsAsync(group),
                (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
        }
        finally
        {
            factory.Clock.Reset();
        }
    }

    [Fact]
    public async Task A_settlement_over_the_cap_is_rejected_without_a_recomputation()
    {
        var (group, _, _) = await SettledAsync();

        await AssertRejectedAsync(group, host =>
            Guest(host, group).SettleUpAsync(group.Id, new { withUserId = group.OwnerId, amount = 7m }));
    }

    /// <summary>
    /// Sends <paramref name="write"/> against a host whose worker is held, so a recomputation
    /// the rejected write wrongly requested would still read as pending instead of racing the
    /// worker to clear it.
    /// </summary>
    private async Task AssertRejectedAsync(
        GroupFixture group,
        Func<WebApplicationFactory<Program>, Task<HttpResponseMessage>> write)
    {
        var before = await group.Owner.ReadSummaryAsync(group.Id);
        var expensesBefore = await ReadExpensesAsync(group);

        using var gate = new RecomputeGate(group.Id);
        await using var gated = factory.WithGate(gate);

        Assert.False((await write(gated)).IsSuccessStatusCode);

        var after = await group.Owner.ReadSummaryAsync(group.Id);
        Assert.False(after.BalancesPending);
        Assert.Equal(before.SimplifiedDebts, after.SimplifiedDebts);
        Assert.Equal(expensesBefore, await ReadExpensesAsync(group));
    }

    /// What the guest owes by the rows alone. The owner paid for every expense here, and the guest
    /// for every settlement.
    private Task<decimal> OwedByRowsAsync(GroupFixture group) => factory.UseDbAsync(db => db.ExpenseSplit
        .Where(s => s.Expense.GroupId == group.Id && s.UserId != s.Expense.PaidBy)
        .SumAsync(s => s.Expense.Type == ExpenseType.Payment ? -Math.Abs(s.Amount) : s.Amount));

    private static ApiClient Guest(WebApplicationFactory<Program> host, GroupFixture group) =>
        ApiClient.Create(host, group.GuestToken);

    private static async Task<string> ReadExpensesAsync(GroupFixture group) =>
        await (await group.Owner.GetExpensesAsync(group.Id)).Content.ReadAsStringAsync();
}
