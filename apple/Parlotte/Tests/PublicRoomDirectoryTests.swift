import Testing
import ParlotteSDK
@testable import ParlotteLib

@MainActor
@Suite("Public room directory")
struct PublicRoomDirectoryTests {
    private let mock = MockMatrixClient()
    private let appState = AppState(profile: "test")
    private let directory: PublicRoomDirectory

    init() {
        appState.client = mock
        directory = appState.publicRoomDirectory()
    }

    private func page(_ ids: [String], next: String? = nil) -> PublicRoomsPage {
        PublicRoomsPage(rooms: ids.map {
            PublicRoomInfo(id: $0, name: $0, topic: nil, memberCount: 1, alias: nil)
        }, nextBatch: next)
    }

    @Test("Pages add up to the last one, without repeating a room, in the same search")
    func paging() async {
        mock.publicRoomsPages = [nil: page(["a", "b"], next: "p2"), "p2": page(["b", "c"])]
        await directory.search("x")
        #expect(directory.hasMore)
        await directory.loadMore()
        #expect(directory.rooms.map(\.id) == ["a", "b", "c"])
        #expect(!directory.hasMore)
        await directory.loadMore()
        #expect(mock.publicRoomsCalls.map(\.search) == ["x", "x"])
        #expect(mock.publicRoomsCalls.map(\.since) == [nil, "p2"])
    }

    @Test("A slow answer to an older search is dropped")
    func staleAnswer() async {
        mock.publicRoomsPages = [nil: page(["right"])]
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        mock.publicRoomsGate = { search in
            if search == "old" { for await _ in gate { break } }
        }
        let slow = Task { await directory.search("old") }
        while mock.publicRoomsCalls.isEmpty { await Task.yield() }
        await directory.search("new")
        mock.publicRoomsPages = [nil: page(["stale"])]
        open.yield()
        await slow.value
        #expect(directory.rooms.map(\.id) == ["right"])
        #expect(!directory.isSearching)
    }

    @Test("A failed page keeps the rooms and can be tried again; a failed search shows none")
    func failures() async {
        mock.publicRoomsPages = [nil: page(["a"], next: "p2"), "p2": page(["b"])]
        await directory.search("")
        mock.publicRoomsError = ParlotteError.Network(message: "unreachable")
        await directory.loadMore()
        #expect(directory.rooms.map(\.id) == ["a"])
        #expect(directory.errorMessage != nil)
        mock.publicRoomsError = nil
        await directory.loadMore()
        #expect(directory.rooms.map(\.id) == ["a", "b"])
        #expect(directory.errorMessage == nil)

        mock.publicRoomsError = ParlotteError.Network(message: "unreachable")
        await directory.search("z")
        #expect(directory.rooms.isEmpty)
        #expect(directory.errorMessage != nil)
        #expect(!directory.isSearching)
    }
}
