using System.Net;

namespace Splitty.API.Tests;

/// <summary>
/// Settling stays unilateral — one member, one request, no confirmation — but bounded by
/// what the payer actually owes the payee.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class SettlementBoundsTests(ApiFactory factory)
{
    /// <summary>
    /// The owner pays for both, so the guest owes the owner half and is the only member
    /// with anything to settle.
    /// </summary>
    private async Task<GroupFixture> GroupWhereGuestOwesAsync(decimal owed)
    {
        var group = await GroupFixture.CreateAsync(factory);

        await group.CreateExpenseAsync(amount: owed * 2, share: owed);
        await factory.WaitForSettledAsync(group.Id);

        return group;
    }

    [Fact]
    public async Task Settling_zero_or_a_negative_amount_is_rejected()
    {
        var group = await GroupWhereGuestOwesAsync(10m);

        var zero = await group.Guest.SettleUpAsync(group.Id, new { withUserId = group.OwnerId, amount = 0m });
        var negative = await group.Guest.SettleUpAsync(group.Id, new { withUserId = group.OwnerId, amount = -5m });

        await ErrorResponseAssertions.AssertErrorAsync(zero, HttpStatusCode.BadRequest);
        await ErrorResponseAssertions.AssertErrorAsync(negative, HttpStatusCode.BadRequest);
    }

    [Fact]
    public async Task Settling_with_oneself_is_rejected()
    {
        var group = await GroupWhereGuestOwesAsync(10m);

        var response = await group.Guest.SettleUpAsync(group.Id, new { withUserId = group.GuestId, amount = 5m });

        await ErrorResponseAssertions.AssertErrorAsync(response, HttpStatusCode.BadRequest);
    }

    /// <summary>
    /// The cap reads the money rows, not the balance table, so an expense no replay has
    /// turned into a balance yet still counts. See docs/adr/0009-the-settlement-cap-reads-the-rows.md.
    /// </summary>
    [Fact]
    public async Task The_cap_counts_an_expense_no_replay_has_seen_yet()
    {
        var group = await GroupFixture.CreateAsync(factory);
        await group.InsertExpenseDirectlyAsync(amount: 20m, share: 10m);

        var over = await group.Guest.SettleUpAsync(group.Id, new { withUserId = group.OwnerId, amount = 10.01m });
        var exact = await group.Guest.SettleUpAsync(group.Id, new { withUserId = group.OwnerId, amount = 10m });

        await ErrorResponseAssertions.AssertErrorAsync(over, HttpStatusCode.BadRequest);
        Assert.Equal(HttpStatusCode.OK, exact.StatusCode);
    }
}
