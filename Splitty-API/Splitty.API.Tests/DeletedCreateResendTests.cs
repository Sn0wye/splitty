using System.Net;
using System.Text.Json;
using Microsoft.EntityFrameworkCore;

namespace Splitty.API.Tests;

/// <summary>
/// A create whose answer was lost is sent again after another member deleted its row. The delete
/// wins: nothing is made again, and the answer is a version conflict that carries no row, which
/// is what tells the app that someone deleted it. See docs/adr/0008-offline-writes.md.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class DeletedCreateResendTests(ApiFactory factory)
{
    private const string AddsAnExpense = "INSERT INTO \"Expense\" (";
    private const string RecordsADelete = "INSERT INTO \"DeletedClientId\"";
    private const string DeletesAnExpense = "DELETE FROM \"Expense\"";

    [Theory]
    [InlineData("a delete")]
    [InlineData("a delete that lost a race to an edit")]
    [InlineData("a delete sent twice at once")]
    public async Task A_deleted_expense_is_not_made_again(string deletedBy)
    {
        var group = await GroupFixture.CreateAsync(factory);
        await group.CreateExpenseAsync(amount: 20m, share: 10m);
        var body = group.RecurringBody(repeat: null, date: null, clientId: Guid.NewGuid());
        var id = await CreatedAsync(group.Owner, group.Id, body);

        var interceptor = new CommandInterceptor();
        await using var host = factory.WithInterceptor(interceptor);
        if (deletedBy == "a delete that lost a race to an edit")
        {
            interceptor.Before(command => command.CommandText.Contains(DeletesAnExpense), async () =>
                (await group.Guest.UpdateExpenseAsync(group.Id, id, new { description = "Edited" })).EnsureSuccessStatusCode());
        }
        else if (deletedBy == "a delete sent twice at once")
        {
            // Both have read the row. Any later, and the second waits for the first to commit.
            interceptor.Before(command => command.CommandText.Contains(RecordsADelete), async () =>
                (await group.Guest.DeleteExpenseAsync(group.Id, id)).EnsureSuccessStatusCode());
        }

        var deleted = await ApiClient.Create(host, group.GuestToken).DeleteExpenseAsync(group.Id, id);
        var again = await group.Guest.DeleteExpenseAsync(group.Id, id);

        if (deletedBy != "a delete") await interceptor.Fired;
        Assert.Equal(HttpStatusCode.NoContent, deleted.StatusCode);
        Assert.Equal(HttpStatusCode.NotFound, again.StatusCode);
        await AssertDeletedAsync(await group.Owner.CreateExpenseAsync(group.Id, body));
        await AssertLeftAsync(group, rows: 1, owed: 10m);
    }

    [Fact]
    public async Task A_deleted_payment_is_not_made_again()
    {
        var group = await GroupFixture.CreateAsync(factory);
        await group.CreateExpenseAsync(amount: 20m, share: 10m);
        var body = new { withUserId = group.OwnerId, amount = 10m, clientId = Guid.NewGuid() };
        var id = (await group.Guest.ReadJsonAsync(await group.Guest.SettleUpAsync(group.Id, body))).GetProperty("id").GetInt32();
        (await group.Owner.DeleteSettlementAsync(group.Id, id)).EnsureSuccessStatusCode();

        await AssertDeletedAsync(await group.Guest.SettleUpAsync(group.Id, body));
        await AssertLeftAsync(group, rows: 1, owed: 10m);
    }

    [Theory]
    [InlineData("following")]
    [InlineData("this")]
    public async Task A_deleted_repeating_expense_does_not_start_again(string scope)
    {
        var group = await GroupFixture.CreateAsync(factory);
        // Two weeks late, so the create also adds two repeats.
        var body = group.RecurringBody("weekly", DateTime.UtcNow.AddDays(-14), clientId: Guid.NewGuid());
        var id = await CreatedAsync(group.Owner, group.Id, body);
        (await group.Guest.DeleteExpenseAsync(group.Id, id, scope)).EnsureSuccessStatusCode();

        await AssertDeletedAsync(await group.Owner.CreateExpenseAsync(group.Id, body));

        await group.OpenAsync();
        await AssertLeftAsync(group, rows: scope == "this" ? 2 : 0, owed: scope == "this" ? 20m : 0m);
        Assert.Equal(scope == "this" ? 1 : 0,
            await factory.UseDbAsync(db => db.RecurringExpense.CountAsync(r => r.GroupId == group.Id)));
    }

    [Fact]
    public async Task An_expense_a_following_edit_removed_is_not_made_again()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var body = group.RecurringBody("weekly", DateTime.UtcNow.AddDays(-14), clientId: Guid.NewGuid());
        var id = await CreatedAsync(group.Owner, group.Id, body);
        // Moved after the others, so stopping the repeat from the next one deletes it.
        (await group.Guest.UpdateExpenseAsync(group.Id, id, new { date = DateTime.UtcNow.AddDays(3) })).EnsureSuccessStatusCode();
        var next = (await group.ExpensesAsync()).OrderBy(e => e.GetProperty("date").GetDateTime()).First();
        (await group.Guest.UpdateExpenseAsync(group.Id, next.GetProperty("id").GetInt32(), "following", new { repeat = "never" }))
            .EnsureSuccessStatusCode();

        await AssertDeletedAsync(await group.Owner.CreateExpenseAsync(group.Id, body));
        await AssertLeftAsync(group, rows: 1, owed: 10m);
    }

    // The resend finds neither the row nor its delete, and both land before it saves.
    [Theory]
    [InlineData("expense")]
    [InlineData("payment")]
    public async Task A_resend_that_saves_after_the_delete_keeps_nothing(string kind)
    {
        var group = await GroupFixture.CreateAsync(factory);
        await group.CreateExpenseAsync(amount: 20m, share: 10m);
        await factory.WaitForSettledAsync(group.Id);
        var clientId = Guid.NewGuid();
        var interceptor = new CommandInterceptor();
        await using var host = factory.WithInterceptor(interceptor);
        interceptor.Before(command => command.CommandText.Contains(AddsAnExpense), async () =>
        {
            var id = (await group.Owner.ReadJsonAsync(await SendAsync(group.Guest))).GetProperty("id").GetInt32();
            (await (kind == "payment"
                ? group.Owner.DeleteSettlementAsync(group.Id, id)
                : group.Owner.DeleteExpenseAsync(group.Id, id, "following"))).EnsureSuccessStatusCode();
        });

        var resent = await SendAsync(ApiClient.Create(host, group.GuestToken));

        await interceptor.Fired;
        await AssertDeletedAsync(resent);
        await AssertLeftAsync(group, rows: 1, owed: 10m);
        Assert.False(await factory.UseDbAsync(db => db.RecurringExpense.AnyAsync(r => r.GroupId == group.Id)));

        Task<HttpResponseMessage> SendAsync(ApiClient client) => kind == "payment"
            ? client.SettleUpAsync(group.Id, new { withUserId = group.OwnerId, amount = 5m, clientId })
            : client.CreateExpenseAsync(group.Id, group.RecurringBody("weekly", DateTime.UtcNow, clientId: clientId));
    }

    // The resend found the row, and the delete lands before the row is read for the answer.
    [Fact]
    public async Task A_resend_that_finds_the_row_just_before_the_delete_says_it_is_deleted()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var body = group.RecurringBody(repeat: null, date: null, clientId: Guid.NewGuid());
        var id = await CreatedAsync(group.Owner, group.Id, body);
        var interceptor = new CommandInterceptor();
        await using var host = factory.WithInterceptor(interceptor);
        interceptor.Before(command => command.CommandText.Contains("LEFT JOIN \"ExpenseSplit\""), async () =>
            (await group.Guest.DeleteExpenseAsync(group.Id, id)).EnsureSuccessStatusCode());

        var resent = await ApiClient.Create(host, group.OwnerToken).CreateExpenseAsync(group.Id, body);

        await interceptor.Fired;
        await AssertDeletedAsync(resent);
    }

    [Fact]
    public async Task A_deleted_client_id_is_refused_only_in_its_group_which_can_still_be_deleted()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var other = await GroupFixture.CreateAsync(factory);
        var clientId = Guid.NewGuid();
        var id = await CreatedAsync(group.Owner, group.Id, group.RecurringBody(repeat: null, date: null, clientId: clientId));
        (await group.Owner.DeleteExpenseAsync(group.Id, id)).EnsureSuccessStatusCode();

        await CreatedAsync(other.Owner, other.Id, other.RecurringBody(repeat: null, date: null, clientId: clientId));
        // What "save as new" sends.
        var anew = await CreatedAsync(group.Owner, group.Id, group.RecurringBody(repeat: null, date: null, clientId: Guid.NewGuid()));
        (await group.Owner.DeleteExpenseAsync(group.Id, anew)).EnsureSuccessStatusCode();
        await factory.WaitForSettledAsync(group.Id);
        (await group.Guest.LeaveGroupAsync(group.Id)).EnsureSuccessStatusCode();
        (await group.Owner.LeaveGroupAsync(group.Id)).EnsureSuccessStatusCode();

        Assert.False(await factory.UseDbAsync(db => db.Group.AnyAsync(g => g.Id == group.Id)));
    }

    private static async Task<int> CreatedAsync(ApiClient client, int groupId, object body) =>
        (await client.ReadJsonAsync(await client.CreateExpenseAsync(groupId, body))).GetProperty("id").GetInt32();

    private static async Task AssertDeletedAsync(HttpResponseMessage response)
    {
        var body = await response.Content.ReadAsStringAsync();
        Assert.True(response.StatusCode == HttpStatusCode.Conflict, $"{(int)response.StatusCode}: {body}");
        var error = JsonDocument.Parse(body).RootElement;
        Assert.Equal("version_conflict", error.GetProperty("code").GetString());
        Assert.False(error.TryGetProperty("expense", out _));
        // What the app shows when it predates this answer.
        Assert.Equal("This was already saved, and someone has deleted it since.", error.GetProperty("message").GetString());
    }

    private async Task AssertLeftAsync(GroupFixture group, int rows, decimal owed)
    {
        Assert.Equal(rows, await factory.UseDbAsync(db => db.Expense.CountAsync(e => e.GroupId == group.Id)));
        await factory.WaitForSettledAsync(group.Id);
        Assert.Equal(owed, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }
}
