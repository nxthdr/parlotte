import Foundation
import ParlotteSDK
import Testing
@testable import ParlotteLib

@Suite("Threads")
@MainActor
struct ThreadTests {
    private let room = "!room:example.com"
    private let mock = MockMatrixClient()
    private let appState: AppState

    init() async {
        appState = AppState(profile: "thread-tests-\(UUID().uuidString)")
        appState.client = mock
        appState.isAppActiveProvider = { true }
        mock.timelineInitialSnapshot = [message("$root"), message("$last")]
        appState.selectedRoomId = room
        await settle()
    }

    private func message(_ id: String, from sender: String = "@bob:example.com") -> MessageInfo {
        MessageInfo(
            eventId: id, sender: sender, body: id, formattedBody: nil, messageType: "text", timestampMs: 1,
            isEdited: false, repliedToEventId: nil, mediaSource: nil, mediaMimeType: nil, mediaWidth: nil,
            mediaHeight: nil, mediaSize: nil, reactions: []
        )
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    private func openThread(_ messages: [MessageInfo]) async {
        mock.threadPages = [messages]
        await appState.openThread(rootEventId: "$root")
        await appState.loadMoreThreadMessages()
        await settle()
    }

    @Test("What's written in the thread goes there, and leaves the room's draft and position alone")
    func composer() async {
        await openThread([message("$root")])
        appState.composer.text = "for the room"
        appState[composer: .thread].text = "for the thread"
        await appState.sendComposer(in: .thread)?.value
        await appState.sendComposer(in: .thread, replyingTo: "$root")?.value
        #expect(mock.timelineSendMessageCalls.map(\.thread) == ["$root"])
        #expect(mock.timelineSendMessageCalls.map(\.body) == ["for the thread"])
        #expect(appState.composer.text == "for the room" && appState[composer: .thread].text.isEmpty)
        await appState.sendComposer()?.value
        #expect(mock.timelineSendMessageCalls.map(\.thread) == ["$root", nil])
    }

    @Test("A reaction goes to where the message is; the first one is in the room too")
    func reactions() async {
        await openThread([message("$root"), message("$reply")])
        await appState.toggleReaction(eventId: "$reply", key: "👍")
        await appState.toggleReaction(eventId: "$root", key: "👍")
        #expect(mock.timelineToggleReactionCalls.map(\.thread) == ["$root", nil])
    }

    @Test("Going to a message in a thread opens it there, and the room stays where it is")
    func jump() async {
        mock.threadAtEvent = "$root"
        mock.threadPages = [[message("$reply2")], [message("$root"), message("$reply"), message("$reply2")]]
        #expect(await appState.jumpToMessage(eventId: "$reply"))
        #expect(appState.thread?.rootEventId == "$root" && appState.thread?.scrollTarget?.eventId == "$reply")
        #expect(!appState.isShowingHistory && !appState.isJumping && appState.messages.count == 2)
        // It's there now.
        #expect(await appState.jumpToMessage(eventId: "$reply2"))
        #expect(mock.startTimelineAtCalls.count == 1 && mock.startThreadCalls.count == 1)
    }

    @Test("Leaving the room, logging out or closing ends it, and late messages don't bring it back",
          arguments: ["room", "logout", "close"])
    func ends(by way: String) async {
        await openThread([message("$root")])
        appState[composer: .thread].text = "draft"
        let listener = mock.threadListener
        switch way {
        case "room": appState.selectedRoomId = "!other:example.com"
        case "logout": await appState.logout()
        default: appState.closeThread()
        }
        listener?.onTimelineUpdate(messages: [message("$late")])
        await settle()
        #expect(appState.thread == nil && appState.threadMessages.isEmpty)
        #expect(appState[composer: .thread].text.isEmpty)
        #expect(mock.stopThreadCalls == (way == "close" ? 1 : 0))
    }

    @Test("A closed thread keeps its draft until the room is left")
    func drafts() async {
        await openThread([message("$root")])
        appState[composer: .thread].text = "draft"
        await appState.openThread(rootEventId: "$last")
        #expect(appState[composer: .thread].text.isEmpty)
        appState.closeThread()
        await appState.openThread(rootEventId: "$root")
        #expect(appState[composer: .thread].text == "draft")
        appState.selectedRoomId = "!other:example.com"
        appState.selectedRoomId = room
        await appState.openThread(rootEventId: "$root")
        #expect(appState[composer: .thread].text.isEmpty)
    }

    @Test("When the SDK drops the older replies, they can be loaded again")
    func dropped() async {
        await openThread([message("$root"), message("$reply")])
        #expect(appState.thread?.hasMoreMessages == false)
        mock.threadListener?.onTimelineUpdate(messages: [message("$reply")])
        await settle()
        #expect(appState.thread?.hasMoreMessages == true)
    }

    @Test("Going to a message in the room uncovers it when the window is narrow")
    func narrow() async {
        await openThread([message("$root")])
        await appState.jumpToMessage(eventId: "$root", from: .thread)
        #expect(appState.thread?.scrollTarget?.eventId == "$root" && appState.scrollTarget == nil)
        await appState.jumpToMessage(eventId: "$last")
        #expect(appState.thread != nil)
        appState.isThreadCoveringRoom = true
        await appState.jumpToMessage(eventId: "$last")
        #expect(appState.thread == nil && appState.scrollTarget?.eventId == "$last")
    }

    @Test("When it can't be opened, the user is told")
    func failure() async {
        mock.startThreadError = ParlotteError.Room(message: "nope")
        await appState.openThread(rootEventId: "$root")
        #expect(appState.thread == nil && appState.problem != nil)
    }

    @Test("Ignored people's replies aren't shown")
    func ignored() async {
        await openThread([message("$root"), message("$rude", from: "@eve:example.com")])
        appState.ignoredUsers = ["@eve:example.com"]
        #expect(appState.threadMessages.map(\.eventId) == ["$root"])
    }

    @Test("A reply that appears in the open thread is read, even if the user leaves the room right away")
    func readBeforeLeaving() async {
        await openThread([message("$root"), message("$old")])
        await settle()
        let before = mock.sendReadReceiptCalls.count
        let id = appState.thread!.id
        appState.isAppActiveProvider = { false }
        appState.handleThreadUpdate(id: id, messages: [message("$root"), message("$old"), message("$away")])
        await settle()
        #expect(mock.sendReadReceiptCalls.count == before)

        appState.isAppActiveProvider = { true }
        let room = appState.selectedRoomId
        appState.handleThreadUpdate(id: id, messages: [message("$root"), message("$old"), message("$new")])
        appState.selectedRoomId = nil
        await settle()
        #expect(mock.sendReadReceiptCalls.dropFirst(before).map(\.eventId) == ["$new"])
        #expect(mock.sendReadReceiptCalls.last?.roomId == room)
    }

    @Test("The newest reply in any thread is marked as read, once, and only when the user is there")
    func receipts() async {
        await settle()
        let before = mock.sendReadReceiptCalls.count
        mock.latestMessageIdResult = "$reply"
        appState.isAppActiveProvider = { false }
        await appState.acknowledgeThreadReplies()
        #expect(mock.sendReadReceiptCalls.count == before)
        appState.isAppActiveProvider = { true }
        await appState.acknowledgeThreadReplies()
        await appState.acknowledgeThreadReplies()
        #expect(mock.sendReadReceiptCalls.count == before + 1)
        // The room's own latest message has been.
        mock.latestMessageIdResult = "$last"
        await appState.acknowledgeThreadReplies()
        #expect(mock.sendReadReceiptCalls.count == before + 1)
    }
}
