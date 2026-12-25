using Splitty.Domain.Entities;

namespace Splitty.Service;

/// <summary>
/// One day a recurring expense has added an expense for, and the expense now in it, or null
/// when that expense was deleted on its own.
/// </summary>
internal sealed class RecurringPlace(DateTime due, DateOnly day)
{
    /// The instant it came due: local midnight in the zone the recurring expense had then.
    public DateTime Due { get; } = due;

    /// The day it came due on in that zone, which can be another day in the zone it has now.
    public DateOnly Day { get; } = day;

    public Expense? Expense { get; set; }

    /// <summary>
    /// Whether <paramref name="date"/> is still in this place's day, rather than one a member
    /// moved its expense to. A place after the start is computed in the zone the recurring
    /// expense has now, and an expense added before that zone was given is midnight of the same
    /// day in another one.
    /// </summary>
    public bool Holds(DateTime date, TimeZoneInfo zone) =>
        (Due <= date && date < Due.AddDays(1))
        || (date.Ticks % TimeSpan.FromMinutes(15).Ticks == 0 && LocalCalendar.DayStartingAt(date, zone) == Day);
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
            .Select(day => new RecurringPlace(LocalCalendar.MidnightUtc(day, zone), day));

        // Nothing was recorded for one restarted before the column existed. The expenses still
        // there are the places it can know of. Their dates need not be midnights.
        var earlier = recurring.EarlierPlaces?.Select(due => new RecurringPlace(due, LocalCalendar.DayStartingAt(due, zone)))
            ?? expenses.Select(a => a.Date).Where(date => date < start).Distinct()
                .Select(date => new RecurringPlace(date, LocalCalendar.DayOf(date, zone)));

        var places = earlier
            .Append(new RecurringPlace(start, recurring.StartDate))
            .Concat(fromStart)
            .OrderBy(p => p.Due)
            .ToList();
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
