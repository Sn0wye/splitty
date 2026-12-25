import Combine
import Foundation

struct GroupLiveBalance: Equatable {
    let netBalanceCents: Int
    let balancesPending: Bool
}

@MainActor
final class GroupSessionStore: ObservableObject {
    @Published private(set) var current: GroupSession?
    @Published private(set) var signedInUserId: Int?
    var currentGroupId: Int? { current?.groupId }
    private let defaults: UserDefaults
    private var observations: [Int: AnyCancellable] = [:]
    private let dataSource: () -> GroupDataSource
    private var sessions: [Int: GroupSession] = [:]
    private var recentGroupIds: [Int] = []
    private let cacheLimit = 8
    /// Nil leaves every write online-only and keeps nothing on disk, which is what most
    /// tests want. The app passes the shared outbox (ADR 0008).
    let outbox: Outbox?

    init(
        defaults: UserDefaults = .standard,
        dataSource: @escaping () -> GroupDataSource = { .live },
        outbox: Outbox? = nil
    ) {
        self.defaults = defaults
        self.dataSource = dataSource
        self.outbox = outbox
        // The groups list and its banner read the outbox's network state through the store.
        outbox?.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &outboxSubscriptions)
        outbox?.events
            .sink { [weak self] in self?.handle($0) }
            .store(in: &outboxSubscriptions)
    }

    private var outboxSubscriptions: Set<AnyCancellable> = []

    /// Leaving is done once the server says so: only then is what this device kept for the
    /// group deleted.
    private func handle(_ event: OutboxEvent) {
        switch event {
        case .confirmed(let write, _) where write.isLeave:
            if let groupId = write.groupId { remove(groupId) }
        case .groupCreated(let write, let group):
            if let localId = write.groupId { move(localId, to: group) }
        default:
            break
        }
    }

    /// Files a group made here under the id the server gave it. Its session stays the same
    /// one, so whatever is open on it stays open.
    private func move(_ localId: Int, to group: Group) {
        guard let session = sessions.removeValue(forKey: localId) else { return }
        observations[group.id] = observations.removeValue(forKey: localId)
        sessions.updateValue(session, forKey: group.id)?.discard()
        recentGroupIds.removeAll { $0 == group.id }
        recentGroupIds = recentGroupIds.map { $0 == localId ? group.id : $0 }
        session.adopt(group)
        persistCurrentGroup()
    }

    /// Screens opened on a group made here may still hold the id it had then.
    private func currentId(_ groupId: Int) -> Int { outbox?.currentId(groupId) ?? groupId }

    private static func currentGroupKey(userId: Int) -> String { "currentGroupId.\(userId)" }

    func setSignedInUser(_ userId: Int?) {
        guard signedInUserId != userId else { return }
        discard()
        signedInUserId = userId
        outbox?.setUser(userId)
        if let userId,
           let groupId = (defaults.object(forKey: Self.currentGroupKey(userId: userId)) as? Int).map(currentId),
           // A group made here and dropped since.
           groupId >= 0 || outbox?.unsentGroup(groupId) != nil {
            open(groupId).appear()
        }
    }

    func session(for groupId: Int) -> GroupSession? { sessions[currentId(groupId)] }

    /// Groups opened this launch, newest first. Only the cached sessions are remembered.
    var recentlyOpenedGroupIds: [Int] { recentGroupIds.reversed() }

    func liveBalance(for groupId: Int) -> GroupLiveBalance? {
        guard let session = session(for: groupId), let cents = session.netBalanceCents else { return nil }
        return GroupLiveBalance(netBalanceCents: cents, balancesPending: session.balancesPending)
    }

    private func persistCurrentGroup() {
        guard let signedInUserId else { return }
        let key = Self.currentGroupKey(userId: signedInUserId)
        if let currentGroupId { defaults.set(currentGroupId, forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }

    @discardableResult
    func open(_ groupId: Int, seed: Group? = nil) -> GroupSession {
        let groupId = currentId(groupId)
        if let session = sessions[groupId] {
            recentGroupIds.removeAll { $0 == groupId }
            recentGroupIds.append(groupId)
            current = session
            persistCurrentGroup()
            return session
        }
        let session = GroupSession(
            groupId: groupId,
            seed: seed,
            dataSource: dataSource(),
            cache: outbox?.cache,
            outbox: outbox
        )
        sessions[groupId] = session
        observations[groupId] = session.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        recentGroupIds.append(groupId)
        current = session
        persistCurrentGroup()
        if recentGroupIds.count > cacheLimit {
            let oldest = recentGroupIds.removeFirst()
            observations.removeValue(forKey: oldest)
            sessions.removeValue(forKey: oldest)?.discard()
        }
        return session
    }

    /// The group is gone for this member: left, removed, or no longer readable. The copy on
    /// this device goes too, unless there are unsent writes to it: those are the member's to
    /// send or discard (Unsent changes), and are shown from that copy.
    func remove(_ groupId: Int) {
        let groupId = currentId(groupId)
        if outbox?.writes(for: groupId).isEmpty != false { outbox?.cache?.remove(groupId: groupId) }
        observations.removeValue(forKey: groupId)
        sessions.removeValue(forKey: groupId)?.discard()
        recentGroupIds.removeAll { $0 == groupId }
        if current?.groupId == groupId {
            current = nil
            persistCurrentGroup()
        }
    }

    func discard() {
        for session in sessions.values { session.discard() }
        observations.removeAll()
        sessions.removeAll()
        recentGroupIds.removeAll()
        current = nil
    }

    func report(_ write: GroupMoneyWrite, groupId: Int) {
        session(for: groupId)?.report(write)
    }

    /// Detail screens only open inside a live session, so a missing one is an eviction
    /// race rather than a row the server has already lost.
    func delete(_ row: Expense, scope: ExpenseScope? = nil, groupId: Int) -> Task<GroupDeleteOutcome, Never> {
        session(for: groupId)?.delete(row, scope: scope) ?? Task { .failed(L10n.Errors.generic) }
    }
}
