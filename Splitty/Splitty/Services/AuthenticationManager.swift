import Combine
import Foundation
import SwiftUI

@MainActor
protocol AuthenticationSource {
    func isAuthenticated() -> Bool
    func currentUser() async throws -> User
    func logout()
    /// Who the stored credentials name, read without a network. Nil when unknown.
    func storedUser() -> User?
}

extension AuthenticationSource {
    func storedUser() -> User? { nil }
}

@MainActor
class AuthenticationManager: ObservableObject {
    @Published var isAuthenticated = false

    /// Who is signed in. Everything that says "you" — the default payer, the checkbox
    /// defaults, whether a row reads *lent* or *borrowed* — reads this. The last profile the
    /// server gave is kept on this device until sign-out, so the name and photo are there
    /// without a network; every launch still asks for the current one. A new name or photo
    /// still waiting to be sent is already in here.
    @Published var currentUser: User? {
        didSet { hasProfile = currentUser != nil }
    }

    /// `currentUser` as the server described it, now or on an earlier launch. Nil while only
    /// the stored token says who is signed in: the token carries no photo, so it must not
    /// replace one a group has.
    var profile: User? { hasProfile ? currentUser : nil }
    private var hasProfile = false
    /// `currentUser` without what this device has not sent yet.
    private var serverUser: User?
    /// Whether the server has described the user since this launch.
    private var isCurrent = false

    static let shared = AuthenticationManager()

    private let source: any AuthenticationSource
    private let store: LocalStore?
    private let outbox: Outbox?
    private var outboxSubscriptions: Set<AnyCancellable> = []
    private static let profileKey = "profile"

    private convenience init() {
        self.init(source: AuthService.shared, store: .shared, outbox: .shared)
    }

    init(source: any AuthenticationSource, store: LocalStore? = nil, outbox: Outbox? = nil) {
        self.source = source
        self.store = store
        self.outbox = outbox
        checkAuthenticationStatus()
        setupUnauthorizedObserver()
        // `$writes` sends before the queue has changed, so this reads it a turn later.
        outbox?.$writes
            .map { $0.filter { $0.profileEdit != nil } }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.showUnsentProfile() }
            .store(in: &outboxSubscriptions)
        outbox?.savedProfiles
            .sink { [weak self] in self?.updateCurrentUser($0) }
            .store(in: &outboxSubscriptions)
    }

    /// Puts the unsent name and photo on the profile the server last gave.
    private func showUnsentProfile() {
        guard let outbox, let serverUser, outbox.userId == serverUser.id, currentUser?.id == serverUser.id else { return }
        let shown = outbox.shown(serverUser)
        guard shown != currentUser else { return }
        let hadProfile = hasProfile
        currentUser = shown
        hasProfile = hadProfile
    }

    private func setupUnauthorizedObserver() {
        NotificationCenter.default.addObserver(
            forName: .unauthorizedError,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            print("🔴 Refresh token rejected - forcing logout")
            Task { @MainActor in self?.logout() }
        }
    }

    func checkAuthenticationStatus() {
        if PerformanceScenarioLaunch.isEnabled {
            isAuthenticated = true
            currentUser = PerformanceScenarios.profileUser
            return
        }
        isAuthenticated = source.isAuthenticated()
        useStoredUser()
    }

    /// The groups and writes this device kept are keyed by user, and the first screen reads
    /// them before any request is answered: the stored token says whose they are (ADR 0008).
    private func useStoredUser() {
        guard isAuthenticated, currentUser == nil, let stored = source.storedUser() else { return }
        let saved = store?.value(User.self, user: stored.id, key: Self.profileKey)
        serverUser = saved ?? stored
        currentUser = serverUser.map { outbox?.shown($0) ?? $0 }
        hasProfile = saved != nil
        isCurrent = false
    }

    /// Takes the user as the server just described them, and keeps the profile.
    private func use(_ user: User) {
        serverUser = user
        currentUser = outbox?.shown(user) ?? user
        isCurrent = true
        store?.set(user, user: user.id, key: Self.profileKey)
    }

    /// A stored refresh token decides the first screen, however old the access token is;
    /// the profile fetch completes `currentUser` when one exists. There is no cosmetic delay.
    func restoreSession() async {
        if PerformanceScenarioLaunch.isEnabled {
            isAuthenticated = true
            currentUser = PerformanceScenarios.profileUser
            return
        }
        checkAuthenticationStatus()
        await hydrateCurrentUser()
    }

    func login(user: User) {
        use(user)
        isAuthenticated = true
    }

    func updateCurrentUser(_ user: User) {
        guard currentUser?.id == user.id else { return }
        use(user)
    }

    /// Loads the profile on a launch that skipped the sign-in screen, or when the app comes
    /// back to the foreground without having reached the server. The request
    /// refreshes an expired access token first, so a 401 here means the server rejected
    /// the refresh token too. A network blip leaves the session alone for a later screen
    /// to retry, but a server that answers and does not recognize the user means there is
    /// no session to keep: log out so the login screen shows instead of a
    /// half-authenticated app.
    func hydrateCurrentUser() async {
        guard isAuthenticated, !isCurrent else { return }
        let launchUserId = currentUser?.id
        // A sign-out or another sign-in while the request ran makes its answer stale.
        var isStale: Bool { !isAuthenticated || currentUser?.id != launchUserId }

        do {
            let user = try await source.currentUser()
            if !isStale { use(user) }
        } catch where isStale {
            return
        } catch let error as APIError {
            switch error {
            case .httpError(400..<500, _), .noAuthToken:
                print("🔴 Server rejected the stored session (\(error)) - forcing logout")
                logout()
            default:
                print("⚠️ Could not load the signed-in profile: \(error.localizedDescription)")
                retryProfile()
            }
        } catch {
            print("⚠️ Could not load the signed-in profile: \(error.localizedDescription)")
            retryProfile()
        }
    }

    /// Fills in the real profile once the network is back.
    private func retryProfile() {
        guard let stored = currentUser else { return }
        Task { [weak self] in
            for delay in [5, 15, 30, 60, 120] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, self.isAuthenticated, self.currentUser?.id == stored.id else { return }
                if let user = try? await self.source.currentUser() {
                    self.updateCurrentUser(user)
                    return
                }
            }
        }
    }

    func logout() {
        source.logout()
        if let currentUser { store?.removeValue(user: currentUser.id, key: Self.profileKey) }
        serverUser = nil
        currentUser = nil
        isCurrent = false
        isAuthenticated = false
    }
}
