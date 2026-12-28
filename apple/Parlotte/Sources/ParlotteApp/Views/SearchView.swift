import ParlotteLib
import ParlotteSDK
import SwiftUI

/// Searches messages, in the open room or in all of them.
struct SearchView: View {
    @Environment(AppState.self) private var appState
    @FocusState private var isFocused: Bool

    var body: some View {
        // Nil while the sheet closes.
        let search = appState.search ?? MessageSearch()
        VStack(spacing: 0) {
            HStack(spacing: Spacing.sm) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(AppColor.textTertiary)
                TextField("Search messages", text: Binding(
                    get: { appState.search?.text ?? "" },
                    set: { appState.setSearchText($0) }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .focused($isFocused)
                Button("Done") { appState.closeSearch() }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(Spacing.lg)

            if appState.selectedRoomId != nil {
                Picker("Search in", selection: Binding(
                    get: { search.roomId == nil },
                    set: { appState.openSearch(everywhere: $0) }
                )) {
                    Text("This Room").tag(false)
                    Text("All Rooms").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, Spacing.lg)
                .padding(.bottom, Spacing.md)
            }

            Divider().opacity(0.5)

            ScrollView {
                LazyVStack(spacing: Spacing.xs) {
                    ForEach(search.results, id: \.eventId) { result in
                        MessageSummaryRow(
                            sender: result.sender,
                            senderName: result.senderName ?? appState.shownName(for: result.sender),
                            date: Date(timeIntervalSince1970: Double(result.timestampMs) / 1000),
                            text: SearchExcerpt.make(from: result.body, matching: search.resultsText),
                            place: search.roomId == nil ? roomName(result.roomId) : nil
                        ) {
                            Task { await appState.openSearchResult(result) }
                        }
                    }
                    if search.hasMore {
                        Button("Show More") { appState.showMoreSearchResults() }
                            .padding(Spacing.md)
                    } else if hasQuery(search) {
                        SearchFooter(search: search)
                    }
                }
                .padding(Spacing.md)
            }
        }
        .frame(width: 520, height: 480)
        .onAppear { isFocused = true }
    }

    private func hasQuery(_ search: MessageSearch) -> Bool {
        search.resultsText.contains { $0.isLetter || $0.isNumber }
    }

    private func roomName(_ roomId: String) -> String? {
        appState.rooms.first { $0.id == roomId }.map { "in \($0.displayName)" }
    }
}

/// Below the results: how far back they go, and a way to go further.
private struct SearchFooter: View {
    @Environment(AppState.self) private var appState
    let search: MessageSearch

    var body: some View {
        VStack(spacing: Spacing.sm) {
            if search.results.isEmpty {
                Text("No messages found")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AppColor.textSecondary)
            }
            Text(explanation)
                .font(.system(size: 12))
                .foregroundStyle(AppColor.textTertiary)
                .multilineTextAlignment(.center)
            if search.roomId != nil, search.coverage?.hasUndecrypted == true {
                Text("Some messages can't be found because this Mac can't decrypt them, or not yet.")
                    .font(.system(size: 12))
                    .foregroundStyle(AppColor.textTertiary)
                    .multilineTextAlignment(.center)
            }
            if search.roomId != nil, search.coverage?.isComplete == false {
                Button { Task { await appState.searchOlderMessages() } } label: {
                    if search.isSearchingOlder {
                        HStack(spacing: Spacing.sm) {
                            ProgressView().controlSize(.small)
                            Text("Searching…")
                        }
                    } else {
                        Text("Search Older Messages")
                    }
                }
                .disabled(search.isSearchingOlder)
            }
            if let problem = search.problem {
                Text(problem)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.lg)
    }

    private var explanation: String {
        guard search.roomId != nil else {
            return "Only messages this Mac has already loaded. Search in a room to go further back."
        }
        guard let coverage = search.coverage else { return "" }
        if coverage.isComplete { return "That's the whole conversation." }
        if let since = coverage.sinceMs {
            let date = Date(timeIntervalSince1970: Double(since) / 1000)
            return "Searched back to \(date.formatted(date: .long, time: .omitted))."
        }
        return "Only messages this Mac has already loaded."
    }
}

/// "Find" in the menu bar, which is what binds Cmd+F.
struct SearchCommands: Commands {
    let appState: AppState

    var body: some Commands {
        CommandGroup(replacing: .textEditing) {
            button("Find in Room…", everywhere: false)
                .keyboardShortcut("f", modifiers: .command)
                .disabled(appState.selectedRoomId == nil)
            button("Find in All Rooms…", everywhere: true)
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!appState.isLoggedIn)
        }
    }

    private func button(_ title: String, everywhere: Bool) -> some View {
        Button(title) {
            // Not behind another sheet, and not with no window to show it in.
            guard let window = NSApp.keyWindow, window.sheetParent == nil, window.attachedSheet == nil else { return }
            appState.closeQuickSwitcher()
            appState.openSearch(everywhere: everywhere)
        }
    }
}
