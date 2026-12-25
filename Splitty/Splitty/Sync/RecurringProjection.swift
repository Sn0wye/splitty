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

        let moved = FieldGroup.wholeSeconds(row.effectiveDate) != FieldGroup.wholeSeconds(base.effectiveDate)
        let restarts = moved || frequency != base.repeatFrequency
        let today = RecurringDueDays.dayString(now, calendar: calendar)

        let following = later.map { old -> FollowingRow in
            var date = old.effectiveDate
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
            return renumbered(shown, like: row, calendar: calendar(timeZone))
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
    private static func renumbered(_ rows: [Expense], like edited: Expense, calendar: Calendar) -> [Expense] {
        guard let series = edited.recurringExpenseId else { return rows }
        let ids = rows.filter { $0.recurringExpenseId == series }
            .sorted { ($0.effectiveDate ?? .distantPast, $0.id) < ($1.effectiveDate ?? .distantPast, $1.id) }
            .map(\.id)
        let numbers = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0 + 1) })
        let remaining = remainingCount(of: edited, now: Date(), calendar: calendar)
        return rows.map { row in
            guard let number = numbers[row.id] else { return row }
            var row = row
            row.repeatFrequency = edited.repeatFrequency
            row.endsOn = edited.endsOn
            row.installment = remaining.map { ExpenseInstallment(number: number, total: ids.count + $0) }
            return row
        }
    }

    /// How many more expenses are due after today, counted from `edited`. Nil with no end.
    private static func remainingCount(of edited: Expense, now: Date, calendar: Calendar) -> Int? {
        guard let endsOn = edited.endsOn, edited.repeatFrequency != nil else { return nil }
        return dueDays(of: edited, after: now, calendar: calendar).prefix { $0 <= endsOn }.count
    }

    /// The days after today `edited`'s recurring expense comes due, in order.
    private static func dueDays(of edited: Expense, after now: Date, calendar: Calendar) -> AnySequence<String> {
        guard let start = edited.effectiveDate, let frequency = edited.repeatFrequency else { return AnySequence([]) }
        return dueDays(from: start, frequency: frequency, after: now, calendar: calendar)
    }

    private static func dueDays(
        from start: Date, frequency: ExpenseRepeat, after now: Date, calendar: Calendar
    ) -> AnySequence<String> {
        let today = RecurringDueDays.dayString(now, calendar: calendar)
        return AnySequence(
            (1...).lazy
                .map { RecurringDueDays.dueDay(start: start, frequency: frequency, n: $0, calendar: calendar) }
                .prefix { $0 != nil }
                .compactMap { $0 }
                .map { RecurringDueDays.dayString($0, calendar: calendar) }
                .drop { $0 <= today }
        )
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
                    let next = dueDays(of: newest, after: now, calendar: calendar).first(where: { _ in true })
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
                    let next = dueDays(of: row, after: now, calendar: calendar).first { _ in true } ?? plan.nextDueOn
                    if let endsOn = row.endsOn, next > endsOn { return nil }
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
                            total: remainingCount(of: row, now: now, calendar: calendar).map { added + $0 }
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
