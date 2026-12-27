import Foundation
import ParlotteSDK

/// What's being written in the open room: the text, the people picked from the
/// "@" suggestions, and which suggestion is highlighted.
public struct Composer {
    public var text = "" {
        didSet {
            guard text != oldValue else { return }
            query = Self.query(in: text, caret: Self.caret(from: oldValue, to: text))
            highlightedId = nil
        }
    }

    /// The "@name" being typed: where it is in `text` ("@" included), and the
    /// name so far. Nil when no name is being typed, or after Escape.
    struct Query: Equatable {
        let range: Range<String.Index>
        let name: String
    }
    private(set) var query: Query?
    /// People picked from the suggestions, with the name put in the text.
    private var picked: [(name: String, userId: String)] = []
    /// The suggestion the arrows moved to; nil means the first one.
    private var highlightedId: String?

    /// The room's members, loaded when a name starts being typed.
    var members: MemberList?

    static let maxSuggestions = 6

    public init() {}

    // MARK: - Suggestions

    /// Members to offer for the name being typed, best first: names that start
    /// with it, then with a word that does, then user ids, then anywhere.
    func suggestions(excluding hidden: Set<String>) -> [RoomMemberInfo] {
        guard let query, let members else { return [] }
        let typed = query.name.foldedForSearch
        func rank(_ member: RoomMemberInfo) -> Int {
            let name = member.shownName.foldedForSearch
            if name.hasPrefix(typed) { return 0 }
            if name.split(separator: " ").contains(where: { $0.hasPrefix(typed) }) { return 1 }
            return member.userId.dropFirst().lowercased().hasPrefix(typed) ? 2 : 3
        }
        let found = members.matching(query.name).lazy.filter { !hidden.contains($0.userId) }
        if typed.isEmpty { return Array(found.prefix(Self.maxSuggestions)) }
        return found.enumerated()
            .map { (rank: rank($1), offset: $0, member: $1) }
            .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
            .prefix(Self.maxSuggestions)
            .map(\.member)
    }

    func highlighted(in suggestions: [RoomMemberInfo]) -> RoomMemberInfo? {
        suggestions.first { $0.userId == highlightedId } ?? suggestions.first
    }

    public func highlightedId(in suggestions: [RoomMemberInfo]) -> String? {
        highlighted(in: suggestions)?.userId
    }

    mutating func moveHighlight(by offset: Int, in suggestions: [RoomMemberInfo]) {
        guard !suggestions.isEmpty else { return }
        let index = suggestions.firstIndex { $0.userId == highlightedId } ?? 0
        let count = suggestions.count
        highlightedId = suggestions[((index + offset) % count + count) % count].userId
    }

    /// Put `member`'s name in place of what was typed.
    mutating func pick(_ member: RoomMemberInfo) {
        guard let range = query?.range else { return }
        // One space after it, without doubling one that is already there.
        let gap = text[range.upperBound...].first?.isWhitespace == true ? "" : " "
        text.replaceSubrange(range, with: "@\(member.shownName)\(gap)")
        query = nil
        picked.append((member.shownName, member.userId))
    }

    mutating func dismissSuggestions() { query = nil }

    /// Who the text mentions: people picked whose name is still in it, and
    /// members whose whole user id was typed.
    func mentions(isMember: (String) -> Bool) -> [String] {
        var ids = picked.filter { Self.contains(text, "@\($0.name)") }.map(\.userId)
        ids += text.split(whereSeparator: \.isWhitespace)
            .filter { $0.hasPrefix("@") && $0.contains(":") }
            .flatMap { word in
                // Without the punctuation that may follow: "@bob:example.com,".
                [String(word), String(word.reversed().drop { !$0.isLetter && !$0.isNumber }.reversed())]
            }
            .filter(isMember)
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    // MARK: - Text

    /// `name` in `text`, not as the start of a longer word ("@Al" in "@Alice").
    private static func contains(_ text: String, _ name: String) -> Bool {
        var start = text.startIndex
        while let found = text.range(of: name, range: start..<text.endIndex) {
            guard let next = text[found.upperBound...].first, next.isLetter || next.isNumber else { return true }
            start = found.upperBound
        }
        return false
    }

    /// Where the change from `old` to `new` ended, which is where the caret is.
    /// (SwiftUI's own text selection is only reported after the change.)
    static func caret(from old: String, to new: String) -> String.Index {
        let shared = zip(old, new).prefix { $0 == $1 }.count
        let limit = min(old.count, new.count) - shared
        let after = zip(old.reversed(), new.reversed()).prefix(limit).prefix { $0 == $1 }.count
        return new.index(new.endIndex, offsetBy: -after)
    }

    /// The "@name" that ends at `caret`. The "@" must start a word, so that
    /// e-mail addresses don't count.
    static func query(in text: String, caret: String.Index) -> Query? {
        let before = text[..<caret]
        let start = before.lastIndex(where: \.isWhitespace).map(text.index(after:)) ?? text.startIndex
        guard let at = before[start...].firstIndex(of: "@"),
              before[start..<at].allSatisfy(\.isPunctuation) else { return nil }
        return Query(range: at..<caret, name: String(before[text.index(after: at)...]))
    }
}
