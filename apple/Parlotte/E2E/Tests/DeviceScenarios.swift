import ParlotteE2EKit
import Testing

@Suite("Devices", .serialized, .timeLimit(.minutes(4)))
struct DeviceScenarios {
    @Test("Sessions are listed, renamed and signed out with the account's password")
    func manageSessions() async throws {
        try await E2EWorld.run("manage sessions") { w in
            let user = try await w.user("alice")
            async let laptopApp = w.app(for: user, device: "laptop")
            async let phoneApp = w.app(for: user, device: "phone")
            let (laptop, phone) = try await (laptopApp, phoneApp)
            let laptopId = try await laptop.currentDeviceId()
            let phoneId = try await phone.currentDeviceId()
            try #require(laptopId != phoneId)

            try await laptop.cmd("refresh_devices")
            try #require(try await laptop.string("devices.list.0.id") == laptopId)
            try #require(try await laptop.strings("devices.list.*.id").contains(phoneId))

            // The other session sees its new name too.
            try await laptop.cmd("rename_device", ["device": phoneId, "name": "Old phone"])
            // `wait`, as `strings` can't hold the unnamed session's null.
            try await laptop.wait("devices.list.*.name", "contains", "Old phone")
            try await phone.cmd("refresh_devices")
            try #require(try await phone.string("devices.list.0.name") == "Old phone")

            // A wrong password signs nothing out.
            try await laptop.cmd("request_sign_out", ["device": phoneId])
            try await laptop.cmd("confirm_sign_out")
            try #require(try await laptop.string("devices.signOut.step") == "password")
            try await expectFailure("signing out with a wrong password") {
                try await laptop.cmd("submit_sign_out_password", ["password": "nope"])
            }
            try #require(try await laptop.string("devices.signOut.error") == "Wrong password.")
            try await laptop.cmd("refresh_devices")
            try #require(try await laptop.strings("devices.list.*.id").contains(phoneId))
            try #require(try await phone.bool("isLoggedIn") == true)

            try await laptop.cmd("submit_sign_out_password", ["password": user.password])
            try #require(try await laptop.strings("devices.list.*.id").contains(phoneId) == false)
            try await phone.wait("connectionState", "eq", "loggedOut")
            try #require(try await laptop.string("connectionState") == "syncing")

            // The phone says why, forgot everything, and can sign in again.
            try await phone.wait("errorMessage", "contains", "signed out")
            try #require(try await phone.state("loggedInUserId") == nil)
            try await phone.restart()
            try await phone.wait("connectionState", "eq", "loggedOut", timeout: 30)
            try await phone.login()
            try #require(try await phone.currentDeviceId() != phoneId)
        }
    }

    @Test("Signing out all others spares this session, and reaches one that was closed")
    func signOutAllOthers() async throws {
        try await E2EWorld.run("sign out all others") { w in
            let user = try await w.user("alice")
            let laptop = try await w.app(for: user, device: "laptop")
            let phone = try await w.app(for: user, device: "phone")
            let laptopId = try await laptop.currentDeviceId()
            phone.quit()

            try await laptop.cmd("refresh_devices")
            try await laptop.cmd("request_sign_out", ["all": true])
            try await laptop.cmd("confirm_sign_out")
            try await laptop.cmd("submit_sign_out_password", ["password": user.password])
            try #require(try await laptop.strings("devices.list.*.id") == [laptopId])
            try #require(try await laptop.string("connectionState") == "syncing")

            try await phone.restart()
            try await phone.wait("connectionState", "ne", "checkingSession", timeout: 30)
            try await phone.wait("connectionState", "eq", "loggedOut", timeout: 30)
            try await phone.wait("errorMessage", "contains", "signed out")
        }
    }

    @Test("A session shows as verified once it is, on both sides")
    func verifiedState() async throws {
        try await E2EWorld.run("verified sessions") { w in
            let user = try await w.user("alice")
            let laptop = try await w.app(for: user, device: "laptop")
            let enabled = try await laptop.cmd("enable_recovery")
            let key = try #require(enabled["recoveryKey"] as? String)
            let phone = try await w.app(for: user, device: "phone")
            let phoneId = try await phone.currentDeviceId()

            // The new phone can vouch for no one, not even itself.
            try #require(try await phone.state("devices.list.*.isVerified") as? [Bool] == [false, false, false])
            try #require(try await laptop.verifiedDevices().contains(phoneId) == false)

            try await phone.wait("recovery.state", "eq", "incomplete")
            try await phone.cmd("recover", ["key": key])
            try await eventually("the laptop to see the phone as verified") {
                try await laptop.verifiedDevices().contains(phoneId)
            }
            try await eventually("the phone to see both as verified") {
                try await phone.verifiedDevices().count == 2
            }
        }
    }
}

@Suite("Recovery nudge", .serialized, .timeLimit(.minutes(3)))
struct RecoveryNudgeScenarios {
    @Test("Recovery is suggested once there's an encrypted room, until set up on another device")
    func vanishesWhenSetUpElsewhere() async throws {
        try await E2EWorld.run("recovery nudge") { w in
            let user = try await w.user("alice")
            async let laptopApp = w.app(for: user, device: "laptop")
            async let phoneApp = w.app(for: user, device: "phone")
            let (laptop, phone) = try await (laptopApp, phoneApp)
            try await laptop.wait("recovery.state", "eq", "disabled")
            try #require(try await laptop.bool("recovery.isSuggested") == false)

            try await laptop.cmd("create_room", ["name": "Private"])
            try await laptop.wait("recovery.isSuggested", "eq", true)
            try await phone.wait("recovery.isSuggested", "eq", true)

            // No command on the phone: it must notice by itself.
            try await laptop.cmd("enable_recovery")
            try await laptop.wait("recovery.isSuggested", "eq", false)
            try await phone.wait("recovery.isSuggested", "eq", false)
            try #require(try await phone.string("recovery.state") != "disabled")
        }
    }

    @Test("Once dismissed, it stays away: after a relaunch, and a new login")
    func dismissalSticks() async throws {
        try await E2EWorld.run("recovery nudge dismissed") { w in
            let alice = try await w.app(for: w.user("alice"))
            try await alice.cmd("create_room", ["name": "Private"])
            try await alice.wait("recovery.isSuggested", "eq", true)
            try await alice.cmd("dismiss_recovery_nudge")
            try #require(try await alice.bool("recovery.isSuggested") == false)

            try await alice.restart()
            try await alice.waitUntilKnown()
            try #require(try await alice.bool("recovery.isSuggested") == false)

            try await alice.cmd("logout")
            try await alice.login()
            try await alice.waitUntilKnown()
            try #require(try await alice.bool("recovery.isSuggested") == false)
        }
    }
}

private extension E2EApp {
    /// Wait until everything the suggestion depends on is in.
    func waitUntilKnown() async throws {
        // macOS alone can take a while to start several apps at once.
        try await wait("connectionState", "ne", "checkingSession", timeout: 30)
        try await wait("connectionState", "eq", "syncing", timeout: 30)
        try await wait("recovery.state", "eq", "disabled")
        try await wait("rooms.*.isEncrypted", "contains", true)
    }

    /// Reload the sessions, and return the ID of the one this app runs in.
    func currentDeviceId() async throws -> String {
        try await cmd("refresh_devices")
        return try #require(try await string("devices.list.0.id"))
    }

    func verifiedDevices() async throws -> [String] {
        try await cmd("refresh_devices")
        let ids = try await strings("devices.list.*.id")
        let verified = try await state("devices.list.*.isVerified") as? [Bool] ?? []
        return zip(ids, verified).filter(\.1).map(\.0)
    }
}
