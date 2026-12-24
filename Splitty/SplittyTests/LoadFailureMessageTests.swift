import Foundation
import Testing
@testable import Splitty

/// What the groups list and a group's screen say when a read fails with nothing saved on
/// the device, and what the forms around them say when a write does.
@MainActor
@Suite(.appLanguage(.english))
struct LoadFailureMessageTests {
    private static let unreachable = "Couldn't reach Splitty. Check your connection and try again."
    private let offline = APIError.networkError(URLError(.notConnectedToInternet))
    private let refused = APIError.httpError(503, message: "Splitty is down for maintenance.")
    private let group = Group(id: 1, name: "Lisbon trip", description: nil, netBalanceCents: 0,
                              createdAt: "2026-01-01T12:00:00Z", members: TestExpense.members)

    private func groupsList(failingWith error: Error, cache: GroupCache? = nil) async -> GroupsViewModel {
        let viewModel = GroupsViewModel(fetchGroups: { throw error })
        await viewModel.loadGroups(cache: cache)
        return viewModel
    }

    private func session(group groupError: Error? = nil, expenses expensesError: Error? = nil) async -> GroupSession {
        let session = GroupSession(groupId: 1, dataSource: GroupDataSource(
            group: { [group] _ in
                if let groupError { throw groupError }
                return group
            },
            expenses: { _ in
                if let expensesError { throw expensesError }
                return []
            },
            summary: { _ in GroupBalanceSummary(simplifiedDebts: [], balancesPending: false) },
            requestBalanceRefresh: { _ in },
            deleteExpense: { _, _, _ in },
            deletePayment: { _, _ in }
        ))
        await session.refresh()
        return session
    }

    @Test func theGroupsListSaysSplittyCouldNotBeReached() async {
        #expect(await groupsList(failingWith: offline).errorMessage == Self.unreachable)
    }

    @Test func aGroupSaysSplittyCouldNotBeReached() async {
        #expect(await session(group: offline, expenses: offline).errorMessage == Self.unreachable)
    }

    @Test(.appLanguage(.brazilianPortuguese))
    func bothFollowTheAppLanguage() async {
        let message = "Não foi possível acessar o Splitty. Verifique sua conexão e tente novamente."
        #expect(await groupsList(failingWith: offline).errorMessage == message)
        #expect(await session(expenses: offline).errorMessage == message)
    }

    @Test func theServersOwnMessageIsShownAsItIs() async {
        #expect(await groupsList(failingWith: refused).errorMessage == "Splitty is down for maintenance.")
        #expect(await session(expenses: refused).errorMessage == "Splitty is down for maintenance.")
    }

    @Test func aCancelledReadIsNotAnError() async {
        for error in [CancellationError(), APIError.networkError(URLError(.cancelled))] as [Error] {
            #expect(await groupsList(failingWith: error).errorMessage == nil)
            #expect(await session(group: error, expenses: error).errorMessage.isEmpty)
        }
    }

    @Test func aSavedListStaysWithoutAnError() async {
        let cache = GroupCache(store: LocalStore(url: nil), userId: 1)
        cache.save(groups: [group])

        let viewModel = await groupsList(failingWith: offline, cache: cache)

        #expect(viewModel.groups.map(\.id) == [1])
        #expect(viewModel.savedAt != nil)
        #expect(viewModel.errorMessage == nil)
    }

    @Test func theGroupFormAndTheInviteCodeSayItToo() {
        #expect(GroupFormViewModel.message(for: offline) == Self.unreachable)
        #expect(JoinGroupViewModel.message(for: offline) == Self.unreachable)
    }

    // A captive portal answers 200 with its own page, which does not decode.
    @Test func anAnswerThatDoesNotDecodeHidesTheTechnicalDetail() {
        let error = APIError.decodingError(URLError(.cannotParseResponse))
        #expect(error.displayMessage == "Something went wrong. Try again.")
    }
}
