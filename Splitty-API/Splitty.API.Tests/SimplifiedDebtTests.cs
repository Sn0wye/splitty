using System.Net;

namespace Splitty.API.Tests;

[Collection(nameof(ApiCollection))]
public sealed class SimplifiedDebtTests(ApiFactory factory)
{
    [Fact]
    public async Task A_chain_can_be_settled_directly_and_edited_down_without_losing_money()
    {
        var (group, creditor, creditorId) = await ChainAsync();
        (await group.Guest.SettleUpAsync(group.Id, new { withUserId = creditorId, amount = 10m }))
            .EnsureSuccessStatusCode();
        await factory.WaitForSettledAsync(group.Id);
        Assert.Empty((await group.Owner.ReadSummaryAsync(group.Id)).SimplifiedDebts);

        var expenses = await group.Owner.ReadJsonAsync(await group.Owner.GetExpensesAsync(group.Id));
        var payment = Assert.Single(expenses.EnumerateArray(), e => e.GetProperty("type").GetString() == "payment");
        var id = payment.GetProperty("id").GetInt32();
        (await group.Owner.UpdateSettlementAsync(group.Id, id, new { amount = 4m })).EnsureSuccessStatusCode();
        await factory.WaitForSettledAsync(group.Id);
        var debt = Assert.Single((await creditor.ReadSummaryAsync(group.Id)).SimplifiedDebts);
        Assert.Equal(new SimplifiedDebtEntry(group.GuestId, creditorId, 6m), debt);
        var named = (await creditor.ReadJsonAsync(await creditor.GetSummaryAsync(group.Id))).GetProperty("simplifiedDebts")[0];
        Assert.Equal("Guest", named.GetProperty("from").GetProperty("name").GetString());
        Assert.Equal("Creditor", named.GetProperty("to").GetProperty("name").GetString());

        var nets = new List<decimal>();
        foreach (var client in new[] { group.Owner, group.Guest, creditor })
        {
            var body = await client.ReadJsonAsync(await client.GetGroupAsync(group.Id));
            nets.Add(body.GetProperty("netBalance").GetDecimal());
        }
        Assert.Equal(new[] { 0m, -6m, 6m }, nets);
        Assert.Equal(0m, nets.Sum());
        await ErrorResponseAssertions.AssertErrorAsync(
            await group.Guest.UpdateSettlementAsync(group.Id, id, new { amount = 10.01m }),
            HttpStatusCode.BadRequest);
    }

    [Fact]
    public async Task Pending_balances_still_accept_creation_and_edit_within_the_rows_cap()
    {
        var (group, _, creditorId) = await ChainAsync();
        (await group.Guest.SettleUpAsync(group.Id, new { withUserId = creditorId, amount = 2m }))
            .EnsureSuccessStatusCode();
        await factory.WaitForSettledAsync(group.Id);
        var expenses = await group.Owner.ReadJsonAsync(await group.Owner.GetExpensesAsync(group.Id));
        var id = expenses.EnumerateArray().Single(e => e.GetProperty("type").GetString() == "payment")
            .GetProperty("id").GetInt32();
        using var gate = new RecomputeGate(group.Id);
        await using var gated = factory.WithGate(gate);
        var guest = ApiClient.Create(gated, group.GuestToken);
        (await guest.RequestSummaryRefreshAsync(group.Id)).EnsureSuccessStatusCode();
        await gate.WaitForEntryAsync();
        Assert.True((await guest.ReadSummaryAsync(group.Id)).BalancesPending);

        // The cap reads the rows, not the pending flag (ADR 0009).
        (await guest.SettleUpAsync(group.Id, new { withUserId = creditorId, amount = 1m })).EnsureSuccessStatusCode();
        (await guest.UpdateSettlementAsync(group.Id, id, new { amount = 1m })).EnsureSuccessStatusCode();

        gate.Release();
        await gated.WaitForSettledAsync(group.Id);
    }

    [Fact]
    public async Task Greedy_matching_reselects_largest_positions_and_breaks_ties_by_user_id()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var third = await ApiClient.Create(factory).SignInAsync(name: "Third");
        var fourth = await ApiClient.Create(factory).SignInAsync(name: "Fourth");
        var fifth = await ApiClient.Create(factory).SignInAsync(name: "Fifth");
        foreach (var user in new[] { third, fourth, fifth })
            (await ApiClient.Create(factory, user.Token).AcceptInviteAsync(await group.Owner.CreateInviteAsync(group.Id)))
                .EnsureSuccessStatusCode();
        // Debts of 7, 7, 6 and credits of 12, 8 force the largest creditor to change after each match.
        foreach (var (payer, debtor, amount) in new[]
                 { (third.Id, group.OwnerId, 7m), (third.Id, group.GuestId, 5m),
                     (fourth.Id, group.GuestId, 2m), (fourth.Id, fifth.Id, 6m) })
        {
            (await group.Owner.CreateExpenseAsync(group.Id, new
            {
                paidBy = payer, amount, description = "Match", splitMode = "custom",
                splits = new[] { new { userId = debtor, amount } }
            })).EnsureSuccessStatusCode();
            await factory.WaitForSettledAsync(group.Id);
        }
        var expected = new[]
        {
            new SimplifiedDebtEntry(group.OwnerId, third.Id, 7m),
            new SimplifiedDebtEntry(group.GuestId, fourth.Id, 7m),
            new SimplifiedDebtEntry(fifth.Id, third.Id, 5m),
            new SimplifiedDebtEntry(fifth.Id, fourth.Id, 1m)
        };
        Assert.Equal(expected, (await group.Owner.ReadSummaryAsync(group.Id)).SimplifiedDebts);
        (await group.Owner.RequestSummaryRefreshAsync(group.Id)).EnsureSuccessStatusCode();
        await factory.WaitForSettledAsync(group.Id);
        Assert.Equal(expected, (await group.Owner.ReadSummaryAsync(group.Id)).SimplifiedDebts);
    }

    [Fact]
    public async Task Startup_recovers_pending_groups_through_the_worker()
    {
        GroupFixture group;
        await using (var failed = factory.WithReplay((_, _) =>
            Task.FromException(new InvalidOperationException("Leave work pending for restart"))))
        {
            group = await GroupFixture.CreateAsync(failed);
            await group.CreateExpenseAsync(20m, 10m);
            Assert.True((await group.Guest.ReadSummaryAsync(group.Id)).BalancesPending);
        }
        await using var restarted = factory.WithWebHostBuilder(_ => { });
        var guest = ApiClient.Create(restarted, group.GuestToken);
        await restarted.WaitForSettledAsync(group.Id);
        var summary = await guest.ReadSummaryAsync(group.Id);
        Assert.False(summary.BalancesPending);
        Assert.Equal(new SimplifiedDebtEntry(group.GuestId, group.OwnerId, 10m), Assert.Single(summary.SimplifiedDebts));
    }

    private async Task<(GroupFixture Group, ApiClient Creditor, int CreditorId)> ChainAsync(decimal debt = 10m, decimal credit = 10m)
    {
        var group = await GroupFixture.CreateAsync(factory);
        var user = await ApiClient.Create(factory).SignInAsync(name: "Creditor");
        var creditor = ApiClient.Create(factory, user.Token);
        (await creditor.AcceptInviteAsync(await group.Owner.CreateInviteAsync(group.Id))).EnsureSuccessStatusCode();
        await group.CreateExpenseAsync(debt * 2, debt);
        await factory.WaitForSettledAsync(group.Id);
        (await group.Owner.CreateExpenseAsync(group.Id, new
        {
            paidBy = user.Id, amount = credit, description = "Chain", splitMode = "custom",
            splits = new[] { new { userId = group.OwnerId, amount = credit } }
        })).EnsureSuccessStatusCode();
        await factory.WaitForSettledAsync(group.Id);
        return (group, creditor, user.Id);
    }
}
