import Foundation
import ParlotteSDK

/// What's being written in the open room: the text, the people picked from the
/// "@" suggestions, and which suggestion is highlighted.
public struct Composer {
    public var text = "" {
        didSet {
            guard text != oldValue else { return }
            problem = nil
            withEmoji = replacingClosedShortcode(typedIn: oldValue)
            query = Self.query(in: text, caret: Self.caret(from: oldValue, to: text), isCustomEmoji: isCustomEmoji)
            highlightedId = nil
            emoji = query?.kind == .emoji ? EmojiSearch.matches(for: query?.term ?? "", limit: Self.maxSuggestions) : []
            customMatches = query?.kind == .emoji ? customEmoji.matching(query?.term ?? "") : []
        }
    }

    /// What can be put in place of what's being typed.
    public enum Suggestion: Identifiable {
        case member(RoomMemberInfo)
        case emoji(String, shortcode: String)
        case customEmoji(PackImage)
        case command(SlashCommand)

        public var id: String {
            switch self {
            case .member(let member): member.userId
            case .emoji(let emoji, _): emoji
            case .customEmoji(let image): "\(image.shortcode) \(image.url)"
            case .command(let command): "/\(command.rawValue)"
            }
        }
    }

    /// The "@name", ":emoji" or "/command" being typed: where it is in `text`
    /// (first character included), and what follows that character so far.
    struct Query: Equatable {
        enum Kind: Character, CaseIterable { case member = "@", emoji = ":", command = "/" }
        let kind: Kind
        let range: Range<String.Index>
        let term: String
    }
    /// Nil when nothing of the sort is being typed, or after Escape.
    private(set) var query: Query?
    /// The emoji for the query, looked up once each time it changes.
    private var emoji: [EmojiSearch.Match] = []
    /// The custom ones.
    private var customMatches: [PackImage] = []
    /// The text with the emoji in place of the ":name:" just finished.
    private(set) var withEmoji: String?
    /// People picked from the suggestions, with the name put in the text.
    private var picked: [(name: String, userId: String)] = []
    /// The custom emoji picked, by name: another pack can have the same one.
    private var pickedEmoji: [String: PackImage] = [:]
    /// The suggestion the arrows moved to; nil means the first one.
    private var highlightedId: String?

    /// Why the text couldn't be sent, until it's changed.
    public internal(set) var problem: String?

    /// The room's members, loaded when a name starts being typed.
    var members: MemberList?

    /// The room's custom emoji.
    var customEmoji: [PackImage] = []
    /// Whether the panel with emoji and stickers is open.
    public var isPickingImage = false

    static let maxSuggestions = 6

    public init() {}

    // MARK: - Suggestions

    func suggestions(excluding hidden: Set<String>) -> [Suggestion] {
        guard let query else { return [] }
        switch query.kind {
        case .member: return members(named: query.term, excluding: hidden).map(Suggestion.member)
        case .emoji:
            // Both kinds, if there are.
            let custom = customMatches.prefix(max(Self.maxSuggestions / 2, Self.maxSuggestions - emoji.count))
            let suggestions = custom.map(Suggestion.customEmoji) + emoji.map { .emoji($0.emoji, shortcode: $0.shortcode) }
            return Array(suggestions.prefix(Self.maxSuggestions))
        case .command:
            return SlashCommand.allCases.filter { $0.rawValue.hasPrefix(query.term.lowercased()) }.map(Suggestion.command)
        }
    }

    /// Members to offer for a name being typed, best first: names that start
    /// with it, then with a word that does, then user ids, then anywhere.
    private func members(named name: String, excluding hidden: Set<String>) -> [RoomMemberInfo] {
        guard let members else { return [] }
        let typed = name.foldedForSearch
        func rank(_ member: RoomMemberInfo) -> Int {
            let name = member.shownName.foldedForSearch
            if name.hasPrefix(typed) { return 0 }
            if name.split(separator: " ").contains(where: { $0.hasPrefix(typed) }) { return 1 }
            return member.userId.dropFirst().lowercased().hasPrefix(typed) ? 2 : 3
        }
        let found = members.matching(name).lazy.filter { !hidden.contains($0.userId) }
        if typed.isEmpty { return Array(found.prefix(Self.maxSuggestions)) }
        return found.enumerated()
            .map { (rank: rank($1), offset: $0, member: $1) }
            .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
            .prefix(Self.maxSuggestions)
            .map(\.member)
    }

    public func highlighted(in suggestions: [Suggestion]) -> Suggestion? {
        suggestions.first { $0.id == highlightedId } ?? suggestions.first
    }

    mutating func moveHighlight(by offset: Int, in suggestions: [Suggestion]) {
        guard !suggestions.isEmpty else { return }
        let index = suggestions.firstIndex { $0.id == highlightedId } ?? 0
        let count = suggestions.count
        highlightedId = suggestions[((index + offset) % count + count) % count].id
    }

    /// Put `suggestion` in place of what was typed.
    mutating func pick(_ suggestion: Suggestion) {
        guard let range = query?.range else { return }
        let new: String
        switch suggestion {
        case .member(let member): new = "@\(member.shownName)"
        case .emoji(let emoji, _): new = emoji
        case .customEmoji(let image): new = ":\(image.shortcode):"
        case .command(let command): new = "/\(command.rawValue)"
        }
        // One space after it, without doubling one that is already there.
        let gap = text[range.upperBound...].first?.isWhitespace == true ? "" : " "
        // First: this isn't a ":name:" being finished by hand.
        query = nil
        text.replaceSubrange(range, with: new + gap)
        query = nil
        if case .member(let member) = suggestion { picked.append((member.shownName, member.userId)) }
        if case .customEmoji(let image) = suggestion { pickedEmoji[image.shortcode] = image }
    }

    mutating func insert(_ emoji: String) {
        text += emoji
        query = nil
    }

    mutating func insert(_ image: PackImage) {
        let gap = text.isEmpty || text.last?.isWhitespace == true ? "" : " "
        text += "\(gap):\(image.shortcode): "
        query = nil
        pickedEmoji[image.shortcode] = image
    }

    /// The custom emoji in the text.
    var images: [PackImage] { (Array(pickedEmoji.values) + customEmoji).named(in: text) }

    private func isCustomEmoji(_ term: String) -> Bool {
        term.count >= 2 && customEmoji.contains { $0.shortcode.lowercased().hasPrefix(term.lowercased()) }
    }

    mutating func dismissSuggestions() { query = nil }

    /// Whether a command's whole name is typed, so there's nothing to complete.
    var hasWholeCommand: Bool {
        query?.kind == .command && SlashCommand(rawValue: query?.term.lowercased() ?? "") != nil
    }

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

    /// Put in the emoji whose ":name:" was just finished. Not done while the
    /// text is being set: the text field wouldn't notice, and would bring the
    /// name back with the next key.
    mutating func finishShortcode() {
        guard let withEmoji else { return }
        text = withEmoji
        query = nil
    }

    /// Nil unless the change from `old` is the colon that ends an emoji's name.
    private func replacingClosedShortcode(typedIn old: String) -> String? {
        guard let query, query.kind == .emoji, let emoji = EmojiSearch.emoji(for: query.term),
              // The room's own goes first.
              !customEmoji.contains(where: { $0.shortcode == query.term }) else { return nil }
        var closed = old
        closed.insert(":", at: query.range.upperBound)
        guard text == closed else { return nil }
        return old.replacingCharacters(in: query.range, with: emoji)
    }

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

    /// The "@name", ":emoji" or "/command" that ends at `caret`.
    static func query(in text: String, caret: String.Index, isCustomEmoji: (String) -> Bool = { _ in false }) -> Query? {
        let before = text[..<caret]
        let start = before.lastIndex(where: \.isWhitespace).map(text.index(after:)) ?? text.startIndex
        // It must start a word: e-mail addresses and "10:30" don't count.
        guard let at = before[start...].firstIndex(where: { Query.Kind(rawValue: $0) != nil }),
              let kind = Query.Kind(rawValue: text[at]),
              before[start..<at].allSatisfy(\.isPunctuation) else { return nil }
        let term = String(before[text.index(after: at)...])
        switch kind {
        // Someone to invite isn't one of the room's members.
        case .member where text.lowercased().hasPrefix("/invite "): return nil
        case .member: break
        case .emoji: guard isShortcode(term) || isCustomEmoji(term) else { return nil }
        case .command: guard at == text.startIndex, term.allSatisfy(\.isLetter) else { return nil }
        }
        return Query(kind: kind, range: at..<caret, term: term)
    }

    /// Whether this could be (the start of) an emoji's name, and not a smiley
    /// such as ":DD" or ":-P".
    private static func isShortcode(_ term: String) -> Bool {
        if term == "+1" || term == "-1" { return true }
        return term.count >= 2 && term.first?.isLetter == true
            && term.allSatisfy { ($0.isLetter && $0.isLowercase) || $0.isNumber || "_-".contains($0) }
    }
}
