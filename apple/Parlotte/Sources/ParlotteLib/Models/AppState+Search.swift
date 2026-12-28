import Foundation
import ParlotteSDK

/// The open message search.
public struct MessageSearch {
    public internal(set) var text = ""
    /// The room being searched; nil for all of them.
    public internal(set) var roomId: String?
    public internal(set) var results: [SearchResult] = []
    /// The text `results` are for, which may trail what's being typed.
    public internal(set) var resultsText = ""
    /// Whether there may be more than what's in `results`.
    public internal(set) var hasMore = false
    /// How far back the room can be searched.
    public internal(set) var coverage: SearchCoverage?
    public internal(set) var isSearchingOlder = false
    public internal(set) var problem: String?

    /// Messages were decrypted while searching older ones, which goes first.
    var isOutdated = false
    var limit = Self.pageSize
    /// Tells apart two searches: what an earlier one finds is discarded.
    var request = UUID()

    public init() {}

    static let pageSize: UInt32 = 50
    /// How many pages of history one "Search older messages" may fetch.
    static let olderPages = 10
}

extension AppState {
    /// Search the open room, or all of them.
    public func openSearch(everywhere: Bool = false) {
        guard isLoggedIn else { return }
        let text = search?.text ?? ""
        search = MessageSearch()
        search?.text = text
        search?.roomId = everywhere ? nil : selectedRoomId
        runSearch()
    }

    public func closeSearch() { search = nil }

    public func setSearchText(_ text: String) {
        guard search != nil, search?.text != text else { return }
        search?.text = text
        search?.limit = MessageSearch.pageSize
        // Not for each key of a word typed quickly.
        runSearch(after: .milliseconds(120))
    }

    public func showMoreSearchResults() {
        guard let search, search.hasMore else { return }
        self.search?.limit = search.limit + MessageSearch.pageSize
        runSearch()
    }

    /// Go to a message that was found.
    public func openSearchResult(_ result: SearchResult) async {
        closeSearch()
        if selectedRoomId != result.roomId { selectedRoomId = result.roomId }
        await jumpToMessage(eventId: result.eventId)
    }

    /// Fetch more of the room's history, until something new is found or it's
    /// been quite a few pages.
    public func searchOlderMessages() async {
        guard let client, let roomId = search?.roomId, search?.isSearchingOlder == false else { return }
        search?.isSearchingOlder = true
        search?.problem = nil
        let text = search?.text
        let known = Set(search?.results.map(\.eventId) ?? [])
        // Closed, or looking for something else by now.
        func isCurrent() -> Bool { search?.roomId == roomId && search?.text == text && search?.isSearchingOlder == true }
        defer {
            if search?.roomId == roomId {
                search?.isSearchingOlder = false
                if search?.isOutdated == true { runSearch() }
            }
        }

        for _ in 0..<MessageSearch.olderPages {
            do {
                let coverage = try await client.searchOlderMessages(roomId: roomId)
                guard isCurrent() else { return }
                search?.coverage = coverage
                await runSearch()?.value
                guard isCurrent(), !coverage.isComplete,
                      search?.results.allSatisfy({ known.contains($0.eventId) }) == true else { return }
            } catch {
                if isCurrent() { search?.problem = error.displayMessage }
                return
            }
        }
    }

    /// Late keys unlocked messages, which the open search may now find.
    func handleMessagesDecrypted(roomId: String) {
        guard let search, search.roomId == nil || search.roomId == roomId else { return }
        if search.isSearchingOlder { self.search?.isOutdated = true } else { runSearch() }
    }

    @discardableResult
    private func runSearch(after delay: Duration = .zero) -> Task<Void, Never>? {
        guard let client, let search else { return nil }
        let request = UUID()
        self.search?.request = request
        self.search?.isOutdated = false
        return Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard self.search?.request == request else { return }
            do {
                // One more than shown, to know whether there are more.
                var found = try await client.searchMessages(
                    query: search.text, roomId: search.roomId, limit: search.limit + 1
                )
                let coverage = if let roomId = search.roomId { try await client.searchCoverage(roomId: roomId) } else { nil as SearchCoverage? }
                guard self.search?.request == request else { return }
                let hasMore = found.count > Int(search.limit)
                if hasMore { found.removeLast() }
                self.search?.results = found.filter { !ignoredUsers.contains($0.sender) }
                self.search?.resultsText = search.text
                self.search?.hasMore = hasMore
                self.search?.coverage = coverage
                self.search?.problem = nil
            } catch {
                if self.search?.request == request { self.search?.problem = error.displayMessage }
            }
        }
    }
}

/// The part of a message around the words that were searched for.
public enum SearchExcerpt {
    /// How much to keep before the first of them.
    private static let lead = 40

    /// Chinese and Japanese, written without spaces; as in search.rs.
    private static func isUnspaced(_ character: Character) -> Bool {
        switch character.unicodeScalars.first!.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF: true
        default: false
        }
    }

    public static func make(from body: String, matching query: String) -> AttributedString {
        var text = body.split(whereSeparator: \.isNewline).joined(separator: " ")
        let words = query.split { !$0.isLetter && !$0.isNumber }.map(String.init)

        func matches() -> [Range<String.Index>] {
            words.flatMap { word in
                var found: [Range<String.Index>] = [], from = text.startIndex
                while let range = text.range(
                    of: word, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex
                ) {
                    // Only the start of a word counts, where words are visible.
                    let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
                    if isUnspaced(text[range.lowerBound]) || before.map({ !$0.isLetter && !$0.isNumber || isUnspaced($0) }) ?? true { found.append(range) }
                    from = range.upperBound
                }
                return found
            }
        }

        if let first = matches().map(\.lowerBound).min(),
           text.distance(from: text.startIndex, to: first) > lead * 2 {
            let near = text.index(first, offsetBy: -lead)
            let start = text[near..<first].firstIndex(where: \.isWhitespace).map(text.index(after:)) ?? first
            text = "…" + text[start...]
        }
        var excerpt = AttributedString(text)
        for range in matches() {
            if let range = Range(range, in: excerpt) { excerpt[range].inlinePresentationIntent = .stronglyEmphasized }
        }
        return excerpt
    }
}
