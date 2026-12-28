import ParlotteLib
import ParlotteSDK
import SwiftUI

/// The messages of the room, or of a thread, with a line between days. Goes in
/// a `VStack` inside a `MessageScrollView`.
struct MessageRows: View {
    @Environment(AppState.self) private var appState
    let messages: [MessageInfo]
    let place: ComposerPlace
    let onReply: (MessageInfo) -> Void

    var body: some View {
        ForEach(Array(messages.enumerated()), id: \.element.itemId) { index, message in
            let previous = index > 0 ? messages[index - 1] : nil
            let isSameDay = previous.map { Self.calendarDay($0.timestampMs) == Self.calendarDay(message.timestampMs) } ?? false
            if !isSameDay {
                DateSeparator(timestamp: message.timestampMs) {
                    appState.jumpDate = Date(timeIntervalSince1970: Double(message.timestampMs) / 1000)
                }
            }

            BuiltWhenNear(message: message) {
                MessageBubble(
                    message: message,
                    isOwnMessage: message.sender == appState.loggedInUserId,
                    isGrouped: isSameDay && previous.map { isGrouped(message, with: $0) } == true,
                    repliedMessage: message.repliedToEventId.flatMap { replyId in
                        messages.first { $0.eventId == replyId }
                    },
                    place: place,
                    onReply: { onReply(message) },
                    onEdit: { newBody in
                        Task { await appState.editMessage(eventId: message.eventId, newBody: newBody) }
                    },
                    onDelete: {
                        Task { await appState.deleteMessage(eventId: message.eventId) }
                    },
                    onReact: { key in
                        Task { await appState.toggleReaction(eventId: message.eventId, key: key) }
                    }
                )
            }
            .messageRow(id: message.itemId)
        }
    }

    /// Whether it needs no name and avatar: same sender, within 5 minutes.
    private func isGrouped(_ message: MessageInfo, with previous: MessageInfo) -> Bool {
        let gap = message.timestampMs > previous.timestampMs ? message.timestampMs - previous.timestampMs : 0
        return previous.sender == message.sender && gap <= 5 * 60 * 1000
    }

    private static func calendarDay(_ timestampMs: UInt64) -> DateComponents {
        Calendar.current.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(timestampMs) / 1000))
    }
}
