//
//  AppState.swift
//  Splitty
//

import Combine
import SwiftUI

enum AppTab: Int, CaseIterable {
    case groups
    case settings

    var title: String {
        switch self {
        case .groups: L10n.Tabs.groups
        case .settings: L10n.Tabs.settings
        }
    }

    var icon: String {
        switch self {
        case .groups: return "square.grid.2x2"
        case .settings: return "gearshape"
        }
    }
}

enum AddExpenseDestination: Equatable {
    case createGroup
    case expense(Group)

    /// Nil when there are several groups and none is the one in view, such as a pushed
    /// group that has since gone: "+" only lives on a group's screen, so there is nothing
    /// to ask the user to pick from.
    static func resolve(groups: [Group], currentGroupId: Int?) -> AddExpenseDestination? {
        if let currentGroup = groups.first(where: { $0.id == currentGroupId }) {
            return .expense(currentGroup)
        }
        switch groups.count {
        case 0:
            return .createGroup
        case 1:
            return .expense(groups[0])
        default:
            return nil
        }
    }

    static func == (lhs: AddExpenseDestination, rhs: AddExpenseDestination) -> Bool {
        switch (lhs, rhs) {
        case (.createGroup, .createGroup):
            true
        case (.expense(let lhsGroup), .expense(let rhsGroup)):
            lhsGroup.id == rhsGroup.id
        default:
            false
        }
    }
}

/// Shared navigation state: which tab is showing and which group is pushed on the
/// Groups tab's stack.
@MainActor
final class AppState: ObservableObject {
    @Published var selectedTab: AppTab = .groups
    /// The Groups tab's navigation path, as group ids. Holds at most one group: opening
    /// another replaces it, and leaving pops back to the list.
    @Published var groupsPath: [Int] = []
    @Published var groupNotice: String?
    @Published private(set) var exitedGroupId: Int?
    let groupSessions: GroupSessionStore
    private var sessionChanges: AnyCancellable?
    private var goneGroups: AnyCancellable?

    var signedInUserId: Int? { groupSessions.signedInUserId }
    var currentGroupId: Int? { groupSessions.currentGroupId }

    init(groupSessions: GroupSessionStore? = nil) {
        self.groupSessions = groupSessions ?? GroupSessionStore(outbox: .shared)
        sessionChanges = self.groupSessions.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        // A leave sent from Unsent changes, or on its own later, can land while the group is
        // open, and so can discarding a group the server refused to create.
        goneGroups = self.groupSessions.outbox?.events.sink { [weak self] event in
            let gone: PendingWrite? = switch event {
            case .confirmed(let write, _) where write.isLeave: write
            case .dropped(let write) where write.newGroup != nil: write
            default: nil
            }
            guard let self, let id = gone?.groupId, groupsPath.contains(where: { self.currentId($0) == id }) else { return }
            exitGroup(id)
        }
    }

    func setSignedInUser(_ userId: Int?) {
        guard signedInUserId != userId else { return }
        groupSessions.setSignedInUser(userId)
        showGroupList()
    }

    private func currentId(_ groupId: Int) -> Int { groupSessions.outbox?.currentId(groupId) ?? groupId }

    /// A group made on this device keeps the id it was opened under on the path: a new one
    /// would push the same screen again. `groupSessions` follows it to the server's.
    func openGroup(_ id: Int, seed: Group? = nil) {
        groupNotice = nil
        exitedGroupId = nil
        groupSessions.open(id, seed: seed)
        selectedTab = .groups
        groupsPath = [id]
    }

    /// The Groups tab with its list on top, whatever was pushed there.
    func showGroupList() {
        groupsPath = []
        selectedTab = .groups
    }

    func leaveUnavailableGroup(message: String) {
        groupNotice = message
        if let currentGroupId { groupSessions.remove(currentGroupId) }
        showGroupList()
    }

    /// The member left the group, or found out it is gone. While a leave is still waiting to
    /// be sent, the outbox is what hides the group, so a refusal brings it back.
    func exitGroup(_ id: Int, message: String? = nil) {
        groupNotice = message
        exitedGroupId = groupSessions.outbox?.isLeaving(id) == true ? nil : id
        groupSessions.remove(id)
        showGroupList()
    }

    func resolveAddExpenseDestination(
        fetchGroups: () async throws -> [Group]
    ) async throws -> AddExpenseDestination? {
        if let current = groupSessions.current,
           let group = current.group {
            return .resolve(groups: [group], currentGroupId: currentGroupId)
        }
        let saved = groupSessions.outbox?.cache?.groups?.groups ?? []
        let hasSaved = groupSessions.outbox?.shown(saved).isEmpty == false
        var groups: [Group]
        if groupSessions.outbox?.isOnline == false, hasSaved {
            groups = saved
        } else {
            do {
                groups = try await fetchGroups()
            } catch where hasSaved && !error.isCancellation {
                groups = saved
            }
        }
        groups = groupSessions.outbox?.shown(groups) ?? groups
        return .resolve(groups: groups, currentGroupId: currentGroupId)
    }
}
