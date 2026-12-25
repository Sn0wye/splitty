//
//  GroupsViewModel.swift
//  Splitty
//
//  Created by Snowye on 06/02/25.
//

import Combine
import SwiftUI

struct CurrencyBalance: Equatable {
    let currency: Currency
    /// Positive when owed.
    let cents: Int
}

/// What the groups header shows when at least one currency is not settled: one line for
/// the primary currency and the rest folded behind a count.
struct OverallSummary: Equatable {
    let primary: CurrencyBalance
    let others: [CurrencyBalance]
}

@MainActor
class GroupsViewModel: ObservableObject {
    /// The groups as last read. `groups` is what the list shows.
    @Published private var readGroups: [Group] = []
    /// The groups with this device's unsent changes to them and the ones it has not sent yet,
    /// without the ones being left.
    var groups: [Group] {
        get {
            guard let outbox else { return readGroups }
            let nets = unsentNets(in: outbox)
            let shown = outbox.shown(readGroups).map { group in
                var group = group
                group.netBalanceCents += nets[group.id] ?? 0
                return group
            }
            guard outbox.writes.contains(where: { $0.newGroup != nil }) else { return shown }
            return Group.recentFirst(shown, recentlyOpened: recentlyOpened)
        }
        set { readGroups = newValue }
    }
    /// Set only while there is no list to show; stays up during a retry, whose button spins.
    @Published private(set) var failure: LoadFailure?
    @Published var isLoading = false
    /// When the list on screen was read, while it is this device's copy because the latest
    /// read failed. Nil once a read succeeds.
    @Published private(set) var savedAt: Date?
    /// When the list on screen was saved, shown only once a read fails.
    private var shownCopySavedAt: Date?
    private var prefetchTask: Task<Void, Never>?
    private let fetchGroups: () async throws -> [Group]

    private var outbox: Outbox?
    private var outboxEvents: AnyCancellable?
    /// The groups opened this launch, newest first, as of the last load.
    private var recentlyOpened: [Int] = []
    /// How the unsent writes move the member's net in each group, with the queue it was worked
    /// out from. Reading a group's saved rows is too slow to do on every render.
    private var unsentNets: (writes: [PendingWrite], cents: [Int: Int]) = ([], [:])
    /// What the server confirmed while a read was out, whose answer may predate it.
    private var confirmedSinceRead: [([Group]) -> [Group]] = []
    private var heldNets: [Int: HeldNet] = [:]

    /// The member's net in a group after a confirmed write, and the ones shown before it.
    private struct HeldNet {
        let cents: Int
        let past: Set<Int>
        let confirmedAt: Date
    }

    init(fetchGroups: @escaping () async throws -> [Group] = { try await GroupService.shared.getGroups() }) {
        self.fetchGroups = fetchGroups
    }

    /// One net per currency, in the order the list first shows each. Amounts in different
    /// currencies are never added together (ADR 0007), and a currency that nets to zero is
    /// left out, so an empty list means everything is settled. Nil distinguishes an empty
    /// groups list from a real, all-settled total.
    var overallBalances: [CurrencyBalance]? {
        guard !groups.isEmpty else { return nil }
        var order: [Currency] = []
        var nets: [Currency: Int] = [:]
        for group in groups {
            if nets[group.currency] == nil { order.append(group.currency) }
            nets[group.currency, default: 0] += group.netBalanceCents
        }
        return order.compactMap { currency in
            let cents = nets[currency] ?? 0
            return cents == 0 ? nil : CurrencyBalance(currency: currency, cents: cents)
        }
    }

    /// The primary currency is the one most of the groups are in, counting every group,
    /// settled or not: it is the currency the person lives in, so its net is the figure they
    /// came for. A tie goes to the currency that appears first in the list, which is the
    /// order `overallBalances` already has. Nil when there are no groups or every currency
    /// nets to zero; callers read `overallBalances` to tell those two apart.
    var overallSummary: OverallSummary? {
        guard let balances = overallBalances, !balances.isEmpty else { return nil }
        var groupCounts: [Currency: Int] = [:]
        for group in groups { groupCounts[group.currency, default: 0] += 1 }
        let primaryIndex = balances.indices.max { lhs, rhs in
            let lhsCount = groupCounts[balances[lhs].currency] ?? 0
            let rhsCount = groupCounts[balances[rhs].currency] ?? 0
            // `max` keeps the earlier element on a tie only when the later is not greater,
            // so compare the index the other way round to prefer the earlier one.
            return lhsCount != rhsCount ? lhsCount < rhsCount : lhs > rhs
        } ?? 0
        var others = balances
        let primary = others.remove(at: primaryIndex)
        return OverallSummary(primary: primary, others: others)
    }

    /// `id` as last read, shown or not.
    func group(_ id: Int) -> Group? { readGroups.first { $0.id == id } }

    func removeGroup(id: Int) {
        readGroups.removeAll { $0.id == id }
    }

    /// The saved rows changed, so the estimate made from them may have too.
    private func forgetUnsentNets() {
        guard !unsentNets.writes.isEmpty else { return }
        objectWillChange.send()
        unsentNets = ([], [:])
    }

    private func unsentNets(in outbox: Outbox) -> [Int: Int] {
        if unsentNets.writes != outbox.writes {
            unsentNets = (outbox.writes, outbox.unsentNets())
        }
        return unsentNets.cents
    }

    /// Shows the unsent changes in `outbox` on the list, and keeps each one the server confirms.
    func follow(_ outbox: Outbox?) {
        guard let outbox, self.outbox !== outbox else { return }
        self.outbox = outbox
        outboxEvents = outbox.events.sink { [weak self, weak outbox] event in
            guard let self, let outbox else { return }
            if case .confirmed(let write, _) = event, !write.changes.isEmpty {
                return hold(write, in: outbox)
            }
            guard let change = change(by: event) else { return }
            confirmedSinceRead.append(change)
            readGroups = change(readGroups)
        }
    }

    /// What `event` does to the list, if anything.
    private func change(by event: OutboxEvent) -> (([Group]) -> [Group])? {
        switch event {
        case .confirmed(let write, _) where write.isLeave:
            return { $0.filter { $0.id != write.groupId } }
        case .confirmed(let write, _) where write.changes.isEmpty:
            return { $0.map(write.applied(to:)) }
        case .groupCreated(_, let group):
            return { groups in groups.contains { $0.id == group.id } ? groups : groups + [group] }
        default:
            return nil
        }
    }
    
    /// Shows the net `write` leaves. The server works its balances out after it answers a write,
    /// so a read right behind one can return a figure from before it.
    private func hold(_ write: PendingWrite, in outbox: Outbox) {
        // The saved list already counts it, from the rows the server has now.
        guard let index = readGroups.firstIndex(where: { $0.id == write.groupId }),
              let saved = outbox.cache?.groups?.groups.first(where: { $0.id == write.groupId })
        else { return }
        let id = saved.id, before = readGroups[index].netBalanceCents
        guard saved.netBalanceCents != before else { return }
        readGroups[index].netBalanceCents = saved.netBalanceCents
        heldNets[id] = HeldNet(
            cents: saved.netBalanceCents, past: (heldNets[id]?.past ?? []).union([before]), confirmedAt: Date()
        )
    }

    /// `group` as read, with the held net while the server still returns one from before it.
    private func settled(_ group: Group) -> Group {
        guard let held = heldNets[group.id], held.past.contains(group.netBalanceCents),
              Date().timeIntervalSince(held.confirmedAt) < 60
        else {
            heldNets[group.id] = nil
            return group
        }
        var group = group
        group.netBalanceCents = held.cents
        return group
    }

    private func confirmedSinceRead(appliedTo groups: [Group]) -> [Group] {
        confirmedSinceRead.reduce(groups) { $1($0) }
    }

    /// Most recently active first (`Group.recentFirst`). `recentlyOpened` is the session
    /// store's groups opened this launch, newest first.
    ///
    /// With a `cache`, the saved list shows at once and stays when the read fails, and every
    /// group's rows are saved so it opens offline (ADR 0008).
    func loadGroups(recentlyOpened: [Int] = [], cache: GroupCache? = nil) async {
        if PerformanceScenarioLaunch.isEnabled {
            groups = Group.recentFirst(PerformanceScenarios.groups, recentlyOpened: recentlyOpened)
            return
        }
        self.recentlyOpened = recentlyOpened
        if readGroups.isEmpty, let saved = cache?.groups {
            groups = Group.recentFirst(saved.groups, recentlyOpened: recentlyOpened)
            shownCopySavedAt = saved.savedAt
        }
        isLoading = true
        defer { isLoading = false }
        confirmedSinceRead = []
        do {
            let loaded = confirmedSinceRead(appliedTo: try await fetchGroups()).map(settled)
            groups = Group.recentFirst(loaded, recentlyOpened: recentlyOpened)
            failure = nil
            savedAt = nil
            shownCopySavedAt = nil
            if let cache {
                cache.save(groups: loaded)
                prefetch(loaded, into: cache)
            }
        } catch {
            if error.isCancellation { return }
            // The saved list is still the best answer there is; the banner says how old it is.
            if let shownCopySavedAt { savedAt = shownCopySavedAt }
            failure = savedAt == nil || groups.isEmpty ? LoadFailure(error) : nil
        }
    }

    /// Saves the rows of every group this device has no current copy of, one group at a time,
    /// so a group never opened this launch still opens offline. Reads the expense list and
    /// the summary only: `GET group` catches recurring expenses up (ADR 0006), which opening
    /// the group already does, and the list row carries the group itself.
    private func prefetch(_ groups: [Group], into cache: GroupCache) {
        prefetchTask?.cancel()
        prefetchTask = Task {
            for group in groups {
                if Task.isCancelled { return }
                if let saved = cache.snapshot(groupId: group.id), saved.isCurrent(for: group),
                   // A write whose answer was lost: these rows say whether it landed.
                   outbox?.isUncertain(group.id) != true {
                    continue
                }
                let before = cache.snapshot(groupId: group.id)
                guard let expenses = try? await ExpenseService.shared.getExpenses(groupId: group.id) else { return }
                let summary = try? await GroupService.shared.getBalanceSummary(groupId: group.id)
                if Task.isCancelled { return }
                // A session that read the group in the meantime saved something newer, and a write
                // confirmed in the meantime may not be in these rows.
                if let saved = cache.snapshot(groupId: group.id),
                   saved.savedAt != before?.savedAt || saved.expenses != before?.expenses {
                    continue
                }
                cache.save(GroupSnapshot(group: group, expenses: expenses, summary: summary, savedAt: Date()), groupId: group.id)
                outbox?.recognize(expenses)
                forgetUnsentNets()
            }
        }
    }
}
