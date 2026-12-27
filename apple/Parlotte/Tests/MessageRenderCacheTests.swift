import SwiftUI
import Testing
@testable import ParlotteLib

@Suite("MessageRenderCache")
struct MessageRenderCacheTests {

    // Synchronous availability is the load-bearing contract here. If the cache
    // ever returns nil on the first call for valid HTML and only populates on
    // a later call, MessageBubble renders the plain-text fallback first and
    // then re-renders at a different height after the formatted version is
    // ready. That post-render reflow happens *after* MessageScrollView's
    // scroll-to-bottom fires and clips the last message below the viewport.
    @Test("Returns a non-nil AttributedString synchronously on the first call")
    func synchronousFirstCallForFormattedHtml() {
        let html = "<strong>hello</strong> world"
        let result = MessageRenderCache.attributedString(for: html)
        #expect(result != nil)
        let plain = String(result!.characters)
        #expect(plain.contains("hello"))
        #expect(plain.contains("world"))
    }

    @Test("Returns nil for nil input")
    func nilInput() {
        #expect(MessageRenderCache.attributedString(for: nil) == nil)
    }

    @Test("Returns nil for empty string")
    func emptyInput() {
        #expect(MessageRenderCache.attributedString(for: "") == nil)
    }

    @Test("Subsequent calls for the same HTML still return a value")
    func cachedCallStillReturnsValue() {
        let html = "<em>cached</em> message"
        _ = MessageRenderCache.attributedString(for: html)
        let second = MessageRenderCache.attributedString(for: html)
        #expect(second != nil)
        #expect(String(second!.characters).contains("cached"))
    }

    @Test("Different HTML inputs produce different rendered text")
    func distinctInputsProduceDistinctOutput() {
        let a = MessageRenderCache.attributedString(for: "<p>first</p>")
        let b = MessageRenderCache.attributedString(for: "<p>second</p>")
        #expect(a != nil)
        #expect(b != nil)
        #expect(String(a!.characters).contains("first"))
        #expect(String(b!.characters).contains("second"))
    }
}

@Suite("MessageHtmlRenderer")
struct MessageHtmlRendererTests {
    private func render(_ html: String) -> AttributedString? {
        MessageRenderCache.attributedString(for: html)
    }

    @Test("Block structure becomes plain-text layout", arguments: [
        ("a<br>b", "a\nb"),
        ("a<br/><br/>b", "a\n\nb"),
        ("<p>one</p><p>two</p>", "one\n\ntwo"),
        ("<p>one</p>\n<p>two</p>\n", "one\n\ntwo"),
        ("<div>one</div><div>two</div>", "one\ntwo"),
        ("intro<ul><li>a</li><li>b</li></ul>after", "intro\n\n• a\n• b\n\nafter"),
        ("<ol>\n<li>a</li>\n<li>b</li>\n</ol>", "1. a\n2. b"),
        ("<ul><li><p>a</p></li><li><p>b</p></li></ul>", "• a\n• b"),
        ("<ul><li>a<ol><li>x</li></ol></li><li>b</li></ul>", "• a\n    1. x\n• b"),
        ("<h1>Title</h1>text", "Title\n\ntext"),
        ("<pre><code>\nlet a = 1\n  b\n</code></pre>", "let a = 1\n  b"),
        ("<table><tr><th>a</th><th>b</th></tr><tr><td>1</td><td>2</td></tr></table>", "a\tb\n1\t2"),
        ("a<hr>b", "a\n\n———\n\nb"),
        ("  two \n  words <b> bold </b> end ", "two words bold end "),
    ])
    func blocks(html: String, expected: String) {
        #expect(render(html).map { String($0.characters) } == expected)
    }

    @Test("Entities are decoded once, and never become markup", arguments: [
        ("&lt;b&gt;x&lt;/b&gt; &amp; y", "<b>x</b> & y"),
        ("&amp;lt;", "&lt;"),
        ("&#39;&#x1F600;&nbsp;", "'😀\u{a0}"),
        ("AT&T; a & b &unknown; &#xD800; &", "AT&T; a & b &unknown; &#xD800; &"),
        ("1 < 2", "1 < 2"),
    ])
    func entities(html: String, expected: String) {
        #expect(render(html).map { String($0.characters) } == expected)
    }

    @Test("Inline styles reach the text SwiftUI draws")
    func styles() throws {
        let out = try #require(render("<b>b<i>bi</i></b><code>c</code><u>u</u><del>d</del>p"))
        let runs = out.runs.map { (String(out[$0.range].characters), $0) }
        func run(_ text: String) throws -> AttributedString.Runs.Run {
            try #require(runs.first { $0.0 == text }).1
        }
        #expect(try run("b").inlinePresentationIntent == .stronglyEmphasized)
        #expect(try run("bi").inlinePresentationIntent == [.stronglyEmphasized, .emphasized])
        #expect(try run("c").inlinePresentationIntent == .code)
        #expect(try run("u").underlineStyle == .single)
        #expect(try run("d").strikethroughStyle == .single)
        #expect(try run("p").inlinePresentationIntent == nil)
    }

    @Test("Only vetted links are clickable")
    func links() throws {
        let safe = try #require(render(#"<a href="https://x.org/?a=1&amp;b=2">go</a>"#))
        #expect(safe.runs.first?.link?.absoluteString == "https://x.org/?a=1&b=2")
        for bad in [#"<a href="javascript:alert(1)">go</a>"#, #"<a href="&#106;avascript:x">go</a>"#, "<a>go</a>"] {
            let out = try #require(render(bad))
            #expect(out.runs.allSatisfy { $0.link == nil })
        }
    }

    @Test("Unbalanced or empty markup degrades gracefully")
    func malformed() {
        #expect(render("</b></ul></a>x<b>").map { String($0.characters) } == "x")
        #expect(render("<li>x").map { String($0.characters) } == "• x")
        #expect(render("<p></p>") == nil)
        #expect(render("a <").map { String($0.characters) } == "a <")
    }
}

@Suite("HtmlSanitizer")
struct HtmlSanitizerTests {
    @Test("Strips <img> — NSAttributedString would fetch src")
    func stripsImg() {
        let out = HtmlSanitizer.sanitize(#"hi <img src="https://evil/ping"> there"#)
        #expect(!out.lowercased().contains("<img"))
        #expect(!out.contains("evil"))
    }

    @Test("Strips <script> and its contents")
    func stripsScriptBlock() {
        let out = HtmlSanitizer.sanitize("before<script>alert(1)</script>after")
        #expect(!out.lowercased().contains("<script"))
        #expect(!out.contains("alert"))
        #expect(out.contains("before"))
        #expect(out.contains("after"))
    }

    @Test("Strips <style>, <iframe>, <svg>, <link>, <meta>")
    func stripsOtherRiskyTags() {
        let cases = [
            #"x<style>@import 'https://evil/'</style>y"#,
            #"x<iframe src="https://evil"></iframe>y"#,
            #"x<svg><image href="https://evil"/></svg>y"#,
            #"x<link rel="stylesheet" href="https://evil">y"#,
            #"x<meta http-equiv="refresh" content="0;url=https://evil">y"#,
        ]
        for input in cases {
            let out = HtmlSanitizer.sanitize(input)
            #expect(!out.contains("evil"), "leaked `evil` from: \(input) -> \(out)")
            #expect(out.contains("x") && out.contains("y"))
        }
    }

    @Test("Keeps allowed tags")
    func keepsAllowedTags() {
        let input = "<strong>bold</strong> <em>em</em> <code>c</code>"
        let out = HtmlSanitizer.sanitize(input).lowercased()
        #expect(out.contains("<strong>"))
        #expect(out.contains("<em>"))
        #expect(out.contains("<code>"))
    }

    @Test("Strips on* event handlers")
    func stripsEventHandlers() {
        let out = HtmlSanitizer.sanitize(#"<a href="https://ok" onclick="x()">hi</a>"#)
        #expect(!out.contains("onclick"))
        #expect(out.contains("https://ok"))
    }

    @Test("Neutralises javascript: hrefs")
    func neutralisesJavascriptHrefs() {
        let out = HtmlSanitizer.sanitize(#"<a href="javascript:alert(1)">click</a>"#)
        #expect(!out.lowercased().contains("javascript:"))
        #expect(out.contains("click"))
    }

    @Test("Strips unknown tags but keeps inner text")
    func dropsUnknownTagsKeepsText() {
        let out = HtmlSanitizer.sanitize("<foo>keep me</foo>")
        #expect(!out.contains("<foo>"))
        #expect(out.contains("keep me"))
    }

    // MARK: - Attribute stripping (CSS url() fetch / IP-leak vectors)

    @Test("Strips inline style attributes from allowed tags")
    func stripsStyleAttribute() {
        let out = HtmlSanitizer.sanitize(
            #"<div style="background:url('https://evil/leak')">hi</div>"#
        )
        #expect(!out.contains("style"))
        #expect(!out.contains("evil"))
        #expect(out.lowercased().contains("<div>"))
        #expect(out.contains("hi"))
    }

    @Test("Strips legacy background attribute on table cells")
    func stripsBackgroundAttribute() {
        let out = HtmlSanitizer.sanitize(
            #"<table><td background="https://evil/x">cell</td></table>"#
        )
        #expect(!out.contains("evil"))
        #expect(out.contains("cell"))
    }

    @Test("Strips every attribute except href on <a>")
    func stripsAllOtherAttributes() {
        let out = HtmlSanitizer.sanitize(
            #"<span class="x" id="y" data-mx-spoiler title="t">s</span>"#
        )
        #expect(out.lowercased().contains("<span>"))
        #expect(!out.contains("class"))
        #expect(!out.contains("data-mx"))
    }

    @Test("Keeps safe hrefs, quoted and single-quoted")
    func keepsSafeHrefs() {
        for href in ["https://example.com/x", "mailto:a@b.c", "matrix:r/room:x.y"] {
            let out = HtmlSanitizer.sanitize("<a href=\"\(href)\">l</a>")
            #expect(out.contains(href), "dropped safe href \(href): \(out)")
        }
        let single = HtmlSanitizer.sanitize("<a href='https://example.com/s'>l</a>")
        #expect(single.contains("https://example.com/s"))
    }

    @Test("Rejects entity-encoded and unquoted unsafe schemes")
    func rejectsEncodedAndUnquotedSchemes() {
        let cases = [
            #"<a href="&#106;avascript:alert(1)">x</a>"#,
            #"<a href=javascript:alert(1)>x</a>"#,
            #"<a href="data:text/html,<script>">x</a>"#,
            #"<a href="%6aavascript:alert(1)">x</a>"#,
            #"<a href="  javascript:alert(1)">x</a>"#,
        ]
        for input in cases {
            let out = HtmlSanitizer.sanitize(input)
            #expect(!out.contains("href"), "kept unsafe href from: \(input) -> \(out)")
            #expect(out.contains("x"))
        }
    }

    @Test("Rejects hrefs that could break out of the rebuilt attribute")
    func rejectsQuoteBreakout() {
        let out = HtmlSanitizer.sanitize(
            #"<a href='https://ok/" style="background:url(https://evil)'>x</a>"#
        )
        #expect(!out.contains("evil"))
        #expect(!out.contains("style"))
    }

    @Test("Closing tags are rebuilt clean")
    func closingTagsClean() {
        let out = HtmlSanitizer.sanitize(#"<b>x</b foo="bar">"#)
        #expect(out.contains("</b>"))
        #expect(!out.contains("foo"))
    }
}
