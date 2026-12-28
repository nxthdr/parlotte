import ParlotteSDK

/// Finds emoji by their shortcode.
public enum EmojiSearch {
    public struct Match: Equatable, Sendable {
        public let emoji: String
        /// The one that matched, without the colons.
        public let shortcode: String
    }

    /// Read once, when first needed.
    private static let all = allEmoji()
    private static let byShortcode = Dictionary(
        all.flatMap { entry in entry.shortcodes.map { ($0, entry.emoji) } }, uniquingKeysWith: { first, _ in first }
    )

    /// All of them, by their usual shortcode.
    public static let groups: [(group: EmojiGroup, emoji: [Match])] = {
        var groups: [(group: EmojiGroup, emoji: [Match])] = []
        for entry in all {
            if groups.last?.group != entry.group { groups.append((entry.group, [])) }
            groups[groups.count - 1].emoji.append(Match(emoji: entry.emoji, shortcode: entry.shortcodes[0]))
        }
        return groups
    }()

    public static func match(_ shortcode: String) -> Match? {
        emoji(for: shortcode).map { Match(emoji: $0, shortcode: shortcode) }
    }

    static func emoji(for shortcode: String) -> String? { byShortcode[shortcode.lowercased()] }

    /// Best first: the shortcode itself, then those that start with `term`,
    /// then with a word that does, then those that have it anywhere (which
    /// means nothing for just two letters).
    public static func matches(for term: String, limit: Int) -> [Match] {
        let term = term.lowercased()
        var ranked: [[Match]] = [[], [], [], []]
        for entry in all {
            var best: (rank: Int, shortcode: String)?
            for shortcode in entry.shortcodes where shortcode.contains(term) {
                let rank = shortcode == term ? 0
                    : shortcode.hasPrefix(term) ? 1
                    : shortcode.contains("_" + term) ? 2 : 3
                if rank == 3, term.count < 3 { continue }
                if rank < best?.rank ?? 4 { best = (rank, shortcode) }
            }
            if let best { ranked[best.rank].append(Match(emoji: entry.emoji, shortcode: best.shortcode)) }
        }
        return Array(ranked.joined().prefix(limit))
    }
}
