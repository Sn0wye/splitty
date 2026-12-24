import Foundation
import Testing
@testable import Splitty

@MainActor
struct SessionRestorationTests {

    @Test func aStoredTokenSelectsTheSignedInScreenAndHydratesTheProfile() async {
        let user = TestExpense.user(7)
        let session = StubAuthenticationSource(hasValidToken: true, user: user)
        let manager = AuthenticationManager(source: session)

        await manager.restoreSession()

        #expect(manager.isAuthenticated)
        #expect(manager.currentUser?.id == 7)
    }

    @Test func launchingWithoutATokenStaysSignedOutAndDoesNotFetchAProfile() async {
        let session = StubAuthenticationSource(hasValidToken: false, user: TestExpense.user(7))
        let manager = AuthenticationManager(source: session)

        await manager.restoreSession()

        #expect(!manager.isAuthenticated)
        #expect(manager.currentUser == nil)
    }

    @Test func restoringASessionDoesNotInsertAFixedDelay() async {
        let session = StubAuthenticationSource(hasValidToken: true, user: TestExpense.user(1))
        let manager = AuthenticationManager(source: session)

        let elapsed = await ContinuousClock().measure {
            await manager.restoreSession()
        }

        #expect(elapsed < .milliseconds(100))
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

    @Test func noStoredRefreshTokenRestoresSignedOut() async {
        let server = StubServer { _ in (500, Data()) }
        let manager = AuthenticationManager(
            source: AuthService(client: server.client(credentials: InMemoryCredentialStore()))
        )

        await manager.restoreSession()

        #expect(!manager.isAuthenticated)
        #expect(server.requests.isEmpty)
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
    var beforeAnswering: () -> Void = {}

    init(hasValidToken: Bool, user: User) {
        self.hasValidToken = hasValidToken
        self.user = user
    }

    func isAuthenticated() -> Bool { hasValidToken }

    func currentUser() async throws -> User {
        beforeAnswering()
        return user
    }

    func storedUser() -> User? { stored }

    func logout() {}
}
