import ParlotteLib
import ParlotteSDK
import SwiftUI

/// A message in the list. While it's far off screen it costs nothing: it's
/// replaced by empty space of exactly the height it had.
///
/// Why not `LazyVStack`: it guesses the height of rows it hasn't built, so the
/// list would shift as they appear, and with it whatever is being read. Here
/// every row is measured before it can be skipped.
struct MessageRowView: View, Equatable {
    @Environment(AppState.self) private var appState
    let row: MessageRow
    let onReply: () -> Void

    @State private var isNear = true
    /// The row holds something the user would lose, such as an unsent edit.
    @State private var isInUse = false
    @State private var measured: Measured?

    private struct Measured {
        let row: MessageRow
        let size: CGSize
    }

    private struct Geometry: Equatable {
        let size: CGSize
        let isNear: Bool
    }

    /// The list is re-evaluated for every change in the room; only rows that
    /// did change are drawn again.
    nonisolated static func == (a: Self, b: Self) -> Bool { a.row == b.row }

    /// The height to stand in for the row, if it can be skipped.
    private var skippedHeight: CGFloat? {
        guard !isNear, !isInUse, let measured, measured.row == row else { return nil }
        return measured.size.height
    }

    var body: some View {
        Group {
            if let skippedHeight {
                Color.clear.frame(maxWidth: .infinity).frame(height: skippedHeight)
            } else {
                content
            }
        }
        .onGeometryChange(for: Geometry.self) { proxy in
            let viewport = proxy.bounds(of: .scrollView) ?? .zero
            let margin = viewport.height * Self.keptViewports
            return Geometry(
                size: proxy.size,
                isNear: viewport.height == 0
                    || (viewport.minY - margin < proxy.size.height && viewport.maxY + margin > 0)
            )
        } action: { geometry in
            isNear = geometry.isNear
            if skippedHeight == nil {
                measured = Measured(row: row, size: geometry.size)
            } else if measured?.size.width != geometry.size.width {
                // The window was resized: the text wraps differently now.
                measured = nil
            }
        }
    }

    /// How far off screen, in viewports, rows stay ready to show.
    private static let keptViewports = 1.5

    private var content: some View {
        VStack(alignment: .leading, spacing: Self.spacing) {
            if row.startsDay {
                DateSeparator(timestamp: row.message.timestampMs)
            }
            MessageBubble(
                message: row.message,
                isOwnMessage: row.message.sender == appState.loggedInUserId,
                isGrouped: row.isGrouped,
                repliedMessage: row.repliedMessage,
                onReply: onReply,
                onEdit: { newBody in
                    Task { await appState.editMessage(eventId: row.message.eventId, newBody: newBody) }
                },
                onDelete: {
                    Task { await appState.deleteMessage(eventId: row.message.eventId) }
                },
                onReact: { key in
                    Task { await appState.toggleReaction(eventId: row.message.eventId, key: key) }
                }
            )
            .messageRow(id: row.id)
        }
        .onPreferenceChange(RowInUseKey.self) { isInUse = $0 }
    }

    /// Vertical space between messages.
    static let spacing: CGFloat = 6
}

/// Set by a message that must not be skipped, even far off screen.
struct RowInUseKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() || value }
}
