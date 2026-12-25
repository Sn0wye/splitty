import Foundation

/// What a "this and following" write does to the rows and plans on this device before the
/// server applies it (ADR 0008). It follows the server's `RestartFrom`: each later expense
/// keeps its place, takes the edited one's values, and moves only when the date or the
/// frequency changed.
///
/// An estimate, like every row a queued write shows. The server also adds an expense that
/// becomes due under the new days, which appears here only once it has.
enum RecurringProjection {
    // MARK: - Making a write

    /// The rows the same recurring expense added after `expense`, by the date each is filed
    /// under: the same "after" the server uses.
    static func rows(after expense: Expense, in rows: [Expense]) -> [Expense] {
        guard let series = expense.recurringExpenseId, let date = expense.effectiveDate else { return [] }
        return rows.filter { row in
            row.recurringExpenseId == series
                && row.id != expense.id
                && (row.effectiveDate.map { $0 > date } ?? false)
        }
    }

    /// `base` as `request` leaves it, and each of the `later` expenses the same way.
    static func edit(
        _ request: ExpenseUpdateRequest,
        base: Expense,
        later: [Expense],
        members: [GroupMember],
        people: [User] = [],
        now: Date
    ) -> (row: Expense, later: [FollowingRow]) {
        var row = PendingRows.applying(request, to: base, members: members, people: people, now: now)
        guard case .following(let repeats, let timeZone, let end) = request.reach else { return (row, []) }
        guard repeats != .never else {
            return (unlinked(row), later.map { FollowingRow(base: $0, row: nil) })
        }

        let calendar = calendar(timeZone)
        let frequency = repeats ?? base.repeatFrequency
        row.repeatFrequency = frequency
        switch end {
        case .on(let day): row.endsOn = day
        case .never: row.endsOn = nil
        case nil: break
        }

        let restarts = restarts(request, base: base)
        if !moves(request, base: base) { row.date = day(of: base, in: calendar).map { ExpenseService.timestamp(from: $0) } ?? base.date }
        let today = RecurringDueDays.dayString(now, calendar: calendar)

        let following = later.map { old -> FollowingRow in
            var date = day(of: old, in: calendar)
            if restarts, let start = row.effectiveDate, let was = base.effectiveDate, let day = old.effectiveDate,
               let frequency, let oldFrequency = base.repeatFrequency {
                date = RecurringDueDays.dueDay(
                    start: start,
                    frequency: frequency,
                    n: place(of: day, after: was, frequency: oldFrequency),
                    calendar: calendar
                )
            }
            guard let date else { return FollowingRow(base: old, row: old) }
            let day = RecurringDueDays.dayString(date, calendar: calendar)
            // Nothing is added before it is due or after the end.
            if (restarts && day > today) || row.endsOn.map({ day > $0 }) == true {
                return FollowingRow(base: old, row: nil)
            }
            return FollowingRow(base: old, row: copying(row, onto: old, date: date))
        }
        return (row, following)
    }

    /// Whether the edited expense gets another date. Forms resend the one they were given.
    private static func moves(_ request: ExpenseUpdateRequest, base: Expense) -> Bool {
        request.date.map { FieldGroup.wholeSeconds($0) != FieldGroup.wholeSeconds(base.effectiveDate) } ?? false
    }

    /// Whether the recurring expense counts its days from the edited expense from now on.
    /// Otherwise it keeps its days: one from the 31st edited in September is due on 31 October.
    private static func restarts(_ request: ExpenseUpdateRequest, base: Expense) -> Bool {
        guard case .following(let repeats?, _, _) = request.reach, repeats != base.repeatFrequency else {
            return moves(request, base: base)
        }
        return true
    }

    /// The date of `row` in the zone of `calendar`, which an edit gives the whole recurring
    /// expense. What the server adds is dated midnight in the zone the expense had until then,
    /// and stays on that day (`LocalCalendar.DayStartingAt` in the API). A row with another
    /// time was entered or moved by hand and keeps its date.
    private static func day(of row: Expense, in calendar: Calendar) -> Date? {
        guard let date = row.effectiveDate, row.id > 0, calendar.startOfDay(for: date) != date else { return row.effectiveDate }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let parts = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard let hour = parts.hour, let minute = parts.minute, parts.second == 0, minute % 15 == 0 else { return date }
        let isBehind = hour * 60 + minute <= 10 * 60
        return calendar.date(from: DateComponents(year: parts.year, month: parts.month, day: parts.day))
            .flatMap { isBehind ? $0 : calendar.date(byAdding: .day, value: 1, to: $0) }
    }

    /// Which repeat after `start` the expense on `day` is. Rounded rather than counted, so
    /// one moved off its day on its own still takes its nearest place.
    private static func place(of day: Date, after start: Date, frequency: ExpenseRepeat) -> Int {
        let period: Double = switch frequency {
        case .never: .infinity
        case .weekly: 7
        case .fortnightly: 14
        case .monthly: 365.2425 / 12
        case .yearly: 365.2425
        }
        return max(1, Int((day.timeIntervalSince(start) / 86_400 / period).rounded()))
    }

    private static func copying(_ row: Expense, onto old: Expense, date: Date) -> Expense {
        let unmoved = FieldGroup.wholeSeconds(date) == FieldGroup.wholeSeconds(old.effectiveDate)
        return Expense(
            id: old.id, groupId: old.groupId, paidBy: row.paidBy, amount: row.amount,
            description: row.description, type: old.type, category: row.category, splitMode: row.splitMode,
            date: unmoved ? old.date : ExpenseService.timestamp(from: date),
            createdAt: old.createdAt, updatedAt: row.updatedAt, paidByUser: row.paidByUser,
            splits: row.splits.enumerated().map { index, split in
                ExpenseSplit(id: -(abs(old.id) * 100 + index + 1), expenseId: old.id, userId: split.userId,
                             amount: split.amount, percentage: split.percentage, user: split.user)
            },
            recurringExpenseId: old.recurringExpenseId, repeatFrequency: row.repeatFrequency,
            endsOn: row.endsOn, installment: old.installment, clientId: old.clientId, version: old.version
        )
    }

    /// `row` as a plain expense, which is what stopping its recurring expense leaves.
    static func unlinked(_ row: Expense) -> Expense {
        var row = row
        row.recurringExpenseId = nil
        row.repeatFrequency = nil
        row.endsOn = nil
        row.installment = nil
        return row
    }

    // MARK: - A recurring expense not sent yet

    /// `row` as the first expense of a recurring expense this device made, under the local id
    /// `id`. Repeats that come due before it is sent are the server's to add, so it stays the
    /// only one until then.
    static func starting(_ row: Expense, repeating repeats: RepeatStart, as id: Int) -> Expense {
        var row = row
        row.recurringExpenseId = id
        row.repeatFrequency = repeats.frequency
        row.endsOn = repeats.endsOn
        row.installment = nil
        if let start = row.effectiveDate,
           let later = remainingCount(of: row, now: start, calendar: calendar(repeats.timeZone)) {
            row.installment = ExpenseInstallment(number: 1, total: 1 + later)
        }
        return row
    }

    /// How a create repeats once a "this and following" edit is folded into it. Nil when the
    /// edit stops it.
    static func repeats(_ repeats: RepeatStart?, after reach: EditReach?) -> RepeatStart? {
        guard var repeats, case .following(let frequency, let timeZone, let end) = reach else { return repeats }
        guard frequency != .never else { return nil }
        repeats.frequency = frequency ?? repeats.frequency
        repeats.timeZone = timeZone
        switch end {
        case .on(let day): repeats.endsOn = day
        case .never: repeats.endsOn = nil
        case nil: break
        }
        return repeats
    }

    /// `request`, too old for the server to accept, starting `now` instead. One with an end
    /// keeps how many expenses it adds, which is what the member was shown.
    static func restarted(_ request: NewExpenseRequest, now: Date = Date()) -> NewExpenseRequest {
        guard var repeats = request.repeats else { return request }
        var restarted = request
        let calendar = calendar(repeats.timeZone)
        if let endsOn = repeats.endsOn, let start = request.date {
            let count = dueDays(from: start, frequency: repeats.frequency, after: start, calendar: calendar)
                .prefix { $0 <= endsOn }.count
            repeats.endsOn = RecurringDueDays.dueDay(start: now, frequency: repeats.frequency, n: count, calendar: calendar)
                .map { RecurringDueDays.dayString($0, calendar: calendar) }
        }
        restarted.date = now
        restarted.repeats = repeats
        return restarted
    }

    // MARK: - Showing a write

    /// `rows` as `write` leaves them.
    static func applying(_ write: PendingWrite, to rows: [Expense]) -> [Expense] {
        let changes = write.changes
        let changed = Set(changes.map(\.id))
        // The row this adds is the one the server stored for it, if its answer was lost and a
        // read has brought that already.
        let landed = write.addsRow ? write.id : nil
        let shown = rows.filter { !changed.contains($0.id) && (landed == nil || $0.clientId != landed) }
            + changes.compactMap(\.after)

        switch write.action {
        case .deleteFollowing(let base, _):
            return stopping(base, in: shown)
        case .editFollowing(let request, let base, let row, _):
            guard case .following(let repeats, let timeZone, _) = request.reach else { return shown }
            if repeats == .never { return stopping(base, in: shown) }
            return renumbered(shown, like: row, restarts: restarts(request, base: base), calendar: calendar(timeZone))
        default:
            return shown
        }
    }

    /// The recurring expense is gone after `base`: what it added before stays as plain
    /// expenses, and anything it added later that this device learned of since goes too.
    private static func stopping(_ base: Expense, in rows: [Expense]) -> [Expense] {
        guard let series = base.recurringExpenseId, let date = base.effectiveDate else { return rows }
        return rows.compactMap { row in
            guard row.recurringExpenseId == series else { return row }
            return (row.effectiveDate ?? .distantPast) > date ? nil : unlinked(row)
        }
    }

    /// Every expense of the recurring expense with the frequency, the end and the numbering
    /// `edited` leaves it: they are the recurring expense's, not each row's.
    private static func renumbered(
        _ rows: [Expense], like edited: Expense, restarts: Bool, calendar: Calendar
    ) -> [Expense] {
        guard let series = edited.recurringExpenseId else { return rows }
        let added = rows.filter { $0.recurringExpenseId == series }
        let ids = added
            .sorted { ($0.effectiveDate ?? .distantPast, $0.id) < ($1.effectiveDate ?? .distantPast, $1.id) }
            .map(\.id)
        let numbers = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0 + 1) })
        let remaining = remainingCount(
            of: edited, among: restarts ? [] : added.compactMap(\.effectiveDate), now: Date(), calendar: calendar
        )
        return rows.map { row in
            guard let number = numbers[row.id] else { return row }
            var row = row
            row.repeatFrequency = edited.repeatFrequency
            row.endsOn = edited.endsOn
            row.installment = remaining.map { ExpenseInstallment(number: number, total: ids.count + $0) }
            return row
        }
    }

    /// How many more expenses are due after today. Nil with no end. See `dueDays`.
    private static func remainingCount(
        of edited: Expense, among dates: [Date] = [], now: Date, calendar: Calendar
    ) -> Int? {
        guard let endsOn = edited.endsOn, edited.repeatFrequency != nil else { return nil }
        return dueDays(of: edited, among: dates, after: now, calendar: calendar).prefix { $0 <= endsOn }.count
    }

    /// The days after today `edited`'s recurring expense comes due, in order. `dates` are those
    /// of its other expenses, for the day of the month it started on: `edited` may be on one a
    /// shorter month cut short. Without any, it counts from `edited`.
    private static func dueDays(
        of edited: Expense, among dates: [Date] = [], after now: Date, calendar: Calendar
    ) -> AnySequence<String> {
        guard let start = edited.effectiveDate, let frequency = edited.repeatFrequency else { return AnySequence([]) }
        return dueDays(from: start, among: dates, frequency: frequency, after: now, calendar: calendar)
    }

    private static func dueDays(
        from start: Date, among dates: [Date] = [], frequency: ExpenseRepeat, after now: Date, calendar: Calendar
    ) -> AnySequence<String> {
        let today = RecurringDueDays.dayString(now, calendar: calendar)
        let (start, place) = uncut(start, among: dates, frequency: frequency, calendar: calendar)
        return AnySequence(
            (1...).lazy
                .map { RecurringDueDays.dueDay(start: start, frequency: frequency, n: place + $0, calendar: calendar) }
                .prefix { $0 != nil }
                .compactMap { $0 }
                .map { RecurringDueDays.dayString($0, calendar: calendar) }
                .drop { $0 <= today }
        )
    }

    /// `day`, or the one of `dates` latest in its month that `day` is where a shorter month cut
    /// it, with how many repeats after that `day` is.
    private static func uncut(
        _ day: Date, among dates: [Date], frequency: ExpenseRepeat, calendar: Calendar
    ) -> (start: Date, place: Int) {
        func dayOfMonth(_ date: Date) -> Int { calendar.component(.day, from: date) }
        guard frequency == .monthly || frequency == .yearly,
              let latest = dates.max(by: { dayOfMonth($0) < dayOfMonth($1) }), dayOfMonth(latest) > dayOfMonth(day)
        else { return (day, 0) }
        let from = calendar.dateComponents([.year, .month], from: latest)
        let to = calendar.dateComponents([.year, .month], from: day)
        let years = (to.year ?? 0) - (from.year ?? 0)
        let place = frequency == .yearly ? years : years * 12 + (to.month ?? 0) - (from.month ?? 0)
        let due = RecurringDueDays.dueDay(start: latest, frequency: frequency, n: place, calendar: calendar)
        return due == calendar.startOfDay(for: day) ? (latest, place) : (day, 0)
    }

    // MARK: - Plans

    /// The active recurring expenses `rows` describe, for a group whose plans were never
    /// read. Each takes the values of its newest expense.
    static func plans(in rows: [Expense], now: Date = Date()) -> [RecurringPlan] {
        let calendar = RecurringDueDays.calendar(in: .current)
        return Dictionary(grouping: rows.filter(\.isRecurring), by: \.recurringExpenseId).values
            .compactMap { rows -> RecurringPlan? in
                guard let newest = rows.max(by: {
                    ($0.effectiveDate ?? .distantPast, $0.id) < ($1.effectiveDate ?? .distantPast, $1.id)
                }), let id = newest.recurringExpenseId,
                    let next = dueDays(
                        of: newest, among: rows.compactMap(\.effectiveDate), after: now, calendar: calendar
                    ).first(where: { _ in true })
                else { return nil }
                if let endsOn = newest.endsOn, next > endsOn { return nil }
                return RecurringPlan(
                    id: id, description: newest.description, amount: newest.amount, category: newest.category,
                    paidBy: newest.paidBy, frequency: newest.repeatFrequency, nextDueOn: next, endsOn: newest.endsOn,
                    progress: .init(added: rows.count, total: newest.installment?.total)
                )
            }
            .sorted(by: isDueFirst)
    }

    private static func isDueFirst(_ lhs: RecurringPlan, _ rhs: RecurringPlan) -> Bool {
        (lhs.nextDueOn, lhs.id) < (rhs.nextDueOn, rhs.id)
    }

    /// `plans` as the queued `writes` leave them. A plan that is stopped, or whose end falls
    /// before its next day, is no longer active and drops out.
    static func applying(_ writes: [PendingWrite], to plans: [RecurringPlan], now: Date = Date()) -> [RecurringPlan] {
        writes.reduce(plans) { plans, write in
            switch write.action {
            case .createExpense(let request, let row) where request.repeats != nil:
                return (plans + Self.plans(in: [row], now: now)).sorted(by: isDueFirst)
            case .deleteFollowing(let base, _):
                return plans.filter { $0.id != base.recurringExpenseId }
            case .editFollowing(let request, let base, let row, let later):
                guard case .following(let repeats, let timeZone, _) = request.reach else { return plans }
                return plans.compactMap { plan in
                    guard plan.id == base.recurringExpenseId else { return plan }
                    guard repeats != .never else { return nil }
                    let calendar = calendar(timeZone)
                    let restarts = restarts(request, base: base)
                    // It keeps the days it had, and the plan knows the next of them.
                    let next = restarts
                        ? dueDays(of: row, after: now, calendar: calendar).first { _ in true } ?? plan.nextDueOn
                        : plan.nextDueOn
                    if let endsOn = row.endsOn, next > endsOn { return nil }
                    let dates = restarts ? [] : later.compactMap(\.base.effectiveDate)
                        + [RecurringDueDays.date(fromDay: plan.nextDueOn, calendar: calendar)].compactMap { $0 }
                    let remaining = remainingCount(of: row, among: dates, now: now, calendar: calendar)
                    let added = plan.progress.added - later.filter { $0.row == nil }.count
                    return RecurringPlan(
                        id: plan.id,
                        description: row.description,
                        amount: row.amount,
                        category: row.category,
                        paidBy: row.paidBy,
                        frequency: row.repeatFrequency,
                        nextDueOn: next,
                        endsOn: row.endsOn,
                        progress: .init(
                            added: added,
                            total: remaining.map { added + $0 }
                        )
                    )
                }
            default:
                return plans
            }
        }
    }

    private static func calendar(_ timeZone: String) -> Calendar {
        RecurringDueDays.calendar(in: TimeZone(identifier: timeZone) ?? .current)
    }
}
