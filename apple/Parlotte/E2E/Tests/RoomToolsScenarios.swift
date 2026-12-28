import Foundation
import ParlotteE2EKit
import Testing

@Suite("Room tools", .serialized, .timeLimit(.minutes(4)))
struct RoomToolsScenarios {
    @Test("A room's notification mode follows the account to another device and decides the badge",
          arguments: [false, true])
    func notificationMode(isPublic: Bool) async throws {
        // Private rooms are encrypted: the server can't see mentions there.
        try await E2EWorld.run("notification mode \(isPublic ? "public" : "encrypted")") { w in
            let user = try await w.user("alice")
            async let laptopApp = w.app(for: user, device: "laptop")
            async let phoneApp = w.app(for: user, device: "phone")
            async let bobApp = w.app(for: w.user("bob"))
            let (laptop, phone, bob) = try await (laptopApp, phoneApp, bobApp)

            // The laptop never opens these rooms, so its badges count.
            let created = try await bob.cmd("create_room", ["name": "Busy", "public": isPublic])
            let busy = try #require(created["roomId"] as? String)
            try await bob.cmd("invite", ["room": busy, "user": user.userId])
            try await laptop.wait("rooms.*.id", "contains", busy)
            try await laptop.cmd("join_room", ["room": busy])
            try await laptop.wait("rooms.*.notificationMode", "eq", ["all"])
            try await phone.wait("rooms.*.notificationMode", "eq", ["all"])
            try await eventually("bob to see alice in the room") {
                try await bob.powerLevels(room: busy)[user.userId] != nil
            }

            // The phone keeps the room open: it says when a message is there.
            try await phone.open(busy)
            try await phone.cmd("send_message", ["body": "hi from alice"])
            try await bob.wait("messages.-1.body", "eq", "hi from alice")

            /// Once the laptop knows of the newest message, badge or not.
            func delivered(_ body: String) async throws {
                try await phone.wait("messages.-1.body", "eq", body)
                let ts = try #require(try await phone.int("messages.-1.timestampMs"))
                try await laptop.wait("rooms.0.lastActivityTs", "gte", ts)
            }
            func send(_ body: String) async throws {
                try await bob.cmd("send_message", ["room": busy, "body": body])
                try await delivered(body)
            }

            try await send("one")
            try await laptop.wait("rooms.0.unreadCount", "eq", 1)

            try await phone.cmd("set_notification_mode", ["room": busy, "mode": "muted"])
            try await phone.wait("rooms.0.notificationMode", "eq", "muted")
            try await laptop.wait("rooms.0.notificationMode", "eq", "muted")
            try await laptop.wait("rooms.0.unreadCount", "eq", 0)
            try await send("two")
            try #require(try await laptop.int("rooms.0.unreadCount") == 0)

            try await laptop.cmd("set_notification_mode", ["room": busy, "mode": "mentions"])
            try await phone.wait("rooms.0.notificationMode", "eq", "mentions")
            try await send("three")
            try #require(try await laptop.int("rooms.0.unreadCount") == 0)
            // A reply mentions the author of the message it answers.
            try await bob.cmd("reply", ["match": "hi from alice", "body": "hi yourself"])
            try await laptop.wait("rooms.0.unreadCount", "eq", 1)

            // So does a mention in a thread.
            let first = try await bob.cmd("thread", ["match": "hi from alice"])
            try #require(first["rootEventId"] != nil)
            try await bob.cmd("composer", ["thread": true, "text": "\(user.userId) hello", "action": "send"])
            try await laptop.wait("rooms.0.unreadCount", "eq", 2)

            // Straight back and forth: the last choice is the one that stays.
            try await laptop.cmd("set_notification_mode", ["room": busy, "mode": "muted"])
            try await laptop.cmd("set_notification_mode", ["room": busy, "mode": "all"])
            try await phone.wait("rooms.0.notificationMode", "eq", "all")
            try await laptop.wait("rooms.0.unreadCount", "gte", 1)
            let before = try #require(try await laptop.int("rooms.0.unreadCount"))
            try await send("four")
            try await laptop.wait("rooms.0.unreadCount", "gt", before)
        }
    }

    @Test("The member list puts admins first and filters by name or user id")
    func memberFilter() async throws {
        try await E2EWorld.run("member filter") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Crew", owner: bob, member: alice)
            try await alice.cmd("set_display_name", ["name": "Aaliyah"])

            func members(_ filter: String) async throws -> [String] {
                let found = try await alice.cmd("members", ["room": room, "filter": filter])["members"]
                return (found as? [[String: Any]] ?? []).compactMap { $0["userId"] as? String }
            }
            // Bob made the room, so he comes before Aaliyah.
            try await eventually("both members, bob first") {
                try await members("") == [bob.user.userId, alice.user.userId]
            }
            try await eventually("alice found by her new name") {
                try await members("aali") == [alice.user.userId]
            }
            try #require(try await members(bob.user.userId) == [bob.user.userId])
            try #require(try await members("nobody here").isEmpty)
        }
    }

    @Test("The quick switcher finds a room by a few letters and opens it")
    func quickSwitcher() async throws {
        try await E2EWorld.run("quick switcher") { w in
            let alice = try await w.app(for: w.user("alice"))
            let bob = try await w.user("bob")
            for name in ["General", "Frontend Team"] {
                try await alice.cmd("create_room", ["name": name])
                try await alice.wait("rooms.*.displayName", "contains", name)
            }
            try await alice.cmd("create_dm", ["user": bob.userId])
            try await alice.open("General")

            try await alice.cmd("quick_switcher", ["action": "open"])
            // Nothing typed: every room but the open one.
            try await alice.wait("quickSwitcher.results.#", "eq", 2)
            try await alice.cmd("quick_switcher", ["query": "bob"])
            try await alice.wait("quickSwitcher.results.#", "eq", 1)

            // Not "e": it can match the random hex at the end of bob's name.
            try await alice.cmd("quick_switcher", ["query": "en"])
            try await alice.wait("quickSwitcher.results", "eq", ["Frontend Team", "General"])
            try await alice.cmd("quick_switcher", ["action": "down"])
            try await alice.wait("quickSwitcher.highlighted", "eq", "General")

            try await alice.cmd("quick_switcher", ["query": "ft", "action": "submit"])
            try await alice.wait("selectedRoomName", "eq", "Frontend Team")
            try await alice.wait("quickSwitcher.isOpen", "eq", false)

            try await alice.cmd("quick_switcher", ["action": "open"])
            try await alice.cmd("quick_switcher", ["action": "close"])
            try await alice.wait("quickSwitcher.isOpen", "eq", false)
            try #require(try await alice.string("selectedRoomName") == "Frontend Team")
        }
    }

    @Test("Picking someone from the @ suggestions notifies them, and only them")
    func mention() async throws {
        try await E2EWorld.run("mention") { w in
            async let carolApp = w.app(for: w.user("carol"))
            let (alice, bob) = try await w.pair()
            let carol = try await carolApp
            try await alice.cmd("set_display_name", ["name": "Zoé Martin"])

            // Alice and Carol join without opening the room, so badges count.
            let room = try #require(try await bob.cmd("create_room", ["name": "Team"])["roomId"] as? String)
            for app in [alice, carol] {
                try await bob.cmd("invite", ["room": room, "user": app.user.userId])
                try await app.wait("rooms.*.id", "contains", room)
                try await app.cmd("join_room", ["room": room])
                try await app.cmd("set_notification_mode", ["room": room, "mode": "mentions"])
            }
            try await eventually("bob to be offered alice by her name") {
                try await bob.cmd("composer", ["room": room, "text": "hello @zo"])
                return try await bob.strings("composer.suggestions") == [alice.user.userId]
            }
            try await bob.cmd("composer", ["action": "pick"])
            try #require(try await bob.string("composer.text") == "hello @Zoé Martin ")
            try await bob.cmd("composer", ["action": "send"])
            try await bob.wait("composer.text", "eq", "")

            try await alice.wait("rooms.0.unreadCount", "eq", 1)
            let sent = try #require(try await bob.int("messages.-1.timestampMs"))
            try await carol.wait("rooms.0.lastActivityTs", "gte", sent - 1000)
            try #require(try await carol.int("rooms.0.unreadCount") == 0)
        }
    }

    @Test("Emoji names and slash commands typed in the composer reach the others")
    func emojiAndCommands() async throws {
        try await E2EWorld.run("emoji and commands") { w in
            async let carolApp = w.app(for: w.user("carol"))
            let (alice, bob) = try await w.pair()
            let carol = try await carolApp
            let room = try await w.sharedRoom("Commands", owner: alice, member: bob)
            func submit(_ text: String) async throws {
                try await alice.cmd("composer", ["room": room, "text": text, "action": "submit"])
            }

            // The first Return completes, the second sends.
            try await submit("done :tada")
            try await alice.cmd("composer", ["action": "submit"])
            try await bob.wait("messages.-1.body", "eq", "done 🎉")
            // Really typed: the text field must take the emoji over too.
            try await alice.cmd("composer", ["text": "", "action": "focus"])
            try await Task.sleep(for: .milliseconds(300))
            for keys in ["a :rocket:", " b"] { try await alice.cmd("key", ["key": keys]) }
            try await alice.wait("composer.text", "eq", "a 🚀 b")
            // Refused, and still there with the caret at the end.
            try await alice.cmd("composer", ["text": "/tpic", "action": "focus"])
            for keys in ["return", "!"] {
                try await Task.sleep(for: .milliseconds(300))
                try await alice.cmd("key", ["key": keys])
            }
            try await alice.wait("composer.text", "eq", "/tpic!")

            try await submit("/me waves")
            try await bob.wait("messages.-1.messageType", "eq", "emote")
            try await alice.cmd("edit", ["match": "waves", "body": "nods"])
            try await bob.wait("messages.-1.body", "eq", "nods")
            try #require(try await bob.string("messages.-1.messageType") == "emote")
            try await submit("/shrug who knows")
            try await bob.wait("messages.-1.body", "eq", "who knows ¯\\_(ツ)_/¯")

            try await submit("/topic Plans")
            try await bob.wait("rooms.0.topic", "eq", "Plans")
            try await submit("/nick Ally")
            try await eventually("bob to see the new name") {
                let members = try await bob.cmd("members", ["room": room])["members"] as? [[String: Any]]
                return members?.contains { $0["displayName"] as? String == "Ally" } == true
            }

            try await submit("/invite \(carol.user.userId)")
            try await carol.wait("rooms.*.id", "contains", room)
            try await carol.cmd("composer", ["room": room])
            // A room she can join by its id, from another room's composer.
            let open = try #require(try await alice.cmd("create_room", ["name": "Open", "public": true])["roomId"] as? String)
            try await bob.cmd("composer", ["room": room, "text": "/join \(open)", "action": "submit"])
            try await bob.wait("selectedRoomId", "eq", open)

            // It asks before leaving.
            try await bob.cmd("composer", ["room": open, "text": "/leave", "action": "submit"])
            try await bob.wait("composer.isConfirmingLeave", "eq", true)

            // A mistake stays there with the reason, and nobody receives it.
            try await submit("/tpic oops")
            try #require(try await alice.string("composer.text") == "/tpic oops")
            try #require(try await alice.string("composer.problem") != nil)
        }
    }

    @Test("Search finds encrypted messages, follows edits and deletions, and goes back through history")
    func search() async throws {
        try await E2EWorld.run("search") { w in
            let (alice, bob) = try await w.pair()
            let plans = try await w.sharedRoom("Plans", owner: alice, member: bob)
            let other = try await w.sharedRoom("Other", owner: alice, member: bob)
            try await alice.open(plans)
            try #require(try await alice.bool("rooms.0.isEncrypted") == true)
            for body in ["Meet at the café tomorrow", "Bring umbrellas", "unrelated"] {
                try await alice.cmd("send_message", ["room": plans, "body": body])
            }
            func search(_ text: String, finds bodies: [String], everywhere: Bool = false) async throws {
                try await eventually("\(text) to find \(bodies)") {
                    try await bob.cmd("search", ["text": "", "everywhere": everywhere])
                    try await bob.cmd("search", ["text": text])
                    try await bob.wait("search.resultsText", "eq", text)
                    return try await bob.strings("search.results.*.body") == bodies
                }
            }

            // Bob is in another room, so these only came in through sync.
            try await search("CAFE tom", finds: ["Meet at the café tomorrow"], everywhere: true)
            try await search("cafe", finds: [])
            try await search("umbr", finds: ["Bring umbrellas"], everywhere: true)
            try await bob.cmd("search", ["action": "open", "index": 0])
            try await bob.wait("selectedRoomId", "eq", plans)
            let event = try #require(try await alice.string("messages.1.eventId"))
            try await staysOnScreen(event, in: bob)

            try await alice.cmd("edit", ["match": "umbrellas", "body": "Bring sunscreen"])
            try await search("sunscreen", finds: ["Bring sunscreen"])
            try await search("umbrellas", finds: [])
            try await alice.cmd("delete", ["match": "sunscreen"])
            try await search("sunscreen", finds: [])

            // Skipped by sync while Bob is away, it's found in the history.
            try await bob.cmd("select_room", ["room": other])
            bob.quit()
            try await alice.cmd("send_message", ["room": plans, "body": "the needle"])
            let hay = Array(repeating: "hay", count: 200).joined(separator: " ")
            for _ in 1...120 { try await alice.cmd("send_message", ["room": plans, "body": hay]) }
            try await alice.wait("messages.*.isLocalEcho", "not_contains", true)
            try await bob.restart()
            try await bob.wait("rooms.*.id", "contains", plans)
            try await bob.open(plans)
            try await bob.cmd("search", ["text": "needle"])
            try await bob.wait("search.resultsText", "eq", "needle")
            try #require(try await bob.strings("search.results.*.body").isEmpty)
            try await bob.cmd("search", ["action": "older"], timeout: 30)
            try await bob.wait("search.results.*.body", "eq", ["the needle"])
        }
    }

    @Test("A thread is read and answered next to the room, which only shows how many replies it has")
    func threads() async throws {
        try await E2EWorld.run("threads") { w in
            let (alice, bob) = try await w.pair()
            let plans = try await w.sharedRoom("Plans", owner: alice, member: bob)
            let other = try await w.sharedRoom("Other", owner: alice, member: bob)
            try await alice.open(plans)
            try await bob.open(plans)
            try await bob.cmd("set_active")
            try await alice.cmd("send_message", ["body": "Lunch on Friday?"])
            try await alice.cmd("send_message", ["body": "And who books?"])
            try await bob.wait("messages.*.body", "eq", ["Lunch on Friday?", "And who books?"])
            let root = try #require(try await bob.string("messages.0.eventId"))

            func write(_ text: String, in app: E2EApp) async throws {
                try await app.cmd("composer", ["text": text, "thread": true, "action": "submit"])
            }

            try await bob.cmd("thread", ["event": root])
            try await bob.wait("thread.messages.*.body", "eq", ["Lunch on Friday?"])
            try await write("I'm in", in: bob)
            try await alice.wait("messages.0.thread.replyCount", "eq", 1)
            try await alice.wait("messages.0.thread.latestBody", "eq", "I'm in")
            try #require(try await alice.strings("messages.*.body") == ["Lunch on Friday?", "And who books?"])

            try await alice.cmd("thread", ["event": root])
            try await alice.wait("thread.messages.*.body", "eq", ["Lunch on Friday?", "I'm in"])
            try await write("/me cheers", in: alice)
            try await bob.wait("thread.messages.-1.body", "eq", "cheers")
            try await bob.cmd("react", ["match": "cheers", "key": "🎉"])
            try await alice.wait("thread.messages.-1.reactions.*.key", "eq", ["🎉"])
            try await alice.cmd("send_file", ["path": try w.pngFile(named: "menu.png"), "thread": true])
            try await bob.wait("thread.messages.-1.body", "eq", "menu.png")
            try await alice.cmd("edit", ["match": "cheers", "body": "cheers loudly"])
            try await bob.wait("thread.messages.2.body", "eq", "cheers loudly")
            try #require(try await bob.strings("messages.*.body") == ["Lunch on Friday?", "And who books?"])

            // Going to a reply opens its thread.
            let reply = try #require(try await bob.string("thread.messages.1.eventId"))
            try await bob.cmd("thread", ["close": true])
            try await bob.wait("thread.rootEventId", "missing")
            let jump = try await bob.cmd("jump_to", ["event": reply])
            try #require(jump["found"] as? Bool == true)
            try #require(try await bob.string("thread.rootEventId") == root)
            try #require(try await bob.string("thread.scrollTarget") == reply)

            // Replies are read along with the room.
            try await write("anyone else?", in: alice)
            try await bob.wait("thread.messages.-1.body", "eq", "anyone else?")
            try await bob.cmd("select_room", ["room": other])
            try await bob.wait("thread.rootEventId", "missing")
            try await alice.cmd("send_message", ["room": other, "body": "elsewhere"])
            try await bob.wait("messages.-1.body", "eq", "elsewhere")
            try await eventually("the thread to be read") {
                let ids = try await bob.strings("rooms.*.id")
                let index = try #require(ids.firstIndex(of: plans))
                return try await bob.int("rooms.\(index).unreadCount") == 0
            }

            // Without its first message, there's still a way to it.
            try await alice.open(plans)
            try await alice.cmd("delete", ["event": root])
            try await bob.open(plans)
            try await bob.wait("messages.0.messageType", "eq", "deleted")
            try await bob.wait("messages.0.thread.replyCount", "eq", 4)
        }
    }

    @Test("A voice message can be recorded, sent and played by the other user, in an encrypted room and in a thread")
    func voiceMessages() async throws {
        try await E2EWorld.run("voice messages") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Plans", owner: alice, member: bob)
            try await alice.open(room)
            try await bob.open(room)
            try await alice.cmd("record", ["action": "start"])
            try await alice.wait("recording.durationMs", "gte", 300)
            try await alice.cmd("record", ["action": "cancel"])
            try await alice.wait("recording.place", "missing")

            /// Bob gets what alice records, and it can be played.
            func record(thread: Bool, arrivesAt path: String) async throws {
                try await alice.cmd("record", ["action": "start", "thread": thread])
                try await alice.wait("recording.durationMs", "gte", 1500)
                try await alice.cmd("record", ["action": "send"])
                try await bob.wait("\(path).messageType", "eq", "voice")
                let length = try #require(try await bob.int("\(path).audio.durationMs"))
                try #require((1500..<10000).contains(length))
                let event = try #require(try await bob.string("\(path).eventId"))
                try await bob.cmd("play", ["event": event])
                // What's in the file, not what the message says. (Whether it
                // plays depends on the machine having a sound output.)
                try await bob.wait("playback.durationMs", "gte", length - 20)
                try await bob.wait("playback.durationMs", "lte", length + 20)
            }
            try await record(thread: false, arrivesAt: "messages.-1")
            try #require(try await bob.int("messages.#") == 1)
            let root = try #require(try await bob.string("messages.0.eventId"))
            try await bob.cmd("thread", ["event": root])
            try await alice.cmd("thread", ["event": root])
            try await record(thread: true, arrivesAt: "thread.messages.1")
            // An answer to a message.
            try await alice.cmd("record", ["action": "start"])
            try await alice.wait("recording.durationMs", "gte", 600)
            try await alice.cmd("record", ["action": "send", "replyTo": root])
            try await bob.wait("messages.1.repliedToEventId", "eq", root)
            try #require(try await bob.int("messages.#") == 2)
        }
    }

    @Test("Custom emoji and stickers of a room's pack reach the other user, in messages, reactions and threads")
    func customEmoji() async throws {
        try await E2EWorld.run("custom emoji") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Fun", owner: alice, member: bob, isPublic: true)
            try await w.makeImagePack(in: room, by: alice.user, emoji: ["blobcat"], stickers: ["wave"])
            try await alice.open(room)
            try await bob.open(room)
            try await alice.wait("imagePacks.0.name", "eq", "Test pack")

            // Typed, picked from the suggestions and sent.
            try await alice.cmd("composer", ["text": "hi :blobc", "action": "pick"])
            try await alice.cmd("composer", ["action": "send"])
            try await bob.wait("messages.0.body", "eq", "hi :blobcat:")
            try await bob.wait("messages.0.images.0.isLoaded", "eq", true)
            // Other apps know it by its mark.
            let first = try #require(try await bob.string("messages.0.eventId"))
            let content = try #require(try await w.event(first, in: room, as: bob.user)["content"] as? [String: Any])
            let html = try #require(content["formatted_body"] as? String)
            try #require(html.contains("<img data-mx-emoticon src=\"mxc://") && html.contains("title=\"blobcat\""))

            // An edit keeps it.
            try await alice.cmd("edit", ["event": first, "body": "hello :blobcat:"])
            try await bob.wait("messages.0.body", "eq", "hello :blobcat:")
            try await bob.wait("messages.0.images.0.name", "eq", "blobcat")

            try await bob.cmd("send_sticker", ["name": "wave", "replyTo": first])
            try await alice.wait("messages.1.messageType", "eq", "sticker")
            try await alice.wait("messages.1.images.0.isLoaded", "eq", true)
            try #require(try await alice.string("messages.1.body") == "Sticker wave")
            try #require(try await alice.string("messages.1.repliedToEventId") == first)

            try await alice.cmd("thread", ["event": first])
            try await bob.cmd("thread", ["event": first])
            try await alice.cmd("send_sticker", ["name": "wave", "thread": true])
            try await bob.wait("thread.messages.1.messageType", "eq", "sticker")
            try #require(try await bob.int("messages.#") == 2)

            // Standard ones too. The panel goes away with a click elsewhere:
            // on a message's text, the room's title, the composer, and on the
            // button that opens it.
            try await alice.cmd("thread", ["close": true])
            // Fits on every screen (CI's is small): the clicks depend on it.
            let size = try await alice.cmd("resize_window", ["width": 1000, "height": 600])
            try #require(size["height"] as? Int == 600)
            for (x, y) in [(360, 192), (340, 26), (500, 570), (938, 570)] {
                try await alice.cmd("click", ["x": 938, "y": 570])
                try await alice.wait("composer.isPickingImage", "eq", true)
                try await alice.cmd("click", ["x": 850, "y": 230])
                try #require(try await alice.bool("composer.isPickingImage") == true)
                try await alice.cmd("click", ["x": x, "y": y])
                try await alice.wait("composer.isPickingImage", "eq", false)
            }
            // Clicking the composer is enough to go on writing.
            try await alice.cmd("click", ["x": 938, "y": 570])
            try await alice.wait("composer.isPickingImage", "eq", true)
            try await alice.cmd("click", ["x": 500, "y": 570])
            try await alice.cmd("key", ["key": "party "])
            try await alice.wait("composer.text", "eq", "party ")
            try await alice.cmd("insert_emoji", ["name": "tada"])
            try await alice.cmd("composer", ["action": "send"])
            try await bob.wait("messages.-1.body", "eq", "party 🎉")
        }
    }

    @Test("A thread from before this device was there counts and shows every reply")
    func olderThread() async throws {
        try await E2EWorld.run("older thread") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Plans", owner: alice, member: bob)
            // Bob has the first message, but not what follows.
            try await alice.open(room)
            try await alice.cmd("send_message", ["body": "the question"])
            try await alice.wait("messages.-1.isLocalEcho", "eq", false)
            try await bob.open(room)
            try await bob.wait("messages.-1.body", "eq", "the question")
            bob.quit()
            let root = try #require(try await alice.string("messages.-1.eventId"))
            try await alice.cmd("thread", ["event": root])
            for body in ["one", "two", "three"] {
                try await alice.cmd("composer", ["text": body, "thread": true, "action": "send"])
            }
            let hay = Array(repeating: "hay", count: 200).joined(separator: " ")
            for _ in 1...60 { try await alice.cmd("send_message", ["body": hay]) }
            try await alice.wait("messages.*.isLocalEcho", "not_contains", true)

            try await bob.restart()
            try await bob.wait("rooms.*.id", "contains", room)
            try await bob.open(room)
            // The answer comes in before what it answers.
            try await alice.cmd("composer", ["text": "four", "thread": true, "action": "send"])
            try await alice.cmd("send_message", ["body": "the end"])
            try await bob.wait("messages.-1.body", "eq", "the end")
            // Scrolling back brings in the replies before what they answer.
            try await eventually("the first message to load") {
                try await bob.cmd("load_older")
                return try await bob.strings("messages.*.body").contains("the question")
            }
            try await bob.wait("messages.*.thread.replyCount", "contains", 4)

            // The same after going there directly.
            let jump = try await bob.cmd("jump_to", ["event": root])
            try #require(jump["found"] as? Bool == true)
            try await bob.wait("messages.*.body", "contains", "the question")
            try await bob.wait("messages.*.thread.replyCount", "contains", 4)
            try await bob.cmd("thread", ["event": root])
            try await bob.wait("thread.messages.*.body", "eq", ["the question", "one", "two", "three", "four"])
            try await alice.cmd("composer", ["text": "five", "thread": true, "action": "send"])
            try await bob.wait("thread.messages.-1.body", "eq", "five")
        }
    }

    @Test("Links show a preview once turned on, and are never sent to the server from an encrypted room")
    func linkPreviews() async throws {
        try await E2EWorld.run("link previews") { w in
            let (alice, bob) = try await w.pair()
            let secret = try await w.sharedRoom("Secret", owner: alice, member: bob)
            let open = try await w.sharedRoom("Open", owner: alice, member: bob, isPublic: true)
            // The homeserver's own welcome page, as the homeserver reaches it.
            let port = URL(string: E2EWorld.homeserver)?.port ?? 8008
            let link = "http://127.0.0.1:\(port)/_matrix/static/"
            for room in [secret, open] {
                try await alice.cmd("send_message", ["room": room, "body": "look at \(link)"])
            }
            try await bob.wait("messages.*.body", "contains", "look at \(link)")
            try #require(try await bob.bool("linkPreviewsEnabled") == false)
            try #require(try await bob.strings("linkPreviews.*.title").isEmpty)

            try await bob.cmd("set_link_previews", ["enabled": true])
            try await bob.wait("linkPreviews.*.title", "eq", ["Synapse is running"])
            try #require(try await alice.strings("linkPreviews.*.title").isEmpty)

            try await bob.open(secret)
            try await bob.wait("messages.*.body", "contains", "look at \(link)")
            try #require(try await bob.strings("linkPreviews.*.title").isEmpty)
            try await expectFailure("asking about a link in an encrypted room") {
                try await bob.cmd("url_preview", ["url": link])
            }
        }
    }
}
