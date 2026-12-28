import AppKit
import ParlotteLib
import ParlotteSDK
import SwiftUI
import UniformTypeIdentifiers

struct RoomDetailView: View {
    @Environment(AppState.self) private var appState
    @State private var showMembers = false
    @State private var showSettings = false
    @State private var replyingTo: MessageInfo?
    @FocusState private var isComposerFocused: Bool

    private var selectedRoom: some View {
        let room = appState.rooms.first { $0.id == appState.selectedRoomId }
        return Group {
            if let room {
                HStack(spacing: Spacing.md) {
                    // Room identity: avatar + name/topic
                    RoomAvatar(roomName: room.displayName, roomId: room.id, isPublic: room.isPublic, size: AvatarSize.roomHeader)

                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        HStack(spacing: Spacing.sm) {
                            Text(room.displayName)
                                .font(.roomTitle)
                                .lineLimit(1)

                            if room.isEncrypted {
                                Image(systemName: "lock.shield.fill")
                                    .font(.caption)
                                    .foregroundStyle(AppColor.online)
                                    .help("End-to-end encrypted")
                            }
                        }

                        if let topic = room.topic, !topic.isEmpty {
                            Text(topic)
                                .font(.roomTopic)
                                .foregroundStyle(AppColor.textTertiary)
                                .lineLimit(1)
                        }
                    }

                    Spacer()

                    Button { appState.openSearch() } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.body)
                            .foregroundStyle(AppColor.textSecondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Search messages (⌘F)")

                    // Members pill
                    Button { showMembers = true } label: {
                        HStack(spacing: Spacing.xs) {
                            Image(systemName: "person.2")
                                .font(.caption)
                            Text("Members")
                                .font(.caption)
                        }
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.xs)
                        .background(AppColor.surfaceHover, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Members")

                    // Overflow menu
                    Menu {
                        Button { appState.jumpDate = Date() } label: {
                            Label("Jump to Date…", systemImage: "calendar")
                        }
                        Button { showSettings = true } label: {
                            Label("Room Settings", systemImage: "gearshape")
                        }
                        Divider()
                        Button(role: .destructive) { appState.isConfirmingLeave = true } label: {
                            Label("Leave Room", systemImage: "arrow.right.square")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.body)
                            .foregroundStyle(AppColor.textSecondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var currentRoom: RoomInfo? {
        appState.rooms.first { $0.id == appState.selectedRoomId }
    }

    var body: some View {
        if let room = currentRoom, room.isInvited {
            VStack(spacing: 16) {
                Spacer()
                RoomAvatar(roomName: room.displayName, roomId: room.id, isPublic: room.isPublic, size: 56)
                Text("You've been invited to")
                    .font(.system(size: 14))
                    .foregroundStyle(AppColor.textTertiary)
                    .padding(.top, Spacing.sm)
                Text(room.displayName)
                    .font(.system(size: 20, weight: .semibold))
                Button("Accept Invite") {
                    Task { await appState.joinRoom(room.id) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.top, Spacing.sm)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            roomContent
        }
    }

    private var roomContent: some View {
        VStack(spacing: 0) {
            // Room header
            selectedRoom
                .padding(.horizontal, Spacing.lg)
                .padding(.vertical, Spacing.md)

            Divider()
                .opacity(0.5)

            PinnedBanner()

            // Message list. It takes whatever space is left, as an overlay so
            // that its content never takes part in sizing this stack: a stack
            // asks each child for its size, and a ScrollView answers by
            // measuring every message. It also can't overflow onto the typing
            // indicator below.
            Color.clear
                .overlay { messageList }
                .overlay(alignment: .top) {
                    if appState.isJumping { JumpingIndicator() }
                }
                .overlay(alignment: .bottomLeading) {
                    ComposerSuggestions()
                        .padding(.horizontal, Spacing.md)
                }
                // Over the typing indicator, next to the composer.
                .zIndex(1)

            // Typing indicator. This row is ALWAYS present at a fixed height so
            // the message list's frame never changes when someone starts or
            // stops typing — otherwise the list resizes and the messages jump
            // up/down. The indicator text simply fades in/out within the
            // reserved space.
            HStack(spacing: 0) {
                if !appState.currentRoomTypingUsers.isEmpty {
                    TypingIndicator(userIds: appState.currentRoomTypingUsers)
                        .transition(.opacity)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.lg)
            .frame(height: 15)
            .animation(.easeInOut(duration: 0.15), value: appState.currentRoomTypingUsers.isEmpty)

            // Compose area
            VStack(spacing: 0) {
                if let reply = replyingTo {
                    HStack(spacing: Spacing.sm) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(AppColor.accent)
                            .frame(width: 3, height: 28)

                        VStack(alignment: .leading, spacing: 0) {
                            Text(reply.sender)
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundStyle(AppColor.accent)
                            Text(reply.body)
                                .font(.caption)
                                .foregroundStyle(AppColor.textSecondary)
                                .lineLimit(1)
                        }

                        Spacer()

                        Button {
                            replyingTo = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(AppColor.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, Spacing.lg)
                    .padding(.vertical, Spacing.sm)
                }

                if let problem = appState.composer.problem ?? appState.problem {
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Spacing.lg)
                        .padding(.top, Spacing.xs)
                }

                HStack(alignment: .bottom, spacing: Spacing.sm) {
                    Button { attachFile() } label: {
                        Image(systemName: "paperclip")
                            .font(.body)
                            .foregroundStyle(AppColor.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("Attach file")

                    let roomName = appState.rooms.first { $0.id == appState.selectedRoomId }?.displayName ?? "..."
                    TextField("Message \(roomName)", text: composerText, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.messageBody)
                        .lineLimit(1...8)
                        .focused($isComposerFocused)
                        // Wait a moment: focus set while the quick switcher is
                        // still closing, or before this field is on screen
                        // (the room just opened), is lost.
                        .task(id: appState.wantsComposerFocus) {
                            guard appState.wantsComposerFocus,
                                  (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
                            isComposerFocused = true
                            appState.wantsComposerFocus = false
                        }
                        .onSubmit {
                            if appState.completeSuggestion() {
                                isComposerFocused = true
                            } else {
                                send()
                            }
                        }
                        .onKeyPress(keys: [.upArrow, .downArrow, .tab, .escape]) { press in
                            guard let suggestion = appState.highlightedSuggestion else { return .ignored }
                            switch press.key {
                            case .upArrow: appState.moveSuggestionHighlight(by: -1)
                            case .downArrow: appState.moveSuggestionHighlight(by: 1)
                            case .tab: appState.pickSuggestion(suggestion)
                            default: appState.dismissSuggestions()
                            }
                            return .handled
                        }
                        .task(id: appState.isTypingMention) {
                            if appState.isTypingMention { await appState.loadMentionCandidates() }
                        }
                        .onChange(of: appState.composer.text) { oldValue, newValue in
                            appState.finishShortcode()
                            let wasEmpty = oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            let isEmpty = newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            if wasEmpty && !isEmpty {
                                Task { await appState.sendTypingNotice(isTyping: true) }
                            } else if !wasEmpty && isEmpty {
                                Task { await appState.sendTypingNotice(isTyping: false) }
                            }
                        }

                    let canSend = !appState.composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button { send() } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(canSend ? AppColor.accent : AppColor.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                }
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.sm)
                .background(
                    RoundedRectangle(cornerRadius: Radius.lg)
                        .fill(AppColor.surfaceRaised)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.lg)
                        .strokeBorder(AppColor.border, lineWidth: 1)
                )
                .padding(.horizontal, Spacing.md)
                .padding(.bottom, Spacing.md)
                .padding(.top, Spacing.sm)
            }
        }
        .sheet(isPresented: $showMembers) {
            if let roomId = appState.selectedRoomId {
                MemberListView(roomId: roomId)
                    .environment(appState)
            }
        }
        .sheet(isPresented: $showSettings) {
            if let roomId = appState.selectedRoomId {
                RoomSettingsView(roomId: roomId)
                    .environment(appState)
            }
        }
        .sheet(isPresented: Binding(
            get: { appState.jumpDate != nil },
            set: { if !$0 { appState.jumpDate = nil } }
        )) {
            JumpToDateView(date: appState.jumpDate ?? Date())
                .environment(appState)
        }
        .sheet(isPresented: Binding(
            get: { appState.messageDetails != nil },
            set: { if !$0 { appState.detailsEventId = nil } }
        )) {
            MessageDetailsView()
                .environment(appState)
        }
        .sheet(isPresented: Bindable(appState).isShowingPins) {
            PinnedMessagesView()
                .environment(appState)
        }
        .alert("Leave Room", isPresented: Bindable(appState).isConfirmingLeave) {
            Button("Leave", role: .destructive) {
                if let roomId = appState.selectedRoomId {
                    Task { await appState.leaveRoom(roomId: roomId) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to leave this room?")
        }
        .onChange(of: appState.selectedRoomId) {
            replyingTo = nil
        }
    }

    private var messageList: some View {
        // Snapshot once. `visibleMessages` is a computed property that re-filters
        // on every access, so enumerating it and *also* subscripting it with
        // `[index - 1]` can desync (a sync tick or sheet presentation re-renders
        // mid-flight) and crash with "Index out of range". Bind it to a single
        // local so the enumerated array and the subscripts are the same value.
        let visible = appState.visibleMessages
        return MessageScrollView(
            lastItemId: visible.last?.itemId,
            lastItemIsOwn: visible.last.map { $0.sender == appState.loggedInUserId } ?? false,
            loadOlder: appState.hasMoreMessages ? { await appState.loadMoreMessages() } : nil,
            history: appState.isShowingHistory ? .init(
                loadNewer: appState.hasNewerMessages ? { await appState.loadNewerMessages() } : nil,
                returnToLatest: { appState.returnToLatest() }
            ) : nil,
            target: appState.scrollTarget.flatMap { target in
                visible.first { $0.eventId == target.eventId }.map { .init(itemId: $0.itemId, request: target) }
            }
        ) {
            VStack(alignment: .leading, spacing: 6) {
                // Constant height, and kept once everything is loaded: a change
                // here would shift the messages the user is reading.
                if appState.hasMoreMessages || !visible.isEmpty {
                    HStack {
                        Spacer()
                        if appState.isLoadingMoreMessages {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.trailing, Spacing.sm)
                            Text("Loading...")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(AppColor.textTertiary)
                        } else if appState.hasMoreMessages {
                            Button {
                                Task { await appState.loadMoreMessages() }
                            } label: {
                                HStack(spacing: Spacing.xs) {
                                    Image(systemName: "arrow.up")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text("Load older messages")
                                        .font(.system(size: 12, weight: .medium))
                                }
                                .foregroundStyle(AppColor.accent)
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                    }
                    .frame(height: 40)
                }

                ForEach(Array(visible.enumerated()), id: \.element.itemId) { index, message in
                    if index == 0 {
                        dateSeparator(message)
                    } else {
                        let prevDate = Self.calendarDay(visible[index - 1].timestampMs)
                        let thisDate = Self.calendarDay(message.timestampMs)
                        if prevDate != thisDate {
                            dateSeparator(message)
                        }
                    }

                    let isGrouped: Bool = {
                        guard index > 0, index - 1 < visible.count else { return false }
                        let prev = visible[index - 1]
                        guard prev.sender == message.sender else { return false }
                        // Group if within 5 minutes
                        let gap = message.timestampMs > prev.timestampMs
                            ? message.timestampMs - prev.timestampMs
                            : 0
                        if gap > 5 * 60 * 1000 { return false }
                        // Don't group across day boundaries
                        let prevDay = Self.calendarDay(prev.timestampMs)
                        let thisDay = Self.calendarDay(message.timestampMs)
                        return prevDay == thisDay
                    }()

                    BuiltWhenNear(message: message) {
                        MessageBubble(
                            message: message,
                            isOwnMessage: message.sender == appState.loggedInUserId,
                            isGrouped: isGrouped,
                            repliedMessage: message.repliedToEventId.flatMap { replyId in
                                visible.first { $0.eventId == replyId }
                            },
                            onReply: {
                                replyingTo = message
                            },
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

                // Empty conversation state
                if visible.isEmpty && !appState.hasMoreMessages {
                    VStack(spacing: Spacing.md) {
                        Spacer()
                            .frame(height: 80)
                        if let room = appState.rooms.first(where: { $0.id == appState.selectedRoomId }) {
                            RoomAvatar(roomName: room.displayName, roomId: room.id, isPublic: room.isPublic, size: 56)
                            Text(room.displayName)
                                .font(.system(size: 18, weight: .semibold))
                            Text("This is the beginning of your conversation.")
                                .font(.system(size: 13))
                                .foregroundStyle(AppColor.textTertiary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, Spacing.md)
            .padding(.top, Spacing.md)
            // Keep the last message close to the typing line / composer; the
            // always-reserved typing row already provides separation below.
            .padding(.bottom, Spacing.xs)
        }
        .id(appState.timelineId)
    }

    private func dateSeparator(_ message: MessageInfo) -> some View {
        DateSeparator(timestamp: message.timestampMs) {
            appState.jumpDate = Date(timeIntervalSince1970: Double(message.timestampMs) / 1000)
        }
    }

    private func send() {
        if appState.sendComposer(replyingTo: replyingTo?.eventId) != nil {
            replyingTo = nil
        } else {
            // Return selected the whole text, which the next key would erase.
            Task {
                let window = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first
                (window?.firstResponder as? NSTextView)?.moveToEndOfDocument(nil)
            }
        }
    }

    private var composerText: Binding<String> {
        Binding(get: { appState.composer.text }, set: { appState.composer.text = $0 })
    }

    private func attachFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image, .pdf, .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await appState.sendAttachment(fileURL: url) }
    }
}

/// What the "@name", ":emoji" or "/command" being typed could be.
private struct ComposerSuggestions: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let suggestions = appState.composerSuggestions
        let highlightedId = appState.composer.highlighted(in: suggestions)?.id
        if !suggestions.isEmpty {
            VStack(spacing: Spacing.xxs) {
                ForEach(suggestions) { suggestion in
                    let isHighlighted = suggestion.id == highlightedId
                    Button { pick(suggestion) } label: { row(suggestion, isHighlighted: isHighlighted) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
                }
            }
            .padding(Spacing.xs)
            .frame(width: 340)
            .background(AppColor.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.lg))
            .overlay(RoundedRectangle(cornerRadius: Radius.lg).strokeBorder(AppColor.border))
            .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
        }
    }

    private func pick(_ suggestion: Composer.Suggestion) {
        appState.pickSuggestion(suggestion)
        appState.wantsComposerFocus = true
    }

    private func row(_ suggestion: Composer.Suggestion, isHighlighted: Bool) -> some View {
        HStack(spacing: Spacing.sm) {
            switch suggestion {
            case .member(let member):
                MemberAvatar(userId: member.userId, size: 22)
                text(member.shownName, detail: member.userId)
            case .emoji(let emoji, let shortcode):
                Text(emoji)
                    .font(.system(size: 17))
                    .frame(width: 22)
                text(":\(shortcode):")
            case .command(let command):
                text(command.usage, detail: command.summary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.sm)
        .frame(height: 32)
        .background(
            isHighlighted ? AppColor.accent.opacity(0.2) : .clear,
            in: RoundedRectangle(cornerRadius: Radius.sm)
        )
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func text(_ title: String, detail: String? = nil) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(AppColor.textPrimary)
            .lineLimit(1)
        if let detail {
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(AppColor.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

private struct TypingIndicator: View {
    let userIds: [String]

    private var displayText: String {
        let names = userIds.map { userId -> String in
            if userId.hasPrefix("@"), let colon = userId.firstIndex(of: ":") {
                return String(userId[userId.index(after: userId.startIndex)..<colon])
            }
            return userId
        }
        switch names.count {
        case 1: return "\(names[0]) is typing..."
        case 2: return "\(names[0]) and \(names[1]) are typing..."
        default: return "Several people are typing..."
        }
    }

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Text(displayText)
                .font(.system(size: 12))
                .foregroundStyle(AppColor.textTertiary)
                .italic()
            Spacer()
        }
    }
}

/// An avatar, and next to it a column taking the remaining width.
///
/// Not an `HStack`: to find out how flexible the column is, that lays out its
/// text at extreme widths first, only to discard the result. Most of the time
/// spent showing new messages went there.
private struct AvatarRowLayout: SwiftUI.Layout {
    let avatarWidth: CGFloat
    let spacing: CGFloat

    private func columnProposal(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: proposal.width.map { max(0, $0 - avatarWidth - spacing) }, height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let avatar = subviews[0].sizeThatFits(.init(width: avatarWidth, height: nil))
        let column = subviews[1].sizeThatFits(columnProposal(proposal))
        return CGSize(width: avatarWidth + spacing + column.width, height: max(avatar.height, column.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: .init(width: avatarWidth, height: nil))
        subviews[1].place(
            at: CGPoint(x: bounds.minX + avatarWidth + spacing, y: bounds.minY),
            proposal: columnProposal(.init(width: bounds.width, height: nil))
        )
    }
}

struct MessageBubble: View {
    @Environment(AppState.self) private var appState
    let message: MessageInfo
    let isOwnMessage: Bool
    let isGrouped: Bool
    let repliedMessage: MessageInfo?
    let onReply: () -> Void
    let onEdit: (String) -> Void
    let onDelete: () -> Void
    let onReact: (String) -> Void

    @State private var isEditing = false
    @State private var editText = ""
    @State private var isHovered = false
    @State private var showDeleteConfirm = false
    @State private var showReactionPicker = false
    @State private var showReport = false
    @State private var reportReason = ""
    @State private var showReportSent = false

    private var senderName: String {
        let userId = message.sender
        if userId.hasPrefix("@"), let colonIndex = userId.firstIndex(of: ":") {
            return String(userId[userId.index(after: userId.startIndex)..<colonIndex])
        }
        return userId
    }

    var body: some View {
        AvatarRowLayout(avatarWidth: AvatarSize.message, spacing: Layout.avatarGutter) {
            if isGrouped {
                // Show timestamp on hover in the avatar column
                if isHovered && !isEditing {
                    Text(formattedTimeShort)
                        .font(.messageTimestamp)
                        .foregroundStyle(AppColor.textTertiary)
                        .frame(width: AvatarSize.message, alignment: .center)
                } else {
                    Color.clear
                        .frame(width: AvatarSize.message, height: 1)
                }
            } else {
                MemberAvatar(userId: message.sender, size: AvatarSize.message)
            }

            VStack(alignment: .leading, spacing: Spacing.xxs) {
                if !isGrouped {
                    HStack(spacing: Spacing.sm) {
                        Text(appState.memberDisplayName(for: message.sender) ?? senderName)
                            .font(.senderName)
                            .foregroundStyle(AppColor.textPrimary)

                        Text(formattedTime)
                            .font(.messageTimestamp)
                            .foregroundStyle(AppColor.textTertiary)

                        if message.isEdited {
                            Text("(edited)")
                                .font(.messageTimestamp)
                                .foregroundStyle(AppColor.textTertiary)
                        }
                    }
                }

                if message.repliedToEventId != nil {
                    HStack(spacing: Spacing.sm) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(AppColor.accent.opacity(0.6))
                            .frame(width: 3, height: 28)

                        if let replied = repliedMessage {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(replied.sender)
                                    .font(.caption2)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(AppColor.accent)
                                Text(replied.body)
                                    .font(.caption2)
                                    .foregroundStyle(AppColor.textSecondary)
                                    .lineLimit(1)
                            }
                        } else {
                            Text("In reply to an earlier message")
                                .font(.caption2)
                                .foregroundStyle(AppColor.textSecondary)
                        }
                    }
                    .padding(.vertical, Spacing.xxs)
                    .contentShape(Rectangle())
                    .onTapGesture { jumpToRepliedMessage() }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { jumpToRepliedMessage() }
                    .help("Go to this message")
                }

                if isEditing {
                    HStack(spacing: Spacing.sm) {
                        TextField("Edit message...", text: $editText, axis: .vertical)
                            .textFieldStyle(.plain)
                            .font(.messageBody)
                            .lineLimit(1...5)
                            .onSubmit {
                                let text = editText
                                isEditing = false
                                onEdit(text)
                            }

                        Button("Save") {
                            let text = editText
                            isEditing = false
                            onEdit(text)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button("Cancel") {
                            isEditing = false
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else {
                    messageContent
                        .font(.messageBody)
                        .textSelection(.enabled)
                    if let link = appState.linkToPreview(in: message), let roomId = appState.selectedRoomId {
                        LinkPreviewView(url: link, roomId: roomId)
                    }
                }

                if !message.reactions.isEmpty {
                    ReactionBar(
                        reactions: message.reactions,
                        currentUserId: appState.loggedInUserId ?? "",
                        onToggle: onReact,
                        onShowDetails: { appState.detailsEventId = message.eventId }
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.trailing, Layout.receiptGutter)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottomTrailing) {
            // In an older part of the room, they've all read further than this.
            if !message.readBy.isEmpty, !appState.isShowingHistory {
                ReadReceiptsView(readBy: message.readBy) { appState.detailsEventId = message.eventId }
            }
        }
        .padding(.vertical, isGrouped ? Spacing.xxs : Spacing.xs)
        .padding(.horizontal, Spacing.xs)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(isHovered ? AppColor.surfaceHover : .clear)
        )
        .background(JumpHighlight(eventId: message.eventId))
        .overlay(alignment: .topTrailing) {
            if (isHovered || showReactionPicker) && !isEditing {
                actionToolbar
                    .padding(.trailing, Spacing.md)
                    .offset(y: -Spacing.sm)
                    .transition(.opacity)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .alert("Delete Message", isPresented: $showDeleteConfirm) {
            Button("Delete", role: .destructive) { onDelete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to delete this message?")
        }
        // App Store guideline 1.2: users must be able to report objectionable
        // content (and block its author) from where they see it.
        .alert("Report Message", isPresented: $showReport) {
            TextField("Reason (optional)", text: $reportReason)
            Button("Report") { report(andIgnore: false) }
            Button("Report and Ignore \(senderName)", role: .destructive) { report(andIgnore: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The report goes to your homeserver's administrators.")
        }
        .alert("Message Reported", isPresented: $showReportSent) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Thanks. Your homeserver's administrators will review it.")
        }
    }

    private func jumpToRepliedMessage() {
        guard let eventId = message.repliedToEventId else { return }
        Task { await appState.jumpToMessage(eventId: eventId) }
    }

    private func report(andIgnore: Bool) {
        let reason = reportReason
        reportReason = ""
        Task {
            guard await appState.reportMessage(eventId: message.eventId, reason: reason) else { return }
            if andIgnore { await appState.ignoreUser(userId: message.sender) }
            showReportSent = true
        }
    }

    @ViewBuilder
    private var actionToolbar: some View {
        HStack(spacing: Spacing.xs) {
            Button { onReply() } label: {
                Image(systemName: "arrowshape.turn.up.left")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .help("Reply")

            Button { showReactionPicker = true } label: {
                Image(systemName: "face.smiling")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .help("React")
            .popover(isPresented: $showReactionPicker) {
                ReactionPicker { key in
                    showReactionPicker = false
                    onReact(key)
                }
            }

            if !message.eventId.isEmpty {
                Button { appState.detailsEventId = message.eventId } label: {
                    Image(systemName: "info.circle")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Reactions and read receipts")
            }

            if appState.pins.canPin, !message.eventId.isEmpty {
                let isPinned = appState.pins.contains(message.eventId)
                Button {
                    Task { await appState.setPinned(!isPinned, eventId: message.eventId) }
                } label: {
                    Image(systemName: isPinned ? "pin.slash" : "pin")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help(isPinned ? "Unpin" : "Pin")
            }

            if isOwnMessage {
                Button {
                    editText = message.body
                    isEditing = true
                } label: {
                    Image(systemName: "pencil")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Edit")

                Button { showDeleteConfirm = true } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Delete")
            } else if !message.eventId.isEmpty {
                Button { showReport = true } label: {
                    Image(systemName: "flag")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Report")
            }
        }
        .padding(.horizontal, Spacing.sm)
        .padding(.vertical, Spacing.xs)
        .background(
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(AppColor.surfaceRaised)
                .shadow(color: .black.opacity(0.1), radius: 4, y: 2)
        )
    }

    @ViewBuilder
    private var messageContent: some View {
        let attributed = MessageRenderCache.attributedString(for: message.formattedBody)
        switch message.messageType {
        case "image":
            MediaImageView(message: message)
        case "file":
            MediaFileView(message: message)
        case "video":
            Label(message.body, systemImage: "film")
                .foregroundStyle(.secondary)
        case "audio":
            Label(message.body, systemImage: "waveform")
                .foregroundStyle(.secondary)
        case "location":
            Label(message.body, systemImage: "location")
                .foregroundStyle(.secondary)
        case "emote":
            if let attributed {
                Text("* \(senderName) ") + Text(attributed)
            } else {
                Text("* \(senderName) \(message.body)")
                    .italic()
            }
        default:
            if let attributed {
                Text(attributed)
            } else {
                Text(message.body)
            }
        }
    }

    private var formattedTime: String {
        let date = Date(timeIntervalSince1970: Double(message.timestampMs) / 1000.0)
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private var formattedTimeShort: String {
        let date = Date(timeIntervalSince1970: Double(message.timestampMs) / 1000.0)
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

// MARK: - Date Separator

private struct DateSeparator: View {
    let timestamp: UInt64
    let pickDate: () -> Void

    var body: some View {
        HStack(spacing: Spacing.md) {
            line
            Button(action: pickDate) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AppColor.textTertiary)
            }
            .buttonStyle(.plain)
            .help("Jump to a date")
            .layoutPriority(1)
            line
        }
        .padding(.vertical, Spacing.md)
    }

    private var line: some View {
        Rectangle()
            .fill(AppColor.borderSubtle)
            .frame(height: 1)
    }

    private var label: String {
        let date = Date(timeIntervalSince1970: Double(timestamp) / 1000.0)
        let calendar = Calendar.current

        if calendar.isDateInToday(date) {
            return "Today"
        } else if calendar.isDateInYesterday(date) {
            return "Yesterday"
        } else {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return formatter.string(from: date)
        }
    }
}

// MARK: - Reactions

private struct ReactionBar: View {
    let reactions: [ReactionInfo]
    let currentUserId: String
    let onToggle: (String) -> Void

    let onShowDetails: () -> Void
    @Environment(AppState.self) private var appState

    var body: some View {
        FlowLayout(spacing: Spacing.xs) {
            ForEach(MessageDetails.group(reactions, hidden: appState.ignoredUsers)) { group in
                let userReacted = group.senders.contains(currentUserId)
                Button {
                    onToggle(group.key)
                } label: {
                    HStack(spacing: Spacing.xxs) {
                        Text(group.key)
                            .font(.system(size: 13))
                            .lineLimit(1)
                        if group.senders.count > 1 {
                            Text("\(group.senders.count)")
                                .font(.system(size: 11))
                                .foregroundStyle(AppColor.textSecondary)
                        }
                    }
                    .padding(.horizontal, Spacing.sm)
                    .padding(.vertical, Spacing.xxs)
                    .background(
                        Capsule()
                            .fill(userReacted ? AppColor.accent.opacity(0.15) : AppColor.surfaceHover)
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(userReacted ? AppColor.accent.opacity(0.4) : AppColor.borderSubtle, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help(group.senders.map { $0 == currentUserId ? "You" : appState.shownName(for: $0) }.formatted(.list(type: .and)))
                .contextMenu { Button("Who Reacted…", action: onShowDetails) }
            }
        }
    }
}

private struct ReactionPicker: View {
    let onPick: (String) -> Void

    private let commonEmoji = [
        "\u{1f44d}", "\u{1f44e}", "\u{2764}\u{fe0f}", "\u{1f602}",
        "\u{1f60d}", "\u{1f914}", "\u{1f389}", "\u{1f44f}",
        "\u{1f525}", "\u{1f440}", "\u{2705}", "\u{274c}",
    ]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(36)), count: 4), spacing: 4) {
            ForEach(commonEmoji, id: \.self) { emoji in
                Button {
                    onPick(emoji)
                } label: {
                    Text(emoji)
                        .font(.title2)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
    }
}

// MARK: - Helpers

extension RoomDetailView {
    static func calendarDay(_ timestampMs: UInt64) -> DateComponents {
        let date = Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
        return Calendar.current.dateComponents([.year, .month, .day], from: date)
    }
}

// MARK: - Deterministic avatar color

private func deterministicColor(for identifier: String) -> Color {
    // FNV-1a over the UTF-8 bytes. Not `hashValue`: Swift seeds that per
    // process, so the "same" user got a different color on every launch and
    // in every other client instance (and `abs(Int.min)` would trap).
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in identifier.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x0000_0100_0000_01b3
    }
    let colors: [Color] = [
        Color(red: 0.40, green: 0.35, blue: 0.85),  // indigo
        Color(red: 0.65, green: 0.30, blue: 0.70),  // purple
        Color(red: 0.80, green: 0.35, blue: 0.50),  // pink
        Color(red: 0.85, green: 0.50, blue: 0.25),  // orange
        Color(red: 0.25, green: 0.65, blue: 0.60),  // teal
        Color(red: 0.30, green: 0.45, blue: 0.80),  // blue
        Color(red: 0.35, green: 0.70, blue: 0.45),  // green
        Color(red: 0.55, green: 0.40, blue: 0.75),  // violet
    ]
    return colors[Int(hash % UInt64(colors.count))]
}

private func localpart(from userId: String) -> String {
    if userId.hasPrefix("@"), let colon = userId.firstIndex(of: ":") {
        return String(userId[userId.index(after: userId.startIndex)..<colon])
    }
    return userId
}

// MARK: - Member Avatar

struct MemberAvatar: View {
    @Environment(AppState.self) private var appState
    let userId: String
    let size: CGFloat

    @State private var avatarImage: NSImage?

    private var initial: String {
        let name = appState.memberDisplayName(for: userId) ?? localpart(from: userId)
        return String(name.prefix(1)).uppercased()
    }

    var body: some View {
        Group {
            if let image = avatarImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Circle()
                        .fill(deterministicColor(for: userId))
                    Text(initial)
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: appState.avatarUrl(for: userId)) {
            guard let mxcUrl = appState.avatarUrl(for: userId) else {
                avatarImage = nil
                return
            }
            if let data = await appState.loadMedia(mxcUri: mxcUrl) {
                avatarImage = NSImage(data: data)
            }
        }
    }
}

// MARK: - Room Avatar

struct RoomAvatar: View {
    let roomName: String
    let roomId: String
    let isPublic: Bool
    let size: CGFloat

    private var initial: String {
        String(roomName.prefix(1)).uppercased()
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.25)
                .fill(deterministicColor(for: roomId))
            Text(initial)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Media

private struct MediaImageView: View {
    @Environment(AppState.self) private var appState
    let message: MessageInfo

    @State private var imageData: Data?
    @State private var loadFailed = false
    @State private var showFullSize = false

    private var aspectRatio: CGFloat {
        guard let w = message.mediaWidth, let h = message.mediaHeight,
              w > 0, h > 0 else { return 4.0 / 3.0 }
        return CGFloat(w) / CGFloat(h)
    }

    private var maxWidth: CGFloat { 300 }

    @State private var decodedImage: NSImage?

    var body: some View {
        Group {
            if let nsImage = decodedImage {
                Button {
                    showFullSize = true
                } label: {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: maxWidth)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .sheet(isPresented: $showFullSize) {
                    FullSizeImageView(image: nsImage, filename: message.body) {
                        showFullSize = false
                    }
                }
            } else if loadFailed {
                Label("Failed to load image", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.secondary.opacity(0.1))
                    ProgressView()
                }
                .frame(width: maxWidth, height: maxWidth / aspectRatio)
            }
        }
        .task(id: message.itemId) {
            let bytes: Data?
            if let mxc = message.mediaSource {
                bytes = await appState.loadMedia(mxcUri: mxc)
            } else {
                bytes = nil
            }

            if let bytes, let img = NSImage(data: bytes) {
                decodedImage = img
            } else {
                loadFailed = true
            }
        }
    }
}

private struct FullSizeImageView: View {
    let image: NSImage
    let filename: String
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(filename)
                    .font(.headline)
                Spacer()
                Button("Done") { onClose() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            ScrollView([.horizontal, .vertical]) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            }
        }
        .frame(minWidth: 600, minHeight: 400)
    }
}

private struct MediaFileView: View {
    @Environment(AppState.self) private var appState
    let message: MessageInfo

    @State private var isDownloading = false
    @State private var errorText: String?

    private var sizeLabel: String {
        guard let size = message.mediaSize else { return "" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(size))
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.fill")
                .font(.title2)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2) {
                Text(message.body)
                    .font(.body)
                if !sizeLabel.isEmpty {
                    Text(sizeLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

            Spacer()

            if isDownloading {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button {
                    saveFile()
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.title2)
                }
                .buttonStyle(.plain)
                .help("Download")
                .disabled(message.mediaSource == nil)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func saveFile() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = message.body
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        isDownloading = true
        errorText = nil
        Task {
            defer { isDownloading = false }
            guard let mxc = message.mediaSource else {
                errorText = "No media source"
                return
            }
            guard let data = await appState.loadMedia(mxcUri: mxc) else {
                errorText = "Download failed"
                return
            }
            do {
                try data.write(to: destination)
            } catch {
                errorText = error.displayMessage
            }
        }
    }
}
