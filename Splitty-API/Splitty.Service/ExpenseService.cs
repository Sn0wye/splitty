using Splitty.Domain.Entities;
using Splitty.DTO.Internal;
using Splitty.DTO.Response;
using Splitty.Repository;
using Splitty.Repository.Interfaces;
using Splitty.Service.Interfaces;

namespace Splitty.Service;

/// <summary>
/// Every write here changes money, so each one that succeeds requests its own recomputation
/// rather than leaving that to the caller. A route that saved an expense without it would
/// leave balances describing rows that no longer exist — invariant 1.
/// </summary>
public class ExpenseService(
    IExpenseRepository expenseRepository,
    IRecurringExpenseRepository recurringExpenseRepository,
    IRecurringExpenseService recurringExpenseService,
    IGroupLedger groupLedger,
    IGroupReadModel readModel,
    TimeProvider timeProvider
    ): IExpenseService
{
    public async Task<ExpenseResponse> CreateAsync(CreateExpenseDTO dto, int userId)
    {
        // A resent create answers with what its first send made, before anything that may
        // have changed since (a member leaving, the currency) can refuse it.
        if (await ClientWrites.ExistingAsync(readModel, dto.GroupId, dto.ClientId, ExpenseType.Expense) is { } existing)
        {
            return await readModel.GetExpenseAsync(dto.GroupId, existing, userId);
        }

        // Percentages are meaningless off a percentage expense, so they are dropped rather
        // than refused: a client that sends both a mode and leftover percentages is
        // describing an equal split, and the stored rows should say only that.
        var percentages = PercentagesFor(dto.SplitMode, dto.ExpenseSplits.Select(s => s.Percentage));

        EnsureNotPaymentCategory(dto.Category);
        TextLength.Ensure(dto.Description, TextLimits.ExpenseDescription, "Description");

        ExpenseSplitInvariants.Ensure(
            ExpenseType.Expense,
            dto.SplitMode,
            dto.Amount,
            dto.ExpenseSplits.Zip(percentages, (s, p) => new SplitShape(s.Amount, p)));

        var frequency = dto.Repeat is { } repeat ? RecurringExpenses.FrequencyOf(repeat) : null;

        if (dto.EndsOn is not null && frequency is null)
        {
            throw new ArgumentException("endsOn ends a repeat, so it needs a repeat other than never.");
        }

        var splits = dto.ExpenseSplits;

        await EnsureMemberAsync(dto.GroupId, userId);
        await EnsureMemberAsync(dto.GroupId, dto.PaidBy);
        await EnsureMembersAsync(dto.GroupId, splits.Select(s => s.UserId));
        await ClientWrites.EnsureCurrencyAsync(readModel, dto.GroupId, dto.Currency);

        var expense = new Expense
        {
            ClientId = dto.ClientId,
            Amount = dto.Amount,
            Description = dto.Description,
            GroupId = dto.GroupId,
            PaidBy = dto.PaidBy,
            Date = ExpenseDate.Normalize(dto.Date),
            Category = dto.Category ?? ExpenseCategory.General,
            SplitMode = dto.SplitMode,
            Splits = splits.Zip(percentages, (s, percentage) => new ExpenseSplit
            {
                Amount = s.Amount,
                UserId = s.UserId,
                Percentage = percentage,
            }).ToList()
        };

        // Saved with its first expense in one insert, so neither exists without the other.
        if (frequency is { } f)
        {
            expense.RecurringExpense = StartRecurring(expense, f, dto.TimeZone, dto.EndsOn);
        }

        var created = false;
        await groupLedger.WriteAsync(expense.GroupId, async () => created = await expenseRepository.CreateOnceAsync(expense));

        if (!created)
        {
            // A resend of the same create got there first; its row is the answer.
            var first = await ClientWrites.ExistingAsync(readModel, dto.GroupId, dto.ClientId, ExpenseType.Expense);
            return await readModel.GetExpenseAsync(dto.GroupId, first!.Value, userId);
        }

        // One sent late has repeats due already. If this fails, opening the group adds them.
        if (expense.RecurringExpense is not null)
        {
            await recurringExpenseService.CatchUpAsync(expense.GroupId);
        }

        return await readModel.GetExpenseAsync(expense.GroupId, expense.Id, userId);
    }

    /// <summary>
    /// Refuses settlements: they are deleted through their own route, which re-reads the
    /// cap and keeps one delete path per row type. See
    /// docs/adr/0001-settlements-have-their-own-routes.md.
    /// </summary>
    public async Task DeleteAsync(int groupId, int expenseId, int userId, ExpenseScope scope = ExpenseScope.This)
    {
        await EnsureMemberAsync(groupId, userId);

        var expense = await FindInGroupAsync(groupId, expenseId);

        if (expense.Type == ExpenseType.Payment)
        {
            throw new RequestRefusedException(
                "This is a settlement. Delete it through /group/{groupId}/settlements/{expenseId}.");
        }

        if (scope == ExpenseScope.Following)
        {
            await DeleteFollowingAsync(expense, RecurringExpenseIdOrThrow(expense));
        }
        else
        {
            // The recurring expense keeps going. Its AddedThrough is unchanged, so this
            // expense is never added again.
            await groupLedger.WriteAsync(groupId, () => expenseRepository.DeleteAsync(expense));
        }
    }

    /// <summary>
    /// Deletes <paramref name="expense"/>, every one after it, and the recurring expense. A
    /// write that lands between the read and the save makes the save fail whole, and a delete
    /// wins over any edit (docs/adr/0008-offline-writes.md), so it is done again on the rows as
    /// they are now. What follows stays what followed when this was asked: an expense moved
    /// meanwhile is still deleted, and one that was before <paramref name="expense"/> is not.
    /// One that catch-up adds meanwhile comes due after them all, so it is deleted too.
    /// </summary>
    private async Task DeleteFollowingAsync(Expense expense, int recurringExpenseId)
    {
        const int maxAttempts = 10;

        var expenseId = expense.Id;
        var from = DateOf(expense);
        Expense? current = expense;
        List<int> following = [];

        for (var attempt = 1; ; attempt++)
        {
            // First, so that an expense catch-up adds after this read makes the save fail.
            var recurring = await recurringExpenseRepository.GetForUpdateAsync(recurringExpenseId);
            var later = await expenseRepository.GetAddedAfterAsync(recurringExpenseId, from, following);

            // Moved past the others meanwhile, it would be listed twice.
            later.RemoveAll(e => e.Id == expenseId);
            following = later.Select(e => e.Id).ToList();

            try
            {
                await groupLedger.WriteAsync(expense.GroupId, () => expenseRepository.SaveFollowingAsync(
                    current is null ? later : later.Append(current), recurring));
                return;
            }
            // Each failure means another write got through, so this ends once they stop.
            catch (ConcurrentEditException) when (attempt < maxAttempts)
            {
                current = await expenseRepository.GetForUpdateAsync(expenseId);
            }
        }
    }
    
    public async Task<ExpenseResponse> UpdateAsync(UpdateExpenseDTO dto, int userId)
    {
        // The rows and the mode naming them are one fact. Accepting new splits without a
        // mode would leave the stored mode describing rows it has never seen.
        if (dto.ExpenseSplits is not null && dto.SplitMode is null)
        {
            throw new ArgumentException("An update that changes the splits must also send the split mode.");
        }

        if (dto.Repeat is not null && dto.Scope != ExpenseScope.Following)
        {
            throw new ArgumentException("repeat changes the expenses that follow, so it needs scope=following.");
        }

        if (dto.TimeZone is not null && dto.Scope != ExpenseScope.Following)
        {
            throw new ArgumentException("timeZone moves the expenses that follow, so it needs scope=following.");
        }

        if ((dto.EndsOn is not null || dto.EndsNever) && dto.Scope != ExpenseScope.Following)
        {
            throw new ArgumentException("endsOn and endsNever change the expenses that follow, so they need scope=following.");
        }

        if (dto.EndsOn is not null && dto.EndsNever)
        {
            throw new ArgumentException("Send endsOn or endsNever, not both.");
        }

        if (dto.Repeat == Repeat.Never && (dto.EndsOn is not null || dto.EndsNever))
        {
            throw new ArgumentException("repeat=never stops the expense, so it takes no end.");
        }

        // Resolved before anything is written, so an unknown zone refuses the whole edit.
        var zone = dto.TimeZone is null ? null : RecurringExpenses.ZoneOrThrow(dto.TimeZone);

        var expense = await expenseRepository.GetForUpdateAsync(dto.Id);

        if (expense is null)
        {
            throw new KeyNotFoundException("Expense not found");
        }

        // The expense must belong to the group the request was made against,
        // otherwise a member of group A could edit an expense of group B.
        if (dto.GroupId is not null && dto.GroupId != expense.GroupId)
        {
            throw new UnauthorizedAccessException("Expense does not belong to the group");
        }

        await EnsureMemberAsync(expense.GroupId, userId);

        // Same reason the delete route refuses them: a settlement's amount is capped and its
        // splits are rebuilt rather than accepted, neither of which this path does.
        if (expense.Type == ExpenseType.Payment)
        {
            throw new RequestRefusedException(
                "This is a settlement. Edit it through /group/{groupId}/settlements/{expenseId}.");
        }

        // Already applied: the client is resending an edit whose answer it never received.
        if (dto.OpId is { } opId && expense.LastOpId == opId)
        {
            return await readModel.GetExpenseAsync(expense.GroupId, expense.Id, userId);
        }

        if (dto.BaseVersion is { } baseVersion && baseVersion != expense.Version)
        {
            throw RefusalException.VersionConflict(
                await readModel.GetExpenseAsync(expense.GroupId, expense.Id, userId));
        }

        EnsureNotPaymentCategory(dto.Category);

        // The same words as CreateExpenseRequest, which refuses a blank one there.
        if (dto.Description is not null && string.IsNullOrWhiteSpace(dto.Description))
        {
            throw new ArgumentException("Description is required");
        }

        TextLength.Ensure(dto.Description, TextLimits.ExpenseDescription, "Description");
        await ClientWrites.EnsureCurrencyAsync(readModel, expense.GroupId, dto.Currency);

        // Read before the edit moves it: "following" means after where the expense was.
        var originalDate = DateOf(expense);
        var recurringExpenseId = dto.Scope == ExpenseScope.Following ? RecurringExpenseIdOrThrow(expense) : (int?)null;

        // Validate the resulting state, not just the supplied fields: an
        // amount-only update must not leave a nonmember payer or split behind.
        await EnsureMemberAsync(expense.GroupId, dto.PaidBy ?? expense.PaidBy);
        await EnsureMembersAsync(
            expense.GroupId,
            dto.ExpenseSplits is not null
                ? dto.ExpenseSplits.Select(s => s.UserId)
                : expense.Splits.Select(s => s.UserId));

        var resultingAmount = dto.Amount ?? expense.Amount;
        var resultingMode = dto.SplitMode ?? expense.SplitMode;

        // Validate the mode against the rows it will actually name, which for a mode-only
        // edit are the rows already stored. Leaving percentage mode nulls them here too,
        // so an expense never carries percentages its mode does not claim.
        var resultingAmounts = dto.ExpenseSplits is not null
            ? dto.ExpenseSplits.Select(s => s.Amount).ToList()
            : expense.Splits.Select(s => s.Amount).ToList();
        var resultingPercentages = PercentagesFor(
            resultingMode,
            dto.ExpenseSplits is not null
                ? dto.ExpenseSplits.Select(s => s.Percentage)
                : expense.Splits.Select(s => s.Percentage));

        ExpenseSplitInvariants.Ensure(
            expense.Type,
            resultingMode,
            resultingAmount,
            resultingAmounts.Zip(resultingPercentages, (amount, percentage) => new SplitShape(amount, percentage)));

        expense.Amount = resultingAmount;
        expense.SplitMode = resultingMode;
        expense.Category = dto.Category ?? expense.Category;
        expense.Description = dto.Description ?? expense.Description;
        expense.PaidBy = dto.PaidBy ?? expense.PaidBy;
        expense.Date = ExpenseDate.Normalize(dto.Date) ?? expense.Date;
        expense.UpdatedAt = DateTime.UtcNow;
        expense.Version++;
        expense.LastOpId = dto.OpId;

        // Sent splits replace the stored rows outright: the old rows are orphaned and deleted,
        // the new ones inserted. A row is never re-pointed, so an edit cannot reach another
        // expense's split however the request is shaped.
        if (dto.ExpenseSplits is not null)
        {
            expense.Splits = dto.ExpenseSplits.Zip(resultingPercentages, (s, percentage) => new ExpenseSplit
            {
                Amount = s.Amount,
                UserId = s.UserId,
                Percentage = percentage,
            }).ToList();
        }
        else
        {
            foreach (var (split, percentage) in expense.Splits.Zip(resultingPercentages))
            {
                split.Percentage = percentage;
            }
        }
        
        try
        {
            if (recurringExpenseId is { } id)
            {
                await UpdateFollowingAsync(expense, id, originalDate, dto.Repeat, zone, EndFor(dto));
            }
            else
            {
                await groupLedger.WriteAsync(expense.GroupId, () => expenseRepository.UpdateAsync(expense));
            }
        }
        catch (ConcurrentEditException)
        {
            // Another edit or delete, or a catch-up that added an expense this one never read,
            // saved between its read and its save. Nothing was written. An expense that is gone
            // makes this read a 404.
            throw RefusalException.VersionConflict(
                await readModel.GetExpenseAsync(expense.GroupId, expense.Id, userId));
        }

        // The new days may already be due. Only once the edit has committed, so the two never hold
        // recurring expenses a catch-up elsewhere waits for. If this fails, opening the group adds
        // them.
        if (recurringExpenseId is not null)
        {
            await recurringExpenseService.CatchUpAsync(expense.GroupId);
        }

        return await readModel.GetExpenseAsync(expense.GroupId, expense.Id, userId);
    }

    /// <summary>
    /// Applies an edit already made to <paramref name="expense"/> to every expense after it:
    /// the recurring expense restarts from this one and the later ones it added are rewritten
    /// onto the new days (see <see cref="RestartFrom"/>). <see cref="Repeat.Never"/> deletes
    /// the later ones and the recurring expense instead, leaving this one and the earlier ones
    /// plain. All in one transaction; the caller catches the group up afterwards.
    /// </summary>
    private async Task UpdateFollowingAsync(
        Expense expense,
        int recurringExpenseId,
        DateTime originalDate,
        Repeat? repeat,
        TimeZoneInfo? zone,
        RecurringEnd? end)
    {
        // First, so that an expense catch-up adds after this read makes the save fail.
        // One that is gone was deleted since the expense was read, which may still be there.
        var recurring = await recurringExpenseRepository.GetForUpdateAsync(recurringExpenseId)
            ?? throw new ConcurrentEditException();
        var added = await expenseRepository.GetAddedAsync(recurringExpenseId);

        var frequency = repeat is { } r ? RecurringExpenses.FrequencyOf(r) : recurring.Frequency;

        var removed = frequency is { } f
            ? RestartFrom(recurring, expense, originalDate, f, zone, end, added)
            : added.Where(e => e.Id != expense.Id && DateOf(e) > originalDate).ToList();

        await groupLedger.WriteAsync(expense.GroupId, () =>
            expenseRepository.SaveFollowingAsync(removed, stopped: frequency is null ? recurring : null));
    }

    /// <summary>
    /// Restarts <paramref name="recurring"/> from <paramref name="expense"/>'s values, day,
    /// <paramref name="frequency"/> and, when one is given, <paramref name="newZone"/>, and
    /// rewrites the later of the <paramref name="added"/> expenses onto the new days. Each keeps
    /// its place: the nth repeat after this expense stays the nth, so one deleted on its own
    /// stays a gap rather than being added again. A place whose new day is not due yet is
    /// dropped, since nothing is added before it is due. Returns the expenses to delete.
    ///
    /// Later means dated after this expense was. One moved there on its own, whose place is
    /// before this expense, takes the new values and keeps its date: no new day is its own.
    ///
    /// The start stays where it was when this expense is on a day a shorter month cut short and
    /// neither its date nor the frequency changed. 30 September is where the 31st fell, not a
    /// day the member chose, so October goes back to the 31st.
    ///
    /// An expense it added is stored as local midnight of its day in its zone. A new zone
    /// keeps this expense and the later ones on their days and moves them to that midnight,
    /// so a later edit made from the new zone reads the same days. Earlier expenses are not
    /// part of the edit and keep their dates. An edit made from one of those later takes the
    /// day it came due on, not the day its date is in the new zone.
    ///
    /// The end is an absolute day and stays put when the start moves; <paramref name="end"/>
    /// replaces it when given. A place after the end is dropped like one not due yet.
    /// </summary>
    private List<Expense> RestartFrom(
        RecurringExpense recurring,
        Expense expense,
        DateTime originalDate,
        RepeatFrequency frequency,
        TimeZoneInfo? newZone,
        RecurringEnd? end,
        List<Expense> added)
    {
        var oldZone = TimeZoneInfo.FindSystemTimeZoneById(recurring.TimeZone);
        var zone = newZone ?? oldZone;

        // Read under the old values, before the edit moved this expense.
        var places = RecurringPlaces.Of(
            recurring,
            added.Select(e => (e, e.Id == expense.Id ? originalDate : DateOf(e))));
        var following = places.Where(p => p.Due > originalDate && p.Expense?.Id != expense.Id).ToList();

        // The day it came due on, which the zone may since have changed under. One moved off it
        // on its own is on the day it was moved to.
        var ownPlace = places.Find(p => p.Expense?.Id == expense.Id);
        var originalDay = ownPlace is not null && ownPlace.Holds(originalDate, oldZone)
            ? ownPlace.Day
            : LocalCalendar.DayOf(originalDate, oldZone);

        // Clients resend the date they were given, so only a different instant is a pick, and
        // a pick is the day the member chose where they are: the zone they sent. An unchanged
        // date stays the day it was. Whole seconds, since a client may drop the fraction.
        var moved = WholeSeconds(DateOf(expense)) != WholeSeconds(originalDate);
        var startDay = moved ? LocalCalendar.DayOf(DateOf(expense), zone) : originalDay;
        var endsOn = end is { } e ? e.EndsOn : recurring.EndsOn;

        // Checked before the recurring expense is touched, so a refusal changes nothing.
        EnsureEndNotBeforeStart(startDay, endsOn);

        // This expense's own place counted from the start: 0 when it becomes the start.
        var fromStart = moved || frequency != recurring.Frequency
            ? 0
            : RecurringDueDays.ShortenedPlace(recurring.StartDate, frequency, originalDay);

        if (fromStart == 0)
        {
            recurring.StartDate = startDay;
            recurring.EarlierPlaces = places
                .Where(p => p.Expense?.Id != expense.Id)
                .Except(following)
                .Select(p => p.Due)
                .ToList();
        }

        RecurringExpenses.CopyFrom(recurring, expense);
        recurring.Frequency = frequency;
        recurring.EndsOn = endsOn;
        recurring.UpdatedAt = DateTime.UtcNow;

        // Also when an earlier edit gave the zone, and this expense was not part of that one.
        if (zone.Id != oldZone.Id || LocalCalendar.DayOf(DateOf(expense), zone) != startDay)
        {
            expense.Date = LocalCalendar.MidnightUtc(startDay, zone);
            recurring.TimeZone = zone.Id;
        }

        var today = LocalCalendar.DayOf(timeProvider.GetUtcNow(), zone);
        var kept = Enumerable.Range(1, following.Count)
            .Select(NewDay)
            .TakeWhile(day => day <= today && (endsOn is null || day <= endsOn))
            .Count();

        // Covers the gaps too, so catch-up adds only places that were never added.
        recurring.AddedThrough = NewDay(kept);

        var removed = new List<Expense>();

        foreach (var laterExpense in added.Where(e => e.Id != expense.Id && DateOf(e) > originalDate))
        {
            // 0 when it has no place after this expense.
            var place = following.FindIndex(p => p.Expense?.Id == laterExpense.Id) + 1;
            var date = place == 0
                ? DateOf(laterExpense)
                : LocalCalendar.MidnightUtc(NewDay(place), zone);

            // An end the edit set also ends the ones keeping their date.
            var dropped = place > kept
                || (place == 0 && end?.EndsOn is { } last && LocalCalendar.DayOf(date, zone) > last);

            if (dropped)
            {
                removed.Add(laterExpense);
                continue;
            }

            RecurringExpenses.CopyTo(laterExpense, recurring, date);
            laterExpense.UpdatedAt = DateTime.UtcNow;
            laterExpense.Version++;
        }

        return removed;

        // The nth due day after this expense, which is the 0th.
        DateOnly NewDay(int n) => RecurringDueDays.DueDay(recurring.StartDate, frequency, fromStart + n);
    }

    /// How many days after its start a repeating expense made offline may still be sent.
    private const int MaxDaysLate = 30;

    /// <summary>
    /// The recurring expense <paramref name="first"/> starts, unsaved. Its start day is the
    /// expense's date, or now, as a day in <paramref name="timeZone"/>, and may not be
    /// before today there: a mistyped date must not add months of expenses. One with a client
    /// id may have been made offline and sent late, so it gets <see cref="MaxDaysLate"/>
    /// (docs/adr/0008-offline-writes.md).
    /// </summary>
    private RecurringExpense StartRecurring(
        Expense first,
        RepeatFrequency frequency,
        string? timeZone,
        DateOnly? endsOn)
    {
        var zone = RecurringExpenses.ZoneOrThrow(timeZone);
        var now = timeProvider.GetUtcNow();
        var today = LocalCalendar.DayOf(now, zone);
        var start = first.Date is { } date ? LocalCalendar.DayOf(date, zone) : today;

        if (first.ClientId is null && start < today)
        {
            throw RefusalException.RepeatStartsTooEarly("A repeating expense cannot start before today.");
        }

        if (start < today.AddDays(-MaxDaysLate))
        {
            throw RefusalException.RepeatStartsTooEarly(
                $"A repeating expense cannot start more than {MaxDaysLate} days before today.");
        }

        EnsureEndNotBeforeStart(start, endsOn);

        var recurring = new RecurringExpense
        {
            GroupId = first.GroupId,
            Description = first.Description,
            Frequency = frequency,
            StartDate = start,
            AddedThrough = start,
            EarlierPlaces = [],
            EndsOn = endsOn,
            TimeZone = zone.Id
        };
        RecurringExpenses.CopyFrom(recurring, first);

        return recurring;
    }

    /// <summary>
    /// The end a "this and following" edit asks for: a new day, none at all, or null when
    /// the edit leaves the end as it is.
    /// </summary>
    private sealed record RecurringEnd(DateOnly? EndsOn);

    private static RecurringEnd? EndFor(UpdateExpenseDTO dto) =>
        dto.EndsNever ? new RecurringEnd(null)
        : dto.EndsOn is { } endsOn ? new RecurringEnd(endsOn)
        : null;

    /// An end before the start would leave a recurring expense with no installment.
    private static void EnsureEndNotBeforeStart(DateOnly start, DateOnly? endsOn)
    {
        if (endsOn < start)
        {
            throw new ArgumentException("A repeating expense cannot end before it starts.");
        }
    }

    private static int RecurringExpenseIdOrThrow(Expense expense) =>
        expense.RecurringExpenseId
            ?? throw new ArgumentException("This expense does not repeat, so no expenses follow it.");

    private static DateTime WholeSeconds(DateTime instant) =>
        instant.AddTicks(-(instant.Ticks % TimeSpan.TicksPerSecond));

    /// The date an expense reads as, the same fallback the expense list sorts by.
    private static DateTime DateOf(Expense expense) => expense.Date ?? expense.CreatedAt;

    /// <summary>
    /// Payment is the category a settlement carries, and settlements are written through
    /// their own routes — a client filing an expense as one is confused about what it is
    /// writing, the same way a client editing a settlement through the expense route is.
    /// </summary>
    private static void EnsureNotPaymentCategory(ExpenseCategory? category)
    {
        if (category is ExpenseCategory.Payment)
        {
            throw new ArgumentException(
                "Payment is the category of a settlement. Record one through /group/{groupId}/settle.");
        }
    }

    /// <summary>
    /// The percentage each split row should store under <paramref name="mode"/>: what was
    /// supplied when the mode is <see cref="SplitMode.Percentage"/>, and <c>null</c>
    /// otherwise. Nulling rather than rejecting is what lets a client switch an expense
    /// back to an equal split without first stripping the fields it no longer means.
    /// </summary>
    private static List<decimal?> PercentagesFor(SplitMode? mode, IEnumerable<decimal?> supplied) =>
        mode is SplitMode.Percentage
            ? supplied.ToList()
            : supplied.Select(_ => (decimal?)null).ToList();

    /// The expense must belong to the group the request was made against, otherwise a
    /// member of group A could read or delete an expense of group B.
    private async Task<Expense> FindInGroupAsync(int groupId, int expenseId)
    {
        var expense = await expenseRepository.GetForUpdateAsync(expenseId);

        if (expense is null || expense.GroupId != groupId)
        {
            throw new KeyNotFoundException("Expense not found");
        }

        return expense;
    }

    private async Task EnsureMemberAsync(int groupId, int userId)
    {
        if (!await readModel.IsMemberAsync(groupId, userId))
        {
            throw new UnauthorizedAccessException("User is not a member of the group");
        }
    }

    private async Task EnsureMembersAsync(int groupId, IEnumerable<int> userIds)
    {
        foreach (var userId in userIds.Distinct())
        {
            await EnsureMemberAsync(groupId, userId);
        }
    }
}
