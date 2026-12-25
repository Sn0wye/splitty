import Combine
import Foundation
import SwiftUI

enum GroupMoneyWrite {
    case expenseCreated(Expense)
    case expenseEdited(Expense)
    /// A "this and following" edit. The server also rewrote or removed the later expenses
    /// the same recurring expense added, so only a refetch can show them.
    case expenseEditedWithFollowing(Expense)
    /// `clientId` matches the payment to the server's row; `queued` says it has not been
    /// sent yet, so its net comes from the outbox until it is (ADR 0008).
    case paymentRecorded(payerId: Int, payeeId: Int, amountCents: Int, date: Date, currentUserId: Int,
                         clientId: UUID? = nil, queued: Bool = false)
    case paymentEdited(id: Int, amountCents: Int, date: Date)
}

enum GroupDeleteOutcome: Equatable {
    case deleted
    case alreadyGone
    case failed(String)

    /// What the screen the delete came from shows; nil when the row is gone either way.
    var failureMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// How a row stands with the server, when this device has a write for it not yet confirmed.
enum RowSyncState: Equatable {
    /// Kept to send; nothing is wrong.
    case waiting
    /// The server refused it in a way only the member can resolve.
    case needsAttention
}

/// One group's observable state and work, independent of a screen's lifetime.
@MainActor
final class GroupSession: ObservableObject {
    /// The group as the server last described it.
    @Published private var serverGroup: GroupDetail?
    @Published private(set) var expenses: [Expense] = []
    @Published private(set) var groupedExpenses: [GroupedExpense] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasLoadedExpenses = false
    private var hasCompletedInitialRead = false
    @Published private(set) var loadFailure: LoadFailure?

    /// A failed delete belongs next to the list, not in place of it: `loadFailure` takes
    /// the timeline's place, which is the right shape for a load that failed and the wrong one for
    /// an action that did.
    @Published private(set) var actionErrorMessage: String?

    /// The group with the changes to it this device has not sent yet.
    var group: GroupDetail? { (outbox?.unsentGroup(groupId) ?? serverGroup).map { outbox?.shown($0) ?? $0 } }

    /// True while the balance worker still owes this group a recomputation, so the header
    /// number is known to predate the last write.
    @Published private(set) var balancesPending = false
    @Published private(set) var latestSummary: GroupBalanceSummary?

    /// The rows the server last answered with, before anything this device adds to them.
    private var serverRows: [Expense] = []
    /// Whether `serverRows` is an answer or a saved copy, rather than nothing yet.
    private var hasServerRows = false
    /// Payments recorded through the server but not in its rows yet, under negative ids.
    private var pendingPayments: [Expense] = []
    private var pendingPaymentIds: Set<Int> { Set(pendingPayments.map(\.id)) }
    private var pendingRows: [Int: PendingRowWrite] = [:]
    private var hiddenDeletionIds: Set<Int> = []
    private var successfulDeletionIds: Set<Int> = []
    private var knownServerIdsAtPaymentWrite: [Int: Set<Int>] = [:]
    private var nextPendingPaymentId = -1
    private var pendingNetAdjustmentCents = 0
    private var needsPostWriteSettlement = false

    private let dataSource: GroupDataSource
    /// Where this group's last snapshot is kept, so it opens without a network.
    private let cache: GroupCache?
    /// The writes made on this device and not confirmed yet (ADR 0008).
    let outbox: Outbox?
    private var outboxSubscriptions: Set<AnyCancellable> = []
    /// The outbox writes this session shows as not yet sent. A write a screen is still
    /// waiting on is not in here: that screen reports it once it knows how it went.
    private var queuedWriteIds: Set<UUID> = []
    /// How those writes move each member's net, worked out from the rows they leave: one the
    /// server has already applied, whose answer was lost, changes nothing in rows read since.
    @Published private var queuedNets: [Int: Int] = [:]
    /// When the rows on screen were read, once a read has failed and they are this device's
    /// copy. Nil while the server's answer is still coming, and once a read succeeds.
    @Published private(set) var savedAt: Date?
    /// When the copy on screen was saved, shown only after a read fails.
    private var shownCopySavedAt: Date?

    /// The refresh this session owns, so a new one can cancel the one it replaces
    /// instead of racing it.
    private var refreshTask: Task<Void, Never>?
    private var balanceWatchTask: Task<Void, Never>?
    private var rowReconciliationTask: Task<Void, Never>?
    private var balanceWatchGeneration = 0

    /// Counts started loads. A load that is no longer the newest publishes nothing:
    /// cancellation is cooperative and a request already past its last suspension point
    /// would otherwise overwrite a fresher snapshot.
    private var loadGeneration = 0

    private enum PendingRowWrite {
        case expense(Expense)
        case payment(Expense)

        var row: Expense {
            switch self {
            case .expense(let row), .payment(let row): row
            }
        }

        func matches(_ stored: Expense) -> Bool {
            let expected = row
            guard stored.type == expected.type,
                  Money.cents(from: stored.amount) == Money.cents(from: expected.amount),
                  stored.date.flatMap(Expense.parseTimestamp) == expected.date.flatMap(Expense.parseTimestamp)
            else { return false }
            switch self {
            case .payment:
                return true
            case .expense:
                return stored.paidBy == expected.paidBy
                    && stored.description == expected.description
                    && stored.category == expected.category
                    && stored.splitMode == expected.splitMode
                    && stored.splits.count == expected.splits.count
                    && expected.splits.allSatisfy { split in
                        stored.splits.contains {
                            $0.userId == split.userId
                                && Money.cents(from: $0.amount) == Money.cents(from: split.amount)
                                && $0.percentage == split.percentage
                        }
                    }
            }
        }

        func isSuperseded(by stored: Expense) -> Bool {
            guard let storedAt = Expense.parseTimestamp(stored.updatedAt),
                  let expectedAt = Expense.parseTimestamp(row.updatedAt)
            else { return false }
            return storedAt > expectedAt
        }
    }

    /// Negative while the group exists only on this device; `adopt` gives it the server's.
    private(set) var groupId: Int
    /// Nothing on the server to read: the outbox holds all there is.
    private var isOnlyHere: Bool { groupId < 0 }
    private var initialLoad: Task<Void, Never>?
    private var finishedInitialLoad = false
    @Published private(set) var summaryFailure: LoadFailure?

    init(
        groupId: Int,
        seed: Group? = nil,
        dataSource: GroupDataSource = .live,
        cache: GroupCache? = nil,
        outbox: Outbox? = nil
    ) {
        self.groupId = groupId
        self.serverGroup = seed
        self.dataSource = dataSource
        self.cache = cache
        self.outbox = outbox
        // The scenario's rows are local, so they are already in hand when the session is
        // made: the first frame shows them instead of a loader waiting for `.task`.
        if PerformanceScenarioLaunch.isEnabled {
            publishPerformanceScenario()
            return
        }
        if isOnlyHere {
            serverGroup = outbox?.unsentGroup(groupId)
            latestSummary = .settled
            hasServerRows = true
            hasLoadedExpenses = true
        }
        if let snapshot = cache?.snapshot(groupId: groupId) {
            restore(snapshot)
            outbox?.recognize(snapshot.expenses)
        }
        // A group whose rows were never read still has its entry in the saved groups list.
        if serverGroup == nil { serverGroup = cache?.groups?.groups.first { $0.id == groupId } }
        if let outbox {
            restoreQueuedWrites(from: outbox)
            outbox.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &outboxSubscriptions)
            outbox.events
                .sink { [weak self] event in
                    guard let self, event.write.groupId == self.groupId else { return }
                    handle(event)
                }
                .store(in: &outboxSubscriptions)
        }
    }

    /// The server created this group as `created`. The rows waiting for it already carry its id,
    /// and the screens open on this session stay as they are.
    func adopt(_ created: Group) {
        groupId = created.id
        serverGroup = created
        publishRows()
        beginRefresh()
    }

    /// A failed read cannot replace balances already on screen, the same rule the timeline
    /// follows.
    func balanceState(currentUserId: Int) -> BalancesDisplayState {
        if let displaySummary { return BalancesDisplayState(summary: displaySummary, currentUserId: currentUserId) }
        if let summaryFailure { return .failed(summaryFailure) }
        return .loading
    }

    /// The signed-in member's net as shown: the server's, plus what this device's unsent
    /// writes will move it by.
    var netBalanceCents: Int? { group.map { $0.netBalanceCents + queuedNetCents } }

    /// The server's simplified debts with this device's unsent writes added and simplified
    /// again, the way the server will once it has them. An estimate while `hasUnsentWrites`.
    var displaySummary: GroupBalanceSummary? {
        guard let latestSummary else { return nil }
        return LedgerMath.projected(latestSummary, adding: queuedNets, members: members)
    }

    /// True while the figures on screen count writes the server has not seen.
    var hasUnsentWrites: Bool { !queuedWrites.isEmpty }

    /// Every write of this group the outbox holds, problems first.
    var unsentWrites: [PendingWrite] {
        let writes = outbox?.writes(for: groupId) ?? []
        return writes.filter { $0.problem != nil } + writes.filter { $0.problem == nil }
    }

    var isOffline: Bool { outbox.map { !$0.isOnline } ?? false }

    func syncState(for expense: Expense) -> RowSyncState? {
        guard let write = write(for: expense) else { return nil }
        return write.problem == nil ? .waiting : .needsAttention
    }

    private var queuedWrites: [PendingWrite] {
        guard let outbox, !queuedWriteIds.isEmpty else { return [] }
        return outbox.writes(for: groupId).filter { queuedWriteIds.contains($0.id) }
    }

    private var queuedNetCents: Int { outbox?.userId.flatMap { queuedNets[$0] } ?? 0 }

    /// The outbox write behind a row: by the id it was created under, then by the row it touches.
    private func write(for expense: Expense) -> PendingWrite? {
        guard let outbox else { return nil }
        if let clientId = expense.clientId, let write = outbox.writes.first(where: { $0.id == clientId }) {
            return write
        }
        return outbox.write(touching: expense.id).flatMap { $0.groupId == groupId ? $0 : nil }
    }

    @discardableResult
    func appear() -> Task<Void, Never> {
        if !finishedInitialLoad {
            if let initialLoad {
                if !hasCompletedInitialRead { return initialLoad }
                initialLoad.cancel()
                finishedInitialLoad = true
                return beginRefresh()
            }
            let task = Task { [weak self] in
                guard let self else { return }
                await loadGroupData()
                finishedInitialLoad = true
            }
            initialLoad = task
            return task
        }
        return beginRefresh()
    }

    func discard() {
        initialLoad?.cancel()
        cancelRefresh()
    }

    @discardableResult
    func record(_ result: SettleUpResult, currentUserId: Int) -> Task<Void, Never> {
        if let id = result.settlementId {
            return report(.paymentEdited(id: id, amountCents: result.amountCents, date: result.date))
        }
        return report(.paymentRecorded(payerId: result.payerId, payeeId: result.payeeId,
                                       amountCents: result.amountCents, date: result.date,
                                       currentUserId: currentUserId,
                                       clientId: result.clientId, queued: result.queued))
    }

    func summaryForSettleUp() async throws -> GroupBalanceSummary {
        try await summary(force: !balancesPending)
    }

    func readSummary() async throws -> GroupBalanceSummary {
        try await summary(force: false)
    }

    func refreshBalances() async {
        guard !isOnlyHere else { return }
        do {
            try await dataSource.requestBalanceRefresh(groupId)
            await refresh()
        } catch {
            if !error.isCancellation { summaryFailure = LoadFailure(error) }
        }
    }

    var members: [GroupMember] { group?.members ?? [] }

    /// Where the expense sheet sends its writes: through the outbox when there is one.
    func expenseFormDataSource() -> ExpenseFormDataSource {
        guard let outbox else { return .live }
        return .queued(outbox: outbox, members: members, currency: currency) { [weak self] id in
            self?.row(id)
        } later: { [weak self] expense in
            RecurringProjection.rows(after: expense, in: self?.expenses ?? [])
        }
    }

    /// Where the settle-up sheet sends a new payment or an edit of one.
    func settleUpDataSource() -> SettleUpDataSource {
        guard let outbox else { return .live }
        return .queued(outbox: outbox, members: members, currency: currency) { [weak self] id in
            self?.row(id)
        }
    }

    /// The plans the server's rows describe, for a group whose plans were never read.
    func plansFromRows() -> PlansSnapshot? {
        guard hasLoadedExpenses else { return nil }
        return PlansSnapshot(plans: RecurringProjection.plans(in: serverRows), savedAt: savedAt ?? shownCopySavedAt ?? Date())
    }

    /// The row on screen for `id`. A row created on this device changes from its local id to
    /// the server's while a screen may still be open on it; `row(for:)` follows it.
    func row(_ id: Int) -> Expense? { expenses.first { $0.id == id } }

    func row(for shown: Expense) -> Expense? {
        row(shown.id) ?? shown.clientId.flatMap { clientId in expenses.first { $0.clientId == clientId } }
    }

    var currency: Currency { group?.currency ?? .usd }

    /// Charts only has something to chart once an expense exists, and asks for one until
    /// then: settlements count in neither group spend nor share.
    var hasExpenses: Bool {
        expenses.contains { $0.type == .expense }
    }

    private func loadGroupData() async {
        isLoading = group == nil
        let generation = await load()
        isLoading = false
        hasCompletedInitialRead = true

        if let generation { startBackgroundWork(generation: generation) }
    }

    /// Pull to refresh returns after the three snapshot reads publish. The balance
    /// watcher keeps working after the refresh spinner stops.
    func refresh() async {
        // The only news a group made here can have is that it was sent.
        if isOnlyHere { outbox?.resume() }
        refreshTask?.cancel()
        let generation = await load()
        if let generation { startBackgroundWork(generation: generation) }
    }

    @discardableResult
    func report(_ write: GroupMoneyWrite) -> Task<Void, Never> {
        cancelRefresh()
        let before = settledRows
        // A write still on this device moves no server figure, so nothing is pending for it:
        // the outbox's estimate covers it until it is sent.
        let queued = markQueued(write)
        if !queued {
            needsPostWriteSettlement = true
            balancesPending = true
        }
        switch write {
        case _ where queued:
            // The outbox's own row for it is what shows.
            break
        case .expenseCreated(let row), .expenseEdited(let row):
            pendingRows[row.id] = .expense(row)
        case .expenseEditedWithFollowing(let row):
            // Shown at once like any saved row, but not held against the refetch: the
            // edit committed with the later rows it rewrote, so the next read is current.
            replaceServerRow(row)
            pendingRows.removeValue(forKey: row.id)
        case .paymentRecorded(let payerId, let payeeId, let amountCents, let date, let currentUserId, let clientId, _):
            if let payer = members.first(where: { $0.userId == payerId }),
               let payee = members.first(where: { $0.userId == payeeId }) {
                insertPendingPayment(
                    payer: payer,
                    payee: payee,
                    amountCents: amountCents,
                    currentUserId: currentUserId,
                    date: date,
                    clientId: clientId
                )
            }
        case .paymentEdited(let id, let amountCents, let date):
            if let old = row(id), old.type == .payment {
                let edit = SettlementUpdateRequest(groupId: groupId, expenseId: id, amountCents: amountCents, date: date)
                pendingRows[id] = .payment(PendingRows.applying(edit, to: old))
            }
        }
        if !queued {
            // The member's own net already moved with a payment, above.
            if case .paymentRecorded = write {
                latestSummary = latestSummary.map {
                    LedgerMath.projected($0, adding: LedgerMath.move(from: before, to: settledRows), members: members)
                }
            } else if hasServerRows {
                holdEstimate(LedgerMath.move(from: before, to: settledRows))
            }
        }
        publishRows()
        return beginRefresh()
    }

    /// Starts a refresh the session owns for callers with nothing to await, such as
    /// group settings, instead of spawning a task nobody can cancel.
    @discardableResult
    func beginRefresh() -> Task<Void, Never> {
        refreshTask?.cancel()
        let task = Task { [weak self] () -> Void in
            await self?.reloadSnapshot()
        }
        refreshTask = task
        return task
    }

    private func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        rowReconciliationTask?.cancel()
        rowReconciliationTask = nil
        balanceWatchTask?.cancel()
        balanceWatchTask = nil
        balanceWatchGeneration += 1
        loadGeneration += 1
    }

    /// Puts a row the server returned in place of the one last read.
    private func replaceServerRow(_ row: Expense) {
        serverRows.removeAll { $0.id == row.id }
        serverRows.append(row)
    }

    private func reloadSnapshot() async {
        guard let generation = await load() else { return }
        startBackgroundWork(generation: generation)
    }

    private func startBackgroundWork(generation: Int) {
        startBalanceWatch()
        rowReconciliationTask?.cancel()
        if !pendingPayments.isEmpty || !pendingRows.isEmpty {
            rowReconciliationTask = Task { [weak self] in
                await self?.reconcilePendingRows(generation: generation)
            }
        }
    }

    private func startBalanceWatch() {
        guard balancesPending, balanceWatchTask == nil else { return }
        balanceWatchGeneration += 1
        let generation = balanceWatchGeneration
        balanceWatchTask = Task { [weak self] in
            await self?.watchBalance(generation: generation)
        }
    }

    private func load() async -> Int? {
        guard !Task.isCancelled else { return nil }
        guard !isOnlyHere else { return nil }
        loadGeneration += 1
        let generation = loadGeneration

        if PerformanceScenarioLaunch.isEnabled {
            publishPerformanceScenario()
            return nil
        }
        async let groupResult = dataSource.group(groupId)
        async let expensesResult = dataSource.expenses(groupId)
        async let summaryResult = dataSource.summary(groupId)

        // Gather before publishing. If SwiftUI cancels its refresh task, none of a
        // three-request snapshot should replace the data already on screen.
        let loadedGroup: GroupDetail?
        let groupError: LoadFailure?
        do {
            loadedGroup = try await groupResult
            groupError = nil
        } catch {
            if error.isCancellation { return nil }
            loadedGroup = nil
            groupError = LoadFailure(error)
        }

        let loadedExpenses: [Expense]?
        let expensesError: LoadFailure?
        do {
            loadedExpenses = try await expensesResult
            expensesError = nil
        } catch {
            if error.isCancellation { return nil }
            loadedExpenses = nil
            expensesError = LoadFailure(error)
        }

        let summary: GroupBalanceSummary?
        let summaryError: LoadFailure?
        do {
            summary = try await summaryResult
            summaryError = nil
        } catch {
            if error.isCancellation { return nil }
            summary = nil
            summaryError = LoadFailure(error)
        }

        // A newer load started while this one was in flight. Its snapshot is the current
        // one, and an older answer arriving late must not replace it.
        guard generation == loadGeneration, !Task.isCancelled else { return nil }
        summaryFailure = summaryError
        save(group: loadedGroup, expenses: loadedExpenses, summary: summary)
        if loadedExpenses == nil, let shownCopySavedAt { savedAt = shownCopySavedAt }

        // A failed background read cannot replace a timeline already on screen.
        loadFailure = hasLoadedExpenses ? nil : (expensesError ?? (group == nil ? groupError : nil))

        if let loadedExpenses {
            publishExpenses(loadedExpenses)
            if !hasLoadedExpenses { hasLoadedExpenses = true }
        }

        let displayedNetCents = serverGroup?.netBalanceCents
        // These requests began together. Even a settled summary may have raced ahead
        // of the group read, so finish a write with a group read after the summary.
        if let summary {
            latestSummary = summary
        }
        balancesPending = (summary?.balancesPending ?? balancesPending) || needsPostWriteSettlement
        if var loadedGroup {
            if balancesPending,
               pendingNetAdjustmentCents != 0,
               let displayedNetCents
            {
                // The pending flag cannot say whether this snapshot already includes our
                // payment. Keep the locally-correct displayed number instead of risking a
                // second adjustment or restoring the known-stale server value.
                loadedGroup.netBalanceCents = displayedNetCents
            } else if !balancesPending {
                pendingNetAdjustmentCents = 0
            }
            serverGroup = loadedGroup
        }

        // Last, so what it settles is counted against these rows and figures.
        if let loadedExpenses { outbox?.recognize(loadedExpenses) }
        return generation
    }

    // MARK: - This device's copy

    /// What a read returned, kept so the group opens without a network. A read that failed
    /// keeps the part it had before.
    private func save(group loadedGroup: GroupDetail?, expenses loadedExpenses: [Expense]?, summary: GroupBalanceSummary?) {
        guard let cache, loadedGroup != nil || loadedExpenses != nil || summary != nil else { return }
        let previous = cache.snapshot(groupId: groupId)
        guard let expenses = loadedExpenses ?? previous?.expenses else { return }
        cache.save(GroupSnapshot(
            group: loadedGroup ?? previous?.group,
            expenses: expenses,
            summary: summary ?? previous?.summary,
            savedAt: loadedExpenses == nil ? previous?.savedAt ?? Date() : Date()
        ), groupId: groupId)
        if loadedExpenses != nil {
            savedAt = nil
            shownCopySavedAt = nil
        }
    }

    /// Shows the copy this device kept, before any read. The seed from the groups list is
    /// newer than the copy's group, so it wins.
    private func restore(_ snapshot: GroupSnapshot) {
        if serverGroup == nil { serverGroup = snapshot.group }
        latestSummary = snapshot.summary
        publishExpenses(snapshot.expenses)
        hasLoadedExpenses = true
        shownCopySavedAt = snapshot.savedAt
    }

    /// Shows every write the outbox still holds for this group, as it was shown when it was
    /// made: a session opened later, or after a relaunch, picks up where the last one was.
    private func restoreQueuedWrites(from outbox: Outbox) {
        queuedWriteIds = Set(outbox.writes(for: groupId).filter { !$0.changes.isEmpty }.map(\.id))
        if !queuedWriteIds.isEmpty { publishRows() }
    }

    /// Whether `write` is one the outbox is still holding, and if so, remembers it so its
    /// estimate shows until the outbox says how it went.
    private func markQueued(_ write: GroupMoneyWrite) -> Bool {
        guard let outbox else { return false }
        switch write {
        case .expenseCreated(let row), .expenseEdited(let row), .expenseEditedWithFollowing(let row):
            return markQueued(touching: row)
        case .paymentEdited(let id, _, _):
            return row(id).map(markQueued(touching:)) ?? false
        case .paymentRecorded(_, _, _, _, _, let clientId, let queued):
            guard queued, let clientId, outbox.writes.contains(where: { $0.id == clientId }) else { return false }
            queuedWriteIds.insert(clientId)
            return true
        }
    }

    private func markQueued(touching row: Expense) -> Bool {
        guard let queued = write(for: row) else { return false }
        queuedWriteIds.insert(queued.id)
        // An edit can wait behind the create of its own row, which is the write found above.
        if let newest = outbox?.write(touching: row.id) { queuedWriteIds.insert(newest.id) }
        return true
    }

    private func handle(_ event: OutboxEvent) {
        let write = event.write
        // The group's name, currency or members. `group` shows it from the outbox until it is
        // confirmed, and from here on until a read returns it.
        if write.changes.isEmpty {
            if case .confirmed = event {
                serverGroup = serverGroup.map(write.applied(to:))
                beginRefresh()
            }
            return
        }
        if case .changed = event {
            if queuedWriteIds.contains(write.id) { publishRows() }
            return
        }
        // A write a screen was still waiting on is that screen's to report.
        guard queuedWriteIds.remove(write.id) != nil else { return }

        switch event {
        case .confirmed(_, let stored):
            // The server has it now but its figures may not yet: hold the estimate the
            // way a payment made online is held, until the next settled read.
            let before = settledRows
            keep(write, stored: stored)
            holdEstimate(hasServerRows ? LedgerMath.move(from: before, to: settledRows) : write.nets)
            needsPostWriteSettlement = true
            balancesPending = true
        case .groupCreated:
            break
        case .dropped:
            switch write.problem {
            // A delete wins: the row is not coming back, whatever is done with the edit.
            case .deletedElsewhere: hideDeleted(Set(write.changes.map(\.id)))
            case .conflict(let theirs): replaceServerRow(theirs)
            default: break
            }
        case .changed:
            break
        }
        publishRows()
        beginRefresh()
    }

    /// Moves the figures on screen by a write the server has, until a settled read returns them.
    private func holdEstimate(_ moved: [Int: Int]) {
        if let me = outbox?.userId, let mine = moved[me], mine != 0 {
            serverGroup?.netBalanceCents += mine
            pendingNetAdjustmentCents += mine
        }
        latestSummary = latestSummary.map { LedgerMath.projected($0, adding: moved, members: members) }
    }

    /// Shows what a write the server has now applied left behind, until a read returns it.
    private func keep(_ write: PendingWrite, stored: Expense?) {
        switch write.action {
        case .createExpense, .editExpense:
            if let stored { pendingRows[stored.id] = .expense(stored) }
        case .settle, .editSettlement:
            if let stored { pendingRows[stored.id] = .payment(stored) }
        case .editFollowing:
            // Not held against the read, for the reason `expenseEditedWithFollowing` is not.
            serverRows = write.confirmed(in: serverRows, stored: stored)
            for change in write.changes { pendingRows.removeValue(forKey: change.id) }
        case .deleteExpense, .deleteSettlement, .deleteFollowing:
            let left = Set(RecurringProjection.applying(write, to: serverRows).map(\.id))
            hideDeleted(Set(serverRows.map(\.id)).subtracting(left).union(write.changes.map(\.id)))
        case .createGroup, .editGroup, .leaveGroup, .removeMember, .editProfile:
            break
        }
    }

    /// Keeps rows the server has deleted off the list until a read no longer returns them.
    private func hideDeleted(_ ids: Set<Int>) {
        hiddenDeletionIds.formUnion(ids)
        successfulDeletionIds.formUnion(ids)
        for id in ids { pendingRows.removeValue(forKey: id) }
    }

    private func publishExpenses(_ loadedExpenses: [Expense]) {
        serverRows = loadedExpenses
        hasServerRows = true
        for (id, pending) in Array(pendingRows) {
            if let stored = loadedExpenses.first(where: { $0.id == id }),
               pending.matches(stored) || pending.isSuperseded(by: stored) {
                pendingRows.removeValue(forKey: id)
            }
        }
        var availableRows = loadedExpenses.filter { $0.type == .payment }
        pendingPayments.removeAll { pending in
            let knownIds = knownServerIdsAtPaymentWrite[pending.id] ?? []
            guard let index = availableRows.firstIndex(where: { stored in
                // The id it was sent under is exact; the shape below is a guess for a
                // payment recorded without one.
                if let clientId = pending.clientId { return stored.clientId == clientId }
                return !knownIds.contains(stored.id)
                    && stored.paidBy == pending.paidBy
                    && stored.amount == pending.amount
                    && stored.date.flatMap(Expense.parseTimestamp)
                        == pending.date.flatMap(Expense.parseTimestamp)
                    && Set(stored.splits.map(\.userId)) == Set(pending.splits.map(\.userId))
            }) else { return false }
            availableRows.remove(at: index)
            knownServerIdsAtPaymentWrite.removeValue(forKey: pending.id)
            return true
        }
        publishRows()

        let serverIds = Set(loadedExpenses.map(\.id))
        let confirmedAbsent = successfulDeletionIds.filter { !serverIds.contains($0) }
        hiddenDeletionIds.subtract(confirmedAbsent)
        successfulDeletionIds.subtract(confirmedAbsent)
    }

    /// The server's rows, then what it has confirmed but not returned yet.
    private var settledRows: [Expense] {
        var rows = serverRows.filter { pendingRows[$0.id] == nil }
        rows += pendingRows.values.map(\.row).sorted { $0.id < $1.id }
        rows += pendingPayments
        rows.removeAll { hiddenDeletionIds.contains($0.id) }
        return rows
    }

    /// The timeline: `settledRows`, then each write still on this device, in the order it was made.
    private func publishRows() {
        let settled = settledRows
        let queued = queuedWrites
        let rows = queued.reduce(settled) { RecurringProjection.applying(named($1), to: $0) }
        let nets = queued.isEmpty ? [:]
            // With no rows to compare, each write says what it changes itself.
            : hasServerRows ? LedgerMath.move(from: settled, to: rows)
            : queued.reduce(into: [:]) { $0 = LedgerMath.adding($0, $1.nets) }
        if nets != queuedNets { queuedNets = nets }
        guard rows != expenses else { return }

        let grouped = Expense.groupExpensesByDate(rows)
        guard hasLoadedExpenses else {
            expenses = rows
            groupedExpenses = grouped
            return
        }
        // Rows already on screen stay put: the fresh read changes only those that
        // differ, and new rows slide in rather than the list redrawing.
        withAnimation(.snappy) {
            expenses = rows
            groupedExpenses = grouped
        }
    }

    /// `write` with its people named. A payment queued by a version that built its row without
    /// the members carries their ids only.
    private func named(_ write: PendingWrite) -> PendingWrite {
        guard case .settle(let draft, let row) = write.action, row.peer?.name.isEmpty == true else { return write }
        var write = write
        write.action = .settle(draft, row: PendingRows.payment(
            draft, payerId: row.paidBy, id: row.id, groupId: groupId, clientId: write.id,
            members: members, now: write.createdAt
        ))
        return write
    }

    private func publishPerformanceScenario() {
        if serverGroup == nil {
            serverGroup = PerformanceScenarios.groups.first { $0.id == groupId }
                ?? PerformanceScenarios.groups[0]
        }
        publishExpenses(PerformanceScenarios.timeline)
        if !hasLoadedExpenses { hasLoadedExpenses = true }
        if loadFailure != nil { loadFailure = nil }
    }

    private func summary(force: Bool) async throws -> GroupBalanceSummary {
        if !force || isOnlyHere, let latestSummary { return latestSummary }
        let summary: GroupBalanceSummary
        do {
            summary = try await dataSource.summary(groupId)
            summaryFailure = nil
        } catch {
            if !error.isCancellation { summaryFailure = LoadFailure(error) }
            throw error
        }
        latestSummary = summary
        balancesPending = summary.balancesPending || needsPostWriteSettlement
        if balancesPending { startBalanceWatch() }
        return summary
    }

    private func watchBalance(generation: Int) async {
        defer {
            if generation == balanceWatchGeneration { balanceWatchTask = nil }
        }
        let pendingCleared = await BalanceRefreshPolicy.waitUntilPendingClears(
            groupId: groupId,
            balancesPending: true,
            fetch: dataSource.summary,
            wait: dataSource.waitForBalanceRetry
        ) { [weak self] summary in
            guard let self, generation == balanceWatchGeneration else { return false }
            latestSummary = summary
            summaryFailure = nil
            return true
        }
        guard pendingCleared else { return }

        var retryIndex = 0
        while generation == balanceWatchGeneration {
            do {
                let refreshedGroup = try await dataSource.group(groupId)
                guard generation == balanceWatchGeneration else { return }

                pendingNetAdjustmentCents = 0
                needsPostWriteSettlement = false
                serverGroup = refreshedGroup
                balancesPending = false
                return
            } catch {
                if error.isCancellation { return }
            }

            let delay = BalanceRefreshPolicy.retryDelays[
                min(retryIndex, BalanceRefreshPolicy.retryDelays.count - 1)
            ]
            retryIndex += 1

            do {
                try await dataSource.waitForBalanceRetry(delay)
            } catch {
                if error.isCancellation { return }
            }
        }
    }

    /// A newer load takes over this retry when pull to refresh cancels its predecessor.
    /// The expense endpoint may lag the settled summary and group reads.
    private func reconcilePendingRows(generation: Int) async {
        var retryIndex = 0
        while (!pendingPayments.isEmpty || !pendingRows.isEmpty), generation == loadGeneration {
            do {
                let settledExpenses = try await dataSource.expenses(groupId)
                guard generation == loadGeneration else { return }
                publishExpenses(settledExpenses)
            } catch {
                if error.isCancellation { return }
            }
            guard !pendingPayments.isEmpty || !pendingRows.isEmpty else { return }
            let delay = BalanceRefreshPolicy.retryDelays[
                min(retryIndex, BalanceRefreshPolicy.retryDelays.count - 1)
            ]
            retryIndex += 1
            do {
                try await dataSource.waitForBalanceRetry(delay)
            } catch {
                if error.isCancellation { return }
            }
        }
    }

    /// The settle route returns no row, so make the one piece of UI it cannot return. Its
    /// negative id keeps navigation and deletion away from a resource that does not exist.
    private func insertPendingPayment(
        payer: GroupMember,
        payee: GroupMember,
        amountCents: Int,
        currentUserId: Int,
        date: Date? = nil,
        clientId: UUID? = nil,
        now: Date = Date()
    ) {
        let id = nextPendingPaymentId
        nextPendingPaymentId -= 1
        let timestamp = ExpenseService.timestamp(from: now)
        let payerUser = Self.user(from: payer, timestamp: timestamp)
        let payeeUser = Self.user(from: payee, timestamp: timestamp)
        let amount = Money.amount(cents: amountCents)

        let payment = Expense(
            id: id,
            groupId: groupId,
            paidBy: payer.userId,
            amount: amount,
            // Server-owned data, not copy: BalanceService writes this exact English
            // string and the refresh overwrites whatever we put here. The row title
            // is localized at render time instead.
            description: "Payment to \(payee.name)",
            type: .payment,
            category: .payment,
            splitMode: nil,
            date: date.map(ExpenseService.timestamp(from:)),
            createdAt: timestamp,
            updatedAt: timestamp,
            paidByUser: payerUser,
            splits: [
                ExpenseSplit(id: id * 10, expenseId: id, userId: payer.userId, amount: amount, percentage: nil, user: payerUser),
                ExpenseSplit(id: id * 10 - 1, expenseId: id, userId: payee.userId, amount: -amount, percentage: nil, user: payeeUser)
            ],
            clientId: clientId
        )

        knownServerIdsAtPaymentWrite[id] = Set(expenses.filter { $0.id > 0 }.map(\.id))
        pendingPayments.append(payment)
        // Paying raises the current user's net, being paid lowers it, and a payment between
        // two others leaves it alone.
        let netChange = payer.userId == currentUserId ? amountCents
            : payee.userId == currentUserId ? -amountCents : 0
        pendingNetAdjustmentCents += netChange
        serverGroup?.netBalanceCents += netChange
        balancesPending = true
    }

    /// Whether `expense` is a payment the server recorded but has not returned yet, so there
    /// is no row to open. One still waiting in the outbox is not: it can be changed there.
    func isPendingPayment(_ expense: Expense) -> Bool {
        pendingPaymentIds.contains(expense.id)
    }

    private static func user(from member: GroupMember, timestamp: String) -> User {
        User(
            id: member.userId,
            name: member.name,
            email: member.email,
            avatarURL: member.avatarUrl.isEmpty ? nil : URL(string: member.avatarUrl),
            createdAt: timestamp,
            updatedAt: timestamp
        )
    }

    /// Deletes an expense or a settlement, whichever the row is. They do not share a route:
    /// the expense route refuses payment rows rather than branching on a type the client
    /// never sent.
    ///
    /// `scope` matters only for an expense a recurring expense added. `.following` also
    /// takes the later expenses the same recurring expense added off the list at once,
    /// since the server deletes them with this one.
    func delete(_ expense: Expense, scope: ExpenseScope? = nil) -> Task<GroupDeleteOutcome, Never> {
        // Asked about a row that has since got its real id.
        let expense = row(for: expense) ?? expense
        let scope = expense.isRecurring ? scope : nil
        if expense.id < 0 {
            // A row that exists only on this device goes with the write behind it.
            guard let outbox, let write = write(for: expense) else {
                return Task { .failed(L10n.Errors.generic) }
            }
            guard !outbox.isSending(write) else { return Task { .failed(L10n.Sync.stillSending) } }
        }
        let later = scope == .following ? RecurringProjection.rows(after: expense, in: expenses) : []
        let removedIds = Set([expense.id] + later.map(\.id))
        actionErrorMessage = nil
        cancelRefresh()
        hiddenDeletionIds.formUnion(removedIds)
        publishRows()

        return Task { [weak self] in
            guard let self else { return .failed(L10n.Errors.generic) }
            var outcome = GroupDeleteOutcome.deleted
            do {
                if let outbox {
                    let write = PendingWrite(
                        id: UUID(),
                        groupId: groupId,
                        action: expense.type == .payment ? .deleteSettlement(base: expense)
                            : scope == .following ? .deleteFollowing(base: expense, later: later)
                            : .deleteExpense(base: expense)
                    )
                    switch await outbox.submit(write) {
                    case .confirmed:
                        break
                    case .queued:
                        // Hidden by the outbox's write until it is sent; nothing on the
                        // server moved yet.
                        hiddenDeletionIds.subtract(removedIds)
                        queuedWriteIds.insert(write.id)
                        publishRows()
                        startBackgroundWork(generation: loadGeneration)
                        return .deleted
                    case .refused(let error):
                        throw error
                    }
                } else {
                    switch expense.type {
                    case .expense:
                        try await dataSource.deleteExpense(groupId, expense.id, scope)
                    case .payment:
                        try await dataSource.deletePayment(groupId, expense.id)
                    }
                }
            } catch {
                if !error.isAlreadyGone {
                    hiddenDeletionIds.subtract(removedIds)
                    publishRows()
                    if !error.isCancellation { actionErrorMessage = error.displayMessage }
                    startBackgroundWork(generation: loadGeneration)
                    return .failed(error.displayMessage)
                }
                outcome = .alreadyGone
            }
            needsPostWriteSettlement = true
            balancesPending = true
            hiddenDeletionIds.subtract(removedIds)
            let before = settledRows
            hideDeleted(removedIds)
            // Rows that were already gone may be out of the server's figures too.
            if outcome == .deleted { holdEstimate(LedgerMath.move(from: before, to: settledRows)) }
            publishRows()
            beginRefresh()
            return outcome
        }
    }
}
