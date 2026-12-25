import Foundation
import Testing
@testable import Splitty

struct AddExpenseDestinationTests {
    @Test func noGroupsOffersGroupCreation() {
        #expect(AddExpenseDestination.resolve(groups: [], currentGroupId: nil) == .createGroup)
    }

    @Test func oneGroupOpensItsExpenseSheet() {
        let group = makeGroup(id: 7)

        #expect(AddExpenseDestination.resolve(groups: [group], currentGroupId: nil) == .expense(group))
    }

    @Test func anOpenGroupWinsWhenSeveralGroupsExist() {
        let first = makeGroup(id: 7)
        let open = makeGroup(id: 9)

        #expect(AddExpenseDestination.resolve(groups: [first, open], currentGroupId: open.id) == .expense(open))
    }

    @Test func aStoredGroupThatIsNoLongerAvailableDoesNotOpen() {
        let groups = [makeGroup(id: 7), makeGroup(id: 9)]

        #expect(AddExpenseDestination.resolve(groups: groups, currentGroupId: 100) == nil)
    }

    // MARK: - Without a network

    @MainActor
    @Test func theSavedGroupsAreUsedWhenTheGroupsCannotBeRead() async throws {
        let group = makeGroup(id: 7)
        let state = appState(saved: [group])

        let destination = try await state.resolveAddExpenseDestination {
            throw APIError.networkError(URLError(.cannotConnectToHost))
        }

        #expect(destination == .expense(group))
    }

    @MainActor
    @Test func withNothingSavedTheFailureIsReported() async {
        let state = appState(saved: [])

        await #expect(throws: APIError.self) {
            _ = try await state.resolveAddExpenseDestination {
                throw APIError.networkError(URLError(.cannotConnectToHost))
            }
        }
    }

    @MainActor
    private func appState(saved: [Group]) -> AppState {
        let store = LocalStore(url: nil)
        if !saved.isEmpty { GroupCache(store: store, userId: 1).save(groups: saved) }
        let state = AppState(groupSessions: GroupSessionStore(outbox: Outbox(store: store, transport: .live)))
        state.setSignedInUser(1)
        return state
    }

    private func makeGroup(id: Int) -> Group {
        Group(
            id: id,
            name: "Group \(id)",
            description: nil,
            netBalanceCents: 0,
            createdAt: "2026-01-01",
            members: []
        )
    }
}
