import Foundation
import SwiftUI

/// Synchronous cache of formatted message bodies (HTML → AttributedString).
///
/// **Why synchronous matters.** Rendering in `.onAppear` made each bubble
/// render twice — first the plain-text fallback, then the formatted version,
/// often at a different height — so rows moved after the list had settled.
/// Returning a value on the **first** call keeps the row's height stable.
/// That in turn means it runs on the main thread during layout and has to be
/// fast: see `MessageHtmlRenderer`.
///
/// **Sanitization.** The input is attacker-controlled (any Matrix sender can
/// embed arbitrary HTML in `formatted_body`). We strip tags not on the
/// Matrix-allowlist and neutralise hrefs with unsafe schemes first; the
/// renderer itself never loads anything.
public enum MessageRenderCache {
    private static let cache = NSCache<NSString, AttributedStringBox>()

    public static func attributedString(for formattedBody: String?) -> AttributedString? {
        guard let formattedBody, !formattedBody.isEmpty else { return nil }
        let key = formattedBody as NSString
        if let cached = cache.object(forKey: key) {
            return cached.value
        }
        guard let computed = build(from: formattedBody) else { return nil }
        cache.setObject(AttributedStringBox(value: computed), forKey: key)
        return computed
    }

    private static func build(from html: String) -> AttributedString? {
        MessageHtmlRenderer.render(HtmlSanitizer.sanitize(html))
    }

    private final class AttributedStringBox {
        let value: AttributedString
        init(value: AttributedString) { self.value = value }
    }
}

/// Minimal allowlist-based HTML sanitiser for Matrix `formatted_body` content.
///
/// This is intentionally simple — we don't need a full parser because we only
/// care about cutting out the tags that would make an HTML engine do I/O
/// (image/link/style/iframe fetches) or execute script. Anything
/// unrecognised is dropped tag-only; the text between the tags survives.
public enum HtmlSanitizer {
    /// Tags whose entire *content* is discarded along with the tag itself —
    /// these either fire network requests, execute script, or render outside
    /// the normal DOM flow in ways NSAttributedString can't vet.
    private static let blockTags: Set<String> = [
        "script", "style", "iframe", "object", "embed",
        "svg", "math", "template", "noscript",
    ]

    /// Tags we keep. Re-emitted with **all attributes dropped** — inline
    /// `style`/`background` on an allowed tag would otherwise make the
    /// renderer fetch CSS `url()` resources. The only attribute that
    /// survives is a scheme-validated `href` on `a`.
    /// This matches the Matrix spec's `formatted_body` allowlist, minus
    /// `img` (but see `customEmoji`) and the wrappers we handle
    /// ourselves (`html`, `body`).
    private static let allowedTags: Set<String> = [
        "a", "b", "i", "u", "s", "strong", "em", "del", "code", "pre",
        "blockquote", "p", "br", "hr",
        "h1", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "li",
        "table", "thead", "tbody", "tr", "th", "td", "caption",
        "span", "div",
    ]

    /// Schemes we allow on `a href`. Anything else (javascript:, data:,
    /// file:, vbscript:, about:, chrome:) is replaced with `#`.
    private static let safeHrefSchemes: Set<String> = [
        "http", "https", "mailto", "matrix", "mxc",
    ]

    public static func sanitize(_ html: String) -> String {
        // 1. Drop entire dangerous blocks, tag + content. Covers both the
        //    "fetches URL" family (`iframe`, `object`, `embed`, `svg`) and
        //    the "executes code" family (`script`, `style`).
        var s = html
        for tag in blockTags where html.range(of: tag, options: .caseInsensitive) != nil {
            // Non-greedy, DOTALL-like via `[\s\S]` (regex `.` doesn't match
            // newlines by default in Foundation).
            let pattern = "<\\s*\(tag)\\b[^>]*>[\\s\\S]*?<\\s*/\\s*\(tag)\\s*>"
            s = s.replacingOccurrences(
                of: pattern, with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            // And the self-closing / unclosed variant.
            s = s.replacingOccurrences(
                of: "<\\s*\(tag)\\b[^>]*/?>",
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
        }

        // 2. Re-emit allowed tags stripped of every attribute (except a
        //    validated href on `a`); drop disallowed tags, keeping inner
        //    text. Attribute stripping is what prevents inline `style=`/
        //    `background=` from triggering CSS url() fetches, and it
        //    subsumes `on*` handlers and unsafe href schemes — including
        //    entity-encoded ones, since the scheme check runs on the raw
        //    (undecoded) text and only ASCII-letter schemes pass.
        s = rebuildAllowedTags(s)

        return s
    }

    private static func rebuildAllowedTags(_ html: String) -> String {
        var out = ""
        out.reserveCapacity(html.count)
        var i = html.startIndex
        while i < html.endIndex {
            let c = html[i]
            if c != "<" {
                out.append(c)
                i = html.index(after: i)
                continue
            }
            // Find the matching `>` (simple HTML — we don't try to handle
            // angle brackets inside attributes; Matrix content shouldn't
            // have them, and any residual parse error just shows as text).
            guard let gt = html[i...].firstIndex(of: ">") else {
                out.append(c)
                i = html.index(after: i)
                continue
            }
            let tagText = html[html.index(after: i)..<gt]
            let isClosing = tagText.first == "/"
            let name = extractTagName(tagText)
            if allowedTags.contains(name) {
                if isClosing {
                    out.append("</\(name)>")
                } else if name == "a", let href = safeHref(in: tagText) {
                    out.append("<a href=\"\(href)\">")
                } else {
                    out.append("<\(name)>")
                }
            } else if name == "img", !isClosing {
                out.append(customEmoji(in: tagText) ?? "")
            }
            // else: drop the tag, keep surrounding text.
            i = html.index(after: gt)
        }
        return out
    }

    /// Extract the href value from an `<a ...>` tag body and return it only
    /// if it carries an explicit, allowlisted scheme. The check runs on the
    /// raw attribute text: `&#106;avascript:` or `%6aavascript:` never
    /// matches a pure-ASCII-letter scheme, so encoded schemes are rejected
    /// before the HTML parser gets a chance to decode them.
    private static func safeHref(in tag: Substring) -> String? {
        guard let value = attribute("href", in: tag), let colon = value.firstIndex(of: ":") else { return nil }
        let scheme = value[..<colon].lowercased()
        guard scheme.allSatisfy({ $0.isLetter }), safeHrefSchemes.contains(scheme) else {
            return nil
        }
        // No quotes in the re-embedded value — prevents attribute breakout.
        guard !value.contains("\""), !value.contains("'") else { return nil }
        return value
    }

    private static func attribute(_ name: String, in tag: Substring) -> String? {
        guard let range = tag.range(
            of: "\(name)\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s>]+)",
            options: [.regularExpression, .caseInsensitive]
        ) else { return nil }

        guard let eq = tag[range].firstIndex(of: "=") else { return nil }
        let value = tag[tag.index(after: eq)..<range.upperBound]
            .trimmingCharacters(in: .whitespaces)
        if (value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2)
            || (value.hasPrefix("'") && value.hasSuffix("'") && value.count >= 2)
        {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    /// Images are only kept if they're from the homeserver: anything else could
    /// tell its server who reads the message. All are taken for custom emoji,
    /// as the SDK removes the attribute that says so. Re-emitted with exactly
    /// `src`, `title` and `alt`.
    private static func customEmoji(in tag: Substring) -> String? {
        guard let src = attribute("\\ssrc", in: tag), src.hasPrefix("mxc://"),
              src.dropFirst(6).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._:/-[]".contains($0)) })
        else { return nil }
        let alt = attribute("\\salt", in: tag) ?? ""
        let title = attribute("\\stitle", in: tag) ?? alt
        func quoted(_ value: String) -> String { "\"\(value.replacingOccurrences(of: "\"", with: "&quot;"))\"" }
        return "<img src=\(quoted(src)) title=\(quoted(title)) alt=\(quoted(alt))>"
    }

    private static func extractTagName(_ tag: Substring) -> String {
        var s = tag
        if s.first == "/" { s = s.dropFirst() }
        var name = ""
        for ch in s {
            if ch.isLetter || ch.isNumber { name.append(ch) } else { break }
        }
        return name.lowercased()
    }
}
