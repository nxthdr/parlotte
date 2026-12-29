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
            let name = try a.string("name")
            guard let id = await s.createRoom(name: name, isPublic: a.bool("public")) else { return [:] }
            try await waitForRoom(id, named: name, in: s, timeout: a.timeout)
            return ["roomId": id]
        },
        "create_dm": Command(args: "user", help: "Create (or reuse) a DM with a user and open it") { a, s in
            let id = try await s.createDirectMessage(userId: a.string("user"))
            return ["roomId": DebugJSON.opt(id)]
        },
        "join_room": Command(args: "room", help: "Join a room (accept an invite or a public room) and wait for it") { a, s in
            let ref = try a.string("room")
            let id = (try? roomId(ref, in: s)) ?? ref
            await s.joinRoom(id)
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
        "members": Command(args: "[filter] [room]", help: "List the room's members in display order, filtered as in the member list") { a, s in
            let id = try await selectIfGiven(a, s) ?? requireSelected(s)
            let list = MemberList(await s.fetchRoomMembers(roomId: id))
            return ["members": list.matching(a.optString("filter") ?? "").map(DebugJSON.member)]
        },
        "public_rooms": Command(args: "[search] [pages=1] [page_size=50]", help: "List the server's public room directory, as Explore does") { a, s in
            let directory = s.publicRoomDirectory(pageSize: UInt32(try a.optInt("page_size") ?? 50))
            await directory.search(a.optString("search") ?? "")
            for _ in 0..<max(0, try a.optInt("pages") ?? 1) - 1 { await directory.loadMore() }
            if let error = directory.errorMessage { throw DebugError.failed(error) }
            return ["rooms": directory.rooms.map(DebugJSON.publicRoom), "hasMore": directory.hasMore]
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
        "set_notification_mode": Command(args: "mode=all|mentions|muted room", help: "Choose what a room notifies about (doesn't open the room)") { a, s in
            let name = try a.string("mode")
            guard let mode = RoomNotificationMode.choices.first(where: { DebugJSON.notificationMode($0) == name }) else {
                throw DebugError.badRequest("mode must be all, mentions or muted")
            }
            try await s.setNotificationMode(roomId: roomId(a.string("room"), in: s), mode: mode)
            return [:]
        },
        "quick_switcher": Command(args: "[query] [action=open|close|up|down|submit]", help: "Drive the Cmd+K panel: type (opens it if needed), then act") { a, s in
            let query = a.optString("query"), action = a.optString("action")
            if s.quickSwitcher == nil, query != nil || action == "open" { s.toggleQuickSwitcher() }
            guard s.quickSwitcher != nil else { throw DebugError.badRequest("the quick switcher is closed") }
            if let query { s.quickSwitcher?.query = query }
            switch action {
            case nil, "open": break
            case "close": s.closeQuickSwitcher()
            case "up": s.moveQuickSwitcherHighlight(by: -1)
            case "down": s.moveQuickSwitcherHighlight(by: 1)
            case "submit": s.openHighlightedRoom()
            default: throw DebugError.badRequest("action must be open, close, up, down or submit")
            }
            return [:]
        },

        // Messages
        "composer": Command(args: "[text] [action=up|down|pick|dismiss|focus|submit|send] [thread=false] [room]", help: "Drive the composer (the open thread's with thread=true): type (replacing the text), then act on the suggestions, submit (what Return does) or send") { a, s in
            try await selectIfGiven(a, s)
            let place: ComposerPlace = a.bool("thread") ? .thread : .room
            if place == .thread, s.thread == nil { throw DebugError.badRequest("no thread is open") }
            if let text = a.optString("text") {
                s[composer: place].text = text
                if s.isTypingMention(in: place) { await s.loadMentionCandidates(in: place) }
            }
            switch a.optString("action") {
            case nil: break
            case "up": s.moveSuggestionHighlight(by: -1, in: place)
            case "down": s.moveSuggestionHighlight(by: 1, in: place)
            case "pick":
                guard let suggestion = s.highlightedSuggestion(in: place) else { throw DebugError.badRequest("no suggestions") }
                s.pickSuggestion(suggestion, in: place)
            case "focus": s.composerToFocus = place
            case "dismiss": s.dismissSuggestions(in: place)
            case "submit": if !s.completeSuggestion(in: place) { await s.sendComposer(in: place)?.value }
            case "send": await s.sendComposer(in: place)?.value
            default: throw DebugError.badRequest("action must be up, down, pick, dismiss, focus, submit or send")
            }
            return ["composer": DebugJSON.composer(s, in: place)]
        },
        "insert_emoji": Command(args: "name=shortcode [thread=false] [room]", help: "Put a custom or standard emoji in the composer, as if picked from the panel") { a, s in
            try await selectIfGiven(a, s)
            let place: ComposerPlace = a.bool("thread") ? .thread : .room
            if !s.customEmoji.contains(where: { $0.shortcode == a.raw["name"] as? String }),
               let emoji = EmojiSearch.emoji(for: try a.string("name")) {
                s.insert(emoji, in: place)
            } else {
                try s.insert(await packImage(a, s) { $0.isEmoticon }, in: place)
            }
            return ["composer": DebugJSON.composer(s, in: place)]
        },
        "send_sticker": Command(args: "name=shortcode [thread=false] [replyTo=eventId] [room]", help: "Send a sticker of the room's packs") { a, s in
            try await selectIfGiven(a, s)
            let image = try await packImage(a, s) { $0.isSticker }
            await s.sendSticker(image, in: a.bool("thread") ? .thread : .room, replyingTo: a.raw["replyTo"] as? String)
            return [:]
        },
        "image_picker": Command(args: "open=true [thread=false] [room]", help: "Open or close the panel with emoji and stickers") { a, s in
            try await selectIfGiven(a, s)
            s[composer: a.bool("thread") ? .thread : .room].isPickingImage = a.bool("open")
            return [:]
        },
        "record": Command(args: "action=start|send|cancel [thread=false] [replyTo=eventId] [room]", help: "Record a voice message (headless: a test tone), then send it or give it up") { a, s in
            try await selectIfGiven(a, s)
            switch try a.string("action") {
            case "start": await s.startRecording(in: a.bool("thread") ? .thread : .room)
            case "send": await s.sendRecording(replyingTo: a.raw["replyTo"] as? String)
            case "cancel": s.cancelRecording()
            default: throw DebugError.badRequest("action must be start, send or cancel")
            }
            return ["recording": DebugJSON.recording(s.voiceDraft)]
        },
        "play": Command(args: "event|match|index [at=0.5] [room]", help: "Play or pause a message's audio, or play from a point between 0 and 1 (headless: without sound)") { a, s in
            try await selectIfGiven(a, s)
            let target = try await resolveMessage(a, s)
            guard target.audio != nil, let source = target.mediaSource else { throw DebugError.badRequest("not an audio message") }
            if let at = (a.raw["at"] as? NSNumber)?.doubleValue {
                await s.audioPlayer.seek(source, to: at)
            } else {
                await s.audioPlayer.toggle(source)
            }
            return ["playback": DebugJSON.playback(s.audioPlayer)]
        },
        "thread": Command(args: "event|match|index|close=true [room]", help: "Open the thread that starts with a message, or close it; write in it with composer thread=true") { a, s in
            try await selectIfGiven(a, s)
            if a.bool("close") {
                s.closeThread()
                return [:]
            }
            let target = try await resolveMessage(a, s)
            await s.openThread(rootEventId: target.eventId)
            return ["rootEventId": target.eventId]
        },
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
        "send_file": Command(args: "path [thread=false] [room]", help: "Upload a local file as an attachment") { a, s in
            try await selectIfGiven(a, s)
            let path = try a.string("path")
            guard FileManager.default.fileExists(atPath: path) else {
                throw DebugError.badRequest("no such file: \(path)")
            }
            await s.sendAttachment(fileURL: URL(fileURLWithPath: path), inThread: a.bool("thread") ? s.thread?.rootEventId : nil)
            return [:]
        },
        "load_older": Command(args: "[room]", help: "Back-paginate the open room") { a, s in
            try await selectIfGiven(a, s)
            await s.loadMoreMessages()
            return ["hasMoreMessages": s.hasMoreMessages, "messages": s.messages.count]
        },
        "load_newer": Command(args: "", help: "After a jump: load the messages after the ones shown") { _, s in
            await s.loadNewerMessages()
            return ["hasNewerMessages": s.hasNewerMessages, "messages": s.messages.count]
        },
        "jump_to": Command(args: "event=$id|date=YYYY-MM-DD|latest=true [room]", help: "Bring a message, the first one of a day, or the latest ones into view") { a, s in
            try await selectIfGiven(a, s)
            if a.bool("latest") {
                s.returnToLatest()
                return [:]
            }
            if let day = a.optString("date") {
                guard let date = try? Date(day, strategy: .iso8601.year().month().day()) else {
                    throw DebugError.badRequest("date must be YYYY-MM-DD")
                }
                // Parsed as UTC; the user picks a local day.
                return ["found": await s.jumpToDate(date.addingTimeInterval(-Double(TimeZone.current.secondsFromGMT(for: date))))]
            }
            return ["found": try await s.jumpToMessage(eventId: a.string("event"))]
        },
        "pick_date": Command(args: "[close=false]", help: "Open (or close) the Jump to Date sheet") { a, s in
            s.jumpDate = a.bool("close") ? nil : Date()
            return [:]
        },
        "search": Command(args: "[text] [everywhere=false] [action=older|more|open|close] [index] [room]", help: "Search messages: open, type, then go further back, show more, or open the result at index") { a, s in
            try await selectIfGiven(a, s)
            if s.search == nil || a.raw["everywhere"] != nil { s.openSearch(everywhere: a.bool("everywhere")) }
            if let text = a.optString("text") { s.setSearchText(text) }
            switch a.optString("action") {
            case nil: break
            case "older": await s.searchOlderMessages()
            case "more": s.showMoreSearchResults()
            case "open":
                let index = Int(try a.optInt("index") ?? 0)
                guard let results = s.search?.results, results.indices.contains(index) else {
                    throw DebugError.badRequest("no such result")
                }
                await s.openSearchResult(results[index])
            case "close": s.closeSearch()
            default: throw DebugError.badRequest("action must be older, more, open or close")
            }
            return [:]
        },
        "details": Command(args: "event|match|index|close=true [room]", help: "Open a message's details: who reacted, who read it") { a, s in
            try await selectIfGiven(a, s)
            s.detailsEventId = a.bool("close") ? nil : try await resolveMessage(a, s).eventId
            return [:]
        },
        "set_active": Command(args: "active=true|false", help: "Act as if the app had (or lost) the focus; needed to send read receipts headless") { a, s in
            let isActive = a.bool("active", default: true)
            s.isAppActiveProvider = { isActive }
            s.acknowledgeLatestMessage()
            await s.acknowledgeThreadReplies()
            return [:]
        },
        "pin": Command(args: "event|match|index [pinned=true] [room]", help: "Pin a message, or unpin it with pinned=false") { a, s in
            try await selectIfGiven(a, s)
            let target = try await resolveMessage(a, s)
            await s.setPinned(a.bool("pinned", default: true), eventId: target.eventId)
            return ["eventId": target.eventId]
        },
        "open_pin": Command(args: "[list=true|false]", help: "Go to the message in the pinned banner, or open/close the list") { a, s in
            if a.optString("list") != nil || a.raw["list"] != nil {
                s.isShowingPins = a.bool("list")
                return [:]
            }
            guard let pin = s.shownPin else { throw DebugError.badRequest("nothing is pinned") }
            await s.openShownPin()
            return ["eventId": pin.eventId]
        },
        "on_screen": Command(args: "", help: "Event IDs of the messages in view, top to bottom") { _, s in
            guard let ids = DebugScreenshot.messageRows()?.itemIdsOnScreen else {
                throw DebugError.failed("no message list on screen")
            }
            let events = Dictionary(s.messages.map { ($0.itemId, $0.eventId) }, uniquingKeysWith: { a, _ in a })
            return ["events": ids.compactMap { events[$0] }]
        },
        "scroll": Command(args: "[to=top|bottom] [sheet=false]", help: "Scroll the message list (or the open sheet) and report its position in points") { a, _ in
            let scrollView = a.bool("sheet")
                ? DebugScreenshot.widestScrollView(in: DebugScreenshot.frontWindow()) : DebugScreenshot.messageScrollView()
            guard let list = scrollView, let document = list.documentView else {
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
        "resize_window": Command(args: "width height", help: "Resize the main window; returns its size") { a, _ in
            guard let window = DebugScreenshot.mainWindow() else { throw DebugError.failed("no window") }
            window.setContentSize(NSSize(width: Double(try a.int("width")), height: Double(try a.int("height"))))
            return ["width": Int(window.frame.width), "height": Int(window.frame.height)]
        },
        "click": Command(args: "x y", help: "Click in the main window or the sheet on it, in points from the window's top left (as in a 1x screenshot)") { a, _ in
            guard let main = DebugScreenshot.mainWindow(), let window = DebugScreenshot.frontWindow() else {
                throw DebugError.failed("no window")
            }
            // Offsets the point by the sheet's position in the main window.
            let point = NSPoint(
                x: Double(try a.int("x")) + main.frame.minX - window.frame.minX,
                y: main.frame.maxY - Double(try a.int("y")) - window.frame.minY
            )
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                guard let event = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
                ) else { throw DebugError.failed("no event") }
                return event
            }
            // Through the application, which also tells event monitors.
            let app = NSApplication.shared
            // Queue the release first: a text field handles the press in a
            // loop of its own, which only returns once it finds the release.
            app.postEvent(try event(.leftMouseUp), atStart: true)
            app.sendEvent(try event(.leftMouseDown))
            // Anything else gets it from here. Not the queued one: while the
            // real mouse moves, AppKit often changes its position to one far
            // away, and the button would take that for a change of mind.
            if app.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) != nil {
                app.sendEvent(try event(.leftMouseUp))
            }
            try await Task.sleep(for: .milliseconds(100))
            return [:]
        },
        "key": Command(args: "key=up|down|return|escape|<text>", help: "Send key presses to whatever has the focus in the front window (no menu shortcuts)") { a, _ in
            guard let main = DebugScreenshot.mainWindow() else { throw DebugError.failed("no window") }
            let window = main.attachedSheet ?? main
            let special: [String: (UInt16, Int)] = [
                "up": (126, NSUpArrowFunctionKey), "down": (125, NSDownArrowFunctionKey),
                "return": (36, 13), "escape": (53, 27),
            ]
            let key = try a.string("key")
            let presses = special[key].map { [($0.0, String(UnicodeScalar(UInt32($0.1))!))] } ?? key.map { (UInt16(0), String($0)) }
            for (code, characters) in presses {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    guard let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: characters, charactersIgnoringModifiers: characters,
                        isARepeat: false, keyCode: code
                    ) else { throw DebugError.failed("no event") }
                    window.sendEvent(event)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return ["focus": window.firstResponder.map { String(describing: type(of: $0)) } ?? "none"]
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
        "set_idle": Command(args: "seconds", help: "Pretend the Mac was last used that long ago (5 min = away)") { a, s in
            let seconds = TimeInterval(try a.int("seconds"))
            s.idleSecondsProvider = { seconds }
            await s.reportPresence()
            return [:]
        },
        "set_notifications": Command(args: "enabled=true|false", help: "Toggle local notifications") { a, s in
            s.notificationsEnabled = a.bool("enabled", default: true)
            return [:]
        },

        "set_shares_presence": Command(args: "enabled=true|false", help: "Toggle showing others whether we're online") { a, s in
            s.sharesPresence = a.bool("enabled", default: true)
            return [:]
        },
        "set_link_previews": Command(args: "enabled=true|false", help: "Toggle link previews in unencrypted rooms") { a, s in
            s.linkPreviewsEnabled = a.bool("enabled", default: true)
            return [:]
        },
        "url_preview": Command(args: "url [room]", help: "Ask the homeserver about a link, whatever the setting") { a, s in
            try await selectIfGiven(a, s)
            let page = try await s.client?.urlPreview(roomId: requireSelected(s), url: a.string("url"))
            return ["title": page?.title as Any? ?? NSNull()]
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

        "dismiss_recovery_nudge": Command(args: "", help: "Dismiss the suggestion to set up recovery") { _, s in
            s.dismissRecoverySuggestion()
            return [:]
        },

        // Sessions (devices)
        "refresh_devices": Command(args: "", help: "Load the account's sessions into devices.list") { _, s in
            await s.refreshDevices()
            if let error = s.devices.errorMessage { throw DebugError.failed(error) }
            return [:]
        },
        "rename_device": Command(args: "device name", help: "Rename a session, by device ID") { a, s in
            guard try await s.renameDevice(deviceId: a.string("device"), name: a.string("name")) else {
                throw DebugError.failed(s.devices.errorMessage ?? "not renamed")
            }
            return [:]
        },
        "request_sign_out": Command(args: "device|all=true", help: "Open the confirmation to sign out another session, or all others") { a, s in
            if a.bool("all") { s.requestSignOutOfOthers() } else { try s.requestSignOut(deviceIds: [a.string("device")]) }
            guard s.devices.signOut != nil else { throw DebugError.notFound("no other session to sign out") }
            return [:]
        },
        "confirm_sign_out": Command(args: "", help: "Confirm; devices.signOut.step then says what's needed, null when done") { _, s in
            try requireSignOut(s)
            await s.confirmSignOut()
            return try signOutResult(s)
        },
        "submit_sign_out_password": Command(args: "password", help: "Answer the password step of a sign-out") { a, s in
            try requireSignOut(s)
            try await s.submitSignOutPassword(a.string("password"))
            return try signOutResult(s)
        },
        "cancel_sign_out": Command(args: "", help: "Close the sign-out confirmation") { _, s in
            s.cancelSignOut()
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

    // MARK: - Sign-out

    static func requireSignOut(_ s: AppState) throws {
        guard s.devices.signOut != nil else { throw DebugError.badRequest("no sign-out in progress") }
    }

    static func signOutResult(_ s: AppState) throws -> [String: Any] {
        if let error = s.devices.signOut?.errorMessage { throw DebugError.failed(error) }
        return ["done": s.devices.signOut == nil]
    }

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

    /// The name can sync later than the room, and `room=<name>` has to work in
    /// the next command.
    static func waitForRoom(_ id: String, named name: String, in s: AppState, timeout: Double) async throws {
        let appeared = { @MainActor in s.rooms.contains { $0.id == id && $0.displayName == name } }
        try await waitUntil(timeout: timeout, "room \(id) to appear as \"\(name)\"") {
            if appeared() { return true }
            await s.refreshRooms()
            return appeared()
        }
    }

    private static func packImage(_ a: DebugArgs, _ s: AppState, where isWanted: (PackImage) -> Bool) async throws -> PackImage {
        await s.loadImagePacks()
        let name = try a.string("name")
        guard let image = s.imagePacks.flatMap(\.images).first(where: { $0.shortcode == name && isWanted($0) }) else {
            throw DebugError.badRequest("no such image; the packs have: \(s.imagePacks.flatMap(\.images).map(\.shortcode))")
        }
        return image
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
            let msgs = s.messages + (s.thread?.loaded ?? []).filter { reply in s.isOnlyInThread(reply.eventId) }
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
