import ParlotteLib
import ParlotteSDK
import SwiftUI

/// The open thread, next to the room.
struct ThreadView: View {
    @Environment(AppState.self) private var appState
    let thread: OpenThread
    @State private var replyingTo: MessageInfo?

    static let width: CGFloat = 380

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Thread")
                    .font(.roomTitle)
                Spacer()
                Button { appState.closeThread() } label: {
                    Image(systemName: "xmark")
                        .font(.body)
                        .foregroundStyle(AppColor.textSecondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close the thread")
                .accessibilityLabel("Close the thread")
            }
            // As high as the room's header.
            .frame(height: AvatarSize.roomHeader)
            .padding(.horizontal, Spacing.lg)
            .padding(.vertical, Spacing.md)

            Divider()
                .opacity(0.5)

            Color.clear
                .overlay { messageList }
                .overlay(alignment: .bottomLeading) {
                    ComposerSuggestions(place: .thread)
                        .padding(.horizontal, Spacing.md)
                }
                .overlay(alignment: .bottomTrailing) {
                    ImagePicker(place: .thread, replyingTo: $replyingTo)
                        .padding(.horizontal, Spacing.md)
                }
                .zIndex(1)

            ComposerView(place: .thread, replyingTo: $replyingTo)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onExitCommand { appState.closeThread() }
    }

    private var messageList: some View {
        let visible = appState.threadMessages
        return MessageScrollView(
            lastItemId: visible.last?.itemId,
            lastItemIsOwn: visible.last.map { $0.sender == appState.loggedInUserId } ?? false,
            loadOlder: thread.hasMoreMessages ? { await appState.loadMoreThreadMessages() } : nil,
            target: thread.scrollTarget.flatMap { target in
                visible.first { $0.eventId == target.eventId }.map { .init(itemId: $0.itemId, request: target) }
            }
        ) {
            VStack(alignment: .leading, spacing: 6) {
                // Constant height, not to shift the messages being read.
                ZStack {
                    if thread.hasMoreMessages { ProgressView().controlSize(.small) }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 24)

                MessageRows(messages: visible, place: .thread) { replyingTo = $0 }
            }
            .padding(.horizontal, Spacing.md)
            .padding(.bottom, Spacing.xs)
        }
    }
}

/// Under a message that started a thread: how many replies, and the latest.
struct ThreadSummaryButton: View {
    @Environment(AppState.self) private var appState
    let thread: ThreadInfo
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.sm) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 11))
                    .foregroundStyle(AppColor.accent)
                Text(thread.replyCount == 1 ? "1 reply" : "\(thread.replyCount) replies")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AppColor.accent)
                if let sender = thread.latestSender, let body = thread.latestBody,
                   !appState.ignoredUsers.contains(sender) {
                    Text("\(appState.shownName(for: sender)): \(body.prefix(200))")
                        .font(.system(size: 12))
                        .foregroundStyle(AppColor.textSecondary)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.xs)
            .background(isHovered ? AppColor.surfaceRaised : AppColor.surfaceHover, in: RoundedRectangle(cornerRadius: Radius.sm))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .padding(.top, Spacing.xxs)
        .help("Open the thread")
    }
}
