import ParlotteSDK
import Testing
@testable import ParlotteLib

@Suite("Pinned messages")
@MainActor
struct PinnedMessagesTests {
    private let room = "!room:example.com"
    private let mock = MockMatrixClient()
    private let appState: AppState

    init() async {
        appState = AppState(profile: "pin-tests")
        appState.client = mock
        mock.canPinResult = true
        await pin(["$a", "$b", "$c"])
        appState.selectedRoomId = room
        await settle()
        mock.pinnedListener?.onTimelineUpdate(messages: ["$a", "$b", "$c"].map { message($0) })
        await settle()
    }

    /// The server lists these as pinned.
    private func pin(_ ids: [String]) async {
        mock.roomsResult = [RoomInfo(
            id: room, displayName: "R", isEncrypted: false, isPublic: false, isDirect: false, topic: nil,
            isInvited: false, unreadCount: 0, pinnedEventIds: ids
        )]
        await appState.refreshRooms()
        await settle()
    }

    private func message(_ id: String, sender: String = "@bob:example.com") -> MessageInfo {
        MessageInfo(
            eventId: id, sender: sender, body: id, formattedBody: nil, messageType: "text", timestampMs: 1,
            isEdited: false, repliedToEventId: nil, mediaSource: nil, mediaMimeType: nil, mediaWidth: nil,
            mediaHeight: nil, mediaSize: nil, reactions: []
        )
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }
    private var shown: [String] { appState.pinnedMessages.map(\.eventId) }

    @Test("An unpinned message goes even though the core still lists it, and comes back when pinned again")
    func unpinned() async {
        #expect(shown == ["$a", "$b", "$c"] && appState.pins.canPin)
        await pin(["$a", "$c"])
        #expect(shown == ["$a", "$c"])
        await pin(["$a", "$c", "$b"])
        #expect(shown == ["$a", "$b", "$c"])
        #expect(mock.startPinnedTimelineCalls == [room], "one subscription is enough")
    }

    @Test("Ignored people's messages aren't shown")
    func ignored() {
        appState.ignoredUsers = ["@bob:example.com"]
        #expect(shown.isEmpty && appState.shownPin == nil)
    }

    @Test("The banner starts at the newest and steps back, then around")
    func stepping() async {
        mock.timelineInitialSnapshot = [message("$a"), message("$b"), message("$c")]
        var visited: [String] = []
        for _ in 0..<4 {
            visited.append(appState.shownPin?.eventId ?? "")
            await appState.openShownPin()
            #expect(mock.startTimelineAtCalls.last == visited.last || appState.scrollTarget?.eventId == visited.last)
            await settle()
        }
        #expect(visited == ["$c", "$b", "$a", "$c"])
        // The one shown is unpinned: back to the newest.
        await pin(["$a", "$c"])
        #expect(appState.shownPin?.eventId == "$c")
    }

    @Test("Another room starts without any; a failed start is tried again")
    func otherRoom() async {
        appState.isShowingPins = true
        appState.selectedRoomId = nil
        #expect(shown.isEmpty && !appState.isShowingPins && !appState.pins.canPin)
        // Late, from the room we left.
        mock.pinnedListener?.onTimelineUpdate(messages: [message("$a")])
        await settle()
        #expect(appState.pins.loaded.isEmpty)

        mock.startPinnedTimelineError = ParlotteError.Network(message: "offline")
        appState.selectedRoomId = room
        await settle()
        mock.startPinnedTimelineError = nil
        await appState.refreshRooms()
        await settle()
        #expect(mock.startPinnedTimelineCalls.count == 3)
    }
}
