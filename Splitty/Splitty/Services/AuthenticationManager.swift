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
    /// defaults, whether a row reads *lent* or *borrowed* — reads this. Not cached in
    /// UserDefaults: the credentials already live in the Keychain, and one request on launch
    /// cannot go stale the way a second copy of the profile can.
    @Published var currentUser: User? {
        didSet { hasProfile = currentUser != nil }
    }

    /// `currentUser` once the server has described it. Nil while only the stored token says
    /// who is signed in: the token carries no photo, so it must not replace one a group has.
    var profile: User? { hasProfile ? currentUser : nil }
    private var hasProfile = false

    static let shared = AuthenticationManager()

    private let source: any AuthenticationSource

    private convenience init() {
        self.init(source: AuthService.shared)
    }

    init(source: any AuthenticationSource) {
        self.source = source
        checkAuthenticationStatus()
        setupUnauthorizedObserver()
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
        currentUser = stored
        hasProfile = false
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
        currentUser = user
        isAuthenticated = true
    }

    func updateCurrentUser(_ user: User) {
        guard currentUser?.id == user.id else { return }
        currentUser = user
    }

    /// Loads the profile on a cold launch that skipped the sign-in screen. The request
    /// refreshes an expired access token first, so a 401 here means the server rejected
    /// the refresh token too. A network blip leaves the session alone for a later screen
    /// to retry, but a server that answers and does not recognize the user means there is
    /// no session to keep: log out so the login screen shows instead of a
    /// half-authenticated app.
    func hydrateCurrentUser() async {
        guard isAuthenticated, profile == nil else { return }
        let launchUserId = currentUser?.id
        // A sign-out or another sign-in while the request ran makes its answer stale.
        var isStale: Bool { !isAuthenticated || currentUser?.id != launchUserId }

        do {
            let user = try await source.currentUser()
            if !isStale { currentUser = user }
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
        currentUser = nil
        isAuthenticated = false
    }
}
