import Testing
import ParlotteSDK
@testable import ParlotteLib

@MainActor
@Suite("Presence", .serialized)
struct PresenceTests {
    private let appState = AppState(profile: "test-presence")
    private let mock = MockMatrixClient()

    init() {
        appState.sharesPresence = true  // Saved by an earlier run.
        signIn()
    }

    private func signIn() {
        appState.client = mock
        appState.isLoggedIn = true
        appState.loggedInUserId = "@alice:x.com"
    }

    private func report(idleFor seconds: Double) async {
        appState.idleSecondsProvider = { seconds }
        await appState.reportPresence()
    }

    @Test("The server is told when the user leaves and comes back, once each")
    func reportsChanges() async {
        await report(idleFor: 0)
        #expect(mock.setPresenceCalls.isEmpty, "a new client is online already")

        await report(idleFor: 299)
        await report(idleFor: 300)
        await report(idleFor: 310)
        await report(idleFor: 1)
        await report(idleFor: 2)
        #expect(mock.setPresenceCalls == [.away, .online])
    }

    @Test("After a logout, the next session starts online and nothing is left of the last one")
    func logoutForgets() async {
        await report(idleFor: 600)
        appState.memberPresences = ["@bob:x.com": .online]
        appState.startReportingPresence()

        appState.handleUnknownToken(softLogout: true)
        #expect(appState.memberPresences.isEmpty)
        #expect(appState.presenceTask == nil)
        await appState.reportPresence()
        #expect(mock.setPresenceCalls == [.away], "nobody to report for")

        // Still away: the new client has to be told.
        signIn()
        await appState.reportPresence()
        #expect(mock.setPresenceCalls == [.away, .away])
    }

    @Test("Someone who chose not to be seen looks offline, from the first sync of the next launch too")
    func hidden() async {
        appState.idleSecondsProvider = { 0 }
        appState.sharesPresence = false
        await appState.reportPresence()
        await report(idleFor: 600)
        await report(idleFor: 0)
        #expect(mock.setPresenceCalls == [nil], "leaving and coming back isn't told")

        let relaunched = AppState(profile: "test-presence")
        #expect(relaunched.sharesPresence == false)
        relaunched.client = mock
        relaunched.isLoggedIn = true
        await relaunched.preparePresence()
        await relaunched.reportPresence()
        #expect(mock.preparedPresences == [nil])
        #expect(mock.setPresenceCalls == [nil], "nothing more to say")

        appState.sharesPresence = true
        await appState.reportPresence()
        #expect(mock.setPresenceCalls == [nil, .online])
    }

    @Test("Members' presence follows each sync, and is cleared with the room")
    func memberPresences() async {
        func bob(_ presence: Presence?) -> RoomMemberInfo {
            RoomMemberInfo(userId: "@bob:x.com", displayName: "Bob", avatarUrl: nil, powerLevel: 0, role: "member", presence: presence)
        }
        appState.selectedRoomId = "!a:x.com"
        for presence in [Presence.online, .away, nil] {
            mock.roomMembersResult = [bob(presence)]
            await appState.handleSyncUpdate()
            #expect(appState.memberPresences["@bob:x.com"] == presence)
        }

        mock.roomMembersResult = [bob(.online)]
        await appState.handleSyncUpdate()
        mock.roomMembersResult = []
        appState.selectedRoomId = "!b:x.com"
        #expect(appState.memberPresences.isEmpty)
    }
}
