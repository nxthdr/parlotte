import Foundation
import ParlotteSDK

/// Everything the message list needs to draw one message, so a row whose
/// value hasn't changed doesn't have to be drawn again.
public struct MessageRow: Equatable, Identifiable {
    public let message: MessageInfo
    /// First message of its day: a date separator goes above it.
    public let startsDay: Bool
    /// Follows a recent message of the same sender: no avatar or name.
    public let isGrouped: Bool
    public let repliedMessage: MessageInfo?

    public var id: String { message.itemId }

    /// The rows for `messages` from index `first` on, as if nothing came before
    /// it: the topmost row keeps its separator and name until the message above
    /// it is shown too. So showing one more always makes the list taller, which
    /// `ScrollHold` can make up for even at the very top of the list.
    public static func rows(
        for messages: [MessageInfo], from first: Int = 0, calendar: Calendar = .current
    ) -> [MessageRow] {
        let repliedTo = Set(messages.compactMap(\.repliedToEventId))
        let replied = Dictionary(
            messages.lazy.filter { repliedTo.contains($0.eventId) }.map { ($0.eventId, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var rows: [MessageRow] = []
        rows.reserveCapacity(messages.count - first)
        var day: DateInterval?
        var previous: MessageInfo?
        for message in messages.dropFirst(first) {
            let date = Date(timeIntervalSince1970: Double(message.timestampMs) / 1000)
            let sameDay = day.map { $0.start <= date && date < $0.end } ?? false
            if !sameDay { day = calendar.dateInterval(of: .day, for: date) }
            let isGrouped = previous.map {
                sameDay && $0.sender == message.sender
                    && message.timestampMs <= $0.timestampMs + 5 * 60 * 1000
            } ?? false
            rows.append(MessageRow(
                message: message,
                startsDay: !sameDay,
                isGrouped: isGrouped,
                repliedMessage: message.repliedToEventId.flatMap { replied[$0] }
            ))
            previous = message
        }
        return rows
    }
}
