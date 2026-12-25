import Combine
import Foundation
import Network

/// The network calls a write is sent through, behind closures so a test controls them.
struct OutboxTransport {
    var create: (NewExpenseRequest) async throws -> Expense
    var update: (ExpenseUpdateRequest) async throws -> Expense
    var deleteExpense: (_ groupId: Int, _ expenseId: Int) async throws -> Void
    var settle: (_ groupId: Int, _ draft: SettleDraft, _ clientId: UUID) async throws -> Expense
    var updateSettlement: (SettlementUpdateRequest) async throws -> Expense
    var deleteSettlement: (_ groupId: Int, _ expenseId: Int) async throws -> Void
    /// Deletes an expense and every later one its recurring expense added, and stops it.
    var deleteFollowing: (_ groupId: Int, _ expenseId: Int) async throws -> Void
    /// The group's rows as they are now, read when a write met a newer row it was not told
    /// about, or one that is gone or no longer repeats.
    var expenses: (_ groupId: Int) async throws -> [Expense]
    /// Creates `group` under `clientId`, or answers with the one already stored under it.
    var createGroup: (_ group: Group, _ clientId: UUID) async throws -> GroupMutationResponse
    /// Answers with the group's details as stored.
    var updateGroup: (_ groupId: Int, _ edit: GroupEdit) async throws -> GroupMutationResponse
    var leave: (_ groupId: Int) async throws -> Void
    var removeMember: (_ groupId: Int, _ userId: Int) async throws -> Void
    /// `photo` is the image `edit` sets, if it sets one.
    var updateProfile: (_ edit: ProfileEdit, _ photo: Data?) async throws -> User

    static let live = OutboxTransport(
        create: { try await ExpenseService.shared.createExpense($0) },
        update: { try await ExpenseService.shared.updateExpense($0) },
        deleteExpense: { try await ExpenseService.shared.deleteExpense(groupId: $0, expenseId: $1) },
        settle: { groupId, draft, clientId in
            try await SettlementService.shared.settleUp(
                groupId: groupId,
                fromUserId: draft.payerId,
                toUserId: draft.payeeId,
                amountCents: draft.amountCents,
                date: draft.date,
                clientId: clientId,
                currency: draft.currency
            )
        },
        updateSettlement: { try await SettlementService.shared.updateSettlement($0) },
        deleteSettlement: { try await SettlementService.shared.deleteSettlement(groupId: $0, expenseId: $1) },
        deleteFollowing: {
            try await ExpenseService.shared.deleteExpense(groupId: $0, expenseId: $1, scope: .following)
        },
        expenses: { try await ExpenseService.shared.getExpenses(groupId: $0) },
        createGroup: { group, clientId in
            try await GroupService.shared.createGroup(
                name: group.name, description: group.description, currency: group.currency, clientId: clientId
            )
        },
        updateGroup: { groupId, edit in
            try await GroupService.shared.updateGroup(
                id: groupId, name: edit.name, description: edit.description, currency: edit.currency
            )
        },
        leave: { try await GroupService.shared.leave(groupId: $0) },
        removeMember: { try await GroupService.shared.removeMember(groupId: $0, userId: $1) },
        updateProfile: { try await ProfileService.shared.update($0, photo: $1) }
    )
}

/// What happened to a write, for the group session that shows it.
enum OutboxEvent {
    /// The server applied it. `row` is the stored row for a create, an edit or a settlement.
    case confirmed(PendingWrite, row: Expense?)
    /// The server created the group `PendingWrite` made. `group` is it under its real id, which
    /// every write still queued for it already has.
    case groupCreated(PendingWrite, group: Group)
    /// It will never be sent: the member discarded it, or the server refused it on its first
    /// send and the screen that made it showed why.
    case dropped(PendingWrite)
    /// It is still queued, but what it will send or show is different now.
    case changed(PendingWrite)
}

extension OutboxEvent {
    var write: PendingWrite {
        switch self {
        case .confirmed(let write, _), .groupCreated(let write, _), .dropped(let write), .changed(let write): write
        }
    }
}

/// How a write fared on the send the screen that made it waited for.
enum SubmitResult {
    /// The server applied it; the stored row when there is one.
    case confirmed(Expense?)
    /// It is kept and will be sent later, or it waits on the member.
    case queued
    /// The server refused it outright and it was dropped. Show the error where it was made.
    case refused(Error)
}

/// Writes made on this device that the server has not confirmed, sent one at a time in the
/// order they were made, kept on disk until they land (ADR 0008).
///
/// A write that fails on the network stays and is retried with backoff, and again whenever
/// the network comes back or the app returns to the foreground. One the server fails on waits on
/// its own, with the rest of its group, while the other groups' writes go out. A write the
/// server refuses in a way only the member can resolve keeps a `problem` and waits.
@MainActor
final class Outbox: ObservableObject {
    static let shared = Outbox(store: .shared, transport: .live, watchesNetwork: true)

    @Published private(set) var writes: [PendingWrite] = []
    @Published private(set) var isOnline = true
    /// The write on the wire, if any. It is not merged with later writes while it is out.
    @Published private(set) var sendingId: UUID?
    private(set) var userId: Int?

    let events = PassthroughSubject<OutboxEvent, Never>()
    /// The member's profile as the server stored it, sent before the write that changed it
    /// leaves the queue.
    let savedProfiles = PassthroughSubject<User, Never>()

    private let store: LocalStore
    private let transport: OutboxTransport
    private let wait: (Duration) async throws -> Void
    private var monitor: NWPathMonitor?
    private var drainTask: Task<Void, Never>?
    /// Which `drainTask` is the current one: a cancelled one can finish after the next started.
    private var drainId = UUID()
    /// Set while nothing is sent because nothing would get through.
    private var pauseTask: Task<Void, Never>?
    /// How many times in a row the queue paused without an answer from the server in between.
    private var pauses = 0
    /// Writes that failed and wait on a timer of their own, with what depends on them. The rest
    /// goes on.
    private var setAside: [UUID: Task<Void, Never>] = [:]
    /// Writes that failed since the server last answered one. A second one means an outage
    /// rather than a write the server cannot take.
    private var failedInARow: Set<UUID> = []
    /// The write a screen gave up waiting on while it was on the wire.
    private var stalledId: UUID?
    private var waiters: [UUID: [CheckedContinuation<SubmitResult, Never>]] = [:]
    /// Writes whose first send a screen is waiting on: a refusal drops them and is shown
    /// there instead of being kept as a problem.
    private var submitted: Set<UUID> = []
    private var localIds = LocalIds()
    /// The server's id for each row created here this launch, by its local id.
    private var rowIds: [Int: Int] = [:]

    static let retryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(15), .seconds(30), .seconds(60), .seconds(300)]

    init(
        store: LocalStore,
        transport: OutboxTransport,
        watchesNetwork: Bool = false,
        isOnline: Bool = true,
        wait: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.transport = transport
        self.wait = wait
        self.isOnline = isOnline
        if watchesNetwork { startMonitoring() }
    }

    // MARK: - Who

    /// Loads `userId`'s queue and starts sending it. Nil stops sending and forgets the
    /// queue in memory; what is on disk stays, so the same user signing back in continues.
    func setUser(_ userId: Int?) {
        guard self.userId != userId else { return }
        drainTask?.cancel()
        drainTask = nil
        forgetFailures()
        sendingId = nil
        self.userId = userId
        writes = userId.map(store.pendingWrites(user:)) ?? []
        localIds = userId.flatMap { store.value(LocalIds.self, user: $0, key: LocalIds.key) } ?? LocalIds()
        // Rows queued before the ids were kept.
        localIds.next = min(localIds.next, (writes.compactMap(\.row?.id).min() ?? 0) - 1)
        rowIds = [:]
        dropUnusedPhotos()
        drain()
    }

    /// Deletes everything kept for the signed-in user, queue included. For a sign-out the
    /// member chose or a deleted account; a forced sign-out keeps it.
    func purgeSignedInUser() {
        guard let userId else { return }
        store.removeAll(user: userId)
        setUser(nil)
    }

    var cache: GroupCache? { userId.map { GroupCache(store: store, userId: $0) } }

    // MARK: - Reading

    func writes(for groupId: Int) -> [PendingWrite] {
        writes.filter { $0.groupId == groupId }
    }

    /// The write that touches `expenseId`, newest first: a create shows its own negative id.
    func write(touching expenseId: Int) -> PendingWrite? {
        writes.last { $0.touches(expenseId) }
    }

    func isSending(_ write: PendingWrite) -> Bool { sendingId == write.id }

    /// Whether the member left `groupId` here and the server has not refused it: the group is
    /// not shown, but nothing kept for it is deleted until the server confirms.
    func isLeaving(_ groupId: Int) -> Bool {
        writes.contains { $0.isLeave && $0.groupId == groupId && $0.problem == nil }
    }

    /// `group` with the changes to it that are still on this device.
    func shown(_ group: Group) -> Group {
        writes.reduce(group) { $1.problem == nil ? $1.applied(to: $0) : $0 }
    }

    /// `groups`, as the server lists them, the way this device shows them: with its unsent
    /// changes and the groups it has not sent yet, without the ones left.
    func shown(_ groups: [Group]) -> [Group] {
        let creates = writes.filter { $0.newGroup != nil }
        // One whose answer was lost is listed by the server too. It is this device's until the
        // resend is answered, since that is where its other changes are.
        let listed = groups.filter { group in !creates.contains { $0.id == group.clientId } }
        return (listed + creates.compactMap(\.newGroup)).filter { !isLeaving($0.id) }.map(shown)
    }

    /// How the unsent writes move the member's own net in each group, from the rows this device
    /// kept for it: the same estimate the group shows once it is open.
    func unsentNets() -> [Int: Int] {
        guard let userId else { return [:] }
        let byGroup = Dictionary(grouping: writes.filter { !$0.changes.isEmpty }) { $0.groupId ?? 0 }
        return byGroup.reduce(into: [:]) { nets, group in
            guard let rows = cache?.snapshot(groupId: group.key)?.expenses else {
                nets[group.key] = group.value.reduce(0) { $0 + ($1.nets[userId] ?? 0) }
                return
            }
            let shown = group.value.reduce(rows) { RecurringProjection.applying($1, to: $0) }
            nets[group.key] = LedgerMath.move(from: rows, to: shown)[userId]
        }
    }

    /// The group `groupId` is, while its create is still in the queue.
    func unsentGroup(_ groupId: Int) -> Group? { create(of: groupId)?.newGroup }

    /// Whether `groupId` has never been sent, so dropping it here is all it takes to be rid of it.
    func isOnlyHere(_ groupId: Int) -> Bool {
        create(of: groupId).map { $0.id != sendingId && !$0.mayBeApplied } ?? false
    }

    private func create(of groupId: Int) -> PendingWrite? {
        writes.first { $0.newGroup != nil && $0.groupId == groupId }
    }

    /// The id a group or a row created here goes by now: the server's once it has one. A
    /// screen opened before that still holds the local one.
    func currentId(_ id: Int) -> Int { localIds.groups[id] ?? rowIds[id] ?? id }

    /// `user`, the signed-in member, with the name and photo still on this device.
    func shown(_ user: User) -> User {
        guard user.id == userId else { return user }
        return writes.filter { $0.problem == nil }.compactMap(\.profileEdit).reduce(user) { user, edit in
            var user = user
            if let name = edit.name { user.name = name }
            switch edit.photo {
            case .set(let file): user.avatarURL = store.photoURL(file, user: user.id)
            // Which picture takes its place is the server's to say, so initials until then.
            case .remove: user.avatarURL = nil
            case nil: break
            }
            return user
        }
    }

    /// Whether `write` is fine itself but follows one that needs the member.
    func isHeldByAProblem(_ write: PendingWrite) -> Bool {
        write.problem == nil && heldWrites().contains(write.id)
    }

    /// A negative id for a group or a row that exists only on this device.
    func makeLocalId() -> Int {
        let id = localIds.next
        localIds.next -= 1
        if let userId { store.set(localIds, user: userId, key: LocalIds.key) }
        return id
    }

    // MARK: - Writing

    /// Queues `write`, merged with a queued write to the same row where that is safe, and
    /// waits up to `timeout` for its first send. A refusal on that send drops the write and
    /// returns the error, so the screen that made it can say why, the same as online.
    func submit(_ write: PendingWrite, timeout: Duration = .seconds(8)) async -> SubmitResult {
        guard let queued = enqueue(write) else { return .queued }
        // The screen has nothing to wait for when this cannot go out yet.
        guard isOnline, !isWaiting(queued.id), sendingId == nil || sendingId != stalledId else { return .queued }
        submitted.insert(queued.id)
        let result = await answer(to: queued.id, timeout: timeout)
        submitted.remove(queued.id)
        return result
    }

    private func answer(to id: UUID, timeout: Duration) async -> SubmitResult {
        await withCheckedContinuation { continuation in
            waiters[id, default: []].append(continuation)
            drain()
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self, waiters[id] != nil else { return }
                stalledId = sendingId
                resume(id, with: .queued)
            }
        }
    }

    /// The server's id for `groupId`, for what only the server can do with it. Sends a group
    /// it does not have yet now and waits for the answer. Nil when there is still none.
    func serverId(ofGroup groupId: Int, timeout: Duration = .seconds(8)) async -> Int? {
        if let create = create(of: groupId), create.problem == nil, isOnline {
            resume()
            _ = await answer(to: create.id, timeout: timeout)
        }
        let id = currentId(groupId)
        return id < 0 ? nil : id
    }

    /// Queues `write` and persists the queue. Returns the write that will be sent, or nil
    /// when `write` folded into one already queued (an edit of a row not yet created, say).
    @discardableResult
    func enqueue(_ write: PendingWrite) -> PendingWrite? {
        let result = merge(write.groupId.map { currentId($0) == $0 ? write : write.moved(toGroup: currentId($0)) } ?? write)
        persist()
        drain()
        return result
    }

    /// Queues a change to the member's profile. `photo` is an image already prepared for
    /// upload, kept in a file until the server has it.
    func submitProfile(name: String? = nil, photo: Data? = nil, removesPhoto: Bool = false) async throws -> SubmitResult {
        var edit = ProfileEdit(name: name, photo: removesPhoto ? .remove : nil)
        if let photo, let userId {
            guard let file = store.savePhoto(photo, user: userId) else { throw AvatarUploadError.encodingFailed }
            edit.photo = .set(file: file)
        }
        // Queued before anything else can run: a photo no write names is deleted.
        return await submit(PendingWrite(id: UUID(), groupId: nil, action: .editProfile(edit)))
    }

    /// Drops a write the member chose not to keep. The write on the wire cannot be recalled.
    func discard(_ id: UUID) {
        guard sendingId != id, let index = writes.firstIndex(where: { $0.id == id }) else { return }
        if let group = writes[index].newGroup {
            dropGroup(group.id)
            return drain()
        }
        let write = writes.remove(at: index)
        var dropped = [write]
        if write.changes.contains(where: { $0.before == nil }) {
            // Without the row it was to add, there is nothing left for a later change to it.
            let ids = Set(write.changes.map(\.id))
            dropped += writes.filter { $0.id != sendingId && $0.changes.contains { ids.contains($0.id) } }
            writes.removeAll { later in dropped.contains { $0.id == later.id } }
        }
        let changed = redoWrites(from: index, without: write)
        if case .editGroup(let edit, let base) = write.action, let dropped = edit.currency, let kept = base.currency {
            restamp(write.groupId, from: dropped, to: kept, in: index..<writes.endIndex)
        }
        persist()
        for write in dropped { events.send(.dropped(write)) }
        for write in changed { events.send(.changed(write)) }
        drain()
    }

    /// Drops a group the server does not have, with everything made in it.
    func dropGroup(_ groupId: Int) {
        let dropped = writes.filter { $0.groupId == groupId }
        writes.removeAll { $0.groupId == groupId }
        persist()
        for write in dropped { events.send(.dropped(write)) }
    }

    /// Later writes were made on the rows `dropped` showed. Redoes them on the rows as they
    /// were before it, so none of it comes back with them. Returns the writes that changed.
    private func redoWrites(from start: Int, without dropped: PendingWrite) -> [PendingWrite] {
        var rows: [Int: Expense] = [:]
        for change in dropped.changes { rows[change.id] = change.before }
        if case .conflict(let theirs) = dropped.problem { rows[theirs.id] = theirs }
        var changed: [PendingWrite] = []
        for index in writes.indices where index >= start && writes[index].id != sendingId {
            guard writes[index].changes.contains(where: { rows[$0.id] != nil }) else { continue }
            writes[index] = writes[index].rebuilt(on: rows)
            changed.append(writes[index])
            for change in writes[index].changes { rows[change.id] = change.after }
        }
        return changed
    }

    /// Records again, as a new row, what `id` was to save on one another member deleted. A delete
    /// is never undone, so it goes out under an id of its own. It carries every later change made
    /// here to the same row: what the member saw is what is saved. Returns the row it shows.
    func saveAsNew(_ id: UUID, in group: Group?) -> Expense? {
        guard sendingId != id, let index = writes.firstIndex(where: { $0.id == id }) else { return nil }
        return writes[index].addsRow ? recordAgain(at: index) : recordEdited(at: index, in: group)
    }

    /// A create, in its own place in the queue: what was made on its row still follows it.
    private func recordAgain(at index: Int) -> Expense? {
        let refused = writes[index]
        var write = PendingWrite(
            id: UUID(), groupId: refused.groupId, action: refused.action, createdAt: refused.createdAt
        )
        guard let row = write.row else { return nil }
        var next = index + 1
        while next < writes.endIndex {
            let later = writes[next]
            // The same limits as when a change is made (`merge`).
            if later.relabels, later.groupId == write.groupId { break }
            guard later.touches(row.id) else { next += 1; continue }
            guard let folded = Self.folding(later.action, into: write) else { break }
            write.action = folded
            writes.remove(at: next)
        }
        switch write.action {
        case .createExpense(var request, var row):
            request.clientId = write.id
            row.clientId = write.id
            write.action = .createExpense(request, row: row)
        case .settle(let draft, var row):
            row.clientId = write.id
            write.action = .settle(draft, row: row)
        default:
            break
        }
        stopWaitingAside(refused.id)
        writes[index] = write
        persist()
        drain()
        return write.row
    }

    /// An edit, as the row it and the later ones left here.
    private func recordEdited(at index: Int, in group: Group?) -> Expense? {
        let refused = writes[index]
        let edits = [refused] + writes[(index + 1)...].filter { $0.row?.id == refused.row?.id }
        guard let edited = edits.last?.row, let groupId = refused.groupId else { return nil }
        let repeats = repeats(of: edited, after: edits)
        let currency = group?.currency ?? refused.currency ?? .usd
        let members = group?.members ?? []
        let clientId = UUID()
        for write in edits.reversed() { discard(write.id) }

        let action: PendingWrite.Action
        if edited.type == .payment {
            guard let payee = edited.peer, let date = edited.effectiveDate else { return nil }
            let draft = SettleDraft(payeeId: payee.id, amountCents: Money.cents(from: edited.amount), date: date,
                                    currency: currency, payerId: edited.paidBy)
            action = .settle(draft, row: PendingRows.payment(
                draft, payerId: edited.paidBy, id: makeLocalId(), groupId: groupId, clientId: clientId, members: members
            ))
        } else {
            let request = NewExpenseRequest(
                groupId: groupId,
                description: edited.description,
                amountCents: Money.cents(from: edited.amount),
                paidBy: edited.paidBy,
                date: edited.effectiveDate,
                category: edited.category,
                splitMode: edited.splitMode ?? .custom,
                splits: ExpenseSplitRequest.all(of: edited),
                repeats: repeats,
                clientId: clientId,
                currency: currency
            )
            action = .createExpense(request, row: PendingRows.expense(
                from: request, id: makeLocalId(), clientId: clientId,
                recurringId: repeats == nil ? nil : makeLocalId(), members: members
            ))
        }
        let write = PendingWrite(id: clientId, groupId: groupId, action: action)
        enqueue(write)
        return write.row
    }

    /// How `edited` repeats once it is a new row. An edit of it alone never said anything about the
    /// repeats, and neither starts them again while the group still has them: the expense is one
    /// plain expense then.
    private func repeats(of edited: Expense, after edits: [PendingWrite]) -> RepeatStart? {
        let zone = edits.compactMap { edit -> String? in
            guard case .editFollowing(let request, _, _, _) = edit.action,
                  case .following(_, let timeZone, _) = request.reach else { return nil }
            return timeZone
        }.last
        guard let zone, let frequency = edited.repeatFrequency, let series = edited.recurringExpenseId else { return nil }
        let rows = cache?.snapshot(groupId: edited.groupId)?.expenses ?? []
        // Rows read before the delete say nothing about what it left.
        let isCurrent = !rows.contains { $0.id == edited.id }
        if isCurrent, rows.contains(where: { $0.recurringExpenseId == series }) { return nil }
        return RepeatStart(frequency: frequency, timeZone: zone, endsOn: edited.endsOn)
    }

    /// Whether the member deleted here, behind `write`, all that it was to save. Then another
    /// member having deleted it too leaves nothing to ask.
    private func isDeletedHere(_ write: PendingWrite) -> Bool {
        guard let row = write.row,
              let last = writes.last(where: { $0.id != write.id && $0.touches(row.id) }), last.isDelete else { return false }
        // Deleting only the first of a new repeating expense keeps the rest of it.
        if case .createExpense(let request, _) = write.action, request.repeats != nil,
           case .deleteExpense = last.action { return false }
        return true
    }

    /// Sends a refused leave or removal again. It goes behind what the member has done since,
    /// such as the payment that settled the balance.
    func tryAgain(_ id: UUID) {
        guard let index = writes.firstIndex(where: { $0.id == id }) else { return }
        if writes[index].isMembership { writes.append(writes.remove(at: index)) }
        resolve(id) { _ in }
    }

    /// Clears a write's problem with the change the member chose, and sends it again.
    func resolve(_ id: UUID, with change: (inout PendingWrite) -> Void) {
        guard let index = writes.firstIndex(where: { $0.id == id }) else { return }
        change(&writes[index])
        writes[index].problem = nil
        writes[index].attempts = 0
        stopWaitingAside(id)
        persist()
        events.send(.changed(writes[index]))
        drain()
    }

    /// Sends what is waiting now rather than at the next retry.
    func resume() {
        forgetFailures()
        drain()
    }

    // MARK: - Merging

    private func merge(_ write: PendingWrite) -> PendingWrite? {
        switch write.action {
        case .deleteExpense, .deleteSettlement:
            return mergeDelete(write)
        case .deleteFollowing(let base, let later):
            return mergeDeleteFollowing(write, base: base, later: later)
        case .editGroup(let edit, _):
            return mergeGroupEdit(write, edit)
        case .leaveGroup, .removeMember:
            // The one asked for last stands for the earlier ones, refused ones included.
            writes.removeAll {
                $0.id != sendingId && $0.groupId == write.groupId && Self.isSameMembership($0.action, write.action)
            }
            return add(write)
        case .editProfile(let edit):
            // Safe even if the earlier one landed: a profile change is applied again whole.
            if let index = writes.lastIndex(where: { $0.profileEdit != nil }), writes[index].id != sendingId,
               let earlier = writes[index].profileEdit {
                writes[index].action = .editProfile(ProfileEdit(name: edit.name ?? earlier.name,
                                                                photo: edit.photo ?? earlier.photo))
                writes[index].problem = nil
                stopWaitingAside(writes[index].id)
                return nil
            }
            return add(write)
        default:
            break
        }
        guard let row = write.row else { return add(write) }

        // Only the last write to the row can take this one in: folding into an earlier one
        // would move this change ahead of whatever was made in between. A change of the
        // group's currency in between splits them too: each amount goes out in the currency
        // the group has when it arrives.
        if let index = writes.lastIndex(where: { $0.touches(row.id) }),
           writes[index].id != sendingId, !writes[index].mayBeApplied,
           !writes[index...].contains(where: { $0.relabels && $0.groupId == write.groupId }),
           let folded = Self.folding(write.action, into: writes[index]) {
            writes[index].action = folded
            writes[index].problem = nil
            return nil
        }
        return add(write)
    }

    /// Puts `write` last, or ahead of a queued leave of its group: the server refuses anything
    /// that arrives after it.
    private func add(_ write: PendingWrite) -> PendingWrite {
        if let groupId = write.groupId, !write.isLeave,
           let leave = writes.firstIndex(where: {
               $0.isLeave && $0.groupId == groupId && $0.problem == nil && $0.id != sendingId
           }) {
            writes.insert(write, at: leave)
        } else {
            writes.append(write)
        }
        return write
    }

    private static func isSameMembership(_ lhs: PendingWrite.Action, _ rhs: PendingWrite.Action) -> Bool {
        switch (lhs, rhs) {
        case (.leaveGroup, .leaveGroup): true
        case (.removeMember(let one), .removeMember(let other)): one.userId == other.userId
        default: false
        }
    }

    /// One edit of the group's details, the later value of each. A new currency is not moved
    /// ahead of amounts written in the old one.
    private func mergeGroupEdit(_ write: PendingWrite, _ edit: GroupEdit) -> PendingWrite? {
        if let groupId = write.groupId, isOnlyHere(groupId) {
            foldEdits(into: groupId, adding: edit)
            return nil
        }
        guard let index = writes.lastIndex(where: {
            if case .editGroup = $0.action { $0.groupId == write.groupId } else { false }
        }), writes[index].id != sendingId, case .editGroup(let earlier, let base) = writes[index].action,
            edit.currency == nil || !writes[index...].contains(where: { $0.groupId == write.groupId && $0.currency != nil })
        else { return add(write) }

        var merged = earlier.adding(edit)
        // Back to how it was: nothing to send, unless the server may have the first one.
        if !writes[index].mayBeApplied { merged = merged.changes(against: base) }
        if merged.isEmpty {
            events.send(.dropped(writes.remove(at: index)))
        } else {
            writes[index].action = .editGroup(merged, base: base)
            writes[index].problem = nil
        }
        return nil
    }

    /// Puts `edit` into the group itself, which goes out as the member has it now. The edits
    /// waiting behind it come first: they were made while it might have landed already. Every
    /// amount in it is this member's, so a new currency relabels them all.
    private func foldEdits(into groupId: Int, adding edit: GroupEdit) {
        guard let index = writes.firstIndex(where: { $0.newGroup != nil && $0.groupId == groupId }),
              var group = writes[index].newGroup else { return }
        writes.removeAll { write in
            guard write.groupId == groupId, case .editGroup(let earlier, _) = write.action else { return false }
            group.apply(earlier)
            return true
        }
        group.apply(edit)
        writes[index].action = .createGroup(group)
        writes[index].problem = nil
        for index in writes.indices where writes[index].groupId == groupId && writes[index].currency != nil {
            writes[index].currency = group.currency
            if writes[index].problem == .currencyChanged { writes[index].problem = nil }
        }
        events.send(.changed(writes[index]))
    }

    /// Gives this group's writes in `range` that carry `old` the currency the group has now.
    /// The member relabelled the group themselves, and that relabels these amounts with it
    /// (ADR 0007). Stops at the next change of currency, which starts from the new one.
    private func restamp(_ groupId: Int?, from old: Currency, to new: Currency, in range: Range<Int>) {
        for index in range where writes[index].groupId == groupId && writes[index].id != sendingId {
            if case .editGroup(let edit, var base) = writes[index].action, edit.currency != nil {
                base.currency = new
                writes[index].action = .editGroup(edit, base: base)
                return
            }
            guard writes[index].currency == old else { continue }
            writes[index].currency = new
            if writes[index].problem == .currencyChanged { writes[index].problem = nil }
        }
    }

    /// `queued` carrying `edit` as well, or nil when the two must go out one after the other.
    private static func folding(_ edit: PendingWrite.Action, into queued: PendingWrite) -> PendingWrite.Action? {
        switch queued.problem {
        // The member still has to choose between their edit and another member's.
        case .conflict, .deletedElsewhere: return nil
        // A corrected write may well be accepted now.
        case nil, .overCap, .currencyChanged, .refused, .outstandingBalance, .repeatStartsTooEarly: break
        }
        switch (edit, queued.action) {
        case (.editExpense(let request, _, let row), .createExpense(let create, _)):
            // An edit of this one alone: the repeats keep what the create says.
            guard create.repeats == nil else { return nil }
            // Not created yet: the create goes out with the edited values instead.
            return .createExpense(applying(request, to: create), row: row)
        case (.editFollowing(let request, _, let row, _), .createExpense(let create, let shown)):
            var merged = applying(request, to: create)
            merged.repeats = RecurringProjection.repeats(create.repeats, after: request.reach)
            guard let repeats = merged.repeats, let id = shown.recurringExpenseId else {
                return .createExpense(merged, row: RecurringProjection.unlinked(row))
            }
            return .createExpense(merged, row: RecurringProjection.starting(row, repeating: repeats, as: id))
        case (.editExpense(let request, _, let row), .editExpense(let earlier, let base, _)):
            // One edit against the first base, carrying both edits' fields.
            return .editExpense(combining(earlier, request), base: base, row: row)
        case (.editSettlement(let request, _, let row), .settle(let draft, _)):
            return .settle(SettleDraft(
                payeeId: draft.payeeId,
                amountCents: request.amountCents ?? draft.amountCents,
                date: request.date ?? draft.date,
                currency: request.currency ?? draft.currency,
                payerId: draft.payerId
            ), row: row)
        case (.editSettlement(let request, _, let row), .editSettlement(var earlier, let base, _)):
            if let amountCents = request.amountCents { earlier.amountCents = amountCents }
            if let date = request.date { earlier.date = date }
            if let currency = request.currency { earlier.currency = currency }
            return .editSettlement(earlier, base: base, row: row)
        default:
            return nil
        }
    }

    /// A delete takes the place of the edits still queued for its row, and of the row itself
    /// when the server never had it.
    private func mergeDelete(_ write: PendingWrite) -> PendingWrite? {
        guard let row = write.row else { return add(write) }
        var delete = write
        while let index = writes.lastIndex(where: { $0.touches(row.id) }), writes[index].id != sendingId {
            let queued = writes[index]
            switch queued.action {
            case .createExpense(let create, _) where create.repeats != nil:
                // Deleting this one leaves its repeats, so the server has to have both.
                break
            case .createExpense where !queued.mayBeApplied, .settle where !queued.mayBeApplied:
                // Never reached the server, so there is nothing to delete there.
                writes.remove(at: index)
                events.send(.dropped(queued))
                return nil
            case .editExpense(_, let base, _), .editSettlement(_, let base, _):
                writes.remove(at: index)
                switch queued.problem {
                case .deletedElsewhere:
                    // Another member already deleted it.
                    events.send(.dropped(queued))
                    return nil
                case .conflict(let theirs):
                    delete = delete.rebuilt(on: [base.id: theirs])
                default:
                    delete = delete.rebuilt(on: [base.id: base])
                }
                continue
            default:
                break
            }
            break
        }
        return add(delete)
    }

    /// A "this and following" delete takes the place of the queued edits of the rows it
    /// removes. An edit that moved a row's date stays: the server finds the later expenses by
    /// date, so it has to see the row where the member saw it.
    private func mergeDeleteFollowing(_ write: PendingWrite, base: Expense, later: [Expense]) -> PendingWrite? {
        if let create = writes.first(where: { $0.touches(base.id) }), case .createExpense = create.action,
           create.id != sendingId, !create.mayBeApplied {
            // Never reached the server, so it goes with everything made on it.
            let dropped = writes.filter { $0.touches(base.id) }
            writes.removeAll { $0.touches(base.id) }
            for write in dropped { events.send(.dropped(write)) }
            return nil
        }
        let removed = Set(([base] + later).map(\.id))
        var rows = Dictionary(uniqueKeysWithValues: ([base] + later).map { ($0.id, $0) })
        var kept: Set<Int> = []
        for index in writes.indices.reversed() {
            let queued = writes[index]
            let changes = queued.changes
            guard changes.contains(where: { removed.contains($0.id) }) else { continue }
            let isEdit = switch queued.action {
            case .editExpense, .editFollowing: true
            default: false
            }
            let movesDate = changes.contains { change in
                change.after.map { $0.effectiveDate != change.before?.effectiveDate } ?? false
            }
            if isEdit, !movesDate, queued.id != sendingId, queued.row.map({ removed.contains($0.id) }) == true,
               kept.isDisjoint(with: changes.map(\.id)) {
                writes.remove(at: index)
                for change in changes { rows[change.id] = change.before }
            } else {
                kept.formUnion(changes.map(\.id))
            }
        }
        var delete = write
        delete.action = .deleteFollowing(
            base: rows.removeValue(forKey: base.id) ?? base,
            later: rows.values.sorted { $0.id < $1.id }
        )
        return add(delete)
    }

    private static func applying(_ edit: ExpenseUpdateRequest, to create: NewExpenseRequest) -> NewExpenseRequest {
        NewExpenseRequest(
            groupId: create.groupId,
            description: edit.description ?? create.description,
            amountCents: edit.amountCents ?? create.amountCents,
            paidBy: edit.paidBy ?? create.paidBy,
            date: edit.date ?? create.date,
            category: edit.category ?? create.category,
            splitMode: edit.splitMode ?? create.splitMode,
            splits: edit.splits ?? create.splits,
            repeats: create.repeats,
            clientId: create.clientId,
            currency: edit.currency ?? create.currency
        )
    }

    private static func combining(_ earlier: ExpenseUpdateRequest, _ later: ExpenseUpdateRequest) -> ExpenseUpdateRequest {
        var combined = earlier
        if later.amountCents != nil || later.paidBy != nil || later.splitMode != nil || later.splits != nil {
            combined.amountCents = later.amountCents
            combined.paidBy = later.paidBy
            combined.splitMode = later.splitMode
            combined.splits = later.splits
        }
        if let description = later.description { combined.description = description }
        if let category = later.category { combined.category = category }
        if let date = later.date { combined.date = date }
        if let currency = later.currency { combined.currency = currency }
        return combined
    }

    // MARK: - Sending

    private func drain() {
        guard drainTask == nil, pauseTask == nil, userId != nil else { return }
        let id = UUID()
        drainId = id
        drainTask = Task { [weak self] in
            await self?.sendAll()
            if self?.drainId == id { self?.drainTask = nil }
        }
    }

    private func sendAll() async {
        while !Task.isCancelled, pauseTask == nil, let next = nextReady() {
            sendingId = next.id
            // Kept before the send: an app killed while waiting for the answer must know on
            // its next launch that the server may already have this.
            if let index = writes.firstIndex(where: { $0.id == next.id }) {
                writes[index].mayHaveLanded = true
                persist()
            }
            let outcome = await send(next)
            guard !Task.isCancelled else { return }
            sendingId = nil
            if case .retry = outcome {} else { serverAnswered() }

            switch outcome {
            case .confirmed(let row):
                confirm(next, stored: row)
            case .groupSaved(let stored):
                // What the server kept is what the group is now, whatever was asked for.
                var saved = next
                if case .editGroup(let edit, let base) = next.action {
                    saved.action = .editGroup(edit.adding(stored.details), base: base)
                }
                confirm(saved, stored: nil)
            case .groupCreated(let stored):
                guard let group = settle(next, as: stored) else { return }
                events.send(.groupCreated(next, group: group))
                resume(next.id, with: .confirmed(nil))
            case .rebased(var rebased):
                if let index = writes.firstIndex(where: { $0.id == next.id }) {
                    rebased.mayHaveLanded = false
                    writes[index] = rebased
                    persist()
                    events.send(.changed(rebased))
                }
            case .retry(let reason, let mayHaveLanded):
                guard let index = writes.firstIndex(where: { $0.id == next.id }) else { continue }
                writes[index].attempts += 1
                writes[index].mayHaveLanded = next.mayBeApplied || mayHaveLanded
                persist()
                keepWaiting(next.id, attempts: writes[index].attempts, because: reason)
            case .problem(let problem, let error):
                if submitted.contains(next.id), Self.dropsOnFirstSend(problem) {
                    writes.removeAll { $0.id == next.id }
                    persist()
                    events.send(.dropped(next))
                    resume(next.id, with: .refused(error))
                } else {
                    if let index = writes.firstIndex(where: { $0.id == next.id }) {
                        writes[index].problem = problem
                        writes[index].mayHaveLanded = false
                        persist()
                    }
                    if problem == .deletedElsewhere, isDeletedHere(next) { discard(next.id) }
                    // Left before it was sent, and the server never made it: nothing is left to do.
                    if let group = next.newGroup, isLeaving(group.id) { dropGroup(group.id) }
                    resume(next.id, with: .queued)
                }
                releaseWaiters()
            }
        }
    }

    /// Takes a write the server has applied off the queue, with the saved copies as it leaves
    /// them: one transaction, so an app killed at any point has the write or its result.
    private func confirm(_ write: PendingWrite, stored: Expense?) {
        followOn(from: write, stored: stored)
        writes.removeAll { $0.id == write.id }
        stopWaitingAside(write.id)
        persist(alongWith: cache?.copies(after: write, stored: stored) ?? [:])
        if write.isLeave, let groupId = write.groupId { cache?.remove(groupId: groupId) }
        events.send(.confirmed(write, row: stored))
        resume(write.id, with: .confirmed(stored))
    }

    /// `rows` as the server listed them. A create or a payment among them landed, whatever
    /// became of its answer: the row is the answer. Until this is known, the row and the one
    /// this device made are the same expense twice.
    func recognize(_ rows: [Expense]) {
        for write in writes where write.id != sendingId && write.addsRow && write.mayBeApplied {
            guard let stored = rows.first(where: { $0.clientId == write.id }) else { continue }
            confirm(write, stored: stored)
        }
    }

    /// Whether the server may hold a write of `groupId` that this device still counts as unsent.
    func isUncertain(_ groupId: Int) -> Bool {
        writes.contains { $0.groupId == groupId && !$0.changes.isEmpty && $0.mayBeApplied }
    }

    /// Brings the writes made after `sent` up to the rows it left on the server.
    private func followOn(from sent: PendingWrite, stored: Expense?) {
        switch sent.action {
        case .createExpense(_, let local), .settle(_, let local):
            // A change made while the create may already have landed waits under the local id.
            guard let stored else { return }
            rowIds[local.id] = stored.id
            // Each is made on the row as the ones ahead of it leave it.
            var current = stored
            for index in writes.indices where writes[index].id != sent.id && writes[index].row?.id == local.id {
                writes[index] = writes[index].retargeted(from: local.id, to: current)
                current = writes[index].changes.first?.after ?? current
            }
        case .editExpense(_, let base, _), .editSettlement(_, let base, _), .editFollowing(_, let base, _, _):
            var edited = Set(sent.changes.filter { $0.after != nil }.map(\.id))
            // An answer more than one version on also holds someone else's edit. The next
            // write has to meet that one as a conflict, not overwrite it unseen.
            if let stored, stored.version != base.version.map({ $0 + 1 }) { edited.remove(base.id) }
            for index in writes.indices { writes[index] = writes[index].countingOwnEdit(of: edited) }
        case .editGroup(let edit, let base):
            // An amount written before the change and still here waits on the member.
            guard let new = edit.currency, let old = base.currency,
                  let index = writes.firstIndex(where: { $0.id == sent.id }) else { return }
            restamp(sent.groupId, from: old, to: new, in: writes.startIndex..<index)
        case .createGroup, .deleteExpense, .deleteSettlement, .deleteFollowing, .leaveGroup, .removeMember, .editProfile:
            break
        }
    }

    /// Takes `create` off the queue and gives everything made in its group the id the server
    /// stored it under. One transaction, with the saved copies the group opens from: an app
    /// killed at any point has either the group still to send, or all of it under its real id.
    private func settle(_ create: PendingWrite, as stored: GroupMutationResponse) -> Group? {
        guard let userId, var group = create.newGroup else { return nil }
        stopWaitingAside(create.id)
        let localId = group.id
        group.id = stored.id
        group.clientId = create.id
        group.apply(stored.details)
        writes.removeAll { $0.id == create.id }
        for index in writes.indices where writes[index].groupId == localId {
            writes[index] = writes[index].moved(toGroup: group.id)
        }
        localIds.groups[localId] = group.id

        var saved = cache?.groups ?? GroupsSnapshot(groups: [], savedAt: Date())
        saved.groups.removeAll { $0.id == group.id }
        saved.groups.append(group)
        let snapshot = GroupSnapshot(group: group, expenses: [], summary: .settled, savedAt: Date())
        store.savePendingWrites(writes, user: userId, alongWith: [
            LocalIds.key: store.encode(localIds),
            GroupsSnapshot.key: store.encode(saved),
            GroupSnapshot.key(groupId: group.id): store.encode(snapshot)
        ].compactMapValues { $0 })
        return group
    }

    /// The first write in order that nothing holds back. During an outage, one that has not
    /// failed in it yet: were the server only failing on some writes, the first of them would
    /// otherwise be all it is ever sent.
    private func nextReady() -> PendingWrite? {
        first(notHeldBy: waiting) ?? first(notHeldBy: Set(setAside.keys))
    }

    private func first(notHeldBy waiting: Set<UUID>) -> PendingWrite? {
        let held = heldWrites(including: waiting)
        return writes.first { !held.contains($0.id) }
    }

    /// The writes that failed and are not about to be sent again.
    private var waiting: Set<UUID> { failedInARow.union(setAside.keys) }

    /// Whether `id` cannot go out before a retry.
    private func isWaiting(_ id: UUID) -> Bool {
        pauseTask != nil || heldWrites(including: waiting).contains(id)
    }

    /// The writes that cannot go out: the ones with a problem, those in `waiting`, and
    /// whatever was made on top of either. Behind one in `waiting`, that is everything later in
    /// its group: a payment is refused if it arrives before the expense it pays for.
    private func heldWrites(including waiting: Set<UUID> = []) -> Set<UUID> {
        var held: Set<UUID> = []
        var rows: Set<Int> = []
        var groups: Set<Int> = []
        var relabelledGroups: Set<Int> = []
        var missingGroups: Set<Int> = []
        var waitingGroups: Set<Int> = []
        var holdsProfile = false
        for write in writes {
            let ids = write.changes.map(\.id)
            let hasAmounts = write.currency != nil || write.relabels
            let isHeld = write.problem != nil || waiting.contains(write.id)
                || !rows.isDisjoint(with: ids)
                // Nothing can be sent to a group the server does not have.
                || write.groupId.map(missingGroups.contains) == true
                || write.groupId.map(waitingGroups.contains) == true
                || write.profileEdit != nil && holdsProfile
                // Amounts in the new currency wait for the group to have it.
                || write.groupId.map { hasAmounts && relabelledGroups.contains($0) } == true
                // Once out of the group, nobody can send what is still waiting on them; and a
                // member's last payments go before the member.
                || write.groupId.map { write.isMembership && groups.contains($0) } == true
            guard isHeld else { continue }
            held.insert(write.id)
            // What waits behind a held write is made on it, so it holds its rows too.
            rows.formUnion(ids)
            if write.profileEdit != nil { holdsProfile = true }
            if let group = write.newGroup { missingGroups.insert(group.id) }
            // Nothing made since depends on a leave or a removal, which can wait a long time for
            // the balances.
            if waiting.contains(write.id), !write.isMembership, let groupId = write.groupId { waitingGroups.insert(groupId) }
            // A refused leave or removal changed nothing, so nothing depends on it.
            if let groupId = write.groupId, !(write.isMembership && write.problem != nil) {
                groups.insert(groupId)
                if write.relabels { relabelledGroups.insert(groupId) }
            }
        }
        return held
    }

    /// Why a write is sent again later.
    private enum RetryReason {
        /// Nothing gets through: no network, no session, or too many requests.
        case unreachable
        /// The server failed on it. That can be the write or an outage.
        case failed
        /// The server answered that this one has to wait.
        case notYet
    }

    private enum Outcome {
        case confirmed(Expense?)
        case groupSaved(GroupMutationResponse)
        case groupCreated(GroupMutationResponse)
        /// Try again later.
        case retry(RetryReason, mayHaveLanded: Bool)
        /// Try again at once, as this: merged onto a newer row, or made to fit it.
        case rebased(PendingWrite)
        case problem(PendingWrite.Problem, Error)
    }

    private func send(_ write: PendingWrite) async -> Outcome {
        if let edit = write.profileEdit { return await sendProfile(edit, as: write) }
        guard let groupId = write.groupId else { return .confirmed(nil) }
        do {
            switch write.action {
            case .createExpense(let request, _):
                var request = request
                request.clientId = write.id
                return .confirmed(try await transport.create(request))
            case .editExpense(let request, _, _):
                var request = request
                request.opId = write.id
                return .confirmed(try await transport.update(request))
            case .deleteExpense(let base):
                try await transport.deleteExpense(groupId, base.id)
                return .confirmed(nil)
            case .settle(let draft, _):
                return .confirmed(try await transport.settle(groupId, draft, write.id))
            case .deleteSettlement(let base):
                try await transport.deleteSettlement(groupId, base.id)
                return .confirmed(nil)
            case .editSettlement(let request, let base, _):
                var request = request
                request.opId = write.id
                // The route takes an amount on every edit, so one that moved only the date
                // sends the amount the row already has.
                request.amountCents = request.amountCents ?? Money.cents(from: base.amount)
                return .confirmed(try await transport.updateSettlement(request))
            case .editFollowing(let request, let base, let row, _):
                var request = request
                request.opId = write.id
                do {
                    return .confirmed(try await transport.update(request))
                } catch let error as APIError where error.isBadRequest {
                    return try await editStoppedSeries(write, groupId: groupId, request: request, base: base, row: row, refusal: error)
                }
            case .deleteFollowing(let base, let later):
                do {
                    try await transport.deleteFollowing(groupId, base.id)
                } catch let error as APIError where error.isBadRequest || error.isAlreadyGone {
                    try await deleteWhatIsLeft(of: base, later: later, groupId: groupId, refusal: error)
                }
                return .confirmed(nil)
            case .createGroup(let group):
                return .groupCreated(try await transport.createGroup(group, write.id))
            case .editGroup(let edit, _):
                return .groupSaved(try await transport.updateGroup(groupId, edit))
            case .leaveGroup:
                try await transport.leave(groupId)
                return .confirmed(nil)
            case .removeMember(let member):
                try await transport.removeMember(groupId, member.userId)
                return .confirmed(nil)
            case .editProfile:
                return .confirmed(nil)
            }
        } catch let error as APIError {
            if case .refused(_, .versionConflict, let message) = error {
                return await conflict(of: write, message: message, refusal: error)
            }
            return classify(error, for: write)
        } catch {
            return classify(error, for: write)
        }
    }

    private func sendProfile(_ edit: ProfileEdit, as write: PendingWrite) async -> Outcome {
        do {
            var photo: Data?
            if let file = edit.photoFile {
                guard let userId, let saved = store.photo(file, user: userId) else {
                    throw AvatarUploadError.encodingFailed
                }
                photo = saved
            }
            let user = try await transport.updateProfile(edit, photo)
            // Signed out, or someone else signed in, while it was on the way.
            if !Task.isCancelled { savedProfiles.send(user) }
            return .confirmed(nil)
        } catch let error as AvatarUploadError {
            return .problem(.refused(message: error.displayMessage), error)
        } catch {
            let outcome = classify(error, for: write)
            // The photo goes to its own storage, so not reaching that says nothing yet about
            // the server the other writes go to.
            if case .retry(.unreachable, let mayHaveLanded) = outcome { return .retry(.failed, mayHaveLanded: mayHaveLanded) }
            return outcome
        }
    }

    /// A conflict whose answer did not carry the newer row in a form this build reads: the
    /// API writes that row's `type`, `category` and `splitMode` as numbers there, unlike
    /// everywhere else. Reads the row instead.
    private func conflict(of write: PendingWrite, message: String?, refusal: APIError) async -> Outcome {
        do {
            let rows = try await transport.expenses(write.groupId ?? 0)
            guard let theirs = rows.first(where: { $0.id == write.row?.id }) else {
                return .problem(.deletedElsewhere, refusal)
            }
            return classify(APIError.versionConflict(current: theirs, message: message), for: write)
        } catch {
            return classify(error, for: write)
        }
    }

    /// The server refused a "this and following" edit. When that is because another member
    /// stopped the recurring expense, no expenses follow this one any more, so the edit goes
    /// out as one of this expense alone.
    private func editStoppedSeries(
        _ write: PendingWrite,
        groupId: Int,
        request: ExpenseUpdateRequest,
        base: Expense,
        row: Expense,
        refusal: APIError
    ) async throws -> Outcome {
        guard let now = try await transport.expenses(groupId).first(where: { $0.id == base.id }),
              now.recurringExpenseId == nil
        else { throw refusal }
        var plain = request
        plain.reach = nil
        plain.opId = nil
        // Only the repeat was to change, and it is already over.
        if plain.isEmpty {
            if case .following(.never, _, _) = request.reach { return .confirmed(now) }
            throw refusal
        }
        var narrowed = write
        narrowed.action = .editExpense(plain, base: base, row: row)
        // Still on the version the edit was made on, so a change made since is met as a conflict.
        return .rebased(narrowed.rebuilt(on: [base.id: RecurringProjection.unlinked(base)]))
    }

    /// Finishes a "this and following" delete whose first expense is gone, or whose recurring
    /// expense was stopped. A `404` alone cannot tell a resend of a delete that landed from
    /// another member having deleted just that one expense, which leaves it repeating.
    private func deleteWhatIsLeft(
        of base: Expense,
        later: [Expense],
        groupId: Int,
        refusal: APIError
    ) async throws {
        let rows = try await transport.expenses(groupId)
        func date(_ row: Expense) -> Date { row.effectiveDate ?? .distantPast }

        let repeating = rows.filter { $0.recurringExpenseId != nil && $0.recurringExpenseId == base.recurringExpenseId }
        guard !repeating.contains(where: { $0.id == base.id }) else { throw refusal }
        if let next = repeating.filter({ date($0) > date(base) }).min(by: { date($0) < date($1) }) {
            try await transport.deleteFollowing(groupId, next.id)
        } else if let last = repeating.max(by: { date($0) < date($1) }) {
            // Nothing later to delete, but it would still add more.
            _ = try await transport.update(ExpenseUpdateRequest(
                groupId: groupId,
                expenseId: last.id,
                reach: .following(repeat: .never, timeZone: TimeZone.current.identifier),
                baseVersion: last.version
            ))
        }

        // Expenses the member deleted that no longer repeat go one by one.
        let removed = Set(([base] + later).map(\.id))
        for row in rows where row.recurringExpenseId == nil && removed.contains(row.id) {
            do {
                try await transport.deleteExpense(groupId, row.id)
            } catch let error as APIError where error.isAlreadyGone {
                continue
            }
        }
    }

    private func classify(_ error: Error, for write: PendingWrite) -> Outcome {
        if error.isCancellation { return .retry(.unreachable, mayHaveLanded: true) }
        guard let apiError = error as? APIError else { return .retry(.unreachable, mayHaveLanded: true) }

        switch apiError {
        case .networkError(let underlying):
            return .retry(.unreachable, mayHaveLanded: !Self.neverReachedServer(underlying))
        case .missingBaseURL, .invalidBaseURL, .noAuthToken:
            return .retry(.unreachable, mayHaveLanded: false)
        case .invalidResponse:
            return .retry(.unreachable, mayHaveLanded: true)
        case .decodingError where write.newGroup != nil:
            // It landed, but the id is what everything made in it waits for.
            return .retry(.notYet, mayHaveLanded: true)
        case .decodingError:
            // The server answered 2xx: the write landed, and the next read brings the row.
            // Retrying would resend into the same answer forever.
            return .confirmed(nil)
        case .httpError(let status, _) where status >= 500 || status == 408:
            return .retry(.failed, mayHaveLanded: true)
        case .httpError(let status, _) where status == 429 || status == 401:
            return .retry(.unreachable, mayHaveLanded: false)
        case .refused(_, .balancesPending, _):
            return .retry(.notYet, mayHaveLanded: false)
        case .refused(_, .outstandingBalance, _):
            return .problem(.outstandingBalance, error)
        // The leave route answers 403 only to someone who is not in the group, and the
        // removal route 404 only when the person to remove is not: either way it is done,
        // by an earlier send whose answer was lost or by someone else. A removal's 403 is a
        // real refusal, since it is this member who is no longer in the group.
        case .httpError(403, _) where write.isLeave, .httpError(404, _) where write.isMembership:
            return .confirmed(nil)
        case .httpError(404, _):
            // A delete of a row that is gone already holds. An edit of one lost to a delete.
            if write.isDelete { return .confirmed(nil) }
            switch write.action {
            case .editExpense, .editSettlement, .editFollowing: return .problem(.deletedElsewhere, error)
            default: return .problem(.refused(message: apiError.displayMessage), error)
            }
        case .versionConflict(let theirs, _):
            return Self.merging(write, with: theirs).map(Outcome.rebased) ?? .problem(.conflict(theirs: theirs), error)
        case .settlementExceedsCap(let cap, _):
            return .problem(.overCap(capCents: cap), error)
        case .refused(_, .currencyChanged, _):
            return .problem(.currencyChanged, error)
        case .refused(_, .repeatStartsTooEarly, _), .httpError(400, Self.oldRepeatStartRefusal):
            return .problem(.repeatStartsTooEarly, error)
        default:
            return .problem(.refused(message: apiError.displayMessage), error)
        }
    }

    /// What an API older than the `repeat_starts_too_early` code says for the same thing, about
    /// any start before today.
    private static let oldRepeatStartRefusal: String? = "A repeating expense cannot start before today."

    /// `write`, an edit, moved onto the newer row it met, or nil when the member must choose.
    private static func merging(_ write: PendingWrite, with theirs: Expense) -> PendingWrite? {
        var merged = write
        switch write.action {
        case .editExpense(let request, let base, let row):
            guard let rebased = EditMerge.rebase(request, base: base, theirs: theirs) else { return nil }
            merged.action = .editExpense(rebased, base: theirs, row: row)
        case .editSettlement(let request, let base, let row):
            guard let rebased = EditMerge.rebase(request, base: base, theirs: theirs) else { return nil }
            merged.action = .editSettlement(rebased, base: theirs, row: row)
        case .editFollowing(let request, let base, let row, let later):
            // The whole expense is copied onto the later ones, so whatever another member
            // changed on this one alone would spread to all of them. The member decides.
            guard FieldGroup.changes(from: base, to: theirs).isEmpty else { return nil }
            merged.action = .editFollowing(EditMerge.overwriting(request, theirs: theirs), base: theirs, row: row, later: later)
        case .createExpense, .settle, .deleteExpense, .deleteSettlement, .deleteFollowing,
             .createGroup, .editGroup, .leaveGroup, .removeMember, .editProfile:
            return nil
        }
        return merged
    }

    /// Whether a send failed before any of it could reach the server.
    private static func neverReachedServer(_ error: Error) -> Bool {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .dataNotAllowed, .internationalRoamingOff, .callIsActive, .secureConnectionFailed:
            true
        default:
            false
        }
    }

    /// Refusals the screen that made the write can show as it always has. A conflict or a
    /// row deleted elsewhere is kept instead: the member resolves it from the queue.
    private static func dropsOnFirstSend(_ problem: PendingWrite.Problem) -> Bool {
        switch problem {
        case .refused, .overCap, .currencyChanged, .outstandingBalance, .repeatStartsTooEarly: true
        case .conflict, .deletedElsewhere: false
        }
    }

    // MARK: - Waiting

    /// Holds a write that failed until its next try, and the whole queue when the others would
    /// not get through either.
    private func keepWaiting(_ id: UUID, attempts: Int, because reason: RetryReason) {
        switch reason {
        case .unreachable:
            failedInARow.insert(id)
            pause()
        case .failed:
            failedInARow.insert(id)
            waitAside(id, after: attempts)
            if failedInARow.count > 1 { pause() }
        case .notYet:
            serverAnswered()
            waitAside(id, after: attempts)
        }
        releaseWaiters()
    }

    private func pause() {
        pauses += 1
        pauseTask?.cancel()
        let delay = Self.retryDelay(after: pauses)
        pauseTask = Task { [weak self] in
            do { try await self?.wait(delay) } catch { return }
            self?.pauseTask = nil
            self?.drain()
        }
    }

    private func waitAside(_ id: UUID, after attempts: Int) {
        let delay = Self.retryDelay(after: attempts)
        setAside.updateValue(Task { [weak self] in
            do { try await self?.wait(delay) } catch { return }
            self?.setAside[id] = nil
            self?.drain()
        }, forKey: id)?.cancel()
    }

    private func stopWaitingAside(_ id: UUID) {
        setAside.removeValue(forKey: id)?.cancel()
        failedInARow.remove(id)
    }

    /// The server is up. What failed while it was not has no reason to wait any longer.
    private func serverAnswered() {
        if pauses > 0 { forgetFailures() } else { failedInARow = [] }
    }

    private func forgetFailures() {
        pauseTask?.cancel()
        pauseTask = nil
        pauses = 0
        for task in setAside.values { task.cancel() }
        setAside = [:]
        failedInARow = []
        stalledId = nil
    }

    /// Lets go of the screens waiting on a write that cannot go out before a retry.
    private func releaseWaiters() {
        for id in waiters.keys where isWaiting(id) { resume(id, with: .queued) }
    }

    private static func retryDelay(after attempts: Int) -> Duration {
        retryDelays[min(max(attempts - 1, 0), retryDelays.count - 1)]
    }

    private func resume(_ id: UUID, with result: SubmitResult) {
        for waiter in waiters.removeValue(forKey: id) ?? [] { waiter.resume(returning: result) }
    }

    private func persist(alongWith copies: [String: Data] = [:]) {
        guard let userId else { return }
        store.savePendingWrites(writes, user: userId, alongWith: copies)
        dropUnusedPhotos()
    }

    /// Deletes the saved photos no queued write will upload: sent, replaced or discarded.
    private func dropUnusedPhotos() {
        guard let userId else { return }
        store.keepPhotos(writes.compactMap(\.profileEdit?.photoFile), user: userId)
    }

    // MARK: - Network

    private func startMonitoring() {
        #if DEBUG
        if OfflineLaunch.isEnabled {
            isOnline = false
            return
        }
        #endif
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.isOnline != online else { return }
                self.isOnline = online
                // A path that says it is up is a reason to try, not a promise: a captive
                // portal looks the same. A failed send just schedules the next retry.
                if online { self.resume() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.splitty.outbox.path"))
        self.monitor = monitor
    }
}

/// One user's saved groups.
struct GroupCache {
    let store: LocalStore
    let userId: Int

    func snapshot(groupId: Int) -> GroupSnapshot? {
        store.value(GroupSnapshot.self, user: userId, key: GroupSnapshot.key(groupId: groupId))
    }

    func save(_ snapshot: GroupSnapshot, groupId: Int) {
        store.set(snapshot, user: userId, key: GroupSnapshot.key(groupId: groupId))
    }

    func remove(groupId: Int) {
        store.removeValue(user: userId, key: GroupSnapshot.key(groupId: groupId))
        store.removeValue(user: userId, key: PlansSnapshot.key(groupId: groupId))
    }

    func plans(groupId: Int) -> PlansSnapshot? {
        store.value(PlansSnapshot.self, user: userId, key: PlansSnapshot.key(groupId: groupId))
    }

    func save(_ plans: PlansSnapshot, groupId: Int) {
        store.set(plans, user: userId, key: PlansSnapshot.key(groupId: groupId))
    }

    /// The saved copies with a write the server has confirmed in them, so it still shows if the
    /// next read fails or never comes. `stored` is the row the server answered with.
    func copies(after write: PendingWrite, stored: Expense?) -> [String: Data] {
        guard let groupId = write.groupId else { return [:] }
        var copies: [String: Data] = [:]
        var moved = write.nets
        if !write.isLeave, var snapshot = snapshot(groupId: groupId) {
            let rows = write.confirmed(in: snapshot.expenses, stored: stored)
            moved = LedgerMath.move(from: snapshot.expenses, to: rows)
            snapshot.expenses = rows
            snapshot.group = snapshot.group.map(write.applied(to:))
            snapshot.group?.netBalanceCents += moved[userId] ?? 0
            snapshot.summary = snapshot.summary.map {
                LedgerMath.projected($0, adding: moved, members: snapshot.group?.members ?? [])
            }
            copies[GroupSnapshot.key(groupId: groupId)] = store.encode(snapshot)
        }
        if var saved = groups {
            if write.isLeave { saved.groups.removeAll { $0.id == groupId } }
            for index in saved.groups.indices where saved.groups[index].id == groupId {
                saved.groups[index] = write.applied(to: saved.groups[index])
                saved.groups[index].netBalanceCents += moved[userId] ?? 0
            }
            copies[GroupsSnapshot.key] = store.encode(saved)
        }
        return copies
    }

    /// `groupId` as this device last read it, for a write whose group is not on screen.
    func group(_ groupId: Int) -> Group? {
        groups?.groups.first { $0.id == groupId } ?? snapshot(groupId: groupId)?.group
    }

    var groups: GroupsSnapshot? {
        store.value(GroupsSnapshot.self, user: userId, key: GroupsSnapshot.key)
    }

    func save(groups: [Group]) {
        store.set(GroupsSnapshot(groups: groups, savedAt: Date()), user: userId, key: GroupsSnapshot.key)
    }
}
