import ParlotteLib
import ParlotteSDK
import SwiftUI

/// The Cmd+K panel: type a few letters, arrows to choose, Return to open,
/// Escape (or a click outside) to close.
struct QuickSwitcherView: View {
    @Environment(AppState.self) private var appState
    @FocusState private var isFocused: Bool

    var body: some View {
        let results = appState.quickSwitcherResults
        let highlightedId = appState.quickSwitcher?.highlighted(in: results)?.id

        ZStack(alignment: .top) {
            Color.black.opacity(0.25)
                .contentShape(Rectangle())
                .onTapGesture { appState.closeQuickSwitcher() }
                .accessibilityHidden(true)

            VStack(spacing: 0) {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(AppColor.textTertiary)
                    TextField("Go to a room or person", text: Binding(
                        get: { appState.quickSwitcher?.query ?? "" },
                        set: { appState.quickSwitcher?.query = $0 }
                    ))
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .focused($isFocused)
                    .onSubmit { appState.openHighlightedRoom() }
                    .onKeyPress(.upArrow) { move(-1) }
                    .onKeyPress(.downArrow) { move(1) }
                    .onKeyPress(.escape) {
                        appState.closeQuickSwitcher()
                        return .handled
                    }
                }
                .padding(Spacing.lg)

                Divider()

                if results.isEmpty {
                    Text("No rooms found")
                        .font(.roomPreview)
                        .foregroundStyle(AppColor.textTertiary)
                        .padding(Spacing.xl)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: Spacing.xxs) {
                                ForEach(results, id: \.id) { room in
                                    row(room, isHighlighted: room.id == highlightedId)
                                }
                            }
                            .padding(Spacing.sm)
                        }
                        .onChange(of: highlightedId) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                    }
                    .frame(height: min(CGFloat(results.count) * 42 + Spacing.lg, 352))
                }
            }
            .frame(width: 480)
            .background(AppColor.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.lg))
            .overlay(RoundedRectangle(cornerRadius: Radius.lg).strokeBorder(AppColor.border))
            .shadow(color: .black.opacity(0.3), radius: 24, y: 8)
            .padding(.top, 96)
        }
        .onAppear { isFocused = true }
    }

    private func row(_ room: RoomInfo, isHighlighted: Bool) -> some View {
        Button { appState.openFromQuickSwitcher(roomId: room.id) } label: {
            HStack(spacing: Spacing.md) {
                RoomAvatar(roomName: room.displayName, roomId: room.id, isPublic: room.isPublic, size: 26)
                Text(room.displayName)
                    .font(.system(size: 14))
                    .foregroundStyle(AppColor.textPrimary)
                    .lineLimit(1)
                Spacer()
                if room.isDirect {
                    Text("Direct message")
                        .font(.system(size: 11))
                        .foregroundStyle(AppColor.textTertiary)
                }
                if room.unreadCount > 0 {
                    Text("\(room.unreadCount)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.xxs)
                        .background(AppColor.unreadBadge, in: Capsule())
                }
            }
            .padding(.horizontal, Spacing.sm)
            .frame(height: 40)
            .background(
                isHighlighted ? AppColor.accent.opacity(0.2) : .clear,
                in: RoundedRectangle(cornerRadius: Radius.sm)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
        .id(room.id)
    }

    private func move(_ offset: Int) -> KeyPress.Result {
        appState.moveQuickSwitcherHighlight(by: offset)
        return .handled
    }
}

/// "Go > Quick Switcher…" in the menu bar, which is what binds Cmd+K.
struct QuickSwitcherCommands: Commands {
    let appState: AppState

    var body: some Commands {
        CommandMenu("Go") {
            Button("Quick Switcher…") {
                // Not behind a sheet, and not with no window to show it in.
                guard let window = NSApp.keyWindow, window.sheetParent == nil,
                      window.attachedSheet == nil else { return }
                appState.toggleQuickSwitcher()
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(!appState.isLoggedIn)
        }
    }
}
