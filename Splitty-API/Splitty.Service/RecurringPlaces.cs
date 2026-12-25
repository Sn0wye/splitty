using Splitty.Domain.Entities;

namespace Splitty.Service;

/// <summary>
/// One day a recurring expense has added an expense for, and the expense now in it, or null
/// when that expense was deleted on its own.
/// </summary>
internal sealed class RecurringPlace(DateTime due)
{
    /// The instant it came due: local midnight in the zone the recurring expense had then.
    public DateTime Due { get; } = due;

    public Expense? Expense { get; set; }
}

internal static class RecurringPlaces
{
    /// <summary>
    /// Every place <paramref name="recurring"/> has added, in order, with each of the
    /// <paramref name="added"/> expenses in at most one of them. The rule gives the places from
    /// its start day on; the ones before it come from
    /// <see cref="RecurringExpense.EarlierPlaces"/>. An expense moved off its day on its own
    /// takes the nearest place left free, which is the one it left unless another expense was
    /// deleted too.
    /// </summary>
    public static List<RecurringPlace> Of(
        RecurringExpense recurring,
        IEnumerable<(Expense Expense, DateTime Date)> added)
    {
        var zone = TimeZoneInfo.FindSystemTimeZoneById(recurring.TimeZone);
        var expenses = added.OrderBy(a => a.Date).ThenBy(a => a.Expense.Id).ToList();

        var start = LocalCalendar.MidnightUtc(recurring.StartDate, zone);
        var fromStart = RecurringDueDays
            .DueDaysBetween(recurring.StartDate, recurring.Frequency, recurring.StartDate, recurring.AddedThrough)
            .Select(day => LocalCalendar.MidnightUtc(day, zone));

        // Nothing was recorded for one restarted before the column existed. The expenses still
        // there are the places it can know of.
        var earlier = recurring.EarlierPlaces
            ?? expenses.Select(a => a.Date).Where(date => date < start).Distinct();

        var places = earlier.Append(start).Concat(fromStart).Order().Select(due => new RecurringPlace(due)).ToList();
        var moved = new List<(Expense Expense, DateTime Date)>();

        foreach (var expense in expenses)
        {
            var onItsDay = places.LastOrDefault(p =>
                p.Expense is null && p.Due <= expense.Date && expense.Date < p.Due.AddDays(1));

            if (onItsDay is null) moved.Add(expense);
            else onItsDay.Expense = expense.Expense;
        }

        foreach (var (expense, date) in moved)
        {
            var nearest = places.Where(p => p.Expense is null).MinBy(p => (p.Due - date).Duration());

            if (nearest is not null) nearest.Expense = expense;
        }

        return places;
    }
}
