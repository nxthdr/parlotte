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
