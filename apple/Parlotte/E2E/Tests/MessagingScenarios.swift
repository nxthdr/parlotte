import ParlotteE2EKit
import Testing

/// Two real app instances talking through a real homeserver. Each assertion
/// is made on the *other* user's app, so it proves the full path:
/// UI state → FFI → Rust core → Synapse → sync → the peer's UI state.
@Suite("Messaging", .serialized, .timeLimit(.minutes(3)))
struct MessagingScenarios {
    @Test("Send, reply, react, edit and delete are all seen by the other user")
    func roomRoundTrip() async throws {
        try await E2EWorld.run("room round trip") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Lobby", owner: alice, member: bob)

            // Private rooms are end-to-end encrypted by default — so every
            // message below also proves bob decrypted it.
            try await bob.wait("rooms.*.isEncrypted", "eq", [true])

            try await alice.cmd("send_message", ["room": room, "body": "hello bob"])
            try await bob.wait("messages.-1.body", "eq", "hello bob")
            try await bob.wait("messages.-1.sender", "eq", alice.user.userId)
            let helloId = try #require(try await bob.string("messages.-1.eventId"))

            try await bob.cmd("reply", ["match": "hello bob", "body": "hi alice"])
            try await alice.wait("messages.-1.body", "eq", "hi alice")
            try await alice.wait("messages.-1.repliedToEventId", "eq", helloId)

            try await alice.cmd("react", ["match": "hi alice", "key": "🎉"])
            try await bob.wait("messages.-1.reactions.*.key", "contains", "🎉")

            try await alice.cmd("edit", ["match": "hello bob", "body": "hello bob!"])
            try await bob.wait("messages.*.body", "contains", "hello bob!")
            try await bob.wait("messages.*.isEdited", "contains", true)

            try await alice.cmd("delete", ["match": "hello bob!"])
            try await bob.wait("messages.*.body", "not_contains", "hello bob!")
        }
    }

    @Test("A direct message lands in the DM section for both users")
    func directMessage() async throws {
        try await E2EWorld.run("direct message") { w in
            let (alice, bob) = try await w.pair()

            let created = try await alice.cmd("create_dm", ["user": bob.user.userId])
            let room = try #require(created["roomId"] as? String)
            try await bob.wait("rooms.*.isInvited", "contains", true)
            try await bob.cmd("join_room", ["room": room])
            try await bob.wait("rooms.*.isDirect", "contains", true)
            try await alice.wait("rooms.*.isDirect", "eq", [true])

            try await alice.cmd("send_message", ["room": room, "body": "psst"])
            try await bob.open(room)
            try await bob.wait("messages.-1.body", "eq", "psst")
        }
    }

    @Test("A long room opens on its last message and scrolls only when it should")
    func scrollPosition() async throws {
        try await E2EWorld.run("scroll position") { w in
            let (alice, bob) = try await w.pair()
            // The same size on every screen (CI's is small): a click below
            // depends on it.
            let size = try await alice.cmd("resize_window", ["width": 1100, "height": 600])
            try #require(size["height"] as? Int == 600)
            let room = try await w.sharedRoom("Long", owner: alice, member: bob)
            let other = try #require(try await alice.cmd("create_room", ["name": "Other"])["roomId"] as? String)
            let long = Array(repeating: "lorem ipsum dolor sit amet", count: 30).joined(separator: " ")
            for i in 1...24 {
                try await alice.cmd("send_message", ["room": room, "body": i % 3 == 0 ? "\(i) \(long)" : "message \(i)"])
            }
            try await alice.wait("messages.*.isLocalEcho", "not_contains", true)
            try await bob.wait("messages.-1.body", "contains", "24 ")

            // Opening the room, from cache, lands on the last message.
            for _ in 1...3 {
                try await alice.open(other)
                try await alice.open(room)
                try await alice.wait("messages.-1.body", "contains", "24 ")
                try await settlesAtBottom(alice)
            }

            // It stays there when the list gets less room.
            try await alice.cmd("composer", ["text": "one\ntwo\nthree\nfour"])
            try await settlesAtBottom(alice)
            try await alice.cmd("composer", ["text": ""])
            try await settlesAtBottom(alice)

            // At the bottom, the list follows incoming messages.
            try await bob.cmd("send_message", ["body": "follow \(long)"])
            try await alice.wait("messages.-1.body", "contains", "follow")
            try await settlesAtBottom(alice)

            // In scrollback, an incoming message doesn't move the reader...
            let before = try await scroll(alice, to: "top")
            try #require(before.fromBottom > 100)
            try await bob.cmd("send_message", ["body": "stay \(long)"])
            try await alice.wait("messages.-1.body", "contains", "stay")
            try await Task.sleep(for: .milliseconds(500))
            try #require(try await scroll(alice).fromBottom > before.fromBottom)

            // ...but sending one does.
            try await alice.cmd("send_message", ["body": "mine"])
            try await alice.wait("messages.-1.body", "eq", "mine")
            try await settlesAtBottom(alice)

            // So does the button in the list's corner, and from there new
            // messages are followed again.
            _ = try await scroll(alice, to: "top")
            try await alice.cmd("click", ["x": 1067, "y": 496])
            try await settlesAtBottom(alice)
            try await bob.cmd("send_message", ["body": "after \(long)"])
            try await alice.wait("messages.-1.body", "contains", "after")
            try await settlesAtBottom(alice)
        }
    }

    @Test("Older messages load while scrolling up without moving what's on screen")
    func historyOnScroll() async throws {
        try await E2EWorld.run("history on scroll") { w in
            let alice = try await w.app(for: w.user("alice"))
            let room = try #require(try await alice.cmd("create_room", ["name": "History"])["roomId"] as? String)
            try await alice.open(room)
            let long = Array(repeating: "lorem ipsum dolor sit amet", count: 30).joined(separator: " ")
            for i in 1...160 {
                try await alice.cmd("send_message", ["room": room, "body": i % 4 == 0 ? "\(i) \(long)" : "message \(i)"])
            }
            try await alice.wait("messages.*.isLocalEcho", "not_contains", true)

            // A relaunch opens on the latest cached chunk, not the whole room.
            // Repeated because the page lands on a different frame each time.
            for _ in 1...3 {
                try await alice.restart()
                try await alice.wait("rooms.*.id", "contains", room)
                try await alice.open(room)
                try await alice.wait("messages.-1.body", "contains", "160 ")
                try await settlesAtBottom(alice)

                // At rest, the app gets history ready ahead of the reader.
                try await eventually("history to be ready above the reader") {
                    try await scroll(alice).scrollable > 1500
                }
                let count = try #require(try await alice.int("messages.#"))
                try #require(count < 160)

                // Pages can still land mid-gesture. The list must go exactly
                // where the fingers send it: a jump shows up as movement
                // nobody asked for.
                async let page = alice.cmd("load_older")
                try await flickMovesOnlyWithTheFingers(alice)
                _ = try await page
                try #require(try #require(try await alice.int("messages.#")) > count)
                try await flickMovesOnlyWithTheFingers(alice)
            }

            // Scrolling hard without a pause must not hit the top of what's
            // loaded: macOS ends the scroll there.
            try await alice.restart()
            try await alice.wait("rooms.*.id", "contains", room)
            try await alice.open(room)
            try await settlesAtBottom(alice)
            let samples = try #require(try await alice.cmd("flick", ["speed": 3, "times": 2])["samples"] as? [[String: Int]])
            let (first, last) = (try #require(samples.first), try #require(samples.last))
            let moved = try #require(last["fromBottom"]) - (try #require(first["fromBottom"]))
            let sent = try #require(last["sent"])
            let (top, slowest) = (samples.compactMap { $0["fromTop"] }.min() ?? -1, zip(samples, samples.dropFirst()).map { $1["ms"]! - $0["ms"]! }.max() ?? -1)
            let strays = zip(samples, samples.dropFirst()).filter { $1["sent"]! - $0["sent"]! != $1["fromBottom"]! - $0["fromBottom"]! }
                .map { "\($0) then \($1)" }.joined(separator: "\n")
            try #require(abs(sent - moved) <= 2, "sent \(sent), moved \(moved), closest to top \(top), slowest frame \(slowest) ms\n\(strays)")
        }
    }

    @Test("A room whose latest events are barely visible fills up with history by itself")
    func shortRoomFills() async throws {
        try await E2EWorld.run("short room fills") { w in
            let user = try await w.user("alice")
            let alice = try await w.app(for: user)
            let room = try #require(try await alice.cmd("create_room", ["name": "Sparse", "public": true])["roomId"] as? String)
            for i in 1...40 { try await alice.cmd("send_message", ["room": room, "body": "message \(i)"]) }
            try await alice.wait("messages.*.isLocalEcho", "not_contains", true)
            // Not displayed, and more than the first sync brings.
            for i in 1...30 { try await alice.cmd("set_room_topic", ["room": room, "topic": "topic \(i)"]) }

            let phone = try await w.app(for: user, device: "phone")
            try await phone.wait("rooms.*.id", "contains", room)
            try await phone.open(room)
            try await phone.wait("messages.-1.body", "eq", "message 40")
            try await settlesAtBottom(phone)

            // The first device had the whole room open when all that arrived,
            // and may have been cut back to the latest events. It must be able
            // to get everything back.
            try await eventually("the whole history to load again") {
                try await alice.cmd("load_older")
                return try await alice.int("messages.#") == 40
            }
        }
    }

    @Test("Jumping to an old message or a date shows it, and the way back leads to the latest")
    func jump() async throws {
        try await E2EWorld.run("jump") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Archive", owner: alice, member: bob)
            let long = Array(repeating: "lorem ipsum dolor sit amet", count: 30).joined(separator: " ")
            var fifth = ""
            for i in 1...160 {
                try await alice.cmd("send_message", ["room": room, "body": i % 4 == 0 ? "\(i) \(long)" : "message \(i)"])
                guard i == 5 else { continue }
                try await bob.wait("messages.-1.body", "eq", "message 5")
                fifth = try #require(try await bob.string("messages.-1.eventId"))
            }
            // Alice's reply arrives last, about something far up.
            try await alice.wait("messages.*.isLocalEcho", "not_contains", true)
            try await alice.cmd("jump_to", ["event": fifth])
            try await alice.cmd("reply", ["event": fifth, "body": "remember this?"])
            try await alice.wait("messages.-1.body", "eq", "remember this?")
            try await alice.wait("isShowingHistory", "eq", false)
            try await bob.wait("messages.-1.body", "eq", "remember this?", timeout: 30)

            // Relaunched, bob has only the latest messages at hand.
            try await bob.restart()
            try await bob.wait("rooms.*.id", "contains", room)
            try await bob.open(room)
            try await bob.wait("messages.-1.repliedToEventId", "eq", fifth)
            try #require(!(try await bob.strings("messages.*.eventId").contains(fifth)))

            try await bob.cmd("jump_to", ["event": fifth])
            try await bob.wait("isShowingHistory", "eq", true)
            try await bob.wait("messages.*.eventId", "contains", fifth)
            try await staysOnScreen(fifth, in: bob)

            // From there everything newer loads too, ending at the latest.
            try await eventually("the newer messages to load") {
                try await scroll(bob, to: "bottom")
                return try await bob.string("messages.-1.body") == "remember this?"
            }
            try await bob.wait("isShowingHistory", "eq", false)
            try await settlesAtBottom(bob)

            // The first message of the day; then a new message brings bob back.
            try await bob.cmd("jump_to", ["date": E2EWorld.today()])
            try await bob.wait("messages.*.body", "contains", "message 1")
            let first = try #require(try await bob.strings("messages.*.eventId").first)
            try await staysOnScreen(first, in: bob)
            try await bob.cmd("send_message", ["body": "found it"])
            try await alice.wait("messages.-1.body", "eq", "found it")
            try await bob.wait("messages.-1.body", "eq", "found it")
            try await settlesAtBottom(bob)
        }
    }

    @Test("Pinned messages are shared, follow edits, lead to the message, and go when unpinned or deleted")
    func pins() async throws {
        try await E2EWorld.run("pins") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Notices", owner: alice, member: bob)
            try await alice.cmd("send_message", ["room": room, "body": "wifi: tulip"])
            try await alice.cmd("send_message", ["room": room, "body": "lunch at 1"])
            try await alice.wait("pins.canPin", "eq", true)
            try await alice.cmd("pin", ["match": "wifi"])
            try await alice.cmd("pin", ["match": "lunch"])
            try await bob.wait("pins.messages.*.body", "eq", ["wifi: tulip", "lunch at 1"])
            // An ordinary member can't pin.
            try #require(try await bob.bool("pins.canPin") == false)

            try await alice.cmd("edit", ["match": "wifi", "body": "wifi: orchid"])
            try await bob.wait("pins.messages.*.body", "contains", "wifi: orchid")

            // Bob gets there from a list that no longer has the message.
            let long = Array(repeating: "lorem ipsum dolor sit amet", count: 30).joined(separator: " ")
            for i in 1...60 { try await alice.cmd("send_message", ["room": room, "body": "\(i) \(long)"]) }
            try await bob.wait("messages.-1.body", "contains", "60 ", timeout: 30)
            try await bob.restart()
            try await bob.wait("rooms.*.id", "contains", room)
            try await bob.open(room)
            try await bob.wait("pins.messages.#", "eq", 2)
            _ = try await bob.cmd("open_pin")
            let wifi = try #require(try await bob.cmd("open_pin")["eventId"] as? String)
            try await bob.wait("messages.*.eventId", "contains", wifi)
            try await staysOnScreen(wifi, in: bob)

            try await alice.cmd("jump_to", ["event": wifi])
            // Two changes at once: neither undoes the other.
            let last = try #require(try await alice.string("messages.-1.eventId"))
            async let pinning = alice.cmd("pin", ["event": last])
            async let unpinning = alice.cmd("pin", ["event": wifi, "pinned": false])
            _ = try await (pinning, unpinning)
            try await bob.wait("pins.messages.*.eventId", "not_contains", wifi)
            try await bob.wait("pins.messages.*.eventId", "contains", last)
            try await alice.cmd("pin", ["event": last, "pinned": false])
            try await bob.wait("pins.messages.*.body", "eq", ["lunch at 1"])
            try await alice.cmd("delete", ["match": "lunch"])
            try await bob.wait("pins.messages.#", "eq", 0)
        }
    }

    @Test("Everyone sees who read up to where, and who reacted")
    func receiptsAndReactions() async throws {
        try await E2EWorld.run("receipts and reactions") { w in
            let (alice, bob) = try await w.pair()
            let (aliceId, bobId) = (alice.user.userId, bob.user.userId)
            let room = try await w.sharedRoom("Seen", owner: alice, member: bob)
            for body in ["one", "two"] { try await alice.cmd("send_message", ["room": room, "body": body]) }
            try await bob.wait("messages.-1.body", "eq", "two")

            // Not looking: nothing is marked as read, not even once more
            // arrives, until the app has the focus.
            try await Task.sleep(for: .milliseconds(500))
            try #require(try await alice.state("messages.*.readBy") as? [[String]] == [[], []])
            try await bob.cmd("set_active")
            try await alice.wait("messages.*.readBy", "eq", [[], [bobId]])

            // Something that isn't displayed takes the receipt further.
            try await alice.cmd("set_room_topic", ["room": room, "topic": "new"])
            try await alice.cmd("send_message", ["room": room, "body": "three"])
            try await alice.wait("messages.*.readBy", "eq", [[], [], [bobId]])

            try await alice.cmd("react", ["match": "one", "key": "🎉"])
            try await bob.wait("messages.0.reactions.*.key", "eq", ["🎉"])
            try await bob.cmd("react", ["match": "one", "key": "🎉"])
            try await alice.cmd("details", ["match": "one"])
            try await alice.wait("details.readers", "eq", [bobId])
            try await alice.wait("details.reactions.0.senders.#", "eq", 2)
            let senders = try await alice.strings("details.reactions.0.senders")
            try #require(Set(senders) == [aliceId, bobId])
        }
    }

    private func flickMovesOnlyWithTheFingers(_ app: E2EApp) async throws {
        let samples = try #require(try await app.cmd("flick")["samples"] as? [[String: Int]])
        let start = try #require(samples.first?["fromBottom"])
        for sample in samples {
            let moved = try #require(sample["fromBottom"]) - start
            let sent = try #require(sample["sent"])
            // The list may trail the fingers by a few 40 pt frames.
            let positions = samples.prefix { $0["ms"]! <= sample["ms"]! + 100 }.suffix(20)
                .map { "\($0["ms"]!) ms: sent \($0["sent"]!), \($0["fromBottom"]!) from bottom, \($0["fromTop"]!) from top" }
            try #require((-2...200).contains(sent - moved), "sent \(sent), moved \(moved)\n\(positions.joined(separator: "\n"))")
        }
        let end = try #require(samples.last)
        try #require(abs(try #require(end["sent"]) - (try #require(end["fromBottom"]) - start)) <= 2)
    }

    @discardableResult
    private func scroll(_ app: E2EApp, to: String? = nil) async throws -> (fromBottom: Int, scrollable: Int) {
        let r = try await app.cmd("scroll", to.map { ["to": $0] } ?? [:])
        return (try #require(r["fromBottom"] as? Int), try #require(r["scrollable"] as? Int))
    }

    /// At the bottom of a list that does scroll — and still there after the
    /// layout passes that follow.
    private func settlesAtBottom(_ app: E2EApp, line: Int = #line) async throws {
        try await eventually("the message list to be at the bottom (line \(line))") {
            let first = try await scroll(app)
            guard first.scrollable > 0, abs(first.fromBottom) <= 2 else { return false }
            try await Task.sleep(for: .milliseconds(400))
            return abs(try await scroll(app).fromBottom) <= 2
        }
    }

    @Test("Unread count rises in the background and clears when the room is opened; typing shows")
    func unreadAndTyping() async throws {
        try await E2EWorld.run("unread and typing") { w in
            let (alice, bob) = try await w.pair()
            // Set up by hand: bob joins but does NOT open the room.
            let created = try await alice.cmd("create_room", ["name": "Busy"])
            let room = try #require(created["roomId"] as? String)
            try await alice.cmd("invite", ["room": room, "user": bob.user.userId])
            try await bob.wait("rooms.*.id", "contains", room)
            try await bob.cmd("join_room", ["room": room])

            try await alice.cmd("send_message", ["room": room, "body": "one"])
            try await alice.cmd("send_message", ["room": room, "body": "two"])
            try await bob.wait("rooms.0.unreadCount", "gte", 2)

            try await bob.open(room)
            try await bob.wait("rooms.0.unreadCount", "eq", 0)

            try await alice.cmd("typing", ["room": room, "on": true])
            try await bob.wait("currentRoomTypingUsers", "contains", alice.user.userId)
        }
    }

    @Test("The other person of a direct message shows as online or away, unless they hide it")
    func presence() async throws {
        try await E2EWorld.run("presence") { w in
            let (alice, bob) = try await w.pair()
            // Whether this Mac is being used doesn't matter here.
            try await alice.cmd("set_idle", ["seconds": 0])
            try await bob.cmd("set_idle", ["seconds": 0])
            let created = try await alice.cmd("create_dm", ["user": bob.user.userId])
            let room = try #require(created["roomId"] as? String)
            try await bob.wait("rooms.*.id", "contains", room)
            try await bob.cmd("join_room", ["room": room])

            try await alice.wait("rooms.0.presence", "eq", "online")
            try await bob.wait("rooms.0.presence", "eq", "online")

            try await bob.cmd("set_idle", ["seconds": 600])
            try await alice.wait("rooms.0.presence", "eq", "away")
            try await alice.open(room)
            try await alice.wait("memberPresences.away", "contains", bob.user.userId)

            try await bob.cmd("set_idle", ["seconds": 0])
            try await alice.wait("rooms.0.presence", "eq", "online")
            try await alice.wait("memberPresences.online", "contains", bob.user.userId)

            // Hidden: also while writing, and after a relaunch.
            try await bob.cmd("set_shares_presence", ["enabled": false])
            try await alice.wait("rooms.0.presence", "ne", "online")
            try #require(try await alice.state("rooms.0.presence") == nil)
            try await bob.restart()
            try await bob.wait("connectionState", "eq", "syncing", timeout: 30)
            try await bob.cmd("send_message", ["room": room, "body": "boo"])
            try await alice.wait("messages.-1.body", "eq", "boo")
            try #require(try await alice.state("rooms.0.presence") == nil)

            try await bob.cmd("set_idle", ["seconds": 0])
            try await bob.cmd("set_shares_presence", ["enabled": true])
            try await alice.wait("rooms.0.presence", "eq", "online")
        }
    }

    @Test("Attachments upload and arrive as images")
    func attachment() async throws {
        try await E2EWorld.run("attachment") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Photos", owner: alice, member: bob)

            try await alice.cmd("send_file", ["room": room, "path": try w.pngFile()])
            try await bob.wait("messages.-1.messageType", "eq", "image", timeout: 30)
            try await bob.wait("messages.-1.mediaMimeType", "eq", "image/png")
        }
    }

    @Test("Room name and topic changes reach the other member")
    func roomSettings() async throws {
        try await E2EWorld.run("room settings") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Draft", owner: alice, member: bob)

            try await alice.cmd("set_room_name", ["room": room, "name": "Final"])
            try await alice.cmd("set_room_topic", ["room": room, "topic": "Ship it"])
            try await bob.wait("rooms.*.displayName", "contains", "Final")
            try await bob.wait("rooms.*.topic", "contains", "Ship it")
        }
    }

    @Test("Ignoring a user hides their messages")
    func ignoreUser() async throws {
        try await E2EWorld.run("ignore user") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Noisy", owner: alice, member: bob)

            try await bob.cmd("send_message", ["room": room, "body": "my own words"])
            // send_message returns at local echo; let the server ack it so the
            // two sends can't race each other.
            try await bob.wait("messages.-1.isLocalEcho", "eq", false)
            try await alice.cmd("send_message", ["room": room, "body": "spam"])
            try await bob.wait("messages.*.body", "contains", "spam")

            try await bob.cmd("ignore", ["user": alice.user.userId])
            try await bob.wait("ignoredUsers", "contains", alice.user.userId)
            // The SDK timeline drops the ignored sender's events outright...
            try await bob.wait("messages.*.body", "not_contains", "spam")
            // ...but must not wipe the rest of the conversation with them.
            try await bob.wait("messages.*.body", "contains", "my own words")
        }
    }

    @Test("Reporting a message reaches the homeserver")
    func reportMessage() async throws {
        try await E2EWorld.run("report message") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Reports", owner: alice, member: bob)

            try await alice.cmd("send_message", ["room": room, "body": "objectionable"])
            try await bob.wait("messages.*.body", "contains", "objectionable")
            // Synapse checks the event exists and the reporter can see it; a
            // rejection surfaces as an app error, which fails the command.
            try await bob.cmd("report", ["match": "objectionable", "reason": "spam"])
        }
    }
}
