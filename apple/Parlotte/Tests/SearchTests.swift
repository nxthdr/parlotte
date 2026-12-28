import Foundation
import ParlotteSDK
import Testing
@testable import ParlotteLib

@MainActor
@Suite("Message search")
struct SearchTests {
    private let mock = MockMatrixClient()
    private let appState = AppState(profile: "test")
    private let room = "!room:x.com"

    init() {
        appState.client = mock
        appState.isLoggedIn = true
        appState.selectedRoomId = room
    }

    private func result(_ id: String, sender: String = "@bob:x.com") -> SearchResult {
        SearchResult(eventId: id, roomId: room, sender: sender, senderName: nil, body: id, timestampMs: 1)
    }

    private func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    @Test("Typing quickly searches once, for the last text; ignored people don't show")
    func typing() async throws {
        mock.searchResults = [result("1"), result("2", sender: "@eve:x.com")]
        appState.ignoredUsers = ["@eve:x.com"]
        appState.openSearch()
        try await settle { mock.searchCalls.count == 1 }
        for text in ["h", "he", "hel"] { appState.setSearchText(text) }
        try await settle { appState.search?.resultsText == "hel" }
        #expect(mock.searchCalls.map(\.query) == ["", "hel"])
        #expect(mock.searchCalls.allSatisfy { $0.roomId == room })
        #expect(appState.search?.results.map(\.eventId) == ["1"])
    }

    @Test("Shows fifty, then fifty more; another scope keeps the text")
    func more() async throws {
        mock.searchResults = (0..<120).map { result("\($0)") }
        appState.openSearch()
        appState.setSearchText("a")
        try await settle { appState.search?.results.count == 50 }
        #expect(appState.search?.hasMore == true)
        for count in [100, 120] {
            appState.showMoreSearchResults()
            try await settle { appState.search?.results.count == count }
        }
        #expect(appState.search?.hasMore == false)
        appState.openSearch(everywhere: true)
        try await settle { mock.searchCalls.last?.roomId == nil }
        #expect(appState.search?.text == "a")
    }

    @Test("Going further back stops at the first new result, or at the start of the room")
    func older() async {
        mock.olderSearchResults = [[], [], [result("old")], [], []]
        appState.openSearch()
        await appState.searchOlderMessages()
        #expect(appState.search?.results.map(\.eventId) == ["old"])
        #expect(mock.olderSearchResults.count == 2)
        #expect(appState.search?.isSearchingOlder == false)
        await appState.searchOlderMessages()
        #expect(mock.olderSearchResults.isEmpty)
        #expect(appState.search?.coverage?.isComplete == true)
    }

    @Test("A failure to go further back is shown and can be tried again")
    func olderFails() async {
        mock.olderSearchResults = [[result("old")]]
        mock.searchOlderError = ParlotteError.Network(message: "offline")
        appState.openSearch()
        await appState.searchOlderMessages()
        #expect(appState.search?.problem?.contains("offline") == true)
        mock.searchOlderError = nil
        await appState.searchOlderMessages()
        #expect(appState.search?.results.map(\.eventId) == ["old"])
    }

    @Test("Messages decrypted late show up by themselves, unless they're in another room")
    func decrypted() async throws {
        appState.openSearch()
        try await settle { mock.searchCalls.count == 1 }
        mock.searchResults = [result("late")]
        appState.handleMessagesDecrypted(roomId: "!other:x.com")
        appState.handleMessagesDecrypted(roomId: room)
        try await settle { appState.search?.results.map(\.eventId) == ["late"] }
        #expect(mock.searchCalls.count == 2)
    }

    @Test("Messages decrypted while going further back show up once that's done")
    func decryptedDuringOlder() async throws {
        mock.olderSearchResults = [[]]
        appState.openSearch()
        try await settle { mock.searchCalls.count == 1 }
        mock.duringSearch = { [mock, appState, late = result("late"), room] in
            mock.duringSearch = nil
            mock.searchResults = [late]
            await appState.handleMessagesDecrypted(roomId: room)
        }
        await appState.searchOlderMessages()
        try await settle { appState.search?.results.map(\.eventId) == ["late"] }
        #expect(mock.searchCalls.count == 3)
        #expect(appState.search?.isSearchingOlder == false)
    }

    @Test("Another room, or logging out, closes it")
    func closes() async {
        appState.openSearch()
        appState.selectedRoomId = "!other:x.com"
        #expect(appState.search == nil)
        appState.openSearch()
        await appState.logout()
        #expect(appState.search == nil)
    }

    @Test("The excerpt marks the starts of words, and skips to the first match", arguments: [
        ("The Café is open", "cafe OP", "The Café is open", ["Café", "op"]),
        ("reopen open", "open", "reopen open", ["open"]),
        ("你好世界", "世界", "你好世界", ["世界"]),
        ("a\nb", "zzz", "a b", []),
        (String(repeating: "word ", count: 30) + "target here", "target", "…" + String(repeating: "word ", count: 7) + "target here", ["target"]),
    ])
    func excerpt(body: String, query: String, text: String, marked: [String]) {
        let excerpt = SearchExcerpt.make(from: body, matching: query)
        #expect(String(excerpt.characters) == text)
        let found = excerpt.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(excerpt[$0.range].characters) }
        #expect(found == marked)
    }
}
