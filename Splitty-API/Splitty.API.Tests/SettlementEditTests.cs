using System.Net;
using Microsoft.EntityFrameworkCore;

namespace Splitty.API.Tests;

/// <summary>
/// Editing and deleting a settlement through its own routes. The edit re-applies the cap of
/// invariant 5 against a balance that already counts the row being edited, which is the one
/// thing this path can get wrong without any test noticing.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class SettlementEditTests(ApiFactory factory)
{
    /// The owner pays 2x, so the guest owes x and settles part of it.
    private async Task<(GroupFixture Group, int SettlementId)> SettledAsync(decimal owed, decimal settled)
    {
        var group = await GroupFixture.CreateAsync(factory);

        await group.CreateExpenseAsync(amount: owed * 2, share: owed);
        await factory.WaitForSettledAsync(group.Id);

        var settlementId = await group.SettleAsync(settled);
        await factory.WaitForSettledAsync(group.Id);

        return (group, settlementId);
    }

    [Fact]
    public async Task Editing_a_settlement_to_zero_or_a_negative_amount_is_rejected()
    {
        var (group, settlementId) = await SettledAsync(owed: 10m, settled: 4m);

        var zero = await group.Guest.UpdateSettlementAsync(group.Id, settlementId, new { amount = 0m });
        var negative = await group.Guest.UpdateSettlementAsync(group.Id, settlementId, new { amount = -4m });

        await ErrorResponseAssertions.AssertErrorAsync(zero, HttpStatusCode.BadRequest);
        await ErrorResponseAssertions.AssertErrorAsync(negative, HttpStatusCode.BadRequest);
    }

    [Fact]
    public async Task The_settlement_routes_refuse_an_ordinary_expense()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var expenseId = await group.CreateExpenseAsync(amount: 20m, share: 10m);

        await ErrorResponseAssertions.AssertErrorAsync(
            await group.Owner.UpdateSettlementAsync(group.Id, expenseId, new { amount = 5m }),
            HttpStatusCode.BadRequest);
        await ErrorResponseAssertions.AssertErrorAsync(
            await group.Owner.DeleteSettlementAsync(group.Id, expenseId),
            HttpStatusCode.BadRequest);

        Assert.NotNull(await factory.UseDbAsync(db => db.Expense.FirstOrDefaultAsync(e => e.Id == expenseId)));
    }

    [Fact]
    public async Task A_non_member_can_neither_edit_nor_delete_a_settlement()
    {
        var (group, settlementId) = await SettledAsync(owed: 10m, settled: 4m);
        var user = await ApiClient.Create(factory).SignInAsync(name: "Stranger");
        var stranger = ApiClient.Create(factory, user.Token);

        Assert.Equal(
            HttpStatusCode.Forbidden,
            (await stranger.UpdateSettlementAsync(group.Id, settlementId, new { amount = 1m })).StatusCode);
        Assert.Equal(
            HttpStatusCode.Forbidden,
            (await stranger.DeleteSettlementAsync(group.Id, settlementId)).StatusCode);
    }

    [Fact]
    public async Task A_settlement_of_another_group_is_not_found()
    {
        var (group, settlementId) = await SettledAsync(owed: 10m, settled: 4m);
        var other = await GroupFixture.CreateAsync(factory);

        var response = await other.Owner.DeleteSettlementAsync(other.Id, settlementId);

        await ErrorResponseAssertions.AssertErrorAsync(response, HttpStatusCode.NotFound);
    }

    [Fact]
    public async Task A_null_date_on_edit_leaves_the_settlement_date_unchanged()
    {
        var group = await GroupFixture.CreateAsync(factory);
        await group.CreateExpenseAsync(amount: 20m, share: 10m);
        await factory.WaitForSettledAsync(group.Id);
        var date = new DateTime(2026, 3, 1, 12, 0, 0, DateTimeKind.Utc);
        var settlementId = await group.SettleAsync(4m, date);
        await factory.WaitForSettledAsync(group.Id);

        (await group.Guest.UpdateSettlementAsync(
            group.Id,
            settlementId,
            new { amount = 4m, date = (DateTime?)null }))
            .EnsureSuccessStatusCode();

        Assert.Equal(date, await StoredDateAsync(settlementId));
    }

    private Task<DateTime?> StoredDateAsync(int settlementId) =>
        factory.UseDbAsync(db => db.Expense
            .Where(e => e.Id == settlementId)
            .Select(e => e.Date)
            .FirstAsync());
}
