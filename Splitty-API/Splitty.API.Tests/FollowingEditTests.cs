using System.Text.Json;
using Microsoft.EntityFrameworkCore;

namespace Splitty.API.Tests;

/// <summary>
/// A "this and following" edit made from an expense before the one an earlier edit started
/// from. Whatever that earlier edit changed, each later expense keeps its place: no two land
/// on one day, none is added again, and one deleted on its own stays deleted. See
/// docs/adr/0006-recurring-expenses-add-rows-on-group-read.md.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class FollowingEditTests : IDisposable
{
    /// A Tuesday, at noon UTC.
    private static readonly DateTimeOffset Now = new(2030, 1, 15, 12, 0, 0, TimeSpan.Zero);

    private static readonly DateOnly Jan15 = new(2030, 1, 15);
    private static readonly DateOnly Jan22 = new(2030, 1, 22);
    private static readonly DateOnly Jan29 = new(2030, 1, 29);
    private static readonly DateOnly Feb5 = new(2030, 2, 5);
    private static readonly DateOnly Feb12 = new(2030, 2, 12);

    private readonly ApiFactory _factory;

    public FollowingEditTests(ApiFactory factory)
    {
        _factory = factory;
        _factory.Clock.Set(Now);
    }

    public void Dispose() => _factory.Clock.Reset();

    // After an earlier edit.

    [Fact]
    public async Task An_edit_from_before_an_earlier_edit_rewrites_every_expense_where_it_stands()
    {
        var group = await WeeklyThroughAsync(Feb5, endsOn: Feb12);
        var before = await RowsAsync(group);

        await EditFollowingAsync(group, before[2], Amount(group, 30m));
        await EditFollowingAsync(group, before[0], Amount(group, 40m));
        await _factory.WaitForSettledAsync(group.Id);

        var after = await RowsAsync(group);
        Assert.Equal([Jan15, Jan22, Jan29, Feb5], after.Select(DayOf));
        Assert.Equal(before.Select(Id), after.Select(Id));
        Assert.All(after, e => Assert.Equal(40m, e.GetProperty("amount").GetDecimal()));
        Assert.Equal([(1, 5), (2, 5), (3, 5), (4, 5)], after.Select(Installment));

        var summary = await group.Owner.ReadSummaryAsync(group.Id);
        Assert.Equal(80m, summary.AmountOwedBy(group.OwnerId, group.GuestId));

        var plan = Assert.Single((await group.Owner.ReadJsonAsync(await group.Owner.GetRecurringAsync(group.Id))).EnumerateArray());
        Assert.Equal("2030-02-12", plan.GetProperty("nextDueOn").GetString());
        Assert.Equal(4, plan.GetProperty("progress").GetProperty("added").GetInt32());
        Assert.Equal(5, plan.GetProperty("progress").GetProperty("total").GetInt32());
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task After_an_edit_that_changed_the_date(bool secondDeleted)
    {
        var group = await WeeklyThroughAsync(Feb12);
        var before = await RowsAsync(group);
        if (secondDeleted) await DeleteAsync(group, before[1]);

        // The 30th, 6 February, and the 13th, which is not due yet and so is dropped.
        await EditFollowingAsync(group, before[2], new { date = Midnight(new DateOnly(2030, 1, 30)) });
        await EditFollowingAsync(group, before[0], Amount(group, 40m));

        await AssertRowsAsync(group, secondDeleted
            ? [Jan15, Jan29, Feb5, Feb12]
            : [Jan15, Jan22, Jan29, Feb5, Feb12]);
        await AssertKeptAsync(group, before[2], Jan29);
        await AssertKeptAsync(group, before[3], Feb5);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task After_an_edit_that_changed_the_frequency(bool secondDeleted)
    {
        var group = await WeeklyThroughAsync(Feb5);
        var before = await RowsAsync(group);
        if (secondDeleted) await DeleteAsync(group, before[1]);

        await EditFollowingAsync(group, before[2], new { repeat = "monthly" });
        await EditFollowingAsync(group, before[0], new { repeat = "weekly" });

        await AssertRowsAsync(group, secondDeleted ? [Jan15, Jan29, Feb5] : [Jan15, Jan22, Jan29, Feb5]);
        await AssertKeptAsync(group, before[2], Jan29);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task After_an_edit_that_changed_the_zone(bool secondDeleted)
    {
        var group = await WeeklyThroughAsync(Feb5);
        var before = await RowsAsync(group);
        if (secondDeleted) await DeleteAsync(group, before[1]);

        // The second expense keeps its UTC midnight, which is the day before in Los Angeles.
        await EditFollowingAsync(group, before[2], new { timeZone = "America/Los_Angeles" });
        await EditFollowingAsync(group, before[0], new { timeZone = "America/Los_Angeles" });

        await AssertRowsAsync(group, secondDeleted ? [Jan15, Jan29, Feb5] : [Jan15, Jan22, Jan29, Feb5]);
        await AssertKeptAsync(group, before[2], Jan29);
        await AssertKeptAsync(group, before[3], Feb5);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task After_an_edit_that_changed_the_end(bool secondDeleted)
    {
        var group = await WeeklyThroughAsync(Feb5);
        var before = await RowsAsync(group);
        if (secondDeleted) await DeleteAsync(group, before[1]);

        await EditFollowingAsync(group, before[2], new { endsOn = Jan29 });
        await EditFollowingAsync(group, before[0], new { endsOn = Feb12 });

        var after = await AssertRowsAsync(group, secondDeleted ? [Jan15, Jan29, Feb5] : [Jan15, Jan22, Jan29, Feb5]);
        await AssertKeptAsync(group, before[2], Jan29);
        Assert.Equal(
            secondDeleted ? [(1, 4), (2, 4), (3, 4)] : [(1, 5), (2, 5), (3, 5), (4, 5)],
            after.Select(Installment));
    }

    [Fact]
    public async Task Edits_from_ever_earlier_expenses_keep_every_place()
    {
        var group = await WeeklyThroughAsync(Feb12);
        var before = await RowsAsync(group);
        await DeleteAsync(group, before[3]);

        await EditFollowingAsync(group, before[4], new { repeat = "fortnightly", timeZone = "Asia/Tokyo" });
        await EditFollowingAsync(group, before[2], new { repeat = "weekly", date = Midnight(new DateOnly(2030, 1, 30)) });
        await EditFollowingAsync(group, before[1], new { timeZone = "UTC" });
        await EditFollowingAsync(group, before[0], Amount(group, 40m));

        // The last was dropped while its day was the 13th, not due yet, and added again since.
        await AssertRowsAsync(group, [Jan15, Jan22, Jan29, Feb12]);
        await AssertKeptAsync(group, before[1], Jan22);
        await AssertKeptAsync(group, before[2], Jan29);
    }

    // What a recurring expense restarted before its earlier places were recorded looks like.
    [Fact]
    public async Task One_restarted_before_places_were_recorded_is_not_added_twice()
    {
        var group = await WeeklyThroughAsync(Feb5);
        var before = await RowsAsync(group);
        await EditFollowingAsync(group, before[2], Amount(group, 30m));
        await _factory.UseDbAsync(db => db.RecurringExpense
            .Where(r => r.GroupId == group.Id)
            .ExecuteUpdateAsync(r => r.SetProperty(x => x.EarlierPlaces, (List<DateTime>?)null)));

        await EditFollowingAsync(group, before[0], Amount(group, 40m));

        var after = await AssertRowsAsync(group, [Jan15, Jan22, Jan29, Feb5]);
        Assert.Equal(before.Select(Id), after.Select(Id));
    }

    // An expense moved on its own.

    [Fact]
    public async Task An_expense_moved_past_another_goes_back_to_its_own_place()
    {
        var group = await WeeklyThroughAsync(Feb5);
        var before = await RowsAsync(group);
        await MoveAsync(group, before[1], new DateOnly(2030, 2, 1));

        await EditFollowingAsync(group, before[0], Amount(group, 40m));

        await AssertRowsAsync(group, [Jan15, Jan22, Jan29, Feb5]);
        await AssertKeptAsync(group, before[1], Jan22);
        await AssertKeptAsync(group, before[2], Jan29);
    }

    // Its place is before the edit, but it reads as one of the following.
    [Fact]
    public async Task An_expense_moved_after_the_edited_one_takes_the_values_and_keeps_its_date()
    {
        var group = await WeeklyThroughAsync(Feb5);
        var before = await RowsAsync(group);
        await MoveAsync(group, before[1], new DateOnly(2030, 2, 1));

        await EditFollowingAsync(group, before[2], Amount(group, 40m));

        var after = await AssertRowsAsync(group, [Jan15, Jan29, new DateOnly(2030, 2, 1), Feb5]);
        Assert.Equal([20m, 40m, 40m, 40m], after.Select(e => e.GetProperty("amount").GetDecimal()));
    }

    [Fact]
    public async Task An_expense_moved_before_the_edited_one_is_left_alone_and_its_place_stays_taken()
    {
        var group = await WeeklyThroughAsync(Feb5);
        var before = await RowsAsync(group);
        await MoveAsync(group, before[2], new DateOnly(2030, 1, 18));

        await EditFollowingAsync(group, before[1], Amount(group, 40m));

        var after = await AssertRowsAsync(group, [Jan15, new DateOnly(2030, 1, 18), Jan22, Feb5]);
        Assert.Equal([20m, 20m, 40m, 40m], after.Select(e => e.GetProperty("amount").GetDecimal()));
    }

    [Fact]
    public async Task Editing_from_an_expense_moved_on_its_own_starts_the_places_after_it()
    {
        var group = await WeeklyThroughAsync(Feb5);
        var before = await RowsAsync(group);
        await MoveAsync(group, before[1], new DateOnly(2030, 1, 18));

        await EditFollowingAsync(group, before[1], Amount(group, 40m));

        await AssertRowsAsync(group,
            [Jan15, new DateOnly(2030, 1, 18), new DateOnly(2030, 1, 25), new DateOnly(2030, 2, 1)]);
        await AssertKeptAsync(group, before[2], new DateOnly(2030, 1, 25));
        await AssertKeptAsync(group, before[3], new DateOnly(2030, 2, 1));
    }

    // Helpers.

    /// A weekly rent in UTC from 15 January, with the group opened at noon on <paramref name="through"/>.
    private async Task<GroupFixture> WeeklyThroughAsync(DateOnly through, DateOnly? endsOn = null)
    {
        var group = await GroupFixture.CreateAsync(_factory);
        await group.CreateRecurringAsync("weekly", Now.UtcDateTime, endsOn: endsOn);
        _factory.Clock.Set(new DateTimeOffset(through.ToDateTime(new TimeOnly(12, 0)), TimeSpan.Zero));
        await group.OpenAsync();
        return group;
    }

    private static async Task<List<JsonElement>> RowsAsync(GroupFixture group) =>
        (await group.ExpensesAsync()).OrderBy(e => e.GetProperty("date").GetDateTime()).ToList();

    /// The group's days, read again after opening it, so an expense added late is seen.
    private static async Task<List<JsonElement>> AssertRowsAsync(GroupFixture group, DateOnly[] days)
    {
        await group.OpenAsync();
        var rows = await RowsAsync(group);
        Assert.Equal(days, rows.Select(DayOf));
        return rows;
    }

    private static async Task AssertKeptAsync(GroupFixture group, JsonElement expense, DateOnly day) =>
        Assert.Equal(day, DayOf(Assert.Single(await group.ExpensesAsync(), e => Id(e) == Id(expense))));

    private static async Task EditFollowingAsync(GroupFixture group, JsonElement expense, object body) =>
        (await group.Owner.UpdateExpenseAsync(group.Id, Id(expense), "following", body)).EnsureSuccessStatusCode();

    private static async Task MoveAsync(GroupFixture group, JsonElement expense, DateOnly day) =>
        (await group.Owner.UpdateExpenseAsync(group.Id, Id(expense), new { date = Midnight(day) })).EnsureSuccessStatusCode();

    private static async Task DeleteAsync(GroupFixture group, JsonElement expense) =>
        (await group.Owner.DeleteExpenseAsync(group.Id, Id(expense))).EnsureSuccessStatusCode();

    private static object Amount(GroupFixture group, decimal amount) => new
    {
        amount,
        splitMode = "equal",
        splits = new[]
        {
            new { userId = group.OwnerId, amount = amount / 2 },
            new { userId = group.GuestId, amount = amount / 2 }
        }
    };

    private static DateTime Midnight(DateOnly day) => day.ToDateTime(TimeOnly.MinValue, DateTimeKind.Utc);

    private static DateOnly DayOf(JsonElement expense) =>
        DateOnly.FromDateTime(expense.GetProperty("date").GetDateTime());

    private static int Id(JsonElement expense) => expense.GetProperty("id").GetInt32();

    private static (int, int) Installment(JsonElement expense)
    {
        var installment = expense.GetProperty("installment");
        return (installment.GetProperty("number").GetInt32(), installment.GetProperty("total").GetInt32());
    }
}
