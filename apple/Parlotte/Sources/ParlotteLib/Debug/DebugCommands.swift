#if DEBUG
import AppKit
import ParlotteSDK

/// The debug IPC command table: one entry per user-facing action on AppState.
///
/// Adding an op = adding one `Command` below. `GET /help` lists them all.
///
/// Conventions shared by every op:
/// - `room` (id `!…` or display name) on any room-scoped op selects that room
///   first, exactly as clicking it in the sidebar would.
/// - Message-targeting ops take one of `event` (event ID), `match` (substring
///   of the body — newest match wins) or `index` (`-1` = newest). The target
///   is awaited for up to `timeout` seconds (default 5), so "send then react"
///   doesn't race the timeline.
/// - Any error AppState surfaces during the op (`errorMessage`,
///   `recoveryErrorMessage`, `verificationErrorMessage`) fails the request
///   with HTTP 500, so a call can't report success while the UI shows an error.
@MainActor
enum DebugCommands {
    typealias Handler = @MainActor (DebugArgs, AppState) async throws -> [String: Any]

    struct Command {
        let args: String
        let help: String
        let run: Handler
    }

    static func run(op: String, args: DebugArgs, state: AppState) async throws -> [String: Any] {
        guard let command = table[op] else {
            throw DebugError.badRequest("unknown op: \(op) (GET /help lists ops)")
        }
        // Clear stale errors so anything set afterwards is attributable to this op.
        state.errorMessage = nil
        state.recoveryErrorMessage = nil
        state.verificationErrorMessage = nil
        let result = try await command.run(args, state)
        if let err = state.errorMessage ?? state.recoveryErrorMessage ?? state.verificationErrorMessage {
            throw DebugError.failed(err)
        }
        return result
    }

    static var help: [[String: String]] {
        table.keys.sorted().map { ["op": $0, "args": table[$0]!.args, "help": table[$0]!.help] }
    }

    // MARK: - Table

    static let table: [String: Command] = [
        // Session
        "login": Command(args: "username password [homeserver]", help: "Password login; waits until logged in") { a, s in
            s.homeserverURL = a.optString("homeserver") ?? s.homeserverURL
            s.username = try a.string("username")
            s.password = try a.string("password")
            await s.login()
            return ["isLoggedIn": s.isLoggedIn, "userId": DebugJSON.opt(s.loggedInUserId)]
        },
        "logout": Command(args: "", help: "Log out immediately (skips the last-device warning)") { _, s in
            await s.logout()
            return [:]
        },
        "request_logout": Command(args: "", help: "Logout as the UI does: may stop at the last-device warning") { _, s in
            await s.requestLogout()
            return ["confirming": s.isConfirmingLastDeviceLogout, "isLoggedIn": s.isLoggedIn]
        },
        "clear_error": Command(args: "", help: "Dismiss the error banner") { _, _ in [:] },

        // Rooms
        "refresh": Command(args: "", help: "Re-fetch the room list") { _, s in
            await s.refreshRooms()
            return ["rooms": s.rooms.count]
        },
        "select_room": Command(args: "room|id|name", help: "Open a room as if clicked in the sidebar") { a, s in
            guard let ref = a.optString("room") ?? a.optString("id") ?? a.optString("name") else {
                throw DebugError.badRequest("missing \"room\"")
            }
            let id = try await select(ref, in: s)
            return ["selectedRoomId": id]
        },
        "create_room": Command(args: "name [public=false]", help: "Create a room and wait until it's in the room list") { a, s in
            guard let id = try await s.createRoom(name: a.string("name"), isPublic: a.bool("public")) else { return [:] }
            try await waitForRoom(id, in: s, timeout: a.timeout)
            return ["roomId": id]
        },
        "create_dm": Command(args: "user", help: "Create (or reuse) a DM with a user and open it") { a, s in
            let id = try await s.createDirectMessage(userId: a.string("user"))
            return ["roomId": DebugJSON.opt(id)]
        },
        "join_room": Command(args: "room", help: "Join a room (accept an invite or a public room) and wait for it") { a, s in
            let ref = try a.string("room")
            let id = (try? roomId(ref, in: s)) ?? ref
            await s.joinRoom(roomId: id)
            if s.errorMessage == nil {
                try await waitUntil(timeout: a.timeout, "\(id) to be joined") {
                    s.rooms.contains { $0.id == id && !$0.isInvited }
                }
            }
            return ["roomId": id]
        },
        "leave_room": Command(args: "room", help: "Leave a room") { a, s in
            try await s.leaveRoom(roomId: roomId(a.string("room"), in: s))
            return [:]
        },
        "invite": Command(args: "user [room]", help: "Invite a user to the room") { a, s in
            try await selectIfGiven(a, s)
            try await s.inviteUser(userId: a.string("user"))
            return [:]
        },
        "members": Command(args: "[room]", help: "List the room's members") { a, s in
            let id = try await selectIfGiven(a, s) ?? requireSelected(s)
            return ["members": await s.fetchRoomMembers(roomId: id).map(DebugJSON.member)]
        },
        "public_rooms": Command(args: "", help: "List the server's public room directory") { _, s in
            ["rooms": await s.fetchPublicRooms().map(DebugJSON.publicRoom)]
        },
        "search_users": Command(args: "term", help: "Search the user directory") { a, s in
            let users = try await s.searchUsers(term: a.string("term"))
            return ["users": users.map(DebugJSON.user)]
        },
        "set_room_name": Command(args: "name [room]", help: "Rename the room") { a, s in
            let id = try await selectIfGiven(a, s) ?? requireSelected(s)
            try await s.updateRoomName(roomId: id, name: a.string("name"))
            return [:]
        },
        "set_room_topic": Command(args: "topic [room]", help: "Set the room topic (empty clears)") { a, s in
            let id = try await selectIfGiven(a, s) ?? requireSelected(s)
            await s.updateRoomTopic(roomId: id, topic: a.optString("topic") ?? "")
            return [:]
        },

        // Messages
        "send_message": Command(args: "body [room]", help: "Send a text message") { a, s in
            try await selectIfGiven(a, s)
            try await s.sendMessage(body: a.string("body"))
            return [:]
        },
        "reply": Command(args: "body event|match|index [room]", help: "Reply to a message") { a, s in
            try await selectIfGiven(a, s)
            let target = try await resolveMessage(a, s)
            try await s.sendReply(eventId: target.eventId, body: a.string("body"))
            return ["inReplyTo": target.eventId]
        },
        "edit": Command(args: "body event|match|index [room]", help: "Edit a message") { a, s in
            try await selectIfGiven(a, s)
            let target = try await resolveMessage(a, s)
            try await s.editMessage(eventId: target.eventId, newBody: a.string("body"))
            return ["eventId": target.eventId]
        },
        "delete": Command(args: "event|match|index [room]", help: "Delete (redact) a message") { a, s in
            try await selectIfGiven(a, s)
            let target = try await resolveMessage(a, s)
            await s.deleteMessage(eventId: target.eventId)
            return ["eventId": target.eventId]
        },
        "report": Command(args: "event|match|index [reason] [room]", help: "Report a message to the homeserver admins") { a, s in
            try await selectIfGiven(a, s)
            let target = try await resolveMessage(a, s)
            await s.reportMessage(eventId: target.eventId, reason: a.optString("reason") ?? "")
            return ["eventId": target.eventId]
        },
        "react": Command(args: "key event|match|index [room]", help: "Toggle a reaction on a message") { a, s in
            try await selectIfGiven(a, s)
            let target = try await resolveMessage(a, s)
            try await s.toggleReaction(eventId: target.eventId, key: a.string("key"))
            return ["eventId": target.eventId]
        },
        "send_file": Command(args: "path [room]", help: "Upload a local file as an attachment") { a, s in
            try await selectIfGiven(a, s)
            let path = try a.string("path")
            guard FileManager.default.fileExists(atPath: path) else {
                throw DebugError.badRequest("no such file: \(path)")
            }
            await s.sendAttachment(fileURL: URL(fileURLWithPath: path))
            return [:]
        },
        "load_older": Command(args: "[room]", help: "Back-paginate the open room") { a, s in
            try await selectIfGiven(a, s)
            await s.loadMoreMessages()
            return ["hasMoreMessages": s.hasMoreMessages, "messages": s.messages.count]
        },
        "scroll": Command(args: "[to=top|bottom]", help: "Scroll the message list (optional) and report its position in points") { a, _ in
            guard let list = DebugScreenshot.messageScrollView(), let document = list.documentView else {
                throw DebugError.failed("no message list on screen")
            }
            let clip = list.contentView
            @MainActor func maxY() -> CGFloat { max(0, document.frame.height - clip.bounds.height) }
            if let to = a.optString("to") {
                guard ["top", "bottom"].contains(to) else { throw DebugError.badRequest("to must be top or bottom") }
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: to == "top" ? 0 : maxY()))
                list.reflectScrolledClipView(clip)
                // Let SwiftUI observe the new offset before the next command.
                try await Task.sleep(for: .milliseconds(100))
            }
            return [
                "fromTop": Int(clip.bounds.minY.rounded()),
                "fromBottom": Int((maxY() - clip.bounds.minY).rounded()),
                "scrollable": Int(maxY().rounded()),
            ]
        },
        "flick": Command(args: "[speed=1] [times=1]", help: "Flick the message list up like a trackpad; returns per-frame positions") { a, _ in
            guard let list = DebugScreenshot.messageScrollView() else {
                throw DebugError.failed("no message list on screen")
            }
            return ["samples": try await DebugScroll.flickUp(
                list, speed: Double(try a.optInt("speed") ?? 1), times: Int(try a.optInt("times") ?? 1)
            )]
        },
        "click": Command(args: "x y", help: "Click in the main window, in points from its top left (as in a 1x screenshot)") { a, _ in
            guard let window = DebugScreenshot.mainWindow(), let content = window.contentView else {
                throw DebugError.failed("no window")
            }
            let point = NSPoint(x: Double(try a.int("x")), y: content.bounds.height - Double(try a.int("y")))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
                ) else { throw DebugError.failed("no event") }
                window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(50))
            }
            return [:]
        },
        "typing": Command(args: "on=true|false [room]", help: "Send a typing notice") { a, s in
            try await selectIfGiven(a, s)
            await s.sendTypingNotice(isTyping: a.bool("on", default: true))
            return [:]
        },

        // Moderation
        "set_power_level": Command(args: "user level [room]", help: "Change a member's power level") { a, s in
            try await selectIfGiven(a, s)
            try await s.setMemberPowerLevel(userId: a.string("user"), level: a.int("level"))
            return [:]
        },
        "kick": Command(args: "user [reason] [room]", help: "Kick a member") { a, s in
            try await selectIfGiven(a, s)
            try await s.kickMember(userId: a.string("user"), reason: a.optString("reason"))
            return [:]
        },
        "ban": Command(args: "user [reason] [room]", help: "Ban a member") { a, s in
            try await selectIfGiven(a, s)
            try await s.banMember(userId: a.string("user"), reason: a.optString("reason"))
            return [:]
        },
        "unban": Command(args: "user [room]", help: "Unban a user") { a, s in
            try await selectIfGiven(a, s)
            try await s.unbanMember(userId: a.string("user"))
            return [:]
        },
        "ignore": Command(args: "user", help: "Ignore (block) a user") { a, s in
            try await s.ignoreUser(userId: a.string("user"))
            return [:]
        },
        "unignore": Command(args: "user", help: "Stop ignoring a user") { a, s in
            try await s.unignoreUser(userId: a.string("user"))
            return [:]
        },

        // Profile & preferences
        "set_display_name": Command(args: "name", help: "Change own display name") { a, s in
            try await s.updateDisplayName(a.string("name"))
            return [:]
        },
        "set_avatar": Command(args: "path", help: "Upload an image file as own avatar") { a, s in
            let url = URL(fileURLWithPath: try a.string("path"))
            guard let data = try? Data(contentsOf: url) else {
                throw DebugError.badRequest("can't read \(url.path)")
            }
            let mime = url.pathExtension.lowercased() == "png" ? "image/png" : "image/jpeg"
            await s.updateAvatar(data: data, mimeType: mime)
            return [:]
        },
        "remove_avatar": Command(args: "", help: "Remove own avatar") { _, s in
            await s.removeAvatar()
            return [:]
        },
        "set_appearance": Command(args: "mode=system|light|dark", help: "Switch light/dark mode") { a, s in
            guard let mode = AppearanceMode(rawValue: try a.string("mode")) else {
                throw DebugError.badRequest("mode must be system, light or dark")
            }
            s.appearance = mode
            return [:]
        },
        "set_notifications": Command(args: "enabled=true|false", help: "Toggle local notifications") { a, s in
            s.notificationsEnabled = a.bool("enabled", default: true)
            return [:]
        },

        // Recovery
        "refresh_recovery": Command(args: "", help: "Re-read the key backup / recovery state") { _, s in
            await s.refreshRecoveryState()
            return ["recoveryState": String(describing: s.recoveryState)]
        },
        "enable_recovery": Command(args: "", help: "Enable key backup; returns the recovery key") { _, s in
            await s.enableRecovery()
            return ["recoveryState": String(describing: s.recoveryState), "recoveryKey": DebugJSON.opt(s.pendingRecoveryKey)]
        },
        "disable_recovery": Command(args: "", help: "Disable key backup") { _, s in
            await s.disableRecovery()
            return ["recoveryState": String(describing: s.recoveryState)]
        },
        "recover": Command(args: "key", help: "Enter a recovery key on this device") { a, s in
            let ok = try await s.recover(recoveryKey: a.string("key"))
            return ["accepted": ok, "recoveryState": String(describing: s.recoveryState)]
        },
        "reset_recovery_key": Command(args: "", help: "Rotate the recovery key; returns the new one") { _, s in
            await s.resetRecoveryKey()
            return ["recoveryKey": DebugJSON.opt(s.pendingRecoveryKey)]
        },
        "dismiss_recovery_key": Command(args: "", help: "Close the recovery-key modal") { _, s in
            s.dismissPendingRecoveryKey()
            return [:]
        },

        // Verification
        "request_verification": Command(args: "", help: "Start self-verification with another device") { _, s in
            await s.requestSelfVerification(); return [:]
        },
        "accept_verification": Command(args: "", help: "Accept the incoming verification request") { _, s in
            await s.acceptVerification(); return [:]
        },
        "start_sas": Command(args: "", help: "Start emoji (SAS) comparison") { _, s in
            await s.startSasVerification(); return [:]
        },
        "confirm_sas": Command(args: "", help: "Confirm the emojis match") { _, s in
            await s.confirmSasVerification(); return [:]
        },
        "mismatch_sas": Command(args: "", help: "Report the emojis don't match") { _, s in
            await s.sasMismatch(); return [:]
        },
        "cancel_verification": Command(args: "", help: "Cancel the active verification") { _, s in
            await s.cancelVerification(); return [:]
        },
        "dismiss_verification": Command(args: "", help: "Close the verification modal") { _, s in
            await s.dismissVerification(); return [:]
        },
        "refresh_verification": Command(args: "", help: "Re-read the verification state") { _, s in
            await s.refreshVerificationState(); return [:]
        },
    ]

    // MARK: - Room / message resolution

    /// Resolve a room reference (`!id` or display name) against the room list.
    static func roomId(_ ref: String, in s: AppState) throws -> String {
        if let r = s.rooms.first(where: { $0.id == ref }) { return r.id }
        let byName = s.rooms.filter { $0.displayName == ref }
        if byName.count > 1 {
            throw DebugError.badRequest("\(byName.count) rooms named \"\(ref)\"; pass the room id")
        }
        if let r = byName.first { return r.id }
        throw DebugError.notFound("room not found: \(ref)")
    }

    @discardableResult
    static func select(_ ref: String, in s: AppState) async throws -> String {
        let id = try roomId(ref, in: s)
        if s.selectedRoomId != id {
            s.selectedRoomId = id
            await s.roomRefreshTask?.value
        }
        return id
    }

    @discardableResult
    static func selectIfGiven(_ a: DebugArgs, _ s: AppState) async throws -> String? {
        guard let ref = a.optString("room") else { return nil }
        return try await select(ref, in: s)
    }

    static func requireSelected(_ s: AppState) throws -> String {
        guard let id = s.selectedRoomId else {
            throw DebugError.badRequest("no room selected (pass \"room\")")
        }
        return id
    }

    static func waitForRoom(_ id: String, in s: AppState, timeout: Double) async throws {
        try await waitUntil(timeout: timeout, "room \(id) to appear") {
            if s.rooms.contains(where: { $0.id == id }) { return true }
            await s.refreshRooms()
            return s.rooms.contains(where: { $0.id == id })
        }
    }

    /// Find the message targeted by `event` / `match` / `index`, waiting for
    /// it to arrive (and to get a server event ID — local echoes can't be
    /// reacted to, edited or redacted).
    static func resolveMessage(_ a: DebugArgs, _ s: AppState) async throws -> MessageInfo {
        _ = try requireSelected(s)
        let event = a.optString("event"), match = a.optString("match")
        let index = try a.optInt("index")
        guard event != nil || match != nil || index != nil else {
            throw DebugError.badRequest("target a message with \"event\", \"match\" or \"index\"")
        }
        var found: MessageInfo?
        let description = event.map { "event \($0)" } ?? match.map { "message matching \"\($0)\"" } ?? "message at index \(index!)"
        try await waitUntil(timeout: a.timeout, description) {
            let msgs = s.messages
            if let event { found = msgs.first { $0.eventId == event } }
            else if let match { found = msgs.last { $0.body.contains(match) } }
            else if let index {
                let i = index < 0 ? msgs.count + Int(index) : Int(index)
                found = msgs.indices.contains(i) ? msgs[i] : nil
            }
            return found.map { !$0.eventId.isEmpty } ?? false
        }
        return found!
    }

    /// Poll `condition` every 50 ms on the main actor until it holds.
    static func waitUntil(timeout: Double, _ what: String, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if await condition() { return }
            if Date() >= deadline { throw DebugError.timeout("timed out after \(timeout)s waiting for \(what)") }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

// MARK: - Args & errors

/// Typed accessors over a JSON command body. Accepts both JSON-typed values
/// and strings (`"true"`, `"42"`) so shell callers don't need to care.
struct DebugArgs {
    let raw: [String: Any]

    func optString(_ k: String) -> String? {
        switch raw[k] {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    func string(_ k: String) throws -> String {
        guard let v = optString(k) else { throw DebugError.badRequest("missing \"\(k)\"") }
        return v
    }

    func bool(_ k: String, default def: Bool = false) -> Bool {
        switch raw[k] {
        case let b as Bool: return b
        case let s as String: return ["true", "1", "yes", "on"].contains(s.lowercased())
        default: return def
        }
    }

    func optInt(_ k: String) throws -> Int64? {
        guard let v = raw[k] else { return nil }
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String, let i = Int64(s) { return i }
        throw DebugError.badRequest("\"\(k)\" must be an integer")
    }

    func int(_ k: String) throws -> Int64 {
        guard let v = try optInt(k) else { throw DebugError.badRequest("missing \"\(k)\"") }
        return v
    }

    var timeout: Double {
        if let n = raw["timeout"] as? NSNumber { return n.doubleValue }
        if let s = raw["timeout"] as? String, let d = Double(s) { return d }
        return 5
    }
}

enum DebugError: Error {
    case badRequest(String)
    case notFound(String)
    case failed(String)
    case timeout(String)

    var status: Int {
        switch self {
        case .badRequest: return 400
        case .notFound: return 404
        case .timeout: return 408
        case .failed: return 500
        }
    }

    var message: String {
        switch self {
        case .badRequest(let m), .notFound(let m), .failed(let m), .timeout(let m): return m
        }
    }
}
#endif
