import ParlotteE2EKit
import Testing

@Suite("Session", .serialized, .timeLimit(.minutes(3)))
struct SessionScenarios {
    @Test("Relaunching restores the session and is synced within seconds")
    func relaunchRestoresQuickly() async throws {
        try await E2EWorld.run("relaunch restores") { w in
            let alice = try await w.app(for: w.user("alice"))
            let created = try await alice.cmd("create_room", ["name": "Kept"])
            let room = try #require(created["roomId"] as? String)

            try await alice.restart()
            // Regression: the catch-up sync used to long-poll, leaving a
            // relaunch on "connecting" with no rooms for up to 30 seconds.
            // Timed from when the saved session is loaded: before that, macOS
            // alone can take seconds to start several apps at once.
            try await alice.wait("connectionState", "ne", "checkingSession", timeout: 30)
            try await alice.wait("connectionState", "eq", "syncing", timeout: 10)
            try await alice.wait("rooms.*.id", "contains", room, timeout: 5)
            try #require(try await alice.string("loggedInUserId") == alice.user.userId)
        }
    }

    @Test("Logging out returns to the login screen and survives a relaunch")
    func logout() async throws {
        try await E2EWorld.run("logout") { w in
            let alice = try await w.app(for: w.user("alice"))
            try await alice.cmd("logout")
            try await alice.wait("connectionState", "eq", "loggedOut")

            try await alice.restart()
            try await alice.wait("connectionState", "eq", "loggedOut")
        }
    }

    @Test("A wrong password fails with an error and stays logged out")
    func wrongPassword() async throws {
        try await E2EWorld.run("wrong password") { w in
            let user = try await w.user("alice")
            let app = try await w.app(for: user, login: false)
            try await expectFailure("login with a wrong password") {
                try await app.cmd("login", [
                    "homeserver": E2EWorld.homeserver, "username": user.localpart, "password": "nope",
                ])
            }
            try #require(try await app.bool("isLoggedIn") == false)
        }
    }
}

@Suite("Encryption", .serialized, .timeLimit(.minutes(4)))
struct EncryptionScenarios {
    @Test("A new device reads old encrypted history after entering the recovery key")
    func recoveryOnNewDevice() async throws {
        try await E2EWorld.run("recovery on new device") { w in
            let user = try await w.user("alice")
            let laptop = try await w.app(for: user, device: "laptop")
            let enabled = try await laptop.cmd("enable_recovery")
            let key = try #require(enabled["recoveryKey"] as? String)
            try await laptop.wait("recovery.state", "eq", "enabled")

            let created = try await laptop.cmd("create_room", ["name": "Diary"])
            let room = try #require(created["roomId"] as? String)
            try await laptop.cmd("send_message", ["room": room, "body": "dear diary"])
            try await laptop.wait("messages.-1.isLocalEcho", "eq", false)

            let phone = try await w.app(for: user, device: "phone")
            try await phone.wait("recovery.state", "eq", "incomplete")
            let recovered = try await phone.cmd("recover", ["key": key])
            try #require(recovered["accepted"] as? Bool == true)

            try await phone.wait("rooms.*.id", "contains", room)
            try await phone.open(room)
            try await phone.wait("messages.*.body", "contains", "dear diary", timeout: 30)
        }
    }

    @Test("Search on a new device goes back through encrypted history as its keys arrive")
    func searchOnNewDevice() async throws {
        try await E2EWorld.run("search on new device") { w in
            let user = try await w.user("alice")
            let laptop = try await w.app(for: user, device: "laptop")
            let enabled = try await laptop.cmd("enable_recovery")
            let key = try #require(enabled["recoveryKey"] as? String)
            try await laptop.wait("recovery.state", "eq", "enabled")
            let created = try await laptop.cmd("create_room", ["name": "Diary"])
            let room = try #require(created["roomId"] as? String)
            try await laptop.cmd("send_message", ["room": room, "body": "dear diary"])
            let filler = Array(repeating: "filler", count: 200).joined(separator: " ")
            for _ in 1...120 { try await laptop.cmd("send_message", ["room": room, "body": filler]) }
            try await laptop.wait("messages.*.isLocalEcho", "not_contains", true)

            let phone = try await w.app(for: user, device: "phone")
            try await phone.wait("rooms.*.id", "contains", room)
            try await phone.open(room)
            try await phone.cmd("search", ["text": "diary"])
            try await phone.cmd("search", ["action": "older"], timeout: 60)
            try await phone.wait("search.hasUndecrypted", "eq", true)
            try #require(try await phone.strings("search.results.*.body").isEmpty)
            try await phone.cmd("search", ["action": "close"])

            let recovered = try await phone.cmd("recover", ["key": key])
            try #require(recovered["accepted"] as? Bool == true)
            try await eventually("the keys to unlock the first message", timeout: 30) {
                try await phone.cmd("search", ["text": "diary"])
                try await phone.cmd("search", ["action": "older"], timeout: 60)
                try await phone.wait("search.resultsText", "eq", "diary")
                let found = try await phone.strings("search.results.*.body") == ["dear diary"]
                if !found { try await phone.cmd("search", ["action": "close"]) }
                return found
            }
            try await phone.wait("search.hasUndecrypted", "eq", false)
        }
    }

    @Test("Two devices of one account verify each other with matching emojis")
    func sasSelfVerification() async throws {
        try await E2EWorld.run("sas self verification") { w in
            let user = try await w.user("alice")
            async let laptopApp = w.app(for: user, device: "laptop")
            async let phoneApp = w.app(for: user, device: "phone")
            let (laptop, phone) = try await (laptopApp, phoneApp)

            try await phone.cmd("request_verification")
            try await laptop.wait("verification.otherUserId", "eq", user.userId, timeout: 30)
            try await laptop.cmd("accept_verification")
            try await phone.wait("verification.state", "eq", "ready", timeout: 30)
            try await phone.cmd("start_sas")

            try await laptop.wait("verification.state", "eq", "sasReadyToCompare", timeout: 30)
            try await phone.wait("verification.state", "eq", "sasReadyToCompare", timeout: 30)
            let laptopEmojis = try await laptop.strings("verification.emojis.*.symbol")
            let phoneEmojis = try await phone.strings("verification.emojis.*.symbol")
            try #require(laptopEmojis.count == 7)
            try #require(laptopEmojis == phoneEmojis)

            try await laptop.cmd("confirm_sas")
            try await phone.cmd("confirm_sas")
            try await laptop.wait("verification.state", "eq", "done", timeout: 30)
            try await phone.wait("verification.state", "eq", "done", timeout: 30)
        }
    }
}

@Suite("Rooms and app", .serialized, .timeLimit(.minutes(3)))
struct RoomScenarios {
    @Test("Public rooms are discoverable, joinable and leavable")
    func publicDirectory() async throws {
        try await E2EWorld.run("public directory") { w in
            let (alice, bob) = try await w.pair()
            let created = try await alice.cmd("create_room", ["name": "Plaza \(alice.user.localpart)", "public": true])
            let room = try #require(created["roomId"] as? String)

            let listed = try await bob.cmd("public_rooms", ["search": alice.user.localpart])
            let ids = (listed["rooms"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
            try #require(ids.contains(room))

            try await bob.cmd("join_room", ["room": room])
            try await bob.wait("rooms.*.isPublic", "eq", [true])
            try await bob.cmd("leave_room", ["room": room])
            try await bob.wait("rooms.*.id", "not_contains", room)
        }
    }

    @Test("Moderation: promote, kick, ban and unban are enforced by the server")
    func moderation() async throws {
        try await E2EWorld.run("moderation") { w in
            let (alice, bob) = try await w.pair()
            let room = try await w.sharedRoom("Moderated", owner: alice, member: bob)

            try await alice.cmd("set_power_level", ["room": room, "user": bob.user.userId, "level": 50])
            try await eventually("bob to see himself as moderator") {
                try await bob.powerLevels(room: room)[bob.user.userId] == 50
            }

            try await alice.cmd("kick", ["room": room, "user": bob.user.userId, "reason": "test"])
            try await bob.wait("rooms.*.id", "not_contains", room)

            try await alice.cmd("ban", ["room": room, "user": bob.user.userId])
            // A banned user can't come back, even to a room they knew about.
            try await expectFailure("banned user rejoining") {
                try await bob.cmd("join_room", ["room": room, "timeout": 3])
            }

            try await alice.cmd("unban", ["room": room, "user": bob.user.userId])
            try await alice.cmd("invite", ["room": room, "user": bob.user.userId])
            try await bob.wait("rooms.*.id", "contains", room)
            try await bob.cmd("join_room", ["room": room])
        }
    }

    @Test("The window renders: screenshot is a real PNG, in light and dark")
    func screenshot() async throws {
        try await E2EWorld.run("screenshot") { w in
            let alice = try await w.app(for: w.user("alice"))
            for mode in ["light", "dark"] {
                try await alice.cmd("set_appearance", ["mode": mode])
                let png = try await alice.screenshot()
                try #require(Array(png.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
                try #require(png.count > 5_000)
            }
        }
    }
}
