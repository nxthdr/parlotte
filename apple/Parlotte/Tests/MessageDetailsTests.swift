import ParlotteSDK
import Testing
@testable import ParlotteLib

@Suite("Message details")
struct MessageDetailsTests {
    private func message(_ id: String, from sender: String, readBy: [String] = [], reactions: [(String, String)] = []) -> MessageInfo {
        var message = MessageInfo(
            eventId: id, sender: sender, body: id, formattedBody: nil, messageType: "text", timestampMs: 1,
            isEdited: false, repliedToEventId: nil, mediaSource: nil, mediaMimeType: nil, mediaWidth: nil,
            mediaHeight: nil, mediaSize: nil,
            reactions: reactions.map { ReactionInfo(eventId: "", key: $0.0, sender: $0.1) }
        )
        message.readBy = readBy.map { ReadReceipt(userId: $0, timestampMs: 5) }
        return message
    }

    private func details(_ messages: [MessageInfo], isComplete: Bool = true, hidden: Set<String> = []) -> MessageDetails? {
        MessageDetails(messages[...], isComplete: isComplete, ownUserId: "me", hidden: hidden)
    }

    @Test("Whoever read or wrote something later has read it; the author and the user don't count")
    func readers() {
        let d = details([
            message("1", from: "ann", readBy: ["bob"]),
            message("2", from: "cat", readBy: ["dan", "ann"]),
            message("3", from: "me", readBy: ["cat"]),
        ])
        #expect(d?.readers?.map(\.userId) == ["bob", "dan", "cat"])
        // Only bob's time is when this very message was read.
        #expect(d?.readers?.map(\.timestampMs) == [5, nil, nil])
    }

    @Test("Unknown while later messages are missing")
    func incomplete() {
        #expect(details([message("1", from: "ann", readBy: ["bob"])], isComplete: false)?.readers == nil)
    }

    @Test("Reactions by emoji, most used first; ignored people don't show")
    func reactions() {
        let message = message("1", from: "ann", readBy: ["eve"], reactions: [
            ("b", "bob"), ("a", "bob"), ("c", "cat"), ("c", "dan"), ("b", "eve"), ("d", "eve"),
        ])
        let d = details([message], hidden: ["eve"])
        #expect(d?.reactions.map(\.key) == ["c", "a", "b"])
        #expect(d?.reactions.first?.senders == ["cat", "dan"])
        #expect(d?.readers?.isEmpty == true)
    }
}
