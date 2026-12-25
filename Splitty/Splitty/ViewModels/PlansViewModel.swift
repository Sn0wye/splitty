//
//  PlansViewModel.swift
//  Splitty
//

import Foundation

struct PlansDataSource {
    var recurringPlans: (Int) async throws -> [RecurringPlan]
    /// The answer this device kept from the last time, for when there is no network.
    var saved: @MainActor (Int) -> PlansSnapshot? = { _ in nil }
    var save: @MainActor (Int, PlansSnapshot) -> Void = { _, _ in }
    /// The group's writes not sent yet, which the plans are shown with.
    var queued: @MainActor (Int) -> [PendingWrite] = { _ in [] }

    /// Reads the server, keeping each answer on disk. A group whose plans were never read
    /// shows the ones its rows describe.
    @MainActor
    static func live(session: GroupSession) -> PlansDataSource {
        let cache = session.outbox?.cache
        // The session's own id, not the one asked for: a group made here gets another while
        // Plans is open. Until then the server has none of its plans.
        return PlansDataSource(
            recurringPlans: { _ in
                let groupId = session.groupId
                return groupId < 0 ? [] : try await GroupService.shared.getRecurringPlans(groupId: groupId)
            },
            saved: { _ in cache?.plans(groupId: session.groupId) ?? session.plansFromRows() },
            save: { _, plans in
                if session.groupId >= 0 { cache?.save(plans, groupId: session.groupId) }
            },
            queued: { _ in session.unsentWrites }
        )
    }
}

/// Backs the Plans screen for one group. Each section loads on its own; Installments, the
/// group's active recurring expenses, is the first.
@MainActor
final class PlansViewModel: ObservableObject {
    enum InstallmentsState: Equatable {
        case loading
        case loaded([RecurringPlan])
        case empty
        case failed(LoadFailure)
    }

    let groupId: Int

    @Published private(set) var installments: InstallmentsState = .loading

    /// When the plans on screen were read, once a read has failed and they are this device's
    /// copy.
    @Published private(set) var savedAt: Date?

    /// The server's last answer, before the writes still on this device.
    private var snapshot: PlansSnapshot?
    private let dataSource: PlansDataSource
    /// A load that is no longer the newest publishes nothing.
    private var loadGeneration = 0

    init(groupId: Int, dataSource: PlansDataSource) {
        self.groupId = groupId
        self.dataSource = dataSource
    }

    /// Shows the copy this device kept until the server answers, and keeps showing it when
    /// the read fails.
    func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        if snapshot == nil { snapshot = dataSource.saved(groupId) }
        if snapshot == nil {
            installments = .loading
        } else if installments == .loading || !dataSource.queued(groupId).isEmpty {
            // Not after a write has just been sent: the copy predates it, and the answer on
            // its way does not.
            publish()
        }
        do {
            let plans = PlansSnapshot(plans: try await dataSource.recurringPlans(groupId), savedAt: Date())
            guard generation == loadGeneration else { return }
            snapshot = plans
            dataSource.save(groupId, plans)
            savedAt = nil
            publish()
        } catch {
            guard generation == loadGeneration, !error.isCancellation else { return }
            if let snapshot {
                savedAt = snapshot.savedAt
                publish()
            } else {
                installments = .failed(LoadFailure(error))
            }
        }
    }

    private func publish() {
        guard let snapshot else { return }
        let plans = RecurringProjection.applying(dataSource.queued(groupId), to: snapshot.plans)
        installments = plans.isEmpty ? .empty : .loaded(plans)
    }
}
