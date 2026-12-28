import ParlotteLib
import ParlotteSDK
import SwiftUI

/// Next to a message: the people who have read up to there.
struct ReadReceiptsView: View {
    @Environment(AppState.self) private var appState
    let readBy: [ReadReceipt]
    let action: () -> Void

    private static let maxAvatars = 3

    var body: some View {
        let readers = readBy.filter { !appState.ignoredUsers.contains($0.userId) }
        // The last place says how many more there are.
        let shown = readers.prefix(readers.count > Self.maxAvatars ? Self.maxAvatars - 1 : Self.maxAvatars)
        if !readers.isEmpty {
            Button(action: action) {
                HStack(spacing: -5) {
                    ForEach(shown, id: \.userId) { reader in
                        MemberAvatar(userId: reader.userId, size: 15)
                            .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
                    }
                    if readers.count > shown.count {
                        Text("+\(readers.count - shown.count)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(AppColor.textTertiary)
                            .padding(.leading, 7)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Read by " + readers.prefix(20).map { appState.shownName(for: $0.userId) }.formatted(.list(type: .and)))
        }
    }
}

/// Who reacted to a message, and who has read it.
struct MessageDetailsView: View {
    private struct Entry: Hashable {
        let group: String
        let userId: String
    }

    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Message Details")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Button("Done") { appState.detailsEventId = nil }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(Spacing.lg)

            Divider().opacity(0.5)

            if let details = appState.messageDetails {
                Text(details.message.body)
                    .font(.system(size: 13))
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Spacing.lg)
                    .padding(.top, Spacing.md)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Spacing.xs) {
                        ForEach(details.reactions) { reaction in
                            HStack(spacing: Spacing.xs) {
                                ReactionKey(key: reaction.key, size: 13)
                                Text("\(reaction.senders.count)").font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundStyle(AppColor.textPrimary)
                            .padding(.top, Spacing.md)
                            // The same person can be in several groups.
                            ForEach(reaction.senders.map { Entry(group: reaction.key, userId: $0) }, id: \.self) {
                                person($0.userId)
                            }
                        }

                        header("Read by")
                        if let readers = details.readers {
                            if readers.isEmpty { note("Nobody else yet") }
                            ForEach(readers) { person($0.userId, readAt: $0.timestampMs) }
                        } else {
                            note("Shown when you're back at the latest messages")
                        }
                    }
                    .padding(.horizontal, Spacing.lg)
                    .padding(.bottom, Spacing.lg)
                }
            }
        }
        .frame(width: 360, height: 420)
    }

    private func header(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(AppColor.textPrimary)
            .padding(.top, Spacing.md)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(AppColor.textTertiary)
    }

    private func person(_ userId: String, readAt timestampMs: UInt64? = nil) -> some View {
        HStack(spacing: Spacing.sm) {
            MemberAvatar(userId: userId, size: 24)
            Text(userId == appState.loggedInUserId ? "You" : appState.shownName(for: userId))
                .font(.system(size: 13))
                .foregroundStyle(AppColor.textPrimary)
                .lineLimit(1)
                .help(userId)
            Spacer(minLength: Spacing.sm)
            if let timestampMs {
                Text(Date(timeIntervalSince1970: Double(timestampMs) / 1000), format: .dateTime.day().month().hour().minute())
                    .font(.system(size: 11))
                    .foregroundStyle(AppColor.textTertiary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Left to right, on as many lines as it takes.
struct FlowLayout: SwiftUI.Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(subviews, width: bounds.width).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = [], x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = CGSize(width: min(ideal.width, width), height: ideal.height)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            widest = max(widest, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return (frames, CGSize(width: widest, height: y + lineHeight))
    }
}
