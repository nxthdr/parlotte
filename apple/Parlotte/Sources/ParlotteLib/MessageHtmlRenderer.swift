import Foundation
import SwiftUI

/// A custom emoji in a message.
public struct Emote: Hashable, Sendable {
    public let url: String
    public let name: String
    public let description: String?
    /// Which one in the message it is. Equal neighbours would become one.
    public internal(set) var index = 0
}

public enum EmoteAttribute: AttributedStringKey {
    public typealias Value = Emote
    public static let name = "emote"
}

extension AttributedString {
    var emotes: [Emote] { runs[EmoteAttribute.self].compactMap(\.0) }
}

/// Renders sanitised message HTML (`HtmlSanitizer`'s output: allowlisted tags,
/// no attributes but a vetted `href`) as an `AttributedString`.
///
/// Custom emoji are their ":name:" with an `EmoteAttribute`, for the view to
/// replace.
///
/// Not `NSAttributedString`'s HTML importer: that starts WebKit, on the main
/// thread — ~200 ms for the first message and a few ms for each one after,
/// which froze the first scroll through a room — and its fonts don't survive
/// the conversion for SwiftUI's `Text`, so bold and code came out plain.
enum MessageHtmlRenderer {
    /// More than this in a message stay text: each is a view's worth of work.
    static let maxEmotes = 100

    /// `nil` when there's no visible text, so callers fall back to the body.
    static func render(_ html: String) -> AttributedString? {
        var renderer = Renderer()
        var rest = html[...]
        while !rest.isEmpty {
            if rest.first == "<", let end = rest.firstIndex(of: ">") {
                renderer.tag(rest[rest.index(after: rest.startIndex)..<end])
                rest = rest[rest.index(after: end)...]
            } else {
                // A "<" that opens no tag is text; always consume it.
                let next = rest.dropFirst().firstIndex(of: "<") ?? rest.endIndex
                renderer.text(decodeEntities(rest[..<next]))
                rest = rest[next...]
            }
        }
        // Code blocks end in a newline, which would leave a gap below.
        var output = renderer.output
        while output.characters.last?.isNewline == true {
            output.characters.removeLast()
        }
        return output.characters.isEmpty ? nil : output
    }

    private struct Renderer {
        var output = AttributedString()
        /// Open count per tag. Counters, not a tree: unbalanced markup is common
        /// and only needs to degrade gracefully.
        private var open: [String: Int] = [:]
        private var links: [URL?] = []
        /// One entry per open list: the next number, or `nil` for bullets.
        private var lists: [Int?] = []
        /// Newlines owed before the next text. Owing them (rather than writing
        /// them) collapses adjacent blocks and leaves none at the ends.
        private var owedNewlines = 0
        /// A bullet was just written: "<li><p>text" stays on its line.
        private var afterMarker = false
        private var atLineStart = true
        private var endsWithSpace = false
        private var emoteCount = 0

        mutating func tag(_ raw: Substring) {
            let closing = raw.first == "/"
            let name = String(raw.drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber })
            switch name {
            case "br":
                if !closing { owedNewlines += 1; endLine() }
            case "hr":
                breakLine(2)
                append("———")
                breakLine(2)
            case "p", "h1", "h2", "h3", "h4", "h5", "h6", "pre", "blockquote", "table":
                breakLine(lists.isEmpty ? 2 : 1)
                count(name, closing)
            case "div", "tr", "caption":
                breakLine(1)
            case "img":
                guard var emote = MessageHtmlRenderer.emote(raw) else { return }
                emoteCount += 1
                emote.index = emoteCount
                append(":\(emote.name):", emote: emoteCount <= MessageHtmlRenderer.maxEmotes ? emote : nil)
            case "td", "th":
                if !closing, !atLineStart, owedNewlines == 0 { append("\t") }
                if name == "th" { count(name, closing) }
            case "ul", "ol":
                breakLine(lists.isEmpty || (closing && lists.count == 1) ? 2 : 1)
                if !closing {
                    lists.append(name == "ol" ? 1 : nil)
                } else if !lists.isEmpty {
                    lists.removeLast()
                }
            case "li":
                afterMarker = false
                breakLine(1)
                if !closing { marker() }
            case "a":
                if !closing {
                    links.append(MessageHtmlRenderer.href(raw))
                } else if !links.isEmpty {
                    links.removeLast()
                }
            default:
                count(name, closing)
            }
        }

        mutating func text(_ text: String) {
            guard !isOpen("pre") else {
                // The newline right after <pre> is markup, not content.
                let content = owedNewlines > 0 || output.characters.isEmpty
                    ? String(text.drop { $0.isNewline }) : text
                if !content.isEmpty { append(content) }
                return
            }
            // HTML collapses whitespace, across tags too.
            var collapsed = ""
            var spaceBefore = endsWithSpace || atLineStart || owedNewlines > 0
            for character in text {
                if character != "\u{a0}", character.isWhitespace {
                    if !spaceBefore { collapsed.append(" ") }
                    spaceBefore = true
                } else {
                    collapsed.append(character)
                    spaceBefore = false
                }
            }
            if !collapsed.isEmpty { append(collapsed) }
        }

        private mutating func marker() {
            let indent = String(repeating: "    ", count: max(0, lists.count - 1))
            if let last = lists.indices.last, let number = lists[last] {
                lists[last] = number + 1
                append("\(indent)\(number). ")
            } else {
                append("\(indent)• ")
            }
            afterMarker = true
        }

        private mutating func breakLine(_ newlines: Int) {
            guard !afterMarker else { return }
            owedNewlines = max(owedNewlines, newlines)
            endLine()
        }

        private mutating func endLine() {
            atLineStart = true
            endsWithSpace = false
        }

        private mutating func append(_ text: String, emote: Emote? = nil) {
            if owedNewlines > 0, !output.characters.isEmpty {
                output.append(AttributedString(String(repeating: "\n", count: owedNewlines)))
            }
            owedNewlines = 0
            afterMarker = false
            var run = AttributedString(text)
            run.mergeAttributes(attributes)
            if let emote { run[EmoteAttribute.self] = emote }
            output.append(run)
            endsWithSpace = text.last == " " || text.last == "\t"
            atLineStart = text.last == "\n"
        }

        private var attributes: AttributeContainer {
            var container = AttributeContainer()
            var intent: InlinePresentationIntent = []
            if isOpen("b", "strong", "th", "h1", "h2", "h3", "h4", "h5", "h6") { intent.insert(.stronglyEmphasized) }
            if isOpen("i", "em") { intent.insert(.emphasized) }
            if isOpen("code", "pre") { intent.insert(.code) }
            if !intent.isEmpty { container.inlinePresentationIntent = intent }
            if isOpen("u") { container.underlineStyle = .single }
            if isOpen("s", "del") { container.strikethroughStyle = .single }
            if isOpen("blockquote") { container.foregroundColor = .secondary }
            if let link = links.last ?? nil { container.link = link }
            return container
        }

        private mutating func count(_ tag: String, _ closing: Bool) {
            open[tag] = max(0, open[tag, default: 0] + (closing ? -1 : 1))
        }

        private func isOpen(_ tags: String...) -> Bool {
            tags.contains { open[$0, default: 0] > 0 }
        }
    }

    /// The sanitiser re-emits links as exactly `a href="…"`, scheme vetted.
    private static func href(_ tag: Substring) -> URL? {
        let parts = tag.split(separator: "\"", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        return URL(string: decodeEntities(parts[1]))
    }

    /// Re-emitted by the sanitiser as exactly `img src="…" title="…" alt="…"`.
    private static func emote(_ tag: Substring) -> Emote? {
        let parts = tag.split(separator: "\"", omittingEmptySubsequences: false)
        guard parts.count == 7 else { return nil }
        // Some apps put the colons in.
        let name = decodeEntities(parts[3]).trimmingCharacters(in: CharacterSet(charactersIn: ":").union(.whitespacesAndNewlines))
        let description = decodeEntities(parts[5])
        return Emote(url: String(parts[1]), name: name.isEmpty ? "emoji" : name, description: description.isEmpty ? nil : description)
    }

    private static let namedEntities: [Substring: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{a0}",
        "hellip": "…", "mdash": "—", "ndash": "–", "bull": "•", "middot": "·", "copy": "©",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "laquo": "«", "raquo": "»",
        "rarr": "→", "larr": "←", "times": "×", "euro": "€",
    ]

    static func decodeEntities(_ text: Substring) -> String {
        guard text.contains("&") else { return String(text) }
        var out = ""
        var rest = text
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            rest = rest[amp...]
            let body = rest.dropFirst().prefix(10)
            if let semicolon = body.firstIndex(of: ";"), let decoded = decode(body[..<semicolon]) {
                out += decoded
                rest = rest[rest.index(after: semicolon)...]
            } else {
                out += "&"
                rest = rest.dropFirst()
            }
        }
        return out + rest
    }

    private static func decode(_ entity: Substring) -> String? {
        guard entity.first == "#" else { return namedEntities[entity] }
        let digits = entity.dropFirst()
        let code = digits.first == "x" || digits.first == "X"
            ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
        return code.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
    }
}
