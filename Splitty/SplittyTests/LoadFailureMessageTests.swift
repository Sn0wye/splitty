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
        #expect(await groupsList(failingWith: offline).failure == LoadFailure(offline))
    }

    @Test func aGroupSaysSplittyCouldNotBeReached() async {
        #expect(await session(group: offline, expenses: offline).loadFailure == LoadFailure(offline))
    }

    @Test(.appLanguage(.brazilianPortuguese))
    func bothFollowTheAppLanguage() async {
        let message = "Não foi possível acessar o Splitty. Verifique sua conexão e tente novamente."
        #expect(await groupsList(failingWith: offline).failure?.message == message)
        #expect(await session(expenses: offline).loadFailure?.message == message)
    }

    @Test func theServersOwnMessageIsShownAsItIs() async {
        #expect(await groupsList(failingWith: refused).failure == LoadFailure(message: "Splitty is down for maintenance."))
        #expect(await session(expenses: refused).loadFailure == LoadFailure(message: "Splitty is down for maintenance."))
    }

    @Test func aCancelledReadIsNotAnError() async {
        for error in [CancellationError(), APIError.networkError(URLError(.cancelled))] as [Error] {
            #expect(await groupsList(failingWith: error).failure == nil)
            #expect(await session(group: error, expenses: error).loadFailure == nil)
        }
    }

    @Test func aSavedListStaysWithoutAnError() async {
        let cache = GroupCache(store: LocalStore(url: nil), userId: 1)
        cache.save(groups: [group])

        let viewModel = await groupsList(failingWith: offline, cache: cache)

        #expect(viewModel.groups.map(\.id) == [1])
        #expect(viewModel.savedAt != nil)
        #expect(viewModel.failure == nil)
    }

    @Test func theGroupFormSaysItToo() {
        #expect(GroupFormViewModel.message(for: offline) == Self.unreachable)
    }

    @Test func whatIsNeverQueuedSaysItNeedsAConnection() {
        #expect(JoinGroupViewModel.message(for: offline)
                == "Joining a group needs an internet connection. Connect and try again.")
        #expect(LoginView.message(for: offline)
                == "Signing in needs an internet connection. Connect and try again.")
        let invite = LoadFailure(offline, needsConnection: L10n.NeedsConnection.createInvite)
        #expect(invite.needsConnection == "Creating an invite needs an internet connection. Connect and try again.")
        // A refusal is not a lost connection.
        #expect(LoadFailure(refused, needsConnection: L10n.NeedsConnection.createInvite).needsConnection == nil)
        #expect(refused.displayMessage(needsConnection: L10n.NeedsConnection.delete) == "Splitty is down for maintenance.")
    }

    // A captive portal answers 200 with its own page, which does not decode.
    @Test func anAnswerThatDoesNotDecodeHidesTheTechnicalDetail() {
        let error = APIError.decodingError(URLError(.cannotParseResponse))
        #expect(error.displayMessage == "Something went wrong. Try again.")
    }
}
