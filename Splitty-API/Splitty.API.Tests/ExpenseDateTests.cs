using Microsoft.EntityFrameworkCore;

namespace Splitty.API.Tests;

/// <summary>
/// The date the user says an expense happened on, which is not the audit timestamp. Rows
/// without one — everything written before the column existed — read as <c>CreatedAt</c>.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class ExpenseDateTests(ApiFactory factory)
{
    private static readonly DateTime March = new(2026, 3, 1, 12, 0, 0, DateTimeKind.Utc);

    private Task<DateTime?> StoredDateAsync(int expenseId) =>
        factory.UseDbAsync(db => db.Expense.Where(e => e.Id == expenseId).Select(e => e.Date).FirstAsync());

    /// <summary>
    /// Ordering keys off the user's date where there is one and the audit timestamp where
    /// there is not, so a backdated expense sorts under its date and not its insert order.
    /// </summary>
    [Fact]
    public async Task The_list_is_ordered_newest_first_by_date_falling_back_to_created_at()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var backdated = await group.CreateExpenseAsync(amount: 20m, share: 10m, date: March);
        var undated = await group.CreateExpenseAsync(amount: 20m, share: 10m);
        var recent = await group.CreateExpenseAsync(amount: 20m, share: 10m, date: DateTime.UtcNow.AddYears(1));

        var body = await group.Guest.ReadJsonAsync(await group.Guest.GetExpensesAsync(group.Id));
        var ids = body.EnumerateArray().Select(e => e.GetProperty("id").GetInt32()).ToList();

        Assert.Equal(new[] { recent, undated, backdated }, ids);
        Assert.Null(await StoredDateAsync(undated));
    }
}
