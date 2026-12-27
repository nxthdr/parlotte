import Foundation
import ParlotteSDK
import Testing
@testable import ParlotteLib

@Suite("Jumping to a message or date")
@MainActor
struct JumpTests {
    private let room = "!room:example.com"
    private let mock = MockMatrixClient()
    private let appState: AppState
    private let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_700_000_000))

    init() async {
        appState = AppState(profile: "jump-tests-\(UUID().uuidString)")
        appState.client = mock
        mock.timelineInitialSnapshot = [message("$new1", 50), message("$new2", 51)]
        appState.selectedRoomId = room
        await settle()
    }

    /// `hours` after the reference day's midnight.
    private func message(_ id: String, _ hours: Double) -> MessageInfo {
        MessageInfo(
            eventId: id, sender: "@bob:example.com", body: id, formattedBody: nil, messageType: "text",
            timestampMs: UInt64((day.timeIntervalSince1970 + hours * 3600) * 1000), isEdited: false,
            repliedToEventId: nil, mediaSource: nil, mediaMimeType: nil, mediaWidth: nil, mediaHeight: nil,
            mediaSize: nil, reactions: []
        )
    }

    /// Lets snapshots queued for the main actor arrive.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func jumpToHistory() async {
        mock.timelineInitialSnapshot = [message("$old1", 1), message("$old2", 2)]
        await appState.jumpToMessage(eventId: "$old2")
        await settle()
    }

    @Test("A loaded message is scrolled to; each jump to it counts")
    func loadedMessage() async {
        #expect(await appState.jumpToMessage(eventId: "$new1"))
        let first = appState.scrollTarget
        #expect(first?.eventId == "$new1" && appState.highlightedEventId == "$new1")
        await appState.jumpToMessage(eventId: "$new1")
        #expect(appState.scrollTarget != first)
        #expect(mock.startTimelineAtCalls.isEmpty && !appState.isShowingHistory)
    }

    @Test("An older message replaces the list once it's loaded")
    func olderMessage() async {
        let before = appState.timelineId
        mock.duringStartTimelineAt = { [appState] in
            #expect(appState.isJumping && appState.messages.count == 2 && !appState.isShowingHistory)
        }
        await jumpToHistory()
        #expect(appState.messages.map(\.eventId) == ["$old1", "$old2"])
        #expect(appState.isShowingHistory && appState.hasNewerMessages && appState.hasMoreMessages && !appState.isJumping)
        #expect(appState.scrollTarget?.eventId == "$old2")
        #expect(appState.timelineId != before)
    }

    @Test("When it can't be loaded, everything stays and the user is told")
    func failure() async {
        mock.startTimelineAtError = ParlotteError.Room(message: "nope")
        #expect(await !appState.jumpToMessage(eventId: "$gone"))
        #expect(appState.messages.count == 2 && !appState.isShowingHistory && !appState.isJumping)
        #expect(appState.errorMessage != nil)
    }

    @Test("A second jump replaces one that is still loading, even to a loaded message")
    func overtakenByJump() async {
        mock.duringStartTimelineAt = { [appState, mock] in
            mock.duringStartTimelineAt = nil
            mock.timelineInitialSnapshot = [message("$new1", 50)]
            Task { await appState.jumpToMessage(eventId: "$new1") }
        }
        mock.startTimelineAtError = nil
        await jumpToHistory()
        await settle()
        #expect(mock.startTimelineAtCalls == ["$old2", "$new1"])
        #expect(appState.messages.map(\.eventId) == ["$new1"] && appState.scrollTarget?.eventId == "$new1")
    }

    @Test("The target is only scrolled to once")
    func targetExpires() async throws {
        await appState.jumpToMessage(eventId: "$new1")
        try await Task.sleep(for: .seconds(2.2))
        #expect(appState.scrollTarget == nil && appState.highlightedEventId == nil)
    }

    @Test("Opening another room meanwhile wins, without an error")
    func overtakenByRoom() async {
        mock.duringStartTimelineAt = { [appState, mock] in
            mock.timelineInitialSnapshot = []
            appState.selectedRoomId = "!other:example.com"
        }
        mock.startTimelineAtError = ParlotteError.Room(message: "another timeline was opened")
        await appState.jumpToMessage(eventId: "$old")
        await settle()
        #expect(appState.errorMessage == nil && !appState.isShowingHistory && appState.scrollTarget == nil)
    }

    @Test("Snapshots of a replaced timeline are dropped")
    func staleSnapshot() async {
        let live = mock.timelineListener
        await jumpToHistory()
        live?.onTimelineUpdate(messages: [message("$new3", 52)])
        await settle()
        #expect(appState.messages.map(\.eventId) == ["$old1", "$old2"])
    }

    @Test("Sending goes back to the latest messages first")
    func sending() async {
        await jumpToHistory()
        mock.timelineInitialSnapshot = [message("$new2", 51)]
        await appState.sendMessage(body: "hi")
        await settle()
        #expect(!appState.isShowingHistory && appState.messages.map(\.eventId) == ["$new2"])
        #expect(mock.timelineSendMessageCalls.count == 1)
    }

    @Test("Old messages aren't acknowledged as read")
    func receipts() async {
        appState.isAppActiveProvider = { true }
        await jumpToHistory()
        await appState.sendReadReceiptForLatestMessage()
        #expect(!mock.sendReadReceiptCalls.contains { $0.eventId.hasPrefix("$old") })
    }

    @Test("Newer messages load until the latest is there")
    func newer() async {
        #expect(await !appState.loadNewerMessages())
        await jumpToHistory()
        mock.paginateReachedEnd = false
        #expect(await appState.loadNewerMessages())
        #expect(appState.hasNewerMessages)
        mock.paginateReachedEnd = true
        await appState.loadNewerMessages()
        #expect(!appState.hasNewerMessages)
    }

    @Test("When the SDK empties its cache, the latest messages come back")
    func emptied() async {
        await jumpToHistory()
        mock.timelineInitialSnapshot = [message("$new2", 51)]
        mock.emitTimeline([])
        await settle()
        #expect(!appState.isShowingHistory && appState.messages.map(\.eventId) == ["$new2"])
    }

    @Test("A day covered by what's loaded needs no server; its first message is shown")
    func loadedDate() async {
        // $new1 is the first loaded message, and there may be earlier ones
        // that day, so only the day after can be trusted.
        appState.messages = [message("$a", 3), message("$b", 25), message("$c", 26)]
        await appState.jumpToDate(day.addingTimeInterval(30 * 3600))
        #expect(appState.scrollTarget?.eventId == "$b")
        await appState.jumpToDate(day.addingTimeInterval(100 * 3600))
        #expect(appState.scrollTarget?.eventId == "$c", "nothing since then: the last message")
        #expect(mock.eventAtTimeCalls.isEmpty)
    }

    @Test("Otherwise the server finds it; what it finds may not be a displayed message")
    func serverDate() async {
        let start = UInt64(day.timeIntervalSince1970 * 1000)
        mock.eventAtTimeResult = EventAtTime(eventId: "$join", timestampMs: start + 5400 * 1000)
        mock.timelineInitialSnapshot = [message("$old1", 1), message("$old2", 2)]
        #expect(await appState.jumpToDate(day.addingTimeInterval(12 * 3600)))
        await settle()
        #expect(mock.eventAtTimeCalls == [start] && mock.startTimelineAtCalls == ["$join"])
        #expect(appState.scrollTarget?.eventId == "$old2")
    }

    @Test("Leaving the room or logging out forgets the jump")
    func leaving() async {
        await jumpToHistory()
        appState.jumpDate = Date()
        appState.selectedRoomId = nil
        #expect(!appState.isShowingHistory && appState.scrollTarget == nil && appState.jumpDate == nil)
        #expect(appState.highlightedEventId == nil && !appState.hasNewerMessages)
    }
}
