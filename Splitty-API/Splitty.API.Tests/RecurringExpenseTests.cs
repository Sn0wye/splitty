using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Npgsql;

namespace Splitty.API.Tests;

/// <summary>
/// A recurring expense adds its first expense at once and each later one once it is due,
/// the next time the group is opened. What it adds are ordinary expenses. See
/// docs/adr/0006-recurring-expenses-add-rows-on-group-read.md.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class RecurringExpenseTests : IDisposable
{
    /// A Tuesday, at noon UTC.
    private static readonly DateTimeOffset Now = new(2030, 1, 15, 12, 0, 0, TimeSpan.Zero);

    private readonly ApiFactory _factory;

    public RecurringExpenseTests(ApiFactory factory)
    {
        _factory = factory;
        _factory.Clock.Set(Now);
    }

    public void Dispose() => _factory.Clock.Reset();

    // Creating.

    [Fact]
    public async Task The_past_is_judged_in_the_given_zone()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        // 01:00 UTC on the 15th is 22:00 on the 14th in São Paulo.
        var response = await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("monthly", new DateTime(2030, 1, 15, 1, 0, 0, DateTimeKind.Utc), "America/Sao_Paulo"));

        await ErrorResponseAssertions.AssertErrorAsync(response, HttpStatusCode.BadRequest);
    }

    [Fact]
    public async Task An_unknown_or_missing_zone_is_refused()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var unknown = await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("monthly", Now.UtcDateTime, "Mars/Olympus_Mons"));
        var missing = await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("monthly", Now.UtcDateTime, null));

        await ErrorResponseAssertions.AssertErrorAsync(unknown, HttpStatusCode.BadRequest);
        await ErrorResponseAssertions.AssertErrorAsync(missing, HttpStatusCode.BadRequest);
        Assert.Empty(await group.ExpensesAsync());
    }

    // Catching up.

    [Fact]
    public async Task Opening_the_group_adds_every_missed_repeat_and_balances_include_them()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        // Midnight, hours before now: earlier today is not in the past.
        var first = await group.CreateRecurringAsync("weekly", Now.UtcDateTime.Date);
        await _factory.WaitForSettledAsync(group.Id);

        _factory.Clock.Set(Now.AddDays(21));
        await group.OpenAsync();
        await _factory.WaitForSettledAsync(group.Id);

        var expenses = await group.ExpensesAsync();
        Assert.Equal(
            [Day(2030, 1, 15), Day(2030, 1, 22), Day(2030, 1, 29), Day(2030, 2, 5)],
            expenses.Select(DayOf).Order());
        Assert.All(expenses, e =>
        {
            Assert.Equal(first.GetProperty("recurringExpenseId").GetInt32(), e.GetProperty("recurringExpenseId").GetInt32());
            Assert.Equal(20m, e.GetProperty("amount").GetDecimal());
            Assert.Equal("rent", e.GetProperty("category").GetString());
            Assert.Equal("Rent", e.GetProperty("description").GetString());
            Assert.Equal(group.OwnerId, e.GetProperty("paidBy").GetInt32());
            Assert.Equal(
                [group.OwnerId, group.GuestId],
                e.GetProperty("splits").EnumerateArray().Select(s => s.GetProperty("userId").GetInt32()));
        });

        var summary = await group.Owner.ReadSummaryAsync(group.Id);
        Assert.False(summary.BalancesPending);
        Assert.Equal(40m, summary.AmountOwedBy(group.OwnerId, group.GuestId));
    }

    [Fact]
    public async Task A_yearly_expense_started_on_29_february_lands_on_28_february()
    {
        var start = new DateTimeOffset(2028, 2, 29, 10, 0, 0, TimeSpan.Zero);
        _factory.Clock.Set(start);
        var group = await GroupFixture.CreateAsync(_factory);
        await group.CreateRecurringAsync("yearly", start.UtcDateTime);

        _factory.Clock.Set(new DateTimeOffset(2032, 3, 1, 10, 0, 0, TimeSpan.Zero));
        await group.OpenAsync();

        Assert.Equal(
            [Day(2028, 2, 29), Day(2029, 2, 28), Day(2030, 2, 28), Day(2031, 2, 28), Day(2032, 2, 29)],
            (await group.ExpensesAsync()).Select(DayOf).Order());
    }

    [Fact]
    public async Task A_fortnightly_expense_adds_every_fourteen_days()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        await group.CreateRecurringAsync("fortnightly", Now.UtcDateTime);

        _factory.Clock.Set(Now.AddDays(28));
        await group.OpenAsync();

        Assert.Equal(
            [Day(2030, 1, 15), Day(2030, 1, 29), Day(2030, 2, 12)],
            (await group.ExpensesAsync()).Select(DayOf).Order());
    }

    [Fact]
    public async Task A_repeat_comes_due_at_local_midnight_in_the_zone_it_was_created_in()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        // Noon UTC is 09:00 in São Paulo, so the start day is the 15th there too.
        await group.CreateRecurringAsync("weekly", Now.UtcDateTime, "America/Sao_Paulo");

        // 23:30 on the 21st in São Paulo, though already the 22nd in UTC.
        _factory.Clock.Set(new DateTimeOffset(2030, 1, 22, 2, 30, 0, TimeSpan.Zero));
        await group.OpenAsync();
        Assert.Single(await group.ExpensesAsync());

        // Just past midnight on the 22nd in São Paulo.
        _factory.Clock.Set(new DateTimeOffset(2030, 1, 22, 3, 1, 0, TimeSpan.Zero));
        await group.OpenAsync();

        var added = (await group.ExpensesAsync()).MaxBy(e => e.GetProperty("date").GetDateTime());
        // Stored as the instant of local midnight.
        Assert.Equal(new DateTime(2030, 1, 22, 3, 0, 0, DateTimeKind.Utc), added.GetProperty("date").GetDateTime());
    }

    // Editing and deleting one expense.

    [Fact]
    public async Task Editing_one_added_expense_leaves_the_others_and_the_recurring_expense_alone()
    {
        var group = await WeeklyThroughAsync(Now.AddDays(14));
        var second = ExpenseOn(await group.ExpensesAsync(), Day(2030, 1, 22));

        var edited = await group.Owner.ReadJsonAsync(
            await group.Owner.UpdateExpenseAsync(group.Id, Id(second), new { amount = 30m, splitMode = "equal", splits = Splits(group, 15m) }));

        Assert.Equal(second.GetProperty("recurringExpenseId").GetInt32(), edited.GetProperty("recurringExpenseId").GetInt32());
        Assert.Equal("weekly", edited.GetProperty("repeat").GetString());

        _factory.Clock.Set(Now.AddDays(21));
        await group.OpenAsync();

        Assert.Equal(
            [20m, 30m, 20m, 20m],
            (await group.ExpensesAsync()).OrderBy(DayOf).Select(e => e.GetProperty("amount").GetDecimal()));
    }

    // Editing and deleting it and every one after it.

    [Fact]
    public async Task Editing_this_and_following_rewrites_the_later_expenses()
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21), endsOn: Day(2030, 2, 12));
        var second = ExpenseOn(await group.ExpensesAsync(), Day(2030, 1, 22));

        (await group.Owner.UpdateExpenseAsync(group.Id, Id(second), "following",
            new { amount = 30m, splitMode = "equal", splits = Splits(group, 15m) })).EnsureSuccessStatusCode();
        await _factory.WaitForSettledAsync(group.Id);

        var expenses = (await group.ExpensesAsync()).OrderBy(DayOf).ToList();
        Assert.Equal(
            [Day(2030, 1, 15), Day(2030, 1, 22), Day(2030, 1, 29), Day(2030, 2, 5)],
            expenses.Select(DayOf));
        Assert.Equal([20m, 30m, 30m, 30m], expenses.Select(e => e.GetProperty("amount").GetDecimal()));
        Assert.All(expenses, e => Assert.Equal(JsonValueKind.Number, e.GetProperty("recurringExpenseId").ValueKind));
        // The edit said nothing about the end, so the end stays.
        Assert.All(expenses, e => Assert.Equal("2030-02-12", e.GetProperty("endsOn").GetString()));

        var summary = await group.Owner.ReadSummaryAsync(group.Id);
        Assert.Equal(55m, summary.AmountOwedBy(group.OwnerId, group.GuestId));
    }

    [Fact]
    public async Task Editing_this_and_following_leaves_a_deleted_later_expense_deleted()
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var expenses = await group.ExpensesAsync();
        (await group.Owner.DeleteExpenseAsync(group.Id, Id(ExpenseOn(expenses, Day(2030, 1, 29))))).EnsureSuccessStatusCode();
        var last = ExpenseOn(expenses, Day(2030, 2, 5));

        (await group.Owner.UpdateExpenseAsync(group.Id, Id(ExpenseOn(expenses, Day(2030, 1, 22))), "following",
            new { amount = 30m, splitMode = "equal", splits = Splits(group, 15m) })).EnsureSuccessStatusCode();
        await group.OpenAsync();

        var after = (await group.ExpensesAsync()).OrderBy(DayOf).ToList();
        Assert.Equal([Day(2030, 1, 15), Day(2030, 1, 22), Day(2030, 2, 5)], after.Select(DayOf));
        Assert.Equal([20m, 30m, 30m], after.Select(e => e.GetProperty("amount").GetDecimal()));
        // Rewritten where it stands, not deleted and added again.
        Assert.Equal(Id(last), Id(after[2]));
    }

    [Fact]
    public async Task Moving_the_date_this_and_following_moves_the_later_expenses_onto_the_new_day()
    {
        var group = await MonthlyFromJanuaryAsync();
        var february = ExpenseOn(await group.ExpensesAsync(), Day(2030, 2, 1));

        (await group.Owner.UpdateExpenseAsync(group.Id, Id(february), "following",
            new { date = new DateTime(2030, 2, 5, 0, 0, 0, DateTimeKind.Utc) })).EnsureSuccessStatusCode();

        Assert.Equal(
            [Day(2030, 1, 1), Day(2030, 2, 5), Day(2030, 3, 5)],
            (await group.ExpensesAsync()).Select(DayOf).Order());
    }

    [Fact]
    public async Task Changing_the_frequency_this_and_following_carries_forward()
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var second = ExpenseOn(await group.ExpensesAsync(), Day(2030, 1, 22));

        var edited = await group.Owner.ReadJsonAsync(
            await group.Owner.UpdateExpenseAsync(group.Id, Id(second), "following", new { repeat = "monthly" }));

        Assert.Equal("monthly", edited.GetProperty("repeat").GetString());
        Assert.Equal([Day(2030, 1, 15), Day(2030, 1, 22)], (await group.ExpensesAsync()).Select(DayOf).Order());

        _factory.Clock.Set(new DateTimeOffset(2030, 2, 22, 12, 0, 0, TimeSpan.Zero));
        await group.OpenAsync();

        Assert.Equal(
            [Day(2030, 1, 15), Day(2030, 1, 22), Day(2030, 2, 22)],
            (await group.ExpensesAsync()).Select(DayOf).Order());
    }

    // This expense and the following ones keep their days in the new zone, so a second edit
    // made from there reads the same days as the first. Earlier ones are not part of a "this
    // and following" edit and keep their dates.
    [Fact]
    public async Task A_second_edit_after_a_zone_change_still_lands_on_the_first()
    {
        var group = await MonthlyFromJanuaryAsync();
        var february = ExpenseOn(await group.ExpensesAsync(), Day(2030, 2, 1));
        (await group.Owner.UpdateExpenseAsync(group.Id, Id(february), "following", new
        {
            date = february.GetProperty("date").GetDateTime(),
            timeZone = "America/Los_Angeles"
        })).EnsureSuccessStatusCode();
        var expenses = await group.ExpensesAsync();
        var moved = Assert.Single(expenses, e => Id(e) == Id(february));
        Assert.Contains(expenses, e =>
            e.GetProperty("date").GetDateTime() == new DateTime(2030, 3, 1, 8, 0, 0, DateTimeKind.Utc));

        (await group.Owner.UpdateExpenseAsync(group.Id, Id(moved), "following", new
        {
            amount = 30m,
            splitMode = "equal",
            splits = Splits(group, 15m),
            date = moved.GetProperty("date").GetDateTime(),
            timeZone = "America/Los_Angeles"
        })).EnsureSuccessStatusCode();

        Assert.Equal(
            [
                new DateTime(2030, 1, 1, 12, 0, 0, DateTimeKind.Utc),
                new DateTime(2030, 2, 1, 8, 0, 0, DateTimeKind.Utc),
                new DateTime(2030, 3, 1, 8, 0, 0, DateTimeKind.Utc)
            ],
            (await group.ExpensesAsync()).Select(e => e.GetProperty("date").GetDateTime()).Order());

        // The next repeat comes due at midnight on 1 April there, now in daylight time.
        _factory.Clock.Set(new DateTimeOffset(2030, 4, 1, 7, 1, 0, TimeSpan.Zero));
        await group.OpenAsync();

        Assert.Equal(
            new DateTime(2030, 4, 1, 7, 0, 0, DateTimeKind.Utc),
            (await group.ExpensesAsync()).Max(e => e.GetProperty("date").GetDateTime()));
    }

    // The date is the day the member picked where they are: the zone they sent. Here that
    // is the 2nd in Tokyo, though still the 1st in the expense's old zone.
    [Fact]
    public async Task A_day_picked_in_the_new_zone_moves_the_expense_though_the_old_zone_disagrees()
    {
        var group = await MonthlyFromJanuaryAsync();
        var february = ExpenseOn(await group.ExpensesAsync(), Day(2030, 2, 1));

        (await group.Owner.UpdateExpenseAsync(group.Id, Id(february), "following", new
        {
            date = new DateTime(2030, 2, 1, 15, 0, 0, DateTimeKind.Utc),
            timeZone = "Asia/Tokyo"
        })).EnsureSuccessStatusCode();

        // Midnight on 2 March in Tokyo.
        var march = Assert.Single(await group.ExpensesAsync(), e => e.GetProperty("date").GetDateTime() > new DateTime(2030, 2, 15));
        Assert.Equal(new DateTime(2030, 3, 1, 15, 0, 0, DateTimeKind.Utc), march.GetProperty("date").GetDateTime());
        var january = ExpenseOn(await group.ExpensesAsync(), Day(2030, 1, 1));
        Assert.Equal(new DateTime(2030, 1, 1, 12, 0, 0, DateTimeKind.Utc), january.GetProperty("date").GetDateTime());
    }

    [Fact]
    public async Task A_zone_needs_scope_following_and_must_be_known()
    {
        var group = await WeeklyThroughAsync(Now);
        var first = Assert.Single(await group.ExpensesAsync());

        var withThis = await group.Owner.UpdateExpenseAsync(group.Id, Id(first), "this", new { timeZone = "Asia/Tokyo" });
        var unknown = await group.Owner.UpdateExpenseAsync(group.Id, Id(first), "following", new { timeZone = "Mars/Olympus" });

        await ErrorResponseAssertions.AssertErrorAsync(withThis, HttpStatusCode.BadRequest);
        await ErrorResponseAssertions.AssertErrorAsync(unknown, HttpStatusCode.BadRequest);
    }

    [Fact]
    public async Task Stopping_with_repeat_never_keeps_this_expense_and_leaves_everything_plain()
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var second = ExpenseOn(await group.ExpensesAsync(), Day(2030, 1, 22));

        var edited = await group.Owner.ReadJsonAsync(
            await group.Owner.UpdateExpenseAsync(group.Id, Id(second), "following", new { repeat = "never" }));

        Assert.Equal(JsonValueKind.Null, edited.GetProperty("recurringExpenseId").ValueKind);
        Assert.Equal(JsonValueKind.Null, edited.GetProperty("repeat").ValueKind);

        _factory.Clock.Set(Now.AddDays(70));
        await group.OpenAsync();

        var expenses = await group.ExpensesAsync();
        Assert.Equal([Day(2030, 1, 15), Day(2030, 1, 22)], expenses.Select(DayOf).Order());
        Assert.All(expenses, e => Assert.Equal(JsonValueKind.Null, e.GetProperty("recurringExpenseId").ValueKind));
        Assert.False(await _factory.UseDbAsync(db => db.RecurringExpense.AnyAsync(r => r.GroupId == group.Id)));
    }

    [Fact]
    public async Task Stopping_one_still_catches_up_the_rest_of_the_group()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        var stopped = await group.CreateRecurringAsync("weekly", Now.UtcDateTime);
        await group.CreateRecurringAsync("monthly", Now.UtcDateTime);

        _factory.Clock.Set(Now.AddDays(31));
        (await group.Owner.UpdateExpenseAsync(group.Id, Id(stopped), "following", new { repeat = "never" }))
            .EnsureSuccessStatusCode();

        Assert.Contains(await group.ExpensesAsync(), e =>
            DayOf(e) == Day(2030, 2, 15) && e.GetProperty("repeat").GetString() == "monthly");
    }

    [Fact]
    public async Task Deleting_this_and_following_stops_the_recurring_expense_and_unlinks_the_earlier_ones()
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var second = ExpenseOn(await group.ExpensesAsync(), Day(2030, 1, 22));

        Assert.Equal(HttpStatusCode.NoContent,
            (await group.Owner.DeleteExpenseAsync(group.Id, Id(second), "following")).StatusCode);

        _factory.Clock.Set(Now.AddDays(70));
        await group.OpenAsync();

        var remaining = Assert.Single(await group.ExpensesAsync());
        Assert.Equal(Day(2030, 1, 15), DayOf(remaining));
        Assert.Equal(JsonValueKind.Null, remaining.GetProperty("recurringExpenseId").ValueKind);
        Assert.False(await _factory.UseDbAsync(db => db.RecurringExpense.AnyAsync(r => r.GroupId == group.Id)));
    }

    // A delete wins over an edit it never saw (docs/adr/0008-offline-writes.md), and a delete
    // of an expense already gone has nothing left to lose.
    [Theory]
    [InlineData("edits this expense")]
    [InlineData("edits a later expense")]
    [InlineData("edits this and following")]
    [InlineData("moves this expense after the others")]
    [InlineData("moves this expense before the first")]
    [InlineData("moves a later expense before this one")]
    [InlineData("deletes this expense")]
    [InlineData("deletes a later expense")]
    [InlineData("deletes this and following")]
    public async Task Deleting_this_and_following_wins_when_another_member(string racing)
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var expenses = await group.ExpensesAsync();
        var second = Id(ExpenseOn(expenses, Day(2030, 1, 22)));
        var third = Id(ExpenseOn(expenses, Day(2030, 1, 29)));

        await _factory.WaitForSettledAsync(group.Id);

        // Both members use this host: a second one's worker would replay the group at the same
        // time (invariant 4).
        var interceptor = new CommandInterceptor();
        using var host = _factory.WithInterceptor(interceptor);
        host.Services.GetRequiredService<TestClock>().Set(Now.AddDays(21));
        var guest = ApiClient.Create(host, group.GuestToken);

        // Runs after the delete has read the rows and before it writes.
        interceptor.Before(
            command => command.CommandText.Contains("DELETE FROM \"Expense\""),
            async () =>
            {
                var response = await (racing switch
                {
                    "edits this expense" =>
                        guest.UpdateExpenseAsync(group.Id, second, new { description = "Edited" }),
                    "edits a later expense" =>
                        guest.UpdateExpenseAsync(group.Id, third, new { description = "Edited" }),
                    // Moves this expense and every later one, and adds one the delete never read.
                    "edits this and following" =>
                        guest.UpdateExpenseAsync(group.Id, second, "following",
                            new { date = new DateTime(2030, 1, 16, 0, 0, 0, DateTimeKind.Utc) }),
                    "moves this expense after the others" =>
                        guest.UpdateExpenseAsync(group.Id, second, new { date = new DateTime(2030, 2, 20, 0, 0, 0, DateTimeKind.Utc) }),
                    "moves this expense before the first" =>
                        guest.UpdateExpenseAsync(group.Id, second, new { date = new DateTime(2030, 1, 10, 0, 0, 0, DateTimeKind.Utc) }),
                    "moves a later expense before this one" =>
                        guest.UpdateExpenseAsync(group.Id, third, new { date = new DateTime(2030, 1, 20, 0, 0, 0, DateTimeKind.Utc) }),
                    "deletes this expense" => guest.DeleteExpenseAsync(group.Id, second),
                    "deletes a later expense" => guest.DeleteExpenseAsync(group.Id, third),
                    "deletes this and following" => guest.DeleteExpenseAsync(group.Id, second, "following"),
                    _ => throw new ArgumentOutOfRangeException(nameof(racing), racing, null)
                });
                response.EnsureSuccessStatusCode();
            });

        var deleted = await ApiClient.Create(host, group.OwnerToken).DeleteExpenseAsync(group.Id, second, "following");
        await interceptor.Fired;

        Assert.Equal(HttpStatusCode.NoContent, deleted.StatusCode);
        await group.OpenAsync();
        Assert.Equal(Day(2030, 1, 15), DayOf(Assert.Single(await group.ExpensesAsync())));
        Assert.False(await _factory.UseDbAsync(db => db.RecurringExpense.AnyAsync(r => r.GroupId == group.Id)));
        await _factory.WaitForSettledAsync(group.Id);
        Assert.Equal(10m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    // Catch-up adds an expense without touching any the delete read, so no expense's version
    // tells the delete about it.
    [Theory]
    [InlineData("FROM \"RecurringExpense\"")]
    [InlineData("DELETE FROM \"Expense\"")]
    [InlineData("DELETE FROM \"RecurringExpense\"")]
    public async Task Deleting_this_and_following_takes_an_expense_added_just_before(string statement)
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var second = Id(ExpenseOn(await group.ExpensesAsync(), Day(2030, 1, 22)));

        var deleted = await WhileTheGroupIsOpenedAsync(group, statement,
            owner => owner.DeleteExpenseAsync(group.Id, second, "following"));

        Assert.Equal(HttpStatusCode.NoContent, deleted.StatusCode);
        await group.OpenAsync();
        Assert.Equal(Day(2030, 1, 15), DayOf(Assert.Single(await group.ExpensesAsync())));
        Assert.False(await _factory.UseDbAsync(db => db.RecurringExpense.AnyAsync(r => r.GroupId == group.Id)));
        await _factory.WaitForSettledAsync(group.Id);
        Assert.Equal(10m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    // The delete also removes the recurring expense and the splits, which the edit's new rows
    // point at. An edit that lost to it is a 404 when its expense is gone, and a 409 with the row
    // when it is still there (docs/adr/0008-offline-writes.md).
    [Theory]
    [InlineData(1, "following", ReadsRecurring, HttpStatusCode.NotFound)]
    [InlineData(1, "following", SavesAnExpense, HttpStatusCode.NotFound)]
    [InlineData(2, "following", SavesAnExpense, HttpStatusCode.NotFound)]
    [InlineData(0, "following", ReadsRecurring, HttpStatusCode.Conflict)]
    [InlineData(0, "following", SavesAnExpense, HttpStatusCode.Conflict)]
    [InlineData(1, "this", SavesAnExpense, HttpStatusCode.NotFound)]
    [InlineData(2, "this", SavesAnExpense, HttpStatusCode.NotFound)]
    public async Task An_edit_that_lost_to_a_following_delete_says_so_and_saves_nothing(
        int edited, string scope, string statement, HttpStatusCode answer)
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var ids = (await group.ExpensesAsync()).OrderBy(DayOf).Select(Id).ToList();

        var response = await WhileAsync(group, statement,
            guest => guest.DeleteExpenseAsync(group.Id, ids[1], "following"),
            owner => owner.UpdateExpenseAsync(group.Id, ids[edited], scope,
                new { description = "Edited", amount = 30m, splitMode = "equal", splits = Splits(group, 15m) }));

        Assert.Equal(answer, response.StatusCode);
        if (answer == HttpStatusCode.Conflict) Assert.Equal(ids[0], await ConflictingIdAsync(response));
        await OnlyTheFirstIsLeftAsync(group);
    }

    // Two writes that hold rows the other one needs: the database ends one of them, whole.
    [Theory]
    [InlineData("delete", "following", "DELETE FROM \"Expense\"")]
    [InlineData("delete", "following", "DELETE FROM \"RecurringExpense\"")]
    [InlineData("delete", "this", "DELETE FROM \"Expense\"")]
    [InlineData("edit", "following", SavesAnExpense)]
    [InlineData("edit", "this", SavesAnExpense)]
    public async Task A_deadlock_is_a_lost_race(string write, string scope, string statement)
    {
        var group = await WeeklyThroughAsync(Now.AddDays(7));
        var ids = (await group.ExpensesAsync()).OrderBy(DayOf).Select(Id).ToList();
        await _factory.WaitForSettledAsync(group.Id);
        var interceptor = new CommandInterceptor();
        using var host = _factory.WithInterceptor(interceptor);
        host.Services.GetRequiredService<TestClock>().Set(Now.AddDays(7));
        var owner = ApiClient.Create(host, group.OwnerToken);
        var ended = false;
        interceptor.Before(command => command.CommandText.Contains(statement), () =>
        {
            ended = true;
            throw new PostgresException("deadlock detected", "ERROR", "ERROR", PostgresErrorCodes.DeadlockDetected);
        });

        var response = await (write == "delete"
            ? owner.DeleteExpenseAsync(group.Id, ids[1], scope)
            : owner.UpdateExpenseAsync(group.Id, ids[1], scope, new { description = "Edited" }));

        Assert.True(ended);
        await host.WaitForSettledAsync(group.Id);
        if (write == "delete")
        {
            Assert.Equal(HttpStatusCode.NoContent, response.StatusCode);
            Assert.Equal(ids[0], Id(Assert.Single(await group.ExpensesAsync())));
        }
        else
        {
            Assert.Equal(ids[1], await ConflictingIdAsync(response));
            Assert.All(await group.ExpensesAsync(), e => Assert.Equal("Rent", e.GetProperty("description").GetString()));
        }
    }

    /// The id of the row a version conflict carries.
    private static async Task<int> ConflictingIdAsync(HttpResponseMessage response)
    {
        Assert.Equal(HttpStatusCode.Conflict, response.StatusCode);
        var error = await response.Content.ReadFromJsonAsync<JsonElement>();
        Assert.Equal("version_conflict", error.GetProperty("code").GetString());
        return Id(error.GetProperty("expense"));
    }

    [Fact]
    public async Task Removing_a_member_whose_recurring_expense_is_being_deleted_is_done_again_after_a_deadlock()
    {
        var group = await WeeklyThroughAsync(Now);
        (await group.Guest.SettleUpAsync(group.Id, new { withUserId = group.OwnerId, amount = 10m })).EnsureSuccessStatusCode();
        await _factory.WaitForSettledAsync(group.Id);
        var interceptor = new CommandInterceptor();
        using var host = _factory.WithInterceptor(interceptor);
        host.Services.GetRequiredService<TestClock>().Set(Now);
        var ended = false;
        interceptor.Before(command => command.CommandText.Contains("DELETE FROM \"RecurringExpense\""), () =>
        {
            ended = true;
            throw new PostgresException("deadlock detected", "ERROR", "ERROR", PostgresErrorCodes.DeadlockDetected);
        });

        var removed = await ApiClient.Create(host, group.OwnerToken).RemoveMemberAsync(group.Id, group.GuestId);

        Assert.True(ended);
        Assert.Equal(HttpStatusCode.NoContent, removed.StatusCode);
        Assert.False(await _factory.UseDbAsync(db => db.RecurringExpense.AnyAsync(r => r.GroupId == group.Id)));
    }

    private async Task OnlyTheFirstIsLeftAsync(GroupFixture group)
    {
        await group.OpenAsync();
        var left = Assert.Single(await group.ExpensesAsync());
        Assert.Equal(Day(2030, 1, 15), DayOf(left));
        Assert.Equal("Rent", left.GetProperty("description").GetString());
        Assert.Equal(1, left.GetProperty("version").GetInt32());
        Assert.False(await _factory.UseDbAsync(db => db.RecurringExpense.AnyAsync(r => r.GroupId == group.Id)));
        await _factory.WaitForSettledAsync(group.Id);
        Assert.Equal(10m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    // Stopping deletes the later ones too. It is an edit, so it is refused rather than redone,
    // unless the expense was added before it read anything that says so.
    [Theory]
    [InlineData(ReadsRecurring, HttpStatusCode.OK)]
    [InlineData(ReadsAdded, HttpStatusCode.Conflict)]
    [InlineData("DELETE FROM \"Expense\"", HttpStatusCode.Conflict)]
    public async Task Stopping_never_leaves_an_expense_added_just_before(string statement, HttpStatusCode answer)
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var second = Id(ExpenseOn(await group.ExpensesAsync(), Day(2030, 1, 22)));

        var response = await WhileTheGroupIsOpenedAsync(group, statement,
            owner => owner.UpdateExpenseAsync(group.Id, second, "following", new { repeat = "never" }));

        Assert.Equal(answer, response.StatusCode);
        if (answer == HttpStatusCode.Conflict)
        {
            Assert.Equal(5, (await group.ExpensesAsync()).Count);
            (await group.Owner.UpdateExpenseAsync(group.Id, second, "following", new { repeat = "never" })).EnsureSuccessStatusCode();
        }

        Assert.Equal([Day(2030, 1, 15), Day(2030, 1, 22)], (await group.ExpensesAsync()).Select(DayOf).Order());
    }

    // The edit would otherwise put AddedThrough back to before the expense just added, and add
    // it again with the new values.
    [Theory]
    [InlineData(ReadsRecurring, HttpStatusCode.OK)]
    [InlineData(ReadsAdded, HttpStatusCode.Conflict)]
    [InlineData("UPDATE \"Expense\"", HttpStatusCode.Conflict)]
    public async Task Editing_this_and_following_never_doubles_an_expense_added_just_before(string statement, HttpStatusCode answer)
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var second = Id(ExpenseOn(await group.ExpensesAsync(), Day(2030, 1, 22)));
        var edit = new { amount = 30m, splitMode = "equal", splits = Splits(group, 15m) };

        var response = await WhileTheGroupIsOpenedAsync(group, statement,
            owner => owner.UpdateExpenseAsync(group.Id, second, "following", edit));

        Assert.Equal(answer, response.StatusCode);
        if (answer == HttpStatusCode.Conflict)
        {
            Assert.Equal([20m, 20m, 20m, 20m, 20m], await AmountsAsync(group));
            (await group.Owner.UpdateExpenseAsync(group.Id, second, "following", edit)).EnsureSuccessStatusCode();
        }

        Assert.Equal(
            [Day(2030, 1, 15), Day(2030, 1, 22), Day(2030, 1, 29), Day(2030, 2, 5), Day(2030, 2, 12)],
            (await group.ExpensesAsync()).Select(DayOf).Order());
        Assert.Equal([20m, 30m, 30m, 30m, 30m], await AmountsAsync(group));
        await _factory.WaitForSettledAsync(group.Id);
        Assert.Equal(70m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    // The edit also catches up the group's other recurring expenses. Losing one of those is no
    // reason to refuse it.
    [Fact]
    public async Task Editing_one_while_another_is_added_adds_the_other_once()
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        _factory.Clock.Set(Now.AddDays(27));
        var other = await group.CreateRecurringAsync("yearly", Now.AddDays(27).UtcDateTime);

        var response = await WhileTheGroupIsOpenedAsync(group, AddsAnExpense,
            owner => owner.UpdateExpenseAsync(group.Id, Id(other), "following", new { description = "Insurance" }));

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Single(await group.ExpensesAsync(), e => DayOf(e) == Day(2030, 2, 12));
    }

    // The open saves the first and waits for the second, which the edit holds. An edit that
    // adds what the first is due before letting go of the second waits for the open in turn.
    [Fact]
    public async Task Editing_one_and_opening_the_group_with_another_due_never_wait_for_each_other()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        await group.CreateRecurringAsync("weekly", Now.UtcDateTime);
        var edited = Id(await group.CreateRecurringAsync("weekly", Now.UtcDateTime));

        Task<HttpResponseMessage>? open = null;
        var response = await WhileAsync(group, ReadsDue,
            async guest =>
            {
                open = guest.GetGroupAsync(group.Id);
                await WorkerHarness.WaitUntilAsync(
                    async () => open.IsCompleted || await _factory.UseDbAsync(db => db.Database.SqlQuery<bool>(
                        $"SELECT EXISTS (SELECT 1 FROM pg_locks WHERE NOT granted) AS \"Value\"").SingleAsync()),
                    "the open to finish or wait for the edit");
                return new HttpResponseMessage(HttpStatusCode.OK);
            },
            owner => owner.UpdateExpenseAsync(group.Id, edited, "following", new { description = "Insurance" }));

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal(HttpStatusCode.OK, (await open!).StatusCode);
        // The first day and the four weeks since, once each.
        Assert.Equal(5, (await group.ExpensesAsync()).Count(e => e.GetProperty("description").GetString() == "Rent"));
        Assert.Equal(5, (await group.ExpensesAsync()).Count(e => e.GetProperty("description").GetString() == "Insurance"));
    }

    // Opening the group while something else happens to what is due.

    [Fact]
    public async Task Two_members_opening_the_group_at_once_add_a_repeat_once()
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));

        var opened = await WhileTheGroupIsOpenedAsync(group, AddsAnExpense, owner => owner.GetGroupAsync(group.Id));

        Assert.Equal(HttpStatusCode.OK, opened.StatusCode);
        Assert.Equal(
            [Day(2030, 1, 15), Day(2030, 1, 22), Day(2030, 1, 29), Day(2030, 2, 5), Day(2030, 2, 12)],
            (await group.ExpensesAsync()).Select(DayOf).Order());
        Assert.Equal(50m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    [Theory]
    [InlineData("deletes")]
    [InlineData("stops")]
    public async Task Opening_the_group_works_while_another_member(string ends)
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var second = Id(ExpenseOn(await group.ExpensesAsync(), Day(2030, 1, 22)));

        var opened = await WhileAsync(group, AddsAnExpense,
            guest => ends == "deletes"
                ? guest.DeleteExpenseAsync(group.Id, second, "following")
                : guest.UpdateExpenseAsync(group.Id, second, "following", new { repeat = "never" }),
            owner => owner.GetGroupAsync(group.Id));

        Assert.Equal(HttpStatusCode.OK, opened.StatusCode);
        Assert.Equal(
            ends == "deletes" ? [Day(2030, 1, 15)] : [Day(2030, 1, 15), Day(2030, 1, 22)],
            (await group.ExpensesAsync()).Select(DayOf).Order());
    }

    // This edit leaves AddedThrough on the day the open read, so only the edit itself tells the
    // open that what it is about to add is no longer due.
    [Fact]
    public async Task Opening_the_group_adds_nothing_an_edit_has_just_made_not_due()
    {
        var group = await WeeklyThroughAsync(Now.AddDays(21));
        var last = Id(ExpenseOn(await group.ExpensesAsync(), Day(2030, 2, 5)));

        var opened = await WhileAsync(group, AddsAnExpense,
            guest => guest.UpdateExpenseAsync(group.Id, last, "following", new { repeat = "monthly" }),
            owner => owner.GetGroupAsync(group.Id));

        Assert.Equal(HttpStatusCode.OK, opened.StatusCode);
        Assert.Equal(
            [Day(2030, 1, 15), Day(2030, 1, 22), Day(2030, 1, 29), Day(2030, 2, 5)],
            (await group.ExpensesAsync()).Select(DayOf).Order());
        var plan = Assert.Single((await group.Owner.ReadJsonAsync(await group.Owner.GetRecurringAsync(group.Id))).EnumerateArray());
        Assert.Equal("2030-03-05", plan.GetProperty("nextDueOn").GetString());
    }

    // Statements a test runs another member's request just before.
    private const string ReadsRecurring = "FROM \"RecurringExpense\"";
    private const string ReadsAdded = "\"RecurringExpenseId\" = @";
    private const string ReadsDue = "WHERE r.\"GroupId\" = @";
    private const string SavesAnExpense = "UPDATE \"Expense\"";
    private const string AddsAnExpense = "INSERT INTO \"Expense\" (";

    /// <summary>
    /// Sends <paramref name="write"/> a week after the group was last opened. The guest opens it,
    /// which adds the expense now due, just before the write's first <paramref name="statement"/>.
    /// </summary>
    private Task<HttpResponseMessage> WhileTheGroupIsOpenedAsync(
        GroupFixture group,
        string statement,
        Func<ApiClient, Task<HttpResponseMessage>> write) =>
        WhileAsync(group, statement, guest => guest.GetGroupAsync(group.Id), write);

    /// <summary>
    /// Sends the owner's <paramref name="request"/> a week after the group was last opened, and
    /// the guest's <paramref name="racing"/> one just before its first <paramref name="statement"/>.
    /// </summary>
    private async Task<HttpResponseMessage> WhileAsync(
        GroupFixture group,
        string statement,
        Func<ApiClient, Task<HttpResponseMessage>> racing,
        Func<ApiClient, Task<HttpResponseMessage>> request)
    {
        await _factory.WaitForSettledAsync(group.Id);
        _factory.Clock.Set(Now.AddDays(28));

        // Both members use this host, so one worker replays the group (invariant 4).
        var interceptor = new CommandInterceptor();
        using var host = _factory.WithInterceptor(interceptor);
        host.Services.GetRequiredService<TestClock>().Set(Now.AddDays(28));
        var guest = ApiClient.Create(host, group.GuestToken);
        interceptor.Before(
            command => command.CommandText.Contains(statement),
            async () => (await racing(guest)).EnsureSuccessStatusCode());

        var response = await request(ApiClient.Create(host, group.OwnerToken));
        await interceptor.Fired;
        // The replay it asked for is queued on this host, which is about to go.
        await host.WaitForSettledAsync(group.Id);
        return response;
    }

    [Fact]
    public async Task Following_and_repeat_on_a_plain_expense_are_refused()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        var plain = await group.CreateExpenseAsync(amount: 20m, share: 10m);

        var editFollowing = await group.Owner.UpdateExpenseAsync(group.Id, plain, "following", new { amount = 20m });
        var repeat = await group.Owner.UpdateExpenseAsync(group.Id, plain, "following", new { repeat = "weekly" });
        var repeatThis = await group.Owner.UpdateExpenseAsync(group.Id, plain, new { repeat = "weekly" });
        var deleteFollowing = await group.Owner.DeleteExpenseAsync(group.Id, plain, "following");

        await ErrorResponseAssertions.AssertErrorAsync(editFollowing, HttpStatusCode.BadRequest);
        await ErrorResponseAssertions.AssertErrorAsync(repeat, HttpStatusCode.BadRequest);
        await ErrorResponseAssertions.AssertErrorAsync(repeatThis, HttpStatusCode.BadRequest);
        await ErrorResponseAssertions.AssertErrorAsync(deleteFollowing, HttpStatusCode.BadRequest);
        Assert.Single(await group.ExpensesAsync());
    }

    // Helpers.

    private static DateOnly Day(int year, int month, int day) => new(year, month, day);

    private static DateOnly DayOf(JsonElement expense) =>
        DateOnly.FromDateTime(expense.GetProperty("date").GetDateTime());

    /// A weekly rent from <see cref="Now"/>, with the group opened at <paramref name="through"/>.
    private async Task<GroupFixture> WeeklyThroughAsync(DateTimeOffset through, DateOnly? endsOn = null)
    {
        var group = await GroupFixture.CreateAsync(_factory);
        await group.CreateRecurringAsync("weekly", Now.UtcDateTime, endsOn: endsOn);
        _factory.Clock.Set(through);
        await group.OpenAsync();
        return group;
    }

    /// A monthly rent in UTC from 1 January 2030, opened on 10 March: the 1st of January,
    /// February and March.
    private async Task<GroupFixture> MonthlyFromJanuaryAsync()
    {
        var start = new DateTimeOffset(2030, 1, 1, 12, 0, 0, TimeSpan.Zero);
        _factory.Clock.Set(start);
        var group = await GroupFixture.CreateAsync(_factory);
        await group.CreateRecurringAsync("monthly", start.UtcDateTime);
        _factory.Clock.Set(new DateTimeOffset(2030, 3, 10, 12, 0, 0, TimeSpan.Zero));
        await group.OpenAsync();
        return group;
    }

    /// The amounts of the group's expenses, in the order they came due.
    private static async Task<IEnumerable<decimal>> AmountsAsync(GroupFixture group) =>
        (await group.ExpensesAsync()).OrderBy(DayOf).Select(e => e.GetProperty("amount").GetDecimal());

    private static int Id(JsonElement expense) => expense.GetProperty("id").GetInt32();

    private static JsonElement ExpenseOn(IEnumerable<JsonElement> expenses, DateOnly day) =>
        expenses.Single(e => DayOf(e) == day);

    private static object[] Splits(GroupFixture group, decimal share) =>
    [
        new { userId = group.OwnerId, amount = share },
        new { userId = group.GuestId, amount = share }
    ];
}
