import Foundation
import ParlotteSDK

/// The server's public rooms as Explore shows them: searched by the server,
/// and loaded a page at a time.
@MainActor
@Observable
public final class PublicRoomDirectory {
    public private(set) var rooms: [PublicRoomInfo] = []
    /// A new search is running; `rooms` still holds the previous results.
    public private(set) var isSearching = false
    public private(set) var isLoadingMore = false
    public private(set) var errorMessage: String?
    public var hasMore: Bool { nextBatch != nil }

    typealias Fetch = @MainActor (_ search: String, _ since: String?) async throws -> PublicRoomsPage
    private let fetch: Fetch
    private var query = ""
    private var nextBatch: String?
    /// Counts searches, so that a slow answer to an old one is dropped.
    private var generation = 0

    init(fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    /// Start over with the rooms matching `query` (all of them when blank).
    public func search(_ query: String) async {
        generation += 1
        let current = generation
        self.query = query
        isSearching = true
        isLoadingMore = false
        errorMessage = nil
        do {
            let page = try await fetch(query, nil)
            guard current == generation else { return }
            rooms = page.rooms
            nextBatch = page.nextBatch
        } catch {
            guard current == generation else { return }
            rooms = []
            nextBatch = nil
            errorMessage = error.displayMessage
        }
        isSearching = false
    }

    /// Add the next page, if there is one and it isn't already on its way.
    public func loadMore() async {
        guard let since = nextBatch, !isSearching, !isLoadingMore else { return }
        let current = generation
        isLoadingMore = true
        errorMessage = nil
        do {
            let page = try await fetch(query, since)
            guard current == generation else { return }
            // The directory can shift between two pages and repeat a room.
            let known = Set(rooms.map(\.id))
            rooms += page.rooms.filter { !known.contains($0.id) }
            nextBatch = page.nextBatch
        } catch {
            guard current == generation else { return }
            errorMessage = error.displayMessage
        }
        isLoadingMore = false
    }
}

extension AppState {
    public func publicRoomDirectory(pageSize: UInt32 = 50) -> PublicRoomDirectory {
        PublicRoomDirectory { [weak self] search, since in
            guard let client = self?.client else { return PublicRoomsPage(rooms: [], nextBatch: nil) }
            return try await client.publicRooms(search: search, since: since, limit: pageSize)
        }
    }
}
