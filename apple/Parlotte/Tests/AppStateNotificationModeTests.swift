import Foundation
import Testing
import ParlotteSDK
@testable import ParlotteLib

@MainActor
@Suite("AppState notification mode")
struct AppStateNotificationModeTests {
    private let appState: AppState
    private let mock: MockMatrixClient
    private let dispatcher: MockNotificationDispatcher
    private let id = "!a:x.com"

    init() {
        mock = MockMatrixClient()
        dispatcher = MockNotificationDispatcher()
        appState = AppState(profile: "test-notification-mode-\(UUID().uuidString)")
        appState.loggedInUserId = "@alice:x.com"
        appState.client = mock
        appState.notificationDispatcher = dispatcher
        appState.isAppActiveProvider = { true }
    }

    private func room(_ mode: RoomNotificationMode?, unread: UInt64 = 0, isInvited: Bool = false) -> RoomInfo {
        RoomInfo(
            id: id, displayName: "Room", isEncrypted: false, isPublic: false, isDirect: false,
            topic: nil, isInvited: isInvited, unreadCount: unread, notificationMode: mode
        )
    }

    /// The core reports `room` from now on, and the app has seen it.
    private func sync(_ room: RoomInfo) async {
        mock.roomsResult = [room]
        await appState.handleSyncUpdate()
    }

    private var shownMode: RoomNotificationMode? { appState.rooms.first?.notificationMode }

    // MARK: - Changing it here

    @Test("A choice shows at once and hides the badge, even while a sync still reports the old mode")
    func optimisticThroughSync() async {
        await sync(room(.allMessages, unread: 3))
        var seen: [RoomNotificationMode?] = []
        var badges: [UInt64] = []
        mock.duringSetRoomNotificationMode = { [appState, mock] _ in
            seen.append(appState.rooms.first?.notificationMode)
            await appState.handleSyncUpdate()
            seen.append(appState.rooms.first?.notificationMode)
            badges.append(appState.rooms.first?.unreadCount ?? 99)
            mock.roomsResult = [self.room(.muted)]
        }

        await appState.setNotificationMode(roomId: id, mode: .muted)

        #expect(seen == [.muted, .muted])
        #expect(badges == [0])
        #expect(shownMode == .muted)
        #expect(appState.errorMessage == nil)
    }

    @Test("A refused change goes back to the old mode and badge, with an error")
    func revertsOnFailure() async {
        await sync(room(.mentionsOnly, unread: 2))
        mock.setRoomNotificationModeError = ParlotteError.Room(message: "nope")

        await appState.setNotificationMode(roomId: id, mode: .muted)

        #expect(shownMode == .mentionsOnly)
        #expect(appState.rooms.first?.unreadCount == 2)
        #expect(appState.errorMessage != nil)

        // Nothing is left pending: a later sync is shown as it is.
        await sync(room(.allMessages))
        #expect(shownMode == .allMessages)
    }

    @Test("Changing one's mind mid-request sends the latest choice last")
    func latestChoiceWins() async {
        await sync(room(.allMessages))
        mock.duringSetRoomNotificationMode = { [appState, mock, id] sent in
            mock.roomsResult = [self.room(sent)]
            guard sent == .muted else { return }
            await appState.setNotificationMode(roomId: id, mode: .allMessages)
            await appState.setNotificationMode(roomId: id, mode: .mentionsOnly)
        }

        await appState.setNotificationMode(roomId: id, mode: .muted)

        #expect(mock.setRoomNotificationModeCalls.map(\.mode) == [.muted, .mentionsOnly])
        #expect(shownMode == .mentionsOnly)
    }

    @Test("Logging out during a change leaves nothing behind")
    func logoutMidRequest() async {
        await sync(room(.allMessages))
        mock.duringSetRoomNotificationMode = { [appState] _ in await appState.logout() }
        mock.setRoomNotificationModeError = ParlotteError.Room(message: "logged out")

        await appState.setNotificationMode(roomId: id, mode: .muted)
        #expect(appState.rooms.isEmpty)
        #expect(appState.errorMessage == nil)

        // The next account's room isn't shown with the previous one's choice.
        appState.client = mock
        await sync(room(.allMessages))
        #expect(shownMode == .allMessages)
    }

    @Test("Invites and the mode already set send nothing")
    func noOps() async {
        await sync(room(nil, isInvited: true))
        await appState.setNotificationMode(roomId: id, mode: .muted)
        await sync(room(.muted))
        await appState.setNotificationMode(roomId: id, mode: .muted)
        #expect(mock.setRoomNotificationModeCalls.isEmpty)
    }

    // MARK: - Changes from another device, and what notifies

    @Test("A mode changed on another device arrives with sync")
    func remoteChange() async {
        await sync(room(.allMessages))
        await sync(room(.muted))
        #expect(shownMode == .muted)
    }

    @Test("Unmuting reveals unread messages without notifying about them; new ones notify")
    func unmutingIsNotNews() async {
        mock.messagesResult = MessageBatch(messages: [], endToken: nil)
        await sync(room(.muted))
        await sync(room(.allMessages, unread: 5))
        #expect(appState.rooms.first?.unreadCount == 5)
        #expect(dispatcher.postedNotifications.isEmpty)

        await sync(room(.allMessages, unread: 6))
        #expect(dispatcher.postedNotifications.count == 1)
    }

    @Test("Unmuting here doesn't notify about old messages either")
    func unmutingHereIsNotNews() async {
        await sync(room(.muted))
        mock.duringSetRoomNotificationMode = { [appState, mock] _ in
            await appState.handleSyncUpdate()
            mock.roomsResult = [self.room(.allMessages, unread: 5)]
        }
        await appState.setNotificationMode(roomId: id, mode: .allMessages)
        #expect(appState.rooms.first?.unreadCount == 5)
        #expect(dispatcher.postedNotifications.isEmpty)
    }

    @Test("A message that arrives while muting is still being sent doesn't notify")
    func pendingMuteIsSilent() async {
        await sync(room(.allMessages))
        mock.duringSetRoomNotificationMode = { [appState, mock] _ in
            mock.roomsResult = [self.room(.allMessages, unread: 1)]
            await appState.handleSyncUpdate()
            mock.roomsResult = [self.room(.muted)]
        }
        await appState.setNotificationMode(roomId: id, mode: .muted)
        #expect(dispatcher.postedNotifications.isEmpty)
    }
}
