import Foundation
import Testing
import ParlotteSDK
@testable import ParlotteLib

/// Session-restore behaviour: a transient failure at launch (offline) must
/// bring the user in against the local store and keep the saved session,
/// while a genuine auth failure (bad/expired token) discards it. The old
/// code wiped the session — and the encrypted store with it — on *any* error.
@MainActor
@Suite("AppState session restore", .serialized)
struct AppStateRestoreTests {
    // Each test gets a unique profile so the per-profile Keychain/UserDefaults
    // session storage can't interfere across tests.
    private func setup(profile: String) -> (AppState, MockMatrixClient) {
        let mock = MockMatrixClient()
        let appState = AppState(profile: profile)
        appState.clientFactory = { _, _ in mock }
        return (appState, mock)
    }

    private func seedSavedSession(_ appState: AppState) {
        appState.saveSession(
            MatrixSessionData(
                userId: "@me:x.com",
                deviceId: "DEV",
                accessToken: "tok"
            ),
            homeserverURL: "http://localhost:8008"
        )
    }

    @Test("Transient sync failure keeps the session and brings the user in")
    mutating func transientFailureKeepsSession() async {
        let (appState, mock) = setup(profile: "restore-transient")
        seedSavedSession(appState)
        defer { appState.clearSavedSession() }

        // syncOnce fails with a network error (offline launch).
        mock.syncOnceError = ParlotteError.Network(message: "offline")

        await appState.restoreSession()

        #expect(appState.isLoggedIn == true, "should bring the user in offline")
        #expect(appState.client != nil)
        #expect(appState.loadSession() != nil, "saved session must be preserved")
    }

    @Test("Auth failure discards the saved session")
    mutating func authFailureDiscardsSession() async {
        let (appState, mock) = setup(profile: "restore-auth")
        seedSavedSession(appState)
        defer { appState.clearSavedSession() }

        // syncOnce fails with an auth error (expired/invalid token).
        mock.syncOnceError = ParlotteError.Auth(message: "M_UNKNOWN_TOKEN")

        await appState.restoreSession()

        #expect(appState.isLoggedIn == false)
        #expect(appState.client == nil)
        #expect(appState.loadSession() == nil, "bad-token session must be cleared")
    }

    @Test("Clean restore logs in and starts sync")
    mutating func cleanRestoreSucceeds() async {
        let (appState, _) = setup(profile: "restore-clean")
        seedSavedSession(appState)
        defer { appState.clearSavedSession() }

        await appState.restoreSession()

        #expect(appState.isLoggedIn == true)
        #expect(appState.isCheckingSession == false)
        #expect(appState.loggedInUserId == "@me:x.com")
    }

    // Regression: every window restores the session when it appears, so
    // closing and reopening it built a second client on the same store.
    @Test("Restoring again, as a reopened window does, keeps the running session")
    mutating func restoringAgainDoesNothing() async throws {
        let (appState, _) = setup(profile: "restore-again")
        seedSavedSession(appState)
        defer { appState.clearSavedSession() }
        var clientsBuilt = 0
        appState.clientFactory = { _, _ in
            clientsBuilt += 1
            return MockMatrixClient()
        }

        async let first: Void = appState.restoreSession()
        async let second: Void = appState.restoreSession()
        _ = await (first, second)
        await appState.restoreSession()

        #expect(clientsBuilt == 1)
        #expect(appState.isLoggedIn)
    }

    private func room(unread: UInt64) -> RoomInfo {
        RoomInfo(id: "!a:x.com", displayName: "Room", isEncrypted: false, isPublic: false,
                 isDirect: false, topic: nil, isInvited: false, unreadCount: unread)
    }

    @Test("Stored rooms are listed before the launch sync returns")
    func storedRoomsAreListedDuringLaunchSync() async {
        let (appState, mock) = setup(profile: "restore-stored-rooms")
        seedSavedSession(appState)
        defer { appState.clearSavedSession() }
        mock.roomsResult = [room(unread: 0)]
        mock.duringSyncOnce = { _ in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    #expect(appState.rooms.map(\.id) == ["!a:x.com"])
                    #expect(appState.connectionState == .connecting)
                }
            }
        }

        await appState.restoreSession()

        #expect(appState.connectionState == .syncing)
    }

    @Test("Messages received while the app was closed don't notify at launch, later ones do")
    func launchSyncDoesNotNotify() async {
        let (appState, mock) = setup(profile: "restore-notifications")
        seedSavedSession(appState)
        defer { appState.clearSavedSession() }
        let dispatcher = MockNotificationDispatcher()
        appState.notificationDispatcher = dispatcher
        appState.isAppActiveProvider = { true }
        mock.roomsResult = [room(unread: 0)]
        let caughtUp = room(unread: 3)
        mock.duringSyncOnce = { _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { mock.roomsResult = [caughtUp] } }
        }

        await appState.restoreSession()
        #expect(appState.rooms.first?.unreadCount == 3)
        #expect(dispatcher.postedNotifications.isEmpty)

        mock.roomsResult = [room(unread: 4)]
        await appState.handleSyncUpdate()
        #expect(dispatcher.postedNotifications.count == 1)
    }

    private func seedSavedOidcSession(_ appState: AppState) {
        appState.saveOidcSession(oidcSession(access: "old-access", refresh: "old-refresh"),
                                 homeserverURL: "http://localhost:8008")
    }

    private func oidcSession(access: String, refresh: String) -> OidcSessionData {
        OidcSessionData(userId: "@me:x.com", deviceId: "DEV", accessToken: access,
                        refreshToken: refresh, clientId: "client")
    }

    // Regression: the listener used to be registered only after the first
    // sync, which is exactly when an expired token gets refreshed. The new
    // refresh token was lost and the next launch used the revoked one.
    @Test("Tokens refreshed during the launch sync are saved")
    func tokensRefreshedDuringLaunchSyncAreSaved() async {
        let (appState, mock) = setup(profile: "restore-refresh")
        seedSavedOidcSession(appState)
        defer { appState.clearSavedOidcSession() }
        let refreshed = oidcSession(access: "new-access", refresh: "new-refresh")
        mock.duringSyncOnce = { $0?.onSessionChange(event: .tokensRefreshed(session: refreshed)) }

        await appState.restoreSession()

        #expect(appState.isLoggedIn)
        #expect(appState.loadOidcSession()?.accessToken == "new-access")
        #expect(appState.loadOidcSession()?.refreshToken == "new-refresh")
    }

    @Test("Refreshed tokens are saved without waiting for the main actor")
    func refreshedTokensAreSavedSynchronously() async throws {
        let (appState, mock) = setup(profile: "restore-refresh-sync")
        seedSavedOidcSession(appState)
        defer { appState.clearSavedOidcSession() }
        await appState.restoreSession()

        // This test holds the main actor: a save that hops to it can't have
        // run by the next line, and quitting here would lose the token.
        let listener = try #require(mock.sessionChangeListener)
        listener.onSessionChange(event: .tokensRefreshed(session: oidcSession(access: "a2", refresh: "r2")))
        #expect(appState.loadOidcSession()?.refreshToken == "r2")
    }

    @Test("A session rejected during the launch sync ends logged out, not half-restored")
    func sessionRejectedDuringLaunchSync() async {
        let (appState, mock) = setup(profile: "restore-rejected")
        seedSavedOidcSession(appState)
        defer { appState.clearSavedOidcSession() }
        mock.duringSyncOnce = { listener in
            listener?.onSessionChange(event: .unknownToken(softLogout: false))
            Thread.sleep(forTimeInterval: 0.1) // let the main actor handle it mid-sync
        }
        // What the core reports when the refresh token itself is refused.
        mock.syncOnceError = ParlotteError.Sync(message: "failed to refresh token: invalid_grant")

        await appState.restoreSession()

        #expect(appState.isLoggedIn == false)
        #expect(appState.isSyncActive == false)
        #expect(appState.hasCompletedInitialSync == false)
        #expect(appState.loadOidcSession() == nil)
        #expect(appState.errorMessage != nil)
    }

    @Test("A login-methods probe finishing after login doesn't replace the logged-in client")
    func staleLoginProbeKeepsAuthenticatedClient() async {
        let appState = AppState(profile: "restore-stale-probe")
        let probe = MockMatrixClient()
        probe.loginMethodsDelay = .milliseconds(300)
        let authenticated = MockMatrixClient()
        var built = 0
        appState.clientFactory = { _, _ in
            built += 1
            return built == 1 ? probe : authenticated
        }

        // The login screen starts probing; the user logs in before it returns.
        let detect = Task { await appState.detectLoginMethods() }
        try? await Task.sleep(for: .milliseconds(30))
        appState.username = "me"
        appState.password = "pw"
        await appState.login()
        await detect.value

        #expect(appState.isLoggedIn)
        #expect(appState.client as AnyObject === authenticated)
        appState.resetLocalData()
    }
}
