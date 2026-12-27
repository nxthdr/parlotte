import Testing
import ParlotteSDK
@testable import ParlotteLib

@MainActor
@Suite("AppState recovery nudge", .serialized)
struct AppStateRecoveryNudgeTests {
    private let appState: AppState
    private let mock = MockMatrixClient()

    init() async {
        appState = AppState(profile: "test-nudge")
        mock.roomsResult = [room(encrypted: true)]
        appState.resetLocalData()
        await signIn("@alice:x.com")
    }

    private func signIn(_ userId: String) async {
        appState.client = mock
        appState.isLoggedIn = true
        appState.loggedInUserId = userId
        await appState.handleSyncUpdate()
    }

    private func room(encrypted: Bool, invited: Bool = false) -> RoomInfo {
        RoomInfo(id: "!a:x.com", displayName: "Room", isEncrypted: encrypted, isPublic: false, isDirect: false, topic: nil, isInvited: invited, unreadCount: 0)
    }

    @Test("Shown only when recovery is known to be off", arguments: [
        (RecoveryState.unknown, false), (.disabled, true), (.incomplete, false), (.enabled, false),
    ])
    func followsState(state: RecoveryState, shown: Bool) async {
        mock.recoveryStateResult = state
        await appState.handleSyncUpdate()
        #expect(appState.isSuggestingRecovery == shown)
    }

    @Test("Not shown before the first sync, nor without an encrypted room")
    func needsSomethingToLose() async {
        appState.hasCompletedInitialSync = false
        #expect(appState.isSuggestingRecovery == false)

        for rooms in [[], [room(encrypted: false)], [room(encrypted: true, invited: true)]] {
            mock.roomsResult = rooms
            await appState.handleSyncUpdate()
            #expect(appState.isSuggestingRecovery == false)
        }
    }

    @Test("Goes away when recovery is enabled here")
    func enabledHere() async {
        #expect(appState.isSuggestingRecovery)
        mock.recoveryStateResult = .enabled
        await appState.enableRecovery()
        #expect(appState.isSuggestingRecovery == false)
    }

    @Test("Comes back only if enabling failed")
    func enableFails() async {
        mock.enableRecoveryError = ParlotteError.Network(message: "offline")
        await appState.enableRecovery()
        #expect(appState.isSuggestingRecovery)
    }

    @Test("Dismissal lasts for that account only, across logout and relaunch")
    func dismissalIsPerAccount() async {
        appState.dismissRecoverySuggestion()
        await appState.handleSyncUpdate()
        #expect(appState.isSuggestingRecovery == false)

        await appState.logout()
        #expect(appState.isSuggestingRecovery == false)
        await signIn("@bob:x.com")
        #expect(appState.isSuggestingRecovery)

        appState.handleUnknownToken(softLogout: false)
        #expect(appState.isSuggestingRecovery == false)
        await signIn("@alice:x.com")
        #expect(appState.isSuggestingRecovery == false)

        #expect(AppState(profile: "test-nudge").recoveryNudgeDismissedBy == ["@alice:x.com"])
        appState.resetLocalData()
        #expect(AppState(profile: "test-nudge").recoveryNudgeDismissedBy.isEmpty)
    }

    @Test("A session replaced mid-change passes nothing on to the next account")
    func accountSwitchInFlight() async {
        let appState = appState
        mock.duringRecoveryCall = {
            appState.handleUnknownToken(softLogout: false)
            await signIn("@bob:x.com")
        }
        await appState.enableRecovery()
        #expect(appState.pendingRecoveryKey == nil)
        #expect(appState.isUpdatingRecovery == false)
        #expect(appState.isSuggestingRecovery)

        await appState.disableRecovery()
        #expect(appState.isSuggestingRecovery)
    }

    @Test("Turning recovery off on purpose doesn't bring it up")
    func disabledOnPurpose() async {
        mock.recoveryStateResult = .enabled
        await appState.handleSyncUpdate()
        mock.recoveryStateResult = .disabled
        await appState.disableRecovery()
        #expect(appState.recoveryState == .disabled)
        #expect(appState.isSuggestingRecovery == false)
    }
}
