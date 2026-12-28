import AppKit
import ParlotteLib
import ParlotteSDK
import SwiftUI

/// Where a message is written, in the room or in the open thread.
struct ComposerView: View {
    @Environment(AppState.self) private var appState
    let place: ComposerPlace
    @Binding var replyingTo: MessageInfo?
    @FocusState private var isFocused: Bool

    private var placeholder: String {
        if place == .thread { return "Reply in thread" }
        return "Message \(appState.rooms.first { $0.id == appState.selectedRoomId }?.displayName ?? "...")"
    }

    private var problem: String? {
        (appState.voiceDraft?.place == place ? appState.voiceDraft?.problem : nil) ?? appState[composer: place].problem ?? (place == .room || appState.isThreadCoveringRoom ? appState.problem : nil)
    }

    var body: some View {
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

            if let problem = problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Spacing.lg)
                    .padding(.top, Spacing.xs)
            }

            Group {
                if let draft = appState.voiceDraft, draft.place == place {
                    RecordingRow(draft: draft, replyingTo: $replyingTo)
                } else {
                    messageRow
                }
            }
            .frame(minHeight: 20)
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.sm)
            .background(
                RoundedRectangle(cornerRadius: Radius.lg)
                    .fill(AppColor.surfaceRaised)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.lg)
                    .strokeBorder(AppColor.border, lineWidth: 1)
                    // It would take the clicks on its middle line.
                    .allowsHitTesting(false)
            )
            .padding(.horizontal, Spacing.md)
            .padding(.bottom, Spacing.md)
            .padding(.top, Spacing.sm)
        }
    }

    private var messageRow: some View {
        HStack(alignment: .bottom, spacing: Spacing.sm) {
            Button { attachFile() } label: {
                Image(systemName: "paperclip")
                    .font(.body)
                    .foregroundStyle(AppColor.textSecondary)
            }
            .buttonStyle(.plain)
            .help("Attach file")

            TextField(placeholder, text: Bindable(appState)[composer: place].text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.messageBody)
                .lineLimit(1...8)
                .focused($isFocused)
                // Wait a moment: focus set while the quick switcher is
                // still closing, or before this field is on screen
                // (the room just opened), is lost.
                .task(id: appState.composerToFocus) {
                    guard appState.composerToFocus == place,
                          (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
                    isFocused = true
                    if appState.composerToFocus == place { appState.composerToFocus = nil }
                }
                .onSubmit {
                    if appState.completeSuggestion(in: place) {
                        isFocused = true
                    } else {
                        send()
                    }
                }
                .onKeyPress(keys: [.upArrow, .downArrow, .tab, .escape]) { press in
                    guard let suggestion = appState.highlightedSuggestion(in: place) else { return .ignored }
                    switch press.key {
                    case .upArrow: appState.moveSuggestionHighlight(by: -1, in: place)
                    case .downArrow: appState.moveSuggestionHighlight(by: 1, in: place)
                    case .tab: appState.pickSuggestion(suggestion, in: place)
                    default: appState.dismissSuggestions(in: place)
                    }
                    return .handled
                }
                .task(id: appState.isTypingMention(in: place)) {
                    if appState.isTypingMention(in: place) { await appState.loadMentionCandidates(in: place) }
                }
                .onChange(of: appState[composer: place].text) { oldValue, newValue in
                    appState.finishShortcode(in: place)
                    let wasEmpty = oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let isEmpty = newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if wasEmpty && !isEmpty {
                        Task { await appState.sendTypingNotice(isTyping: true) }
                    } else if !wasEmpty && isEmpty {
                        Task { await appState.sendTypingNotice(isTyping: false) }
                    }
                }

            Button { appState[composer: place].isPickingImage.toggle() } label: {
                Image(systemName: "face.smiling")
                    .font(.system(size: 16))
                    .foregroundStyle(AppColor.textSecondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .background(PickerButtonArea())
            .help("Emoji and stickers")
            .accessibilityLabel("Emoji and stickers")

        let canSend = !appState[composer: place].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            Button {
                if canSend { send() } else { Task { await appState.startRecording(in: place) } }
            } label: {
                Image(systemName: canSend ? "arrow.up.circle.fill" : "mic")
                    .font(.system(size: canSend ? 18 : 16))
                    .foregroundStyle(canSend ? AppColor.accent : AppColor.textSecondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            // One recording at a time.
            .disabled(!canSend && appState.voiceDraft != nil)
            .help(canSend ? "Send" : "Record a voice message")
            .accessibilityLabel(canSend ? "Send" : "Record a voice message")
        }
    }

    private func send() {
        if appState.sendComposer(in: place, replyingTo: replyingTo?.eventId) != nil {
            replyingTo = nil
        } else {
            // Return selected the whole text, which the next key would erase.
            Task {
                let window = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first
                (window?.firstResponder as? NSTextView)?.moveToEndOfDocument(nil)
            }
        }
    }

    private func attachFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image, .pdf, .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let thread = place == .thread ? appState.thread?.rootEventId : nil
        Task { await appState.sendAttachment(fileURL: url, inThread: thread) }
    }
}

/// What the "@name", ":emoji" or "/command" being typed could be.
struct ComposerSuggestions: View {
    @Environment(AppState.self) private var appState
    let place: ComposerPlace

    var body: some View {
        let suggestions = appState.composerSuggestions(in: place)
        let highlightedId = appState[composer: place].highlighted(in: suggestions)?.id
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
            .frame(maxWidth: 340)
            .background(AppColor.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.lg))
            .overlay(RoundedRectangle(cornerRadius: Radius.lg).strokeBorder(AppColor.border).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
        }
    }

    private func pick(_ suggestion: Composer.Suggestion) {
        appState.pickSuggestion(suggestion, in: place)
        appState.composerToFocus = place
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
            case .customEmoji(let image):
                RemoteImageView(source: image.url, size: .emoji, width: 22)
                text(":\(image.shortcode):", detail: image.body)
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
