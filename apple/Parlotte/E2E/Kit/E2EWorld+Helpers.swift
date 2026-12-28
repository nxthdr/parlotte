import Foundation

/// Retry `check` until it returns true — for values only reachable through a
/// command (e.g. `members`), where `wait` on the state snapshot can't help.
public func eventually(
    _ what: String, timeout: Double = 15, _ check: () async throws -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if try await check() { return }
        if Date() >= deadline { throw E2EError.timeout("timed out after \(timeout)s waiting for \(what)") }
        try await Task.sleep(for: .milliseconds(200))
    }
}

/// Throw (failing the scenario, with artifacts) if `action` succeeds — for
/// things the server or app must refuse.
public func expectFailure(_ what: String, _ action: () async throws -> Void) async throws {
    do {
        try await action()
    } catch {
        return
    }
    throw E2EError.command("expected failure, but it succeeded: \(what)")
}

extension E2EApp {
    /// The open room's members as `userId → powerLevel`.
    public func powerLevels(room: String) async throws -> [String: Int] {
        let members = try await cmd("members", ["room": room])["members"] as? [[String: Any]] ?? []
        var out: [String: Int] = [:]
        for m in members {
            if let id = m["userId"] as? String, let pl = m["powerLevel"] as? NSNumber { out[id] = pl.intValue }
        }
        return out
    }
}

extension E2EWorld {
    /// Today's date as `jump_to` takes it.
    public static func today() -> String {
        let day = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d", day.year!, day.month!, day.day!)
    }

    /// Register alice + bob and launch both logged-in instances concurrently.
    public func pair() async throws -> (alice: E2EApp, bob: E2EApp) {
        async let a = user("alice")
        async let b = user("bob")
        let (aliceUser, bobUser) = try await (a, b)
        async let aliceApp = app(for: aliceUser)
        async let bobApp = app(for: bobUser)
        return try await (aliceApp, bobApp)
    }

    /// `owner` creates a room, invites `member`, who accepts; both end up with
    /// the room open. Returns the room id.
    @discardableResult
    public func sharedRoom(_ name: String, owner: E2EApp, member: E2EApp, isPublic: Bool = false) async throws -> String {
        let created = try await owner.cmd("create_room", ["name": name, "public": isPublic])
        guard let roomId = created["roomId"] as? String else {
            throw E2EError.command("create_room returned no roomId: \(created)")
        }
        try await owner.cmd("invite", ["room": roomId, "user": member.user.userId])
        try await member.wait("rooms.*.id", "contains", roomId)
        try await member.cmd("join_room", ["room": roomId])
        try await owner.open(roomId)
        try await member.open(roomId)
        return roomId
    }
}

/// In view, and still there once the rows around it are laid out and more
/// history has loaded.
public func staysOnScreen(_ event: String, in app: E2EApp) async throws {
    for _ in 1...2 {
        try await eventually("the message to be in view") {
            (try await app.cmd("on_screen")["events"] as? [String])?.contains(event) ?? false
        }
        try await Task.sleep(for: .milliseconds(800))
    }
}
