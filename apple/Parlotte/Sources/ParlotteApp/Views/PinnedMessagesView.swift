import ParlotteLib
import ParlotteSDK
import SwiftUI

/// Above the messages, when the room has pinned ones: click to go to the one
/// shown, again for the one before it.
struct PinnedBanner: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        if let pin = appState.shownPin {
            let messages = appState.pinnedMessages
            let position = (messages.firstIndex { $0.eventId == pin.eventId } ?? 0) + 1
            VStack(spacing: 0) {
                HStack(spacing: Spacing.md) {
                    Button { Task { await appState.openShownPin() } } label: {
                        HStack(spacing: Spacing.md) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(AppColor.accent)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(messages.count > 1 ? "Pinned message \(position) of \(messages.count)" : "Pinned message")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(AppColor.accent)
                                (Text(appState.shownName(for: pin.sender) + ": ").fontWeight(.medium) + Text(pin.singleLineBody))
                                    .font(.system(size: 12))
                                    .foregroundStyle(AppColor.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Go to this message")

                    Button { appState.isShowingPins = true } label: {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 12))
                            .foregroundStyle(AppColor.textSecondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("All pinned messages")
                }
                .padding(.horizontal, Spacing.lg)
                .frame(height: 44)
                .background(AppColor.surfaceHover.opacity(0.5))

                Divider().opacity(0.5)
            }
        }
    }
}

/// All pinned messages, newest first.
struct PinnedMessagesView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let messages = appState.pinnedMessages
        VStack(spacing: 0) {
            HStack {
                Text("Pinned Messages")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Button("Done") { appState.isShowingPins = false }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(Spacing.lg)

            Divider().opacity(0.5)

            if messages.isEmpty {
                Spacer()
                Text("Nothing is pinned any more")
                    .foregroundStyle(AppColor.textTertiary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: Spacing.xs) {
                        ForEach(messages.reversed(), id: \.eventId) { message in
                            HStack(alignment: .top, spacing: Spacing.sm) {
                                MessageSummaryRow(
                                    sender: message.sender,
                                    senderName: appState.shownName(for: message.sender),
                                    date: message.date,
                                    text: AttributedString(message.body)
                                ) {
                                    appState.isShowingPins = false
                                    Task { await appState.jumpToMessage(eventId: message.eventId) }
                                }
                                if appState.pins.canPin {
                                    Button {
                                        Task { await appState.setPinned(false, eventId: message.eventId) }
                                    } label: {
                                        Image(systemName: "pin.slash")
                                            .font(.system(size: 12))
                                            .foregroundStyle(AppColor.textSecondary)
                                            .frame(width: 28, height: 28)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .help("Unpin")
                                }
                            }
                        }
                    }
                    .padding(Spacing.md)
                }
            }
        }
        .frame(width: 460, height: 420)
    }
}

/// A message in a list outside of its conversation; click to go there.
struct MessageSummaryRow: View {
    let sender: String
    let senderName: String
    let date: Date
    let text: AttributedString
    /// The room, when the list has messages of several.
    var place: String?
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: Spacing.md) {
                MemberAvatar(userId: sender, size: 28)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    HStack(spacing: Spacing.sm) {
                        Text(senderName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AppColor.textPrimary)
                            .lineLimit(1)
                        if let place {
                            Text(place)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(AppColor.textSecondary)
                                .lineLimit(1)
                        }
                        Text(date, format: .dateTime.day().month().year().hour().minute())
                            .font(.system(size: 11))
                            .foregroundStyle(AppColor.textTertiary)
                            .lineLimit(1)
                    }
                    Text(text)
                        .font(.system(size: 13))
                        .foregroundStyle(AppColor.textSecondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(Spacing.sm)
            .background(isHovered ? AppColor.surfaceHover : .clear, in: RoundedRectangle(cornerRadius: Radius.sm))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Go to this message")
    }
}

extension MessageInfo {
    var date: Date { Date(timeIntervalSince1970: Double(timestampMs) / 1000) }
    var singleLineBody: String {
        body.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}

extension AppState {
    /// A member's name, or the start of their user ID.
    func shownName(for userId: String) -> String {
        if let name = memberDisplayName(for: userId) { return name }
        guard userId.hasPrefix("@"), let colon = userId.firstIndex(of: ":") else { return userId }
        return String(userId[userId.index(after: userId.startIndex)..<colon])
    }
}
