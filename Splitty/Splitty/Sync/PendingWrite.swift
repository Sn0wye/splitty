import Foundation

/// A settlement recorded on this device, as it will be sent.
struct SettleDraft: Codable, Equatable {
    let payeeId: Int
    let amountCents: Int
    let date: Date
    var currency: Currency? = nil
    /// Nil only in a draft saved before either side could record a payment, which always
    /// meant the current user paid (ADR 0010).
    var payerId: Int? = nil
}

/// An edit of a payment. Only its amount and date may change, never the two sides. Every
/// nil field is left unchanged.
struct SettlementUpdateRequest: Codable, Equatable {
    var groupId: Int
    let expenseId: Int
    var amountCents: Int? = nil
    var date: Date? = nil
    /// The version the edit was made against; a newer row refuses it (ADR 0008).
    var baseVersion: Int? = nil
    /// Makes a resend of an edit that already succeeded answer with the row.
    var opId: UUID? = nil
    var currency: Currency? = nil
}

/// A later expense of the same recurring expense, before and after a "this and following"
/// edit. `row` is nil when the edit removes it.
struct FollowingRow: Codable, Equatable {
    var base: Expense
    var row: Expense?
}

/// A group's name, description or currency. In a write, a nil field is left unchanged; in
/// the values a write was made on, only the description can be missing.
struct GroupEdit: Codable, Equatable {
    var name: String? = nil
    var description: String? = nil
    var currency: Currency? = nil

    var isEmpty: Bool { self == GroupEdit() }

    /// This edit with whatever `base` already says left out.
    func changes(against base: GroupEdit) -> GroupEdit {
        GroupEdit(
            name: name == base.name ? nil : name,
            description: (description ?? "") == (base.description ?? "") ? nil : description,
            currency: currency == base.currency ? nil : currency
        )
    }

    /// This edit with everything `later` changes on top.
    func adding(_ later: GroupEdit) -> GroupEdit {
        GroupEdit(name: later.name ?? name, description: later.description ?? description,
                  currency: later.currency ?? currency)
    }
}

/// The member's own name and photo. A nil field is left unchanged.
struct ProfileEdit: Codable, Equatable {
    enum Photo: Codable, Equatable {
        /// The prepared image's file name in the user's photo folder (`LocalStore.photoURL`).
        case set(file: String)
        case remove
    }

    var name: String? = nil
    var photo: Photo? = nil

    var photoFile: String? {
        if case .set(let file) = photo { return file }
        return nil
    }
}

/// A write made on this device that the server has not confirmed yet (ADR 0008).
///
/// `id` is also what makes a resend safe: it is the `clientId` of a create or a settlement
/// and the `opId` of an edit, so a write sent twice because its answer was lost lands once.
///
/// The queue outlives an app update. Add an `Action` case rather than changing one, and make
/// new properties optional: `LocalStore` drops a write it cannot decode.
struct PendingWrite: Codable, Identifiable, Equatable {
    let id: UUID
    /// Nil for a change to the member's own profile, which belongs to no group. Negative while
    /// the group's own create is still in the queue.
    var groupId: Int?
    var action: Action
    /// Set when the server refused the write in a way only the member can resolve. A write
    /// with a problem is not sent again until it is resolved.
    var problem: Problem? = nil
    var attempts: Int = 0
    var createdAt: Date = Date()
    /// Set before a send and cleared when the send is known not to have been applied. Nil
    /// when it was never sent, or was saved by a version that did not keep this.
    var mayHaveLanded: Bool? = nil

    enum Action: Codable, Equatable {
        /// `row` is what the timeline shows until the server answers, under a negative id.
        case createExpense(NewExpenseRequest, row: Expense)
        /// `base` is the row the edit was made against; `row` is what the timeline shows.
        /// `request` carries only the field groups that changed (see `FieldGroup`).
        case editExpense(ExpenseUpdateRequest, base: Expense, row: Expense)
        case deleteExpense(base: Expense)
        /// `row` is the payment the timeline shows, under a negative id.
        case settle(SettleDraft, row: Expense)
        case deleteSettlement(base: Expense)
        case editSettlement(SettlementUpdateRequest, base: Expense, row: Expense)
        /// A "this and following" edit. `later` is what it does to the expenses after
        /// `base` that this device knows of; the server works out its own list.
        case editFollowing(ExpenseUpdateRequest, base: Expense, row: Expense, later: [FollowingRow])
        /// A "this and following" delete, which also stops the recurring expense.
        case deleteFollowing(base: Expense, later: [Expense])
        /// `base` is the group's name, description and currency as the member saw them.
        case editGroup(GroupEdit, base: GroupEdit)
        /// The signed-in member leaves the group. `name` is the group's, for the notices.
        case leaveGroup(name: String)
        case removeMember(GroupMember)
        case editProfile(ProfileEdit)
        /// A new group. `group` is what this device shows until the server answers, under a
        /// negative id; its name, description and currency are what is sent.
        case createGroup(Group)
    }

    enum Problem: Codable, Equatable {
        /// Another member edited the same fields. `theirs` is the row as it is now.
        case conflict(theirs: Expense)
        /// Another member deleted the row. A delete wins, so the edit can only become a new row.
        case deletedElsewhere
        /// The settlement is above what may be paid now.
        case overCap(capCents: Int)
        /// The group was relabelled to another currency (ADR 0007).
        case currencyChanged
        /// Refused for a reason the member cannot fix here, in the server's words.
        case refused(message: String)
        /// The member leaving or being removed has a balance in the group.
        case outstandingBalance
        /// A repeating expense that starts too long ago for the server to add its repeats.
        case repeatStartsTooEarly
    }

    /// One row a write changes: as it was, nil when the write adds it, and as the timeline
    /// shows it, nil when the write removes it.
    struct RowChange {
        let before: Expense?
        let after: Expense?
        var id: Int { (before ?? after)?.id ?? 0 }
    }

    var changes: [RowChange] {
        switch action {
        case .createExpense(_, let row), .settle(_, let row):
            [RowChange(before: nil, after: row)]
        case .editExpense(_, let base, let row), .editSettlement(_, let base, let row):
            [RowChange(before: base, after: row)]
        case .deleteExpense(let base), .deleteSettlement(let base):
            [RowChange(before: base, after: nil)]
        case .editFollowing(_, let base, let row, let later):
            [RowChange(before: base, after: row)] + later.map { RowChange(before: $0.base, after: $0.row) }
        case .deleteFollowing(let base, let later):
            ([base] + later).map { RowChange(before: $0, after: nil) }
        case .createGroup, .editGroup, .leaveGroup, .removeMember, .editProfile:
            []
        }
    }

    /// The row the write was made on: what the timeline shows for it, or the one it removes.
    /// Nil for a write that is not about an expense or a payment.
    var row: Expense? {
        switch action {
        case .createExpense(_, let row), .editExpense(_, _, let row), .settle(_, let row),
             .editSettlement(_, _, let row), .editFollowing(_, _, let row, _): row
        case .deleteExpense(let base), .deleteSettlement(let base), .deleteFollowing(let base, _): base
        case .createGroup, .editGroup, .leaveGroup, .removeMember, .editProfile: nil
        }
    }

    func touches(_ expenseId: Int) -> Bool { changes.contains { $0.id == expenseId } }

    /// Whether the server stores a new row for this, under this write's id as its `clientId`.
    var addsRow: Bool {
        switch action {
        case .createExpense, .settle: true
        default: false
        }
    }

    var isDelete: Bool {
        switch action {
        case .deleteExpense, .deleteSettlement, .deleteFollowing: true
        default: false
        }
    }

    /// Leaving a group, or removing someone from it.
    var isMembership: Bool {
        switch action {
        case .leaveGroup, .removeMember: true
        default: false
        }
    }

    var isLeave: Bool { if case .leaveGroup = action { true } else { false } }

    /// The group this write creates, as this device shows it. Nil for any other write.
    var newGroup: Group? { if case .createGroup(let group) = action { group } else { nil } }

    var profileEdit: ProfileEdit? { if case .editProfile(let edit) = action { edit } else { nil } }

    /// Whether this changes the group's currency.
    var relabels: Bool { if case .editGroup(let edit, _) = action { edit.currency != nil } else { false } }

    /// The group currency the amounts were written in, which the server checks. Nil when the
    /// write has no amounts, or does not say.
    var currency: Currency? {
        get {
            switch action {
            case .createExpense(let request, _): request.currency
            case .editExpense(let request, _, _), .editFollowing(let request, _, _, _): request.currency
            case .settle(let draft, _): draft.currency
            case .editSettlement(let request, _, _): request.currency
            default: nil
            }
        }
        set {
            switch action {
            case .createExpense(var request, let row):
                request.currency = newValue
                action = .createExpense(request, row: row)
            case .editExpense(var request, let base, let row):
                request.currency = newValue
                action = .editExpense(request, base: base, row: row)
            case .editFollowing(var request, let base, let row, let later):
                request.currency = newValue
                action = .editFollowing(request, base: base, row: row, later: later)
            case .settle(var draft, let row):
                draft.currency = newValue
                action = .settle(draft, row: row)
            case .editSettlement(var request, let base, let row):
                request.currency = newValue
                action = .editSettlement(request, base: base, row: row)
            default:
                break
            }
        }
    }

    /// Whether the server may already hold this write without this device knowing. Such a
    /// write must go out again as it was: the server answers a resend with what it stored,
    /// so anything folded into it since would be lost.
    var mayBeApplied: Bool { mayHaveLanded ?? (attempts > 0) }

    /// How this write moves each member's net once the server applies it. The server's figures
    /// already count the newer row a conflict met, so the move starts there.
    var nets: [Int: Int] {
        let newer: Expense? = if case .conflict(let theirs) = problem { theirs } else { nil }
        return changes.reduce(into: [:]) { nets, change in
            if let after = change.after { nets = LedgerMath.adding(nets, LedgerMath.nets(of: after)) }
            if let before = change.id == newer?.id ? newer : change.before {
                nets = LedgerMath.adding(nets, LedgerMath.nets(of: before).mapValues { -$0 })
            }
        }
    }
}

// MARK: - Rows as a confirmed write leaves them

extension PendingWrite {
    /// `rows`, as the server listed them, once it has applied this write and answered with
    /// `stored`.
    func confirmed(in rows: [Expense], stored: Expense?) -> [Expense] {
        // A "this and following" edit raises the version of each later row too, and the next edit
        // of one made here has to say so.
        let write = countingOwnEdit(of: Set(changes.map(\.id)))
        var rows = RecurringProjection.applying(write, to: rows).filter { $0.id > 0 }
        if let stored {
            rows.removeAll { $0.id == stored.id }
            rows.append(stored)
        }
        return rows
    }
}

// MARK: - Groups and the profile as a write leaves them

extension PendingWrite {
    /// `group` as this write leaves it. Leaving is not shown here: the group is hidden whole
    /// (`Outbox.isLeaving`).
    func applied(to group: Group) -> Group {
        guard group.id == groupId else { return group }
        var group = group
        switch action {
        case .editGroup(let edit, _): group.apply(edit)
        case .removeMember(let member): group.members.removeAll { $0.userId == member.userId }
        default: break
        }
        return group
    }
}

extension Group {
    mutating func apply(_ edit: GroupEdit) {
        name = edit.name ?? name
        description = edit.description ?? description
        currency = edit.currency ?? currency
    }
}

// MARK: - Field groups

/// The parts of an expense an edit changes as a whole. Money is one group because the
/// splits must sum to the total: merging one member's amount with another's splits could
/// produce an expense nobody wrote and the server would refuse.
enum FieldGroup: Hashable {
    case money, description, category, date

    /// The groups that differ between two versions of the same row.
    static func changes(from base: Expense, to other: Expense) -> Set<FieldGroup> {
        var changed: Set<FieldGroup> = []
        if Money.cents(from: base.amount) != Money.cents(from: other.amount)
            || base.paidBy != other.paidBy
            || base.splitMode != other.splitMode
            || splitKey(base.splits) != splitKey(other.splits) {
            changed.insert(.money)
        }
        if base.description != other.description { changed.insert(.description) }
        if base.category != other.category { changed.insert(.category) }
        if wholeSeconds(base.effectiveDate) != wholeSeconds(other.effectiveDate) { changed.insert(.date) }
        return changed
    }

    /// The groups an edit request sends.
    static func sent(by request: ExpenseUpdateRequest) -> Set<FieldGroup> {
        var sent: Set<FieldGroup> = []
        if request.amountCents != nil || request.paidBy != nil || request.splitMode != nil || request.splits != nil {
            sent.insert(.money)
        }
        if request.description != nil { sent.insert(.description) }
        if request.category != nil { sent.insert(.category) }
        if request.date != nil { sent.insert(.date) }
        return sent
    }

    private static func splitKey(_ splits: [ExpenseSplit]) -> [String] {
        splits.map { "\($0.userId):\(Money.cents(from: $0.amount)):\($0.percentage.map { "\($0)" } ?? "-")" }.sorted()
    }

    static func wholeSeconds(_ date: Date?) -> Int? {
        date.map { Int($0.timeIntervalSince1970.rounded(.down)) }
    }
}

extension ExpenseUpdateRequest {
    /// This edit with every field group equal to `base` left out, so it changes only what
    /// the member changed. The form sends every field; the server treats an omitted field
    /// as unchanged, so the difference is what keeps an edit from undoing another member's.
    func changes(against base: Expense) -> ExpenseUpdateRequest {
        var patch = ExpenseUpdateRequest(groupId: groupId, expenseId: expenseId, reach: reach)
        let edited = PendingRows.applying(self, to: base, members: [])
        let changed = FieldGroup.changes(from: base, to: edited)
        if changed.contains(.money) {
            patch.amountCents = amountCents
            patch.paidBy = paidBy
            patch.splitMode = splitMode
            patch.splits = splits
        }
        if changed.contains(.description) { patch.description = description }
        if changed.contains(.category) { patch.category = category }
        if changed.contains(.date) { patch.date = date }
        patch.currency = currency
        return patch
    }

    /// Whether the edit changes anything at all.
    var isEmpty: Bool { FieldGroup.sent(by: self).isEmpty }

    /// This edit with every field taken from `row`, so the row ends up as the member saw it
    /// whatever anyone else changed.
    func sendingAll(of row: Expense) -> ExpenseUpdateRequest {
        var request = self
        request.description = row.description
        request.amountCents = Money.cents(from: row.amount)
        request.paidBy = row.paidBy
        request.date = row.effectiveDate
        request.category = row.category
        request.splitMode = row.splitMode ?? .custom
        request.splits = ExpenseSplitRequest.all(of: row)
        return request
    }

    func addressed(to expenseId: Int) -> ExpenseUpdateRequest {
        ExpenseUpdateRequest(
            groupId: groupId, expenseId: expenseId, description: description, amountCents: amountCents,
            paidBy: paidBy, date: date, category: category, splitMode: splitMode, splits: splits,
            reach: reach, baseVersion: baseVersion, opId: opId, currency: currency
        )
    }
}

extension ExpenseSplitRequest {
    /// The splits `row` already has, as a request sends them.
    static func all(of row: Expense) -> [ExpenseSplitRequest] {
        row.splits.map {
            ExpenseSplitRequest(
                userId: $0.userId,
                amountCents: Money.cents(from: $0.amount),
                percentage: $0.percentage.map { Decimal($0) }
            )
        }
    }
}

extension SettlementUpdateRequest {
    /// The field groups this edit sends.
    var sent: Set<FieldGroup> {
        var sent: Set<FieldGroup> = []
        if amountCents != nil { sent.insert(.money) }
        if date != nil { sent.insert(.date) }
        return sent
    }

    func addressed(to expenseId: Int) -> SettlementUpdateRequest {
        SettlementUpdateRequest(groupId: groupId, expenseId: expenseId, amountCents: amountCents, date: date,
                                baseVersion: baseVersion, opId: opId, currency: currency)
    }
}

// MARK: - Merging

enum EditMerge {
    /// Resolves an edit that met a newer row. When the other edit changed different field
    /// groups, the result is this edit rebased onto `theirs`, ready to resend; when both
    /// changed the same group, nil, and the member chooses.
    static func rebase(
        _ request: ExpenseUpdateRequest,
        base: Expense,
        theirs: Expense
    ) -> ExpenseUpdateRequest? {
        let mine = FieldGroup.sent(by: request)
        let their = FieldGroup.changes(from: base, to: theirs)
        guard mine.isDisjoint(with: their) else { return nil }
        return overwriting(request, theirs: theirs)
    }

    /// The same for an edit of a payment.
    static func rebase(
        _ request: SettlementUpdateRequest,
        base: Expense,
        theirs: Expense
    ) -> SettlementUpdateRequest? {
        guard request.sent.isDisjoint(with: FieldGroup.changes(from: base, to: theirs)) else { return nil }
        var rebased = request
        rebased.baseVersion = theirs.version
        return rebased
    }

    /// This edit resent against `theirs`, keeping this member's version of every group it sends.
    static func overwriting(_ request: ExpenseUpdateRequest, theirs: Expense) -> ExpenseUpdateRequest {
        var rebased = request
        rebased.baseVersion = theirs.version
        return rebased
    }
}

// MARK: - Redoing a write on other rows

extension PendingWrite {
    /// This write redone on `rows`, which replace the rows it was made on: what the member
    /// changed stays, everything else comes from `rows`.
    func rebuilt(on rows: [Int: Expense]) -> PendingWrite {
        var rebuilt = self
        switch action {
        case .createExpense, .settle:
            break
        case .editExpense(var request, let base, let row):
            guard let base = rows[base.id] else { break }
            request.baseVersion = base.version
            rebuilt.action = .editExpense(
                request,
                base: base,
                row: PendingRows.applying(request, to: base, members: [], people: row.people)
            )
        case .editSettlement(var request, let base, _):
            guard let base = rows[base.id] else { break }
            request.baseVersion = base.version
            rebuilt.action = .editSettlement(request, base: base, row: PendingRows.applying(request, to: base))
        case .deleteExpense(let base):
            rebuilt.action = .deleteExpense(base: rows[base.id] ?? base)
        case .deleteSettlement(let base):
            rebuilt.action = .deleteSettlement(base: rows[base.id] ?? base)
        case .editFollowing(var request, let oldBase, let row, let later):
            let base = rows[oldBase.id] ?? oldBase
            request.baseVersion = base.version
            let edited = RecurringProjection.edit(
                request,
                base: base,
                later: later.map { rows[$0.base.id] ?? $0.base },
                members: [],
                people: row.people,
                now: createdAt
            )
            rebuilt.action = .editFollowing(request, base: base, row: edited.row, later: edited.later)
        case .deleteFollowing(let base, let later):
            rebuilt.action = .deleteFollowing(base: rows[base.id] ?? base, later: later.map { rows[$0.id] ?? $0 })
        case .createGroup, .editGroup, .leaveGroup, .removeMember, .editProfile:
            break
        }
        return rebuilt
    }

    /// This write, made on a row that existed only on this device, for the row the server
    /// stored for it. `stored` carries what the writes ahead of this one do to it.
    func retargeted(from localId: Int, to stored: Expense) -> PendingWrite {
        guard row?.id == localId else { return self }
        var retargeted = self
        switch action {
        case .editExpense(let request, _, let row):
            retargeted.action = .editExpense(request.addressed(to: stored.id), base: stored, row: row)
        case .editFollowing(let request, _, let row, let later):
            retargeted.action = .editFollowing(request.addressed(to: stored.id), base: stored, row: row, later: later)
        case .deleteFollowing(_, let later):
            retargeted.action = .deleteFollowing(base: stored, later: later)
        case .editSettlement(let request, _, let row):
            retargeted.action = .editSettlement(request.addressed(to: stored.id), base: stored, row: row)
        case .deleteExpense:
            retargeted.action = .deleteExpense(base: stored)
        case .deleteSettlement:
            retargeted.action = .deleteSettlement(base: stored)
        default:
            return self
        }
        return retargeted.rebuilt(on: [stored.id: stored])
    }

    /// Counts this device's own write in the versions this one was made against. Every edit
    /// raises a row's version by one, and a "this and following" edit does so on each later
    /// row, so without this the next queued edit would conflict with the member's own.
    func countingOwnEdit(of ids: Set<Int>) -> PendingWrite {
        func raised(_ row: Expense) -> Expense {
            guard ids.contains(row.id), let version = row.version else { return row }
            var row = row
            row.version = version + 1
            return row
        }
        var counted = self
        switch action {
        case .createExpense, .settle:
            break
        case .editExpense(var request, let base, let row):
            request.baseVersion = raised(base).version
            counted.action = .editExpense(request, base: raised(base), row: raised(row))
        case .editSettlement(var request, let base, let row):
            request.baseVersion = raised(base).version
            counted.action = .editSettlement(request, base: raised(base), row: raised(row))
        case .deleteExpense(let base):
            counted.action = .deleteExpense(base: raised(base))
        case .deleteSettlement(let base):
            counted.action = .deleteSettlement(base: raised(base))
        case .editFollowing(var request, let base, let row, let later):
            request.baseVersion = raised(base).version
            counted.action = .editFollowing(request, base: raised(base), row: raised(row), later: later.map {
                FollowingRow(base: raised($0.base), row: $0.row.map(raised))
            })
        case .deleteFollowing(let base, let later):
            counted.action = .deleteFollowing(base: raised(base), later: later.map(raised))
        case .createGroup, .editGroup, .leaveGroup, .removeMember, .editProfile:
            break
        }
        return counted
    }

    /// This write, made in a group that existed only on this device, for the group the server
    /// stored as `groupId`: every group id it carries, its rows' included.
    func moved(toGroup groupId: Int) -> PendingWrite {
        func here(_ row: Expense) -> Expense {
            var row = row
            row.groupId = groupId
            return row
        }
        var moved = self
        moved.groupId = groupId
        switch action {
        case .createExpense(var request, let row):
            request.groupId = groupId
            moved.action = .createExpense(request, row: here(row))
        case .editExpense(var request, let base, let row):
            request.groupId = groupId
            moved.action = .editExpense(request, base: here(base), row: here(row))
        case .editFollowing(var request, let base, let row, let later):
            request.groupId = groupId
            moved.action = .editFollowing(request, base: here(base), row: here(row), later: later.map {
                FollowingRow(base: here($0.base), row: $0.row.map(here))
            })
        case .editSettlement(var request, let base, let row):
            request.groupId = groupId
            moved.action = .editSettlement(request, base: here(base), row: here(row))
        case .settle(let draft, let row):
            moved.action = .settle(draft, row: here(row))
        case .deleteExpense(let base):
            moved.action = .deleteExpense(base: here(base))
        case .deleteSettlement(let base):
            moved.action = .deleteSettlement(base: here(base))
        case .deleteFollowing(let base, let later):
            moved.action = .deleteFollowing(base: here(base), later: later.map(here))
        case .createGroup, .editGroup, .leaveGroup, .removeMember, .editProfile:
            break
        }
        return moved
    }
}

private extension Expense {
    /// Everyone this row names.
    var people: [User] { [paidByUser] + splits.map(\.user) }
}

// MARK: - Rows shown before the server answers

/// Builds the rows the timeline shows for a write the server has not confirmed. They are
/// display only: the server owns split identity, so the ids here are never sent.
enum PendingRows {
    static func user(for userId: Int, members: [GroupMember], fallback: User?, timestamp: String) -> User {
        if let member = members.first(where: { $0.userId == userId }) {
            return User(
                id: member.userId,
                name: member.name,
                email: member.email,
                avatarURL: member.avatarUrl.isEmpty ? nil : URL(string: member.avatarUrl),
                createdAt: timestamp,
                updatedAt: timestamp
            )
        }
        return fallback ?? User(id: userId, name: "", email: "", createdAt: timestamp, updatedAt: timestamp)
    }

    /// `recurringId` is the local id of the recurring expense `request` starts, if it repeats.
    static func expense(
        from request: NewExpenseRequest,
        id: Int,
        clientId: UUID,
        recurringId: Int? = nil,
        members: [GroupMember],
        now: Date = Date()
    ) -> Expense {
        let timestamp = ExpenseService.timestamp(from: now)
        let row = Expense(
            id: id,
            groupId: request.groupId,
            paidBy: request.paidBy,
            amount: Money.amount(cents: request.amountCents),
            description: request.description,
            type: .expense,
            category: request.category,
            splitMode: request.splitMode,
            date: request.date.map(ExpenseService.timestamp(from:)),
            createdAt: timestamp,
            updatedAt: timestamp,
            paidByUser: user(for: request.paidBy, members: members, fallback: nil, timestamp: timestamp),
            splits: splits(request.splits, expenseId: id, members: members, existing: [], timestamp: timestamp),
            clientId: clientId
        )
        guard let repeats = request.repeats, let recurringId else { return row }
        return RecurringProjection.starting(row, repeating: repeats, as: recurringId)
    }

    /// `base` with the fields `request` sends replaced. Members not in `members` keep the
    /// user `base` already had for them, or the one in `people`.
    static func applying(
        _ request: ExpenseUpdateRequest,
        to base: Expense,
        members: [GroupMember],
        people: [User] = [],
        now: Date? = nil
    ) -> Expense {
        let timestamp = now.map(ExpenseService.timestamp(from:)) ?? base.updatedAt
        let paidBy = request.paidBy ?? base.paidBy
        let existingUsers = [base.paidByUser] + base.splits.map(\.user) + people
        return Expense(
            id: base.id,
            groupId: base.groupId,
            paidBy: paidBy,
            amount: request.amountCents.map(Money.amount(cents:)) ?? base.amount,
            description: request.description ?? base.description,
            type: base.type,
            category: request.category ?? base.category,
            splitMode: request.splitMode ?? base.splitMode,
            date: request.date.map(ExpenseService.timestamp(from:)) ?? base.date,
            createdAt: base.createdAt,
            updatedAt: timestamp,
            paidByUser: user(
                for: paidBy,
                members: members,
                fallback: existingUsers.first { $0.id == paidBy },
                timestamp: timestamp
            ),
            splits: request.splits.map {
                splits($0, expenseId: base.id, members: members, existing: existingUsers, timestamp: timestamp)
            } ?? base.splits,
            recurringExpenseId: base.recurringExpenseId,
            repeatFrequency: base.repeatFrequency,
            endsOn: base.endsOn,
            installment: base.installment,
            clientId: base.clientId,
            version: base.version
        )
    }

    /// `base`, a payment, with the amount or date `request` sends. Both splits follow the
    /// amount, since they are what the balances read.
    static func applying(_ request: SettlementUpdateRequest, to base: Expense) -> Expense {
        let amount = request.amountCents.map(Money.amount(cents:)) ?? base.amount
        return Expense(
            id: base.id, groupId: base.groupId, paidBy: base.paidBy, amount: amount,
            description: base.description, type: base.type, category: base.category, splitMode: base.splitMode,
            date: request.date.map(ExpenseService.timestamp(from:)) ?? base.date,
            createdAt: base.createdAt, updatedAt: base.updatedAt, paidByUser: base.paidByUser,
            splits: base.splits.map { split in
                ExpenseSplit(id: split.id, expenseId: split.expenseId, userId: split.userId,
                             amount: split.userId == base.paidBy ? amount : -amount,
                             percentage: split.percentage, user: split.user)
            },
            clientId: base.clientId, version: base.version
        )
    }

    /// A payment from `payerId` to `payeeId`, built the way the server builds one: two
    /// opposite splits and the description the server writes (it is data, not copy; the row
    /// title is localized at render time).
    static func payment(
        _ draft: SettleDraft,
        payerId: Int,
        id: Int,
        groupId: Int,
        clientId: UUID,
        members: [GroupMember],
        now: Date = Date()
    ) -> Expense {
        let timestamp = ExpenseService.timestamp(from: now)
        let payer = user(for: payerId, members: members, fallback: nil, timestamp: timestamp)
        let payee = user(for: draft.payeeId, members: members, fallback: nil, timestamp: timestamp)
        let amount = Money.amount(cents: draft.amountCents)
        return Expense(
            id: id,
            groupId: groupId,
            paidBy: payerId,
            amount: amount,
            description: "Payment to \(payee.name)",
            type: .payment,
            category: .payment,
            splitMode: nil,
            date: ExpenseService.timestamp(from: draft.date),
            createdAt: timestamp,
            updatedAt: timestamp,
            paidByUser: payer,
            splits: [
                ExpenseSplit(id: id * 10, expenseId: id, userId: payerId, amount: amount, percentage: nil, user: payer),
                ExpenseSplit(id: id * 10 - 1, expenseId: id, userId: draft.payeeId, amount: -amount, percentage: nil, user: payee)
            ],
            clientId: clientId
        )
    }

    private static func splits(
        _ requests: [ExpenseSplitRequest],
        expenseId: Int,
        members: [GroupMember],
        existing: [User],
        timestamp: String
    ) -> [ExpenseSplit] {
        requests.enumerated().map { index, split in
            ExpenseSplit(
                id: -(abs(expenseId) * 100 + index + 1),
                expenseId: expenseId,
                userId: split.userId,
                amount: Money.amount(cents: split.amountCents),
                percentage: split.percentage.map { NSDecimalNumber(decimal: $0).doubleValue },
                user: user(
                    for: split.userId,
                    members: members,
                    fallback: existing.first { $0.id == split.userId },
                    timestamp: timestamp
                )
            )
        }
    }
}
