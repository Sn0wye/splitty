import Foundation
import Testing
@testable import Splitty

@MainActor
struct SessionRestorationTests {

    @Test func launchingWithoutATokenStaysSignedOutAndDoesNotFetchAProfile() async {
        let session = StubAuthenticationSource(hasValidToken: false, user: TestExpense.user(7))
        let manager = AuthenticationManager(source: session)

        await manager.restoreSession()

        #expect(!manager.isAuthenticated)
        #expect(manager.currentUser == nil)
    }

    @Test func aStoredRefreshTokenOutlivesAnExpiredAccessToken() async {
        let fresh = jwt(expiresIn: 900)
        let store = InMemoryCredentialStore(
            Credentials(accessToken: jwt(expiresIn: -3600), refreshToken: "refresh-1")
        )
        let server = StubServer { request in
            switch request.url?.path {
            case "/auth/refresh":
                return (200, json(["token": fresh, "refreshToken": "refresh-2"]))
            case "/profile" where request.bearer == fresh:
                return (200, json(["id": 7, "name": "User 7", "email": "user7@example.com"]))
            default:
                return (401, Data())
            }
        }
        let manager = AuthenticationManager(source: AuthService(client: server.client(credentials: store)))

        await manager.restoreSession()

        #expect(manager.isAuthenticated)
        #expect(manager.currentUser?.id == 7)
        #expect(server.requests.map(\.url?.path) == ["/auth/refresh", "/profile"])
    }

    @Test func aRejectedRefreshOnLaunchSignsOut() async {
        let store = InMemoryCredentialStore(
            Credentials(accessToken: jwt(expiresIn: -3600, userId: 7), refreshToken: "refresh-1")
        )
        let server = StubServer { _ in (401, Data()) }
        let manager = AuthenticationManager(source: AuthService(client: server.client(credentials: store)))

        await manager.restoreSession()

        #expect(!manager.isAuthenticated)
        #expect(manager.currentUser == nil)
        #expect(store.load() == nil)
    }

    @Test func aRefreshThatCannotReachTheServerOnLaunchStaysSignedIn() async {
        let store = InMemoryCredentialStore(
            Credentials(accessToken: jwt(expiresIn: -3600), refreshToken: "refresh-1")
        )
        let server = StubServer { _ in throw URLError(.notConnectedToInternet) }
        let manager = AuthenticationManager(source: AuthService(client: server.client(credentials: store)))

        await manager.restoreSession()

        #expect(manager.isAuthenticated)
        #expect(store.load() != nil)
    }

    /// The API answers 401 for a revoked sign-in and for a deactivated or deleted account.
    /// Anything else can come from a proxy, a rate limit or a deploy.
    @Test(arguments: [400, 403, 404, 426, 429, 500, 503])
    func anyOtherAnswerToTheProfileStaysSignedIn(_ status: Int) async {
        let session = StubAuthenticationSource(hasValidToken: true, user: TestExpense.user(7))
        session.failure = APIError.httpError(status, message: nil)
        let manager = AuthenticationManager(source: session)

        await manager.restoreSession()

        #expect(manager.isAuthenticated)
    }

    @Test func aRejectedSessionSignsOut() async {
        let session = StubAuthenticationSource(hasValidToken: true, user: TestExpense.user(7))
        session.failure = APIError.httpError(401, message: nil)
        let manager = AuthenticationManager(source: session)

        await manager.restoreSession()

        #expect(!manager.isAuthenticated)
    }

    // MARK: - Signed out by a lost refresh answer, with changes waiting

    /// The server took the refresh token and its answer never arrived, so the next refresh is
    /// refused. What was not sent waits for the same person.
    @Test func unsentChangesOutliveAForcedSignOutAndAreNeverSentAsSomeoneElse() async {
        let local = LocalStore(url: nil)
        let api = FakeServer()
        let credentials = InMemoryCredentialStore(
            Credentials(accessToken: jwt(expiresIn: -3600, userId: 7), refreshToken: "refresh-1")
        )
        let server = StubServer { _ in (401, Data()) }
        let manager = AuthenticationManager(source: AuthService(client: server.client(credentials: credentials)), store: local)
        let outbox = Outbox(store: local, transport: api.transport, wait: { _ in try await Task.sleep(for: .seconds(3600)) })
        let sessions = GroupSessionStore(outbox: outbox)
        sessions.setSignedInUser(manager.currentUser?.id)
        let row = TestExpense.make(id: 9, paidBy: 7, amount: 10, splitAmounts: [7: 10])
        api.deleteAnswers = [APIError.noAuthToken]
        outbox.enqueue(PendingWrite(id: UUID(), groupId: 1, action: .deleteExpense(base: row)))
        await waitUntil { api.deletes.count == 1 && outbox.sendingId == nil }

        await manager.restoreSession()
        sessions.setSignedInUser(manager.currentUser?.id)
        #expect(!manager.isAuthenticated)
        #expect(outbox.writes.isEmpty)

        sessions.setSignedInUser(8)
        #expect(outbox.writes.isEmpty)
        sessions.setSignedInUser(nil)
        #expect(api.deletes.count == 1)

        sessions.setSignedInUser(7)
        await waitUntil { outbox.writes.isEmpty }
        #expect(api.deletes == [9, 9])
    }

    // MARK: - A list that loads before the server says who is signed in (ADR 0008)

    @Test func theSavedGroupsShowBeforeTheProfileAnswers() async {
        let outbox = launchedOutbox(saved: [group("Saved")])
        let viewModel = GroupsViewModel(fetchGroups: { throw APIError.networkError(URLError(.notConnectedToInternet)) })

        await viewModel.loadGroups(cache: outbox.cache)

        #expect(viewModel.groups.map(\.name) == ["Saved"])
        #expect(viewModel.savedAt != nil)
        #expect(viewModel.failure == nil)
    }

    @Test func theGroupsReadBeforeTheProfileAnswersAreSaved() async {
        let outbox = launchedOutbox(saved: [group("Saved")])
        let viewModel = GroupsViewModel(fetchGroups: { [group] in [group("From the server")] })

        await viewModel.loadGroups(cache: outbox.cache)

        #expect(outbox.cache?.groups?.groups.map(\.name) == ["From the server"])
    }

    @Test func theProfileReplacesTheIdentityTheTokenCarries() async {
        let session = StubAuthenticationSource(hasValidToken: true, user: TestExpense.user(7))
        session.stored = User(id: 7, name: "Token 7", email: "", createdAt: "", updatedAt: "")
        let manager = AuthenticationManager(source: session)
        #expect(manager.currentUser?.name == "Token 7")
        #expect(manager.profile == nil)

        await manager.restoreSession()

        #expect(manager.profile == session.user)
        #expect(manager.currentUser == session.user)
    }

    @Test func aProfileThatAnswersAfterAnotherAccountSignedInIsDropped() async {
        let session = StubAuthenticationSource(hasValidToken: true, user: TestExpense.user(1))
        let manager = AuthenticationManager(source: session)
        session.beforeAnswering = {
            manager.logout()
            manager.login(user: TestExpense.user(2))
        }

        await manager.restoreSession()

        #expect(manager.currentUser?.id == 2)
    }

    // MARK: - The profile without a network

    @Test func theLastProfileIsThereOnALaunchWithoutANetworkUntilSignOut() async {
        let local = LocalStore(url: nil)
        let session = StubAuthenticationSource(hasValidToken: true, user: TestExpense.user(7))
        session.user.avatarURL = URL(string: "https://example.com/7.png")
        session.stored = User(id: 7, name: "Token 7", email: "", createdAt: "", updatedAt: "")
        await AuthenticationManager(source: session, store: local).restoreSession()

        session.failure = APIError.networkError(URLError(.notConnectedToInternet))
        let relaunched = AuthenticationManager(source: session, store: local)
        #expect(relaunched.profile == session.user)
        await relaunched.restoreSession()
        #expect(relaunched.currentUser == session.user)

        relaunched.logout()
        #expect(AuthenticationManager(source: session, store: local).currentUser?.name == "Token 7")
    }

    @Test func theSavedProfileIsStillReplacedByTheCurrentOne() async {
        let local = LocalStore(url: nil)
        let session = StubAuthenticationSource(hasValidToken: true, user: TestExpense.user(7))
        session.stored = User(id: 7, name: "Token 7", email: "", createdAt: "", updatedAt: "")
        await AuthenticationManager(source: session, store: local).restoreSession()

        session.user.name = "Renamed elsewhere"
        let relaunched = AuthenticationManager(source: session, store: local)
        await relaunched.restoreSession()

        #expect(relaunched.currentUser?.name == "Renamed elsewhere")
    }

    @Test func anotherAccountsProfileIsNotShown() {
        let local = LocalStore(url: nil)
        let session = StubAuthenticationSource(hasValidToken: true, user: TestExpense.user(1))
        session.stored = User(id: 2, name: "Token 2", email: "", createdAt: "", updatedAt: "")
        local.set(TestExpense.user(1), user: 1, key: "profile")

        #expect(AuthenticationManager(source: session, store: local).currentUser?.name == "Token 2")
    }

    /// The outbox as the first screen finds it on a cold launch: user 7's credentials are
    /// stored, and `restoreSession` has not run, so no request has been answered.
    private func launchedOutbox(saved: [Group]) -> Outbox {
        let local = LocalStore(url: nil)
        let cache = GroupCache(store: local, userId: 7)
        cache.save(groups: saved)
        // Recent rows, so a successful load has nothing to prefetch from the network.
        for group in saved {
            cache.save(GroupSnapshot(group: group, expenses: [], summary: nil, savedAt: Date()), groupId: group.id)
        }
        let credentials = InMemoryCredentialStore(
            Credentials(accessToken: jwt(expiresIn: -3600, userId: 7), refreshToken: "refresh-1")
        )
        let server = StubServer { _ in throw URLError(.notConnectedToInternet) }
        let manager = AuthenticationManager(source: AuthService(client: server.client(credentials: credentials)))
        let outbox = Outbox(store: local, transport: .live)
        GroupSessionStore(outbox: outbox).setSignedInUser(manager.currentUser?.id)
        return outbox
    }

    private func group(_ name: String) -> Group {
        Group(id: 1, name: name, description: nil, netBalanceCents: 0,
              createdAt: "2026-01-01T12:00:00Z", members: TestExpense.members)
    }
}

@MainActor
private final class StubAuthenticationSource: AuthenticationSource {
    var hasValidToken: Bool
    var user: User
    var stored: User?
    var failure: Error?
    var beforeAnswering: () -> Void = {}

    init(hasValidToken: Bool, user: User) {
        self.hasValidToken = hasValidToken
        self.user = user
    }

    func isAuthenticated() -> Bool { hasValidToken }

    func currentUser() async throws -> User {
        beforeAnswering()
        if let failure { throw failure }
        return user
    }

    func storedUser() -> User? { stored }

    func logout() {}
}
