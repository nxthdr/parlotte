import ParlotteSDK
import SwiftUI
import Testing
@testable import ParlotteLib

@Suite("MessageRow")
struct MessageRowTests {
    private static let noon: UInt64 = 1_700_049_600_000 // 2023-11-15 12:00 UTC
    private static let minute: UInt64 = 60 * 1000

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func message(_ id: String, from sender: String = "@a:x", at time: UInt64, replyTo: String? = nil) -> MessageInfo {
        MessageInfo(
            eventId: id, sender: sender, body: id, formattedBody: nil, messageType: "text",
            timestampMs: time, isEdited: false, repliedToEventId: replyTo,
            mediaSource: nil, mediaMimeType: nil, mediaWidth: nil, mediaHeight: nil, mediaSize: nil,
            reactions: []
        )
    }

    @Test("Groups messages of one sender within five minutes")
    func grouping() {
        let t = Self.noon, m = Self.minute
        let rows = MessageRow.rows(for: [
            message("1", at: t),
            message("2", at: t + 5 * m),
            message("3", at: t + 10 * m + 1),
            message("4", from: "@b:x", at: t + 11 * m),
            // Clocks differ between servers: earlier than the one before.
            message("5", from: "@b:x", at: t + 10 * m),
        ], calendar: utc)
        #expect(rows.map(\.isGrouped) == [false, true, false, false, true])
        #expect(rows.map(\.startsDay) == [true, false, false, false, false])
    }

    @Test("A new day gets a separator and breaks the group")
    func days() {
        let midnight = Self.noon + 12 * 60 * Self.minute
        let rows = MessageRow.rows(for: [
            message("1", at: midnight - 1),
            message("2", at: midnight),
            message("3", at: midnight - 1),
        ], calendar: utc)
        #expect(rows.map(\.startsDay) == [true, true, true])
        #expect(rows.map(\.isGrouped) == [false, false, false])
    }

    @Test("The topmost shown message stands on its own, but still finds what it replies to")
    func partlyShown() {
        let t = Self.noon
        let messages = [message("1", at: t), message("2", at: t, replyTo: "1"), message("3", at: t)]
        let rows = MessageRow.rows(for: messages, from: 1, calendar: utc)
        #expect(rows.map(\.id) == ["2", "3"])
        #expect(rows.map(\.startsDay) == [true, false])
        #expect(rows.map(\.isGrouped) == [false, true])
        #expect(rows[0].repliedMessage?.eventId == "1")
    }

    @Test("Finds the replied message; editing it changes the reply's row")
    func replies() {
        let t = Self.noon
        var messages = [message("1", at: t), message("2", at: t, replyTo: "1"), message("3", at: t, replyTo: "gone")]
        let before = MessageRow.rows(for: messages, calendar: utc)
        #expect(before.map(\.repliedMessage?.eventId) == [nil, "1", nil])
        messages[0].body = "edited"
        let after = MessageRow.rows(for: messages, calendar: utc)
        #expect(zip(before, after).map { $0 == $1 } == [false, false, true])
    }
}
