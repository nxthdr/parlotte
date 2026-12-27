import Foundation
import ParlotteSDK

/// The Cmd+K panel's state: what was typed, and which room is highlighted.
///
/// Results are computed from the current room list on demand rather than
/// stored, so rooms that sync in, move or disappear while it's open are right.
public struct QuickSwitcher: Equatable, Sendable {
    public var query = "" {
        didSet { if query != oldValue { highlightedId = nil } }
    }
    /// The room the arrows moved to; nil means the first result.
    private var highlightedId: String?

    public init() {}

    /// Rooms to offer, best first. `rooms` must be most recent first, as
    /// `AppState.rooms` is. With nothing typed: the most recent rooms, without
    /// the open one (`current`), so Return goes back to the previous room.
    public func results(in rooms: [RoomInfo], current: String?) -> [RoomInfo] {
        let joined = rooms.filter { !$0.isInvited }
        let query = FuzzyQuery(query)
        guard !query.isEmpty else { return joined.filter { $0.id != current } }
        return joined.enumerated()
            .compactMap { offset, room in query.score(room.displayName).map { (score: $0, offset: offset, room: room) } }
            // Equally good matches stay most recent first.
            .sorted { ($0.score, $0.offset) < ($1.score, $1.offset) }
            .map(\.room)
    }

    public func highlighted(in results: [RoomInfo]) -> RoomInfo? {
        results.first { $0.id == highlightedId } ?? results.first
    }

    /// Move the highlight by `offset` rows, wrapping around at the ends.
    public mutating func moveHighlight(by offset: Int, in results: [RoomInfo]) {
        guard !results.isEmpty else { return }
        let index = results.firstIndex { $0.id == highlightedId } ?? 0
        let count = results.count
        highlightedId = results[((index + offset) % count + count) % count].id
    }
}

/// Matches a typed query against names. Lower scores are better.
struct FuzzyQuery {
    private let characters: [Character]
    private let words: [[Character]]

    init(_ text: String) {
        words = text.foldedForSearch.split(whereSeparator: \.isWhitespace).map(Array.init)
        characters = Array(words.joined(separator: " "))
    }

    var isEmpty: Bool { characters.isEmpty }

    /// Nil when `name` doesn't match. In order: the whole name, its start, the
    /// start of a word, its initials, inside a word, then the letters in order
    /// with gaps (the tighter the better). A query of several words that isn't
    /// found as a whole matches when each word does, in any order.
    func score(_ name: String) -> Int? {
        let name = Array(name.foldedForSearch)
        if let whole = Self.score(characters, name) { return whole }
        guard words.count > 1 else { return nil }
        var worst = 0
        for word in words {
            guard let score = Self.score(word, name) else { return nil }
            worst = max(worst, score)
        }
        return worst + 1
    }

    private static func score(_ query: [Character], _ name: [Character]) -> Int? {
        guard query.count <= name.count else { return nil }
        if query == name { return 0 }
        if name.starts(with: query) { return 10 }

        let wordStarts = name.indices.filter { i in
            isWordCharacter(name[i]) && (i == 0 || !isWordCharacter(name[i - 1]))
        }
        if wordStarts.contains(where: { name[$0...].starts(with: query) }) { return 20 }
        if query.count > 1, wordStarts.map({ name[$0] }).starts(with: query) { return 30 }
        if name.contains(query) { return 40 }

        return tightestSpan(of: query, in: name).map { 50 + ($0 - query.count) * 10 }
    }

    private static func isWordCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber }

    /// The length of the shortest stretch of `name` with all of `query`'s
    /// characters in order.
    private static func tightestSpan(of query: [Character], in name: [Character]) -> Int? {
        guard let first = query.first else { return nil }
        var best: Int?
        for start in name.indices where name[start] == first {
            var next = 1
            var end = start
            while next < query.count {
                guard let found = name[(end + 1)...].firstIndex(of: query[next]) else { return best }
                end = found
                next += 1
            }
            best = min(best ?? .max, end - start + 1)
        }
        return best
    }
}
