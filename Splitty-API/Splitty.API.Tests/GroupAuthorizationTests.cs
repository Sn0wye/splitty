using System.Net;

namespace Splitty.API.Tests;

/// <summary>
/// The refusals no feature suite owns. Each route checks membership in its own action, so
/// a check dropped from one of these would not show up anywhere else.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class GroupAuthorizationTests(ApiFactory factory)
{
    [Fact]
    public async Task A_stranger_can_neither_read_nor_change_a_group()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var expenseId = await group.CreateExpenseAsync(amount: 20m, share: 10m);
        var user = await ApiClient.Create(factory).SignInAsync(name: "Stranger");
        var stranger = ApiClient.Create(factory, user.Token);

        var answers = new Dictionary<string, HttpResponseMessage>
        {
            ["list expenses"] = await stranger.GetExpensesAsync(group.Id),
            ["read summary"] = await stranger.GetSummaryAsync(group.Id),
            ["refresh summary"] = await stranger.RequestSummaryRefreshAsync(group.Id),
            ["edit expense"] = await stranger.UpdateExpenseAsync(group.Id, expenseId, new { description = "Mine" }),
            ["create invite"] = await stranger.Http.PostAsync($"/group/{group.Id}/invites", null),
            ["remove member"] = await stranger.RemoveMemberAsync(group.Id, group.GuestId),
            ["leave"] = await stranger.LeaveGroupAsync(group.Id),
            ["rename"] = await stranger.UpdateGroupAsync(group.Id, new { name = "Mine" })
        };

        Assert.All(answers, answer =>
            Assert.True(answer.Value.StatusCode is HttpStatusCode.Forbidden, $"{answer.Key}: {answer.Value.StatusCode}"));
    }

    [Fact]
    public async Task An_edit_cannot_bring_someone_outside_the_group_into_an_expense()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var expenseId = await group.CreateExpenseAsync(amount: 20m, share: 10m);
        var outsider = await ApiClient.Create(factory).SignInAsync(name: "Outsider");

        var asPayer = await group.Owner.UpdateExpenseAsync(group.Id, expenseId, new { paidBy = outsider.Id });
        var asParticipant = await group.Owner.UpdateExpenseAsync(group.Id, expenseId, new
        {
            splitMode = "equal",
            splits = new[]
            {
                new { userId = group.OwnerId, amount = 10m },
                new { userId = outsider.Id, amount = 10m }
            }
        });

        await ErrorResponseAssertions.AssertErrorAsync(asPayer, HttpStatusCode.Forbidden);
        await ErrorResponseAssertions.AssertErrorAsync(asParticipant, HttpStatusCode.Forbidden);
    }

    /// The caller belongs to both groups, so only the route's own group can refuse them.
    [Fact]
    public async Task An_expense_cannot_be_edited_or_deleted_through_another_group()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var other = await GroupFixture.CreateAsync(factory);
        (await group.Owner.AcceptInviteAsync(await other.Owner.CreateInviteAsync(other.Id))).EnsureSuccessStatusCode();
        var expenseId = await other.CreateExpenseAsync(amount: 20m, share: 10m);

        var edit = await group.Owner.UpdateExpenseAsync(group.Id, expenseId, new { description = "Mine" });
        var delete = await group.Owner.DeleteExpenseAsync(group.Id, expenseId);

        await ErrorResponseAssertions.AssertErrorAsync(edit, HttpStatusCode.Forbidden);
        await ErrorResponseAssertions.AssertErrorAsync(delete, HttpStatusCode.NotFound);
        Assert.Equal("Dinner", Assert.Single(await other.ExpensesAsync()).GetProperty("description").GetString());
    }
}
