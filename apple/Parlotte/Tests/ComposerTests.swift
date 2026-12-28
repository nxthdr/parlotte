import Testing
import ParlotteSDK
@testable import ParlotteLib

@Suite("Composer")
struct ComposerTests {
    private static func member(_ localpart: String, _ name: String? = nil) -> RoomMemberInfo {
        RoomMemberInfo(userId: "@\(localpart):x.com", displayName: name, avatarUrl: nil, powerLevel: 0, role: "member")
    }

    private func composer(_ members: [RoomMemberInfo] = [
        member("alice", "Alice Martin"), member("bob", "Bob"), member("mal", "Anna Alba"), member("carol"),
    ]) -> Composer {
        var c = Composer()
        c.members = MemberList(members)
        return c
    }

    private func ids(_ c: Composer, hidden: Set<String> = []) -> [String] {
        c.suggestions(excluding: hidden).map { String($0.id.dropFirst().prefix { $0 != ":" }) }
    }

    @Test("A name being typed is recognised at the start of a word only", arguments: [
        ("@", ""), ("@al", "al"), ("hi @al", "al"), ("(@al", "al"), ("line\n@al", "al"),
        ("me@example.com", nil), ("hi", nil), ("@al ", nil), ("", nil),
    ] as [(String, String?)])
    func query(text: String, expected: String?) {
        #expect(Composer.query(in: text, caret: text.endIndex)?.term == expected)
    }

    @Test("Best first: start of the name, start of a word, user id; hidden people aren't offered")
    func order() {
        var c = composer()
        c.text = "@al"
        #expect(ids(c) == ["alice", "mal"])
        c.text = "@ma"
        #expect(ids(c) == ["alice", "mal"])
        #expect(ids(c, hidden: ["@alice:x.com"]) == ["mal"])
        c.text = "@car"
        #expect(ids(c) == ["carol"])
        c.text = "@nobody"
        #expect(ids(c).isEmpty)
    }

    @Test("Never more than six suggestions, even for a bare @")
    func limit() {
        var c = composer((0..<50).map { Self.member("user\($0)") })
        c.text = "@"
        #expect(ids(c).count == 6)
        c.text = "@user"
        #expect(ids(c).count == 6)
    }

    @Test("Picking works in the middle of the text and keeps what follows")
    func pickInTheMiddle() throws {
        var c = composer()
        c.text = "hi , how are you"
        c.text = "hi @b, how are you"
        c.pick(try #require(c.suggestions(excluding: []).first))
        #expect(c.text == "hi @Bob , how are you")
        #expect(ids(c).isEmpty)
        #expect(c.mentions { _ in false } == ["@bob:x.com"])
    }

    @Test("The arrows wrap around, and typing more goes back to the first suggestion")
    func highlight() {
        var c = composer()
        c.text = "@a"
        let all = c.suggestions(excluding: [])
        #expect(all.count >= 2)
        c.moveHighlight(by: -1, in: all)
        #expect(c.highlighted(in: all)?.id == all.last?.id)
        c.moveHighlight(by: 1, in: all)
        #expect(c.highlighted(in: all)?.id == all.first?.id)
        c.moveHighlight(by: 1, in: all)
        c.text = "@al"
        #expect(c.highlighted(in: c.suggestions(excluding: []))?.id == "@alice:x.com")
    }

    @Test("A mention erased from the text notifies nobody; a longer word doesn't count as the name")
    func erased() throws {
        var c = composer([Self.member("al", "Al")])
        c.text = "@a"
        c.pick(try #require(c.suggestions(excluding: []).first))
        #expect(c.mentions { _ in false } == ["@al:x.com"])
        c.text = "@Alfred"
        #expect(c.mentions { _ in false }.isEmpty)
        c.text = "never mind"
        #expect(c.mentions { _ in false }.isEmpty)
    }

    @Test("A whole user id typed by hand mentions members only, once, whatever follows it")
    func typedUserIds() {
        var c = composer()
        c.text = "@bob:x.com, @bob:x.com and @stranger:x.com!"
        #expect(c.mentions { $0 == "@bob:x.com" } == ["@bob:x.com"])
    }

    @Test("An emoji's name is recognised, smileys and times aren't", arguments: [
        (":ta", "ta"), ("so :ta", "ta"), ("(:heart_ey", "heart_ey"), (":+1", "+1"), (":-1", "-1"),
        (":t", nil), (":D", nil), (":DD", nil), (":PP", nil), (":-P", nil), (":)", nil), ("10:30", nil), ("https://x.com", nil), ("#a:bc", nil),
    ] as [(String, String?)])
    func emojiQuery(text: String, expected: String?) {
        #expect(Composer.query(in: text, caret: text.endIndex)?.term == expected)
    }

    @Test("Emoji: the exact name first, picked or finished with a colon")
    func emoji() throws {
        var c = composer()
        c.text = "yes :heart"
        let found = c.suggestions(excluding: [])
        #expect(found.first?.id == "❤️")
        #expect(found.count == 6)
        c.pick(found[0])
        #expect(c.text == "yes ❤️ ")
        // Two letters inside a name mean nothing.
        c.text = "x :dd"
        #expect(ids(c).isEmpty)
        c.text = "yes ❤️ :tada"
        c.text = "yes ❤️ :tada:"
        c.finishShortcode()
        #expect(c.text == "yes ❤️ 🎉")
        #expect(ids(c).isEmpty)
        // Pasted, or after Escape, it stays as it is.
        c.text = "log :tada: line"
        c.finishShortcode()
        #expect(c.text == "log :tada: line")
        c.text = ":tada"
        c.dismissSuggestions()
        c.text = ":tada:"
        c.finishShortcode()
        #expect(c.text == ":tada:")
    }

    @Test("Commands are offered at the very start only, and /invite doesn't offer members")
    func commands() {
        var c = composer()
        c.text = "/"
        #expect(c.suggestions(excluding: []).count == SlashCommand.allCases.count)
        c.text = "/T"
        #expect(c.suggestions(excluding: []).map(\.id) == ["/topic"])
        for text in ["a /t", "/usr/", "/topic x", "/invite @a"] {
            c.text = text
            #expect(ids(c).isEmpty)
        }
    }

    @Test("What a text asks for", arguments: [
        ("hi", .message("hi")), ("//me", .message("/me")), ("/usr/bin is full", .message("/usr/bin is full")),
        ("/", .message("/")), (" /ME  waves\nhi ", .command(.me, argument: "waves\nhi")),
        ("/shrug", .command(.shrug, argument: "")), ("/leave", .command(.leave, argument: "")),
    ] as [(String, SlashCommand.Parsed)])
    func parse(text: String, expected: SlashCommand.Parsed) {
        #expect(SlashCommand.parse(text) == expected)
    }

    @Test("Escape hides the suggestions until the next change")
    func dismiss() {
        var c = composer()
        c.text = "@a"
        c.dismissSuggestions()
        #expect(ids(c).isEmpty)
        c.text = "@al"
        #expect(!ids(c).isEmpty)
    }
}

@MainActor
@Suite("AppState composer")
struct AppStateComposerTests {
    private let mock = MockMatrixClient()
    private let appState = AppState(profile: "test")

    init() async {
        mock.roomMembersResult = [
            RoomMemberInfo(userId: "@me:x.com", displayName: "Me", avatarUrl: nil, powerLevel: 100, role: "admin"),
            RoomMemberInfo(userId: "@bob:x.com", displayName: "Bob", avatarUrl: nil, powerLevel: 0, role: "member"),
        ]
        appState.loggedInUserId = "@me:x.com"
        appState.client = mock
        appState.selectedRoomId = "!room:x.com"
        await appState.roomRefreshTask?.value
    }

    @Test("Sending passes the mentions on, for messages and replies, and empties the composer")
    func send() async throws {
        for reply in [nil, "$e:x.com"] {
            appState.composer.text = "@"
            await appState.loadMentionCandidates()
            // Not ourselves, although we're the admin and first in the list.
            #expect(appState.composerSuggestions().map(\.id) == ["@bob:x.com"])
            appState.pickSuggestion(try #require(appState.highlightedSuggestion()))
            let sending = appState.sendComposer(replyingTo: reply)
            #expect(appState.composer.text.isEmpty)
            await sending?.value
        }
        #expect(mock.timelineSendMessageCalls.map(\.mentions) == [["@bob:x.com"]])
        #expect(mock.timelineSendReplyCalls.map(\.mentions) == [["@bob:x.com"]])
        #expect(mock.timelineSendReplyCalls.map(\.body) == ["@Bob"])
    }

    @Test("Return completes a command, then runs it; /me and /shrug also reply")
    func commands() async {
        appState.composer.text = "/sh"
        #expect(appState.completeSuggestion())
        #expect(appState.composer.text == "/shrug ")
        appState.composer.text = "/shrug"
        #expect(!appState.completeSuggestion())
        await appState.sendComposer()?.value
        appState.composer.text = "/me waves"
        await appState.sendComposer()?.value
        #expect(mock.timelineSendMessageCalls.map(\.body) == ["¯\\_(ツ)_/¯", "waves"])
        #expect(mock.timelineSendMessageCalls.map(\.isEmote) == [false, true])
        appState.composer.text = "/me nods"
        await appState.sendComposer(replyingTo: "$e")?.value
        #expect(mock.timelineSendReplyCalls.map(\.isEmote) == [true])
    }

    @Test("What can't be run stays in the composer with the reason, until it's changed")
    func problems() async {
        for text in ["/nope", "/topic", "/leave now"] {
            appState.composer.text = text
            #expect(appState.sendComposer() == nil)
            #expect(appState.composer.text == text)
            #expect(appState.composer.problem != nil)
            appState.composer.text += "x"
            #expect(appState.composer.problem == nil)
        }
        mock.joinRoomError = ParlotteError.Room(message: "no such room")
        appState.composer.text = "/join #x:x.com"
        await appState.sendComposer()?.value
        #expect(appState.composer.text == "/join #x:x.com")
        #expect(appState.composer.problem?.contains("no such room") == true)
        #expect(appState.selectedRoomId == "!room:x.com")

        // Something else was typed meanwhile: that stays, and so does the error.
        appState.composer.text = "/join #x:x.com"
        let joining = appState.sendComposer()
        appState.composer.text = "next"
        await joining?.value
        #expect(appState.composer.text == "next")
        #expect(appState.problem?.contains("no such room") == true)
    }

    @Test("/join opens the room, /leave asks first and forgets it when the room changes")
    func roomCommands() async {
        appState.composer.text = "/leave"
        await appState.sendComposer()?.value
        #expect(appState.isConfirmingLeave)
        appState.composer.text = "/join #x:x.com"
        await appState.sendComposer()?.value
        #expect(mock.joinRoomCalls == ["#x:x.com"])
        #expect(appState.selectedRoomId == "!joined:x.com")
        #expect(!appState.isConfirmingLeave)
    }

    @Test("Opening another room, or logging out, empties the composer")
    func roomChange() async {
        appState.composer.text = "draft"
        appState.selectedRoomId = "!other:x.com"
        #expect(appState.composer.text.isEmpty)
        appState.composer.text = "draft"
        await appState.logout()
        #expect(appState.composer.text.isEmpty)
    }
}
