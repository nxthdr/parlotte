import Foundation
import ParlotteSDK
import Testing
@testable import ParlotteLib

@Suite("Custom emoji and stickers")
@MainActor
struct CustomEmojiTests {
    private let mock = MockMatrixClient()
    private let appState: AppState
    private let room = "!room:example.com"
    private let other = "!other:example.com"

    init() {
        appState = AppState(profile: "emoji-tests-\(UUID().uuidString)")
        appState.client = mock
        mock.imagePacksResult = [
            room: [Self.pack("a", ["party_cat", "cat", "KEKW"]), Self.pack("b", ["cat"])],
            other: [Self.pack("c", ["dog"])],
        ]
    }

    private static func pack(_ id: String, _ names: [String]) -> ImagePack {
        ImagePack(id: id, name: id, images: names.map {
            PackImage(shortcode: $0, body: nil, url: "mxc://x.org/\(id)-\($0)", isEmoticon: true, isSticker: true, info: nil)
        })
    }

    private func open(_ id: String) async {
        appState.selectedRoomId = id
        await appState.loadImagePacks()
    }

    private func suggested(_ text: String) -> [String] {
        appState.composer.text = text
        return appState.composerSuggestions().map(\.id)
    }

    @Test("Offered next to the others, best first, whatever the case; smileys stay smileys")
    func suggestions() async {
        await open(room)
        let cats = suggested("hi :cat")
        #expect(cats.prefix(3) == ["cat mxc://x.org/a-cat", "cat mxc://x.org/b-cat", "party_cat mxc://x.org/a-party_cat"])
        #expect(cats.contains("🐱") && cats.count == 6)
        #expect(suggested(":kek") == ["KEKW mxc://x.org/a-KEKW"])
        #expect(suggested(":KE").first == "KEKW mxc://x.org/a-KEKW")
        for text in [":DD", ":-P", "10:30", ":K"] { #expect(suggested(text).isEmpty) }
    }

    @Test("The one picked is the one sent, also when another pack has the same name")
    func picked() async {
        await open(room)
        appState.composer.text = "hi :cat"
        let second = appState.composerSuggestions()[1]
        appState.pickSuggestion(second)
        #expect(appState.composer.text == "hi :cat: ")
        appState.composer.text += "and :KEKW: not :dog:"
        await appState.sendComposer()?.value
        #expect(mock.timelineSendMessageCalls.map(\.body) == ["hi :cat: and :KEKW: not :dog:"])
        #expect(mock.timelineSendMessageCalls.first?.images.map(\.url).sorted() == ["mxc://x.org/a-KEKW", "mxc://x.org/b-cat"])

        // Typed without picking: the first pack's.
        appState.composer.text = ":cat:!"
        await appState.sendComposer(replyingTo: "$a")?.value
        #expect(mock.timelineSendReplyCalls.first?.images.map(\.url) == ["mxc://x.org/a-cat"])
    }

    @Test("Inserting keeps a space on both sides, and opens no suggestions")
    func insert() async {
        await open(room)
        let image = appState.customEmoji[0]
        appState.insert(image)
        appState.composer.text += "well"
        appState.insert(image)
        #expect(appState.composer.text == ":party_cat: well :party_cat: ")
        #expect(appState.composerSuggestions().isEmpty)
    }

    @Test("Standard emoji are there without any pack, each once, and go in as they are")
    func standard() async {
        #expect(EmojiSearch.groups.count == 9 && EmojiSearch.groups.first?.emoji.first?.emoji == "😀")
        let all = EmojiSearch.groups.flatMap(\.emoji).map(\.emoji)
        #expect(all.count > 1000 && Set(all).count == all.count)
        // Reactions with the same emoji from another app only add up if it's
        // written the same way.
        #expect(["+1", "heart", "x"].map { EmojiSearch.match($0)?.emoji } == ["👍", "\u{2764}\u{fe0f}", "❌"])
        appState.selectedRoomId = room
        appState.composer.text = "hi "
        appState.insert("🎉")
        appState.insert("🎉")
        #expect(appState.composer.text == "hi 🎉🎉" && appState.composerSuggestions().isEmpty)
    }

    @Test("Each room has its own; a late answer goes to its room, and logging out forgets them")
    func rooms() async {
        await open(room)
        mock.duringImagePacks = { [appState, other] in appState.selectedRoomId = other }
        mock.imagePacksResult[room]?.removeLast()
        await appState.loadImagePacks()
        mock.duringImagePacks = nil
        #expect(!appState.customEmoji.contains { $0.shortcode == "cat" })
        await appState.loadImagePacks()
        #expect(appState.customEmoji.map(\.shortcode) == ["dog"])
        #expect(suggested(":dog").first == "dog mxc://x.org/c-dog")
        appState.selectedRoomId = room
        #expect(appState.imagePacks.map(\.id) == ["a"])
        #expect(suggested(":kekw") == ["KEKW mxc://x.org/a-KEKW"])

        mock.duringImagePacks = { [appState] in Task { await appState.logout() } }
        await appState.logout()
        #expect(appState.imagePacksByRoom.isEmpty)
    }

    @Test("A pack that arrives while the room is open, or goes, is noticed with the sync")
    func sync() async {
        await open(room)
        appState.composer.text = "a draft"
        mock.imagePacksResult[room] = [Self.pack("new", ["fox"])]
        await appState.handleSyncUpdate()
        #expect(appState.imagePacks.map(\.id) == ["new"] && appState.composer.text == "a draft")
        appState.composer.text = ""
        #expect(suggested(":fox").first == "fox mxc://x.org/new-fox")
        mock.imagePacksResult[room] = []
        await appState.handleSyncUpdate()
        #expect(appState.imagePacks.isEmpty)
    }

    @Test("Editing keeps the emoji a message had, even from a pack that isn't there")
    func edit() async {
        await open(room)
        appState.messages = [MessageInfo(
            eventId: "$m", sender: "@me:x.org", body: "a a <3",
            formattedBody: #"a <img src="mxc://y.org/gone" alt="a &lt;3" title=":gone:" height="32">"#,
            messageType: "text", timestampMs: 1, isEdited: false, repliedToEventId: nil, mediaSource: nil,
            mediaMimeType: nil, mediaWidth: nil, mediaHeight: nil, mediaSize: nil, reactions: []
        )]
        #expect(appState.messages[0].editableText == "a :gone:")
        await appState.editMessage(eventId: "$m", newBody: "b :gone: :KEKW:")
        #expect(mock.editMessageCalls.first?.images.map(\.url) == ["mxc://y.org/gone", "mxc://x.org/a-KEKW"])
        #expect(mock.editMessageCalls.first?.images.first?.body == "a <3")
    }

    @Test("A sticker goes where it was picked; a failure is shown")
    func stickers() async {
        await open(room)
        let image = appState.customEmoji[0]
        await appState.openThread(rootEventId: "$root")
        appState.composer.isPickingImage = true
        #expect(await appState.sendSticker(image, replyingTo: "$a"))
        #expect(await appState.sendSticker(image, in: .thread))
        #expect(mock.timelineSendStickerCalls.map(\.thread) == [nil, "$root"])
        #expect(mock.timelineSendStickerCalls.map(\.inReplyTo) == ["$a", nil])
        #expect(!appState.composer.isPickingImage)
        mock.timelineSendStickerError = ParlotteError.Network(message: "offline")
        #expect(await !appState.sendSticker(image))
        #expect(appState.errorMessage != nil)
    }

    @Test("Images in messages: only from the homeserver, by name otherwise", arguments: [
        (#"a <img data-mx-emoticon src="mxc://x.org/1" title="cat" alt="a cat" height="32"> b"#, "a :cat: b", ["mxc://x.org/1"]),
        (#"<img src="mxc://x.org/1" title="cat"><img src="mxc://x.org/1" title="cat">"#, ":cat::cat:", ["mxc://x.org/1", "mxc://x.org/1"]),
        (#"<img title=':cat:' src='mxc://x.org/1'/>"#, ":cat:", ["mxc://x.org/1"]),
        (#"<img src="mxc://x.org/1">"#, ":emoji:", ["mxc://x.org/1"]),
        (#"a<img src="https://evil.org/1" title="cat">"#, "a", []),
        (#"a<img data-src="mxc://x.org/1" src="HTTP://evil.org">"#, "a", []),
        (#"a<img src="mxc://x.org/1<b">"#, "a", []),
        (#"a<img alt="cat">"#, "a", []),
    ] as [(String, String, [String])])
    func images(html: String, text: String, urls: [String]) throws {
        let rendered = try #require(MessageRenderCache.attributedString(for: html))
        #expect(String(rendered.characters) == text)
        #expect(rendered.emotes.map(\.url) == urls)
    }

    @Test("Hundreds of images in one message stay text after the first ones")
    func many() throws {
        let html = String(repeating: #"<img src="mxc://x.org/1" title="cat">"#, count: 500)
        let rendered = try #require(MessageRenderCache.attributedString(for: html))
        #expect(rendered.characters.count == 2500)
        #expect(rendered.emotes.count == MessageHtmlRenderer.maxEmotes)
    }

    @Test("Loaded once for all who show it, and again after a failure")
    func loading() async throws {
        mock.downloadMediaError = ParlotteError.Network(message: "offline")
        let remote = appState.remoteImage("mxc://x.org/1", size: .emoji)
        await appState.loadRemoteImage("mxc://x.org/1", size: .emoji)
        #expect(remote.hasFailed && remote.image == nil)
        mock.downloadMediaError = nil
        mock.downloadMediaResult = MediaTestHelpers.png(width: 30, height: 10)
        await appState.loadRemoteImage("mxc://x.org/1", size: .emoji)
        await appState.loadRemoteImage("mxc://x.org/1", size: .emoji)
        let image = try #require(remote.image)
        #expect(image.width == 96 && image.height == 96 && !remote.hasFailed)
        #expect(mock.downloadThumbnailCalls.count == 2)
    }

    @Test("A few at a time, and none for a view that's gone")
    func limited() async {
        mock.downloadMediaResult = MediaTestHelpers.png(width: 10, height: 10)
        var running = 0, most = 0
        mock.duringDownloadThumbnail = {
            running += 1
            most = max(most, running)
            try? await Task.sleep(for: .milliseconds(5))
            running -= 1
        }
        let tasks = (0..<20).map { index in
            Task { await appState.loadRemoteImage("mxc://x.org/\(index)", size: .emoji) }
        }
        await Task.yield()
        for task in tasks.suffix(10) { task.cancel() }
        for task in tasks { await task.value }
        #expect(most == 4)
        #expect(Set(mock.downloadThumbnailCalls) == Set((0..<10).map { "mxc://x.org/\($0)" }))
    }

    @Test("A name that's also a standard emoji's stays the custom one, picked or typed")
    func sameNameAsStandard() async {
        await open(room)
        appState.composer.text = "hi  there"
        appState.composer.text = "hi :ca there"
        appState.composer.text = "hi :cat there"
        appState.pickSuggestion(appState.composerSuggestions()[0])
        appState.finishShortcode()
        #expect(appState.composer.text == "hi :cat: there")

        appState.composer.text = ":cat"
        appState.composer.text = ":cat:"
        appState.finishShortcode()
        #expect(appState.composer.text == ":cat:")
        appState.composer.text = ":dog"
        appState.composer.text = ":dog:"
        appState.finishShortcode()
        #expect(appState.composer.text == "🐶")
    }

    @Test("The same image in two packs is offered once")
    func copies() async {
        mock.imagePacksResult[room] = [Self.pack("a", ["zebra2"]), Self.pack("a", ["zebra2"])]
        await open(room)
        #expect(suggested(":zebra2").count == 1)
    }

    @Test("A thread's draft comes back without the panel, and with the emoji there are now")
    func threadDraft() async {
        await open(room)
        await appState.openThread(rootEventId: "$root")
        appState.threadComposer.text = "draft"
        appState.threadComposer.isPickingImage = true
        appState.closeThread()
        mock.imagePacksResult[room] = [Self.pack("new", ["fox"])]
        await appState.loadImagePacks()
        await appState.openThread(rootEventId: "$root")
        #expect(appState.threadComposer.text == "draft" && !appState.threadComposer.isPickingImage)
        #expect(appState.threadComposer.customEmoji.map(\.shortcode) == ["fox"])
    }
}
