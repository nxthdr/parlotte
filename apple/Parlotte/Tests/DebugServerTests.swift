#if DEBUG
import Testing
import ParlotteSDK
@testable import ParlotteLib

@MainActor
@Suite("DebugServer")
struct DebugServerTests {
    private let appState: AppState
    private let mock: MockMatrixClient
    private let server: DebugServer
    private let client: DebugClient

    init() async throws {
        mock = MockMatrixClient()
        appState = AppState(profile: "debug-test")
        appState.loggedInUserId = "@alice:example.com"
        appState.client = mock

        server = DebugServer(appState: appState)
        let port = try server.start(port: 0)
        client = DebugClient(port: port)
    }

    // MARK: - Fixtures

    private func makeRoom(id: String = "!room1:example.com", name: String = "General") -> RoomInfo {
        RoomInfo(
            id: id,
            displayName: name,
            isEncrypted: false,
            isPublic: true,
            isDirect: false,
            topic: nil,
            isInvited: false,
            unreadCount: 0
        )
    }

    private func makeMessage(
        eventId: String = "$evt1:example.com",
        body: String = "Hello"
    ) -> MessageInfo {
        MessageInfo(
            eventId: eventId,
            sender: "@bob:example.com",
            body: body,
            formattedBody: nil,
            messageType: "text",
            timestampMs: 1_700_000_000_000,
            isEdited: false,
            repliedToEventId: nil,
            mediaSource: nil,
            mediaMimeType: nil,
            mediaWidth: nil,
            mediaHeight: nil,
            mediaSize: nil,
            reactions: []
        )
    }

    // MARK: - /state

    @Test("GET /state returns a snapshot with core fields")
    func stateReturnsSnapshot() async throws {
        appState.rooms = [makeRoom()]
        appState.isLoggedIn = true

        let (status, body) = try await client.get("/state")

        #expect(status == 200)
        #expect(body["profile"] as? String == "debug-test")
        #expect(body["isLoggedIn"] as? Bool == true)
        #expect(body["loggedInUserId"] as? String == "@alice:example.com")
        let rooms = body["rooms"] as? [[String: Any]]
        #expect(rooms?.count == 1)
        #expect(rooms?.first?["displayName"] as? String == "General")
    }

    @Test("GET /state reflects messages and typing users")
    func stateReflectsMessages() async throws {
        appState.rooms = [makeRoom()]
        appState.selectedRoomId = "!room1:example.com"
        await appState.roomRefreshTask?.value
        appState.messages = [makeMessage(body: "hi there")]
        appState.typingUsers = ["!room1:example.com": ["@bob:example.com"]]

        let (status, body) = try await client.get("/state")

        #expect(status == 200)
        let messages = body["messages"] as? [[String: Any]]
        #expect(messages?.count == 1)
        #expect(messages?.first?["body"] as? String == "hi there")
        let typing = body["currentRoomTypingUsers"] as? [String]
        #expect(typing == ["@bob:example.com"])
    }

    // MARK: - /cmd select_room

    @Test("POST /cmd select_room by id")
    func selectRoomById() async throws {
        appState.rooms = [makeRoom(id: "!alerts:example.com", name: "Alerts")]

        let (status, body) = try await client.post("/cmd", body: [
            "op": "select_room",
            "id": "!alerts:example.com"
        ])

        #expect(status == 200)
        #expect(body["ok"] as? Bool == true)
        #expect(appState.selectedRoomId == "!alerts:example.com")
    }

    @Test("POST /cmd select_room by name")
    func selectRoomByName() async throws {
        appState.rooms = [
            makeRoom(id: "!a:example.com", name: "Alerts"),
            makeRoom(id: "!b:example.com", name: "General"),
        ]

        let (status, body) = try await client.post("/cmd", body: [
            "op": "select_room",
            "name": "General"
        ])

        #expect(status == 200)
        #expect(body["ok"] as? Bool == true)
        #expect(appState.selectedRoomId == "!b:example.com")
    }

    @Test("POST /cmd select_room with unknown room returns 404")
    func selectRoomUnknown() async throws {
        appState.rooms = [makeRoom()]

        let (status, body) = try await client.post("/cmd", body: [
            "op": "select_room",
            "name": "DoesNotExist"
        ])

        #expect(status == 404)
        #expect(body["ok"] as? Bool == false)
    }

    // MARK: - /cmd send_message

    @Test("POST /cmd send_message without body returns 400")
    func sendMessageMissingBody() async throws {
        let (status, _) = try await client.post("/cmd", body: ["op": "send_message"])
        #expect(status == 400)
    }

    // MARK: - /cmd load_older

    // MARK: - /cmd errors

    @Test("POST /cmd with unknown op returns 400")
    func unknownOp() async throws {
        let (status, body) = try await client.post("/cmd", body: ["op": "totally_fake"])
        #expect(status == 400)
        #expect((body["error"] as? String)?.contains("totally_fake") == true)
    }

    @Test("POST /cmd with invalid JSON returns 400")
    func invalidJson() async throws {
        let status = try await client.postText("/cmd", text: "not json")
        #expect(status == 400)
    }

    @Test("Unknown path returns 404")
    func unknownPath() async throws {
        let (status, _) = try await client.get("/nope")
        #expect(status == 404)
    }

    // MARK: - /state?path, /help

    @Test("GET /state?path returns just that value")
    func statePath() async throws {
        appState.rooms = [makeRoom(id: "!a:x", name: "Alerts"), makeRoom(id: "!b:x", name: "General")]

        let (status, body) = try await client.get("/state?path=rooms.*.displayName")
        #expect(status == 200)
        #expect(body["value"] as? [String] == ["Alerts", "General"])

        let (missing, _) = try await client.get("/state?path=rooms.0.nope")
        #expect(missing == 404)
    }

    @Test("GET /help lists every op")
    func helpListsOps() async throws {
        let (status, body) = try await client.get("/help")
        #expect(status == 200)
        let ops = (body["ops"] as? [[String: Any]])?.compactMap { $0["op"] as? String } ?? []
        #expect(ops.count == DebugCommands.table.count)
        #expect(ops.contains("react"))
    }

    // MARK: - Shared command behaviour

    @Test("A command fails with 500 when AppState surfaces an error")
    func commandSurfacesAppError() async throws {
        mock.createRoomError = ParlotteError.Room(message: "forbidden")

        let (status, body) = try await client.post("/cmd", body: ["op": "create_room", "name": "x"])

        #expect(status == 500)
        #expect((body["error"] as? String)?.contains("forbidden") == true)
    }

    @Test("A stale error from before the command doesn't fail it")
    func staleErrorIsCleared() async throws {
        appState.errorMessage = "old banner"
        let (status, _) = try await client.post("/cmd", body: ["op": "clear_error"])
        #expect(status == 200)
        #expect(appState.errorMessage == nil)
    }

    @Test("create_room waits for the room to appear and returns its id")
    func createRoomReturnsId() async throws {
        mock.createRoomResult = "!fresh:example.com"
        mock.roomsResult = [makeRoom(id: "!fresh:example.com", name: "Fresh")]

        let (status, body) = try await client.post("/cmd", body: ["op": "create_room", "name": "Fresh"])

        #expect(status == 200)
        #expect(body["roomId"] as? String == "!fresh:example.com")
        #expect(appState.rooms.contains { $0.id == "!fresh:example.com" })
    }

    @Test("Ambiguous room names are rejected instead of guessing")
    func ambiguousRoomName() async throws {
        appState.rooms = [makeRoom(id: "!a:x", name: "Dup"), makeRoom(id: "!b:x", name: "Dup")]
        let (status, body) = try await client.post("/cmd", body: ["op": "select_room", "room": "Dup"])
        #expect(status == 400)
        #expect((body["error"] as? String)?.contains("pass the room id") == true)
    }

    @Test("match= targets the newest matching message")
    func matchTargetsNewest() async throws {
        appState.rooms = [makeRoom()]
        appState.selectedRoomId = "!room1:example.com"
        await appState.roomRefreshTask?.value
        appState.messages = [
            makeMessage(eventId: "$old:x", body: "hello"),
            makeMessage(eventId: "$new:x", body: "hello again"),
            makeMessage(eventId: "$other:x", body: "unrelated"),
        ]

        let (status, body) = try await client.post("/cmd", body: ["op": "react", "match": "hello", "key": "👍"])

        #expect(status == 200)
        #expect(body["eventId"] as? String == "$new:x")
        #expect(mock.timelineToggleReactionCalls.first?.targetEventId == "$new:x")
    }

    @Test("A local echo (no event id yet) isn't targetable; the wait times out with 408")
    func localEchoTimesOut() async throws {
        appState.rooms = [makeRoom()]
        appState.selectedRoomId = "!room1:example.com"
        await appState.roomRefreshTask?.value
        appState.messages = [makeMessage(eventId: "", body: "sending…")]

        let (status, _) = try await client.post("/cmd", body: [
            "op": "react", "match": "sending", "key": "👍", "timeout": 0.2,
        ])

        #expect(status == 408)
        #expect(mock.timelineToggleReactionCalls.isEmpty)
    }

    // MARK: - /wait

    @Test("POST /wait returns as soon as the predicate holds")
    func waitSucceeds() async throws {
        appState.rooms = [makeRoom(name: "General")]
        let (status, body) = try await client.post("/wait", body: [
            "path": "rooms.*.displayName", "op": "contains", "value": "General",
        ])
        #expect(status == 200)
        #expect(body["value"] as? [String] == ["General"])
    }

    @Test("POST /wait sees a change made while it is waiting")
    func waitObservesLaterChange() async throws {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            appState.errorMessage = "boom"
        }
        let (status, body) = try await client.post("/wait", body: [
            // Long, as other tests can keep the main thread busy for seconds.
            "path": "errorMessage", "op": "eq", "value": "boom", "timeout": 30,
        ])
        #expect(status == 200)
        #expect(body["value"] as? String == "boom")
    }

    @Test("POST /wait times out with 408 and reports the last value")
    func waitTimesOut() async throws {
        appState.isLoggedIn = false
        let (status, body) = try await client.post("/wait", body: [
            "path": "isLoggedIn", "op": "eq", "value": true, "timeout": 0.2,
        ])
        #expect(status == 408)
        #expect(body["value"] as? Bool == false)
    }

    @Test("GET /screenshot without a window is a clean 500, not a crash")
    func screenshotWithoutWindow() async throws {
        let (status, _, _) = try await client.getData("/screenshot")
        #expect(status == 500)
    }
}

@Suite("DebugQuery")
struct DebugQueryTests {
    let snapshot: [String: Any] = [
        "rooms": [["name": "A", "unread": 0], ["name": "B", "unread": 3]],
        "flag": true,
        "count": 1,
        "text": "hello world",
        "none": DebugJSON.opt(nil),
    ]

    private func check(_ path: String, _ op: String, _ value: Any? = nil) throws -> Bool {
        try DebugQuery.evaluate(DebugQuery.resolve(path, in: snapshot), op: op, expected: value)
    }

    @Test("Paths: keys, negative indexes, wildcard, count")
    func paths() throws {
        #expect(try check("rooms.-1.name", "eq", "B"))
        #expect(try check("rooms.*.name", "contains", "A"))
        #expect(try check("rooms.#", "eq", 2))
        #expect(try check("rooms.*.unread", "contains", 3))
        #expect(try check("rooms.5.name", "missing"))
        #expect(try check("nope", "missing"))
    }

    @Test("Booleans and numbers never compare equal")
    func boolVsNumber() throws {
        #expect(try check("flag", "eq", true))
        #expect(try !check("flag", "eq", 1))
        #expect(try !check("count", "eq", true))
        #expect(try check("count", "eq", 1))
    }

    @Test("null is a value, distinct from a missing key")
    func nullVsMissing() throws {
        #expect(try check("none", "eq", DebugJSON.opt(nil)))
        #expect(try check("none", "exists"))
        #expect(try !check("nope", "eq", DebugJSON.opt(nil)))
    }

    @Test("String contains, numeric comparisons, ne on missing")
    func operators() throws {
        #expect(try check("text", "contains", "world"))
        #expect(try check("rooms.1.unread", "gte", 3))
        #expect(try !check("rooms.1.unread", "gt", 3))
        #expect(try !check("text", "gt", 1))
        // A missing value is never "not equal" — it's a typo in the path.
        #expect(try !check("nope", "ne", "x"))
    }

    @Test("Bad operators and missing values are errors, not false")
    func errors() {
        #expect(throws: (any Error).self) { try check("text", "matches", "x") }
        #expect(throws: (any Error).self) { try check("text", "eq") }
    }
}

@MainActor
@Suite("DebugServer auth")
struct DebugServerAuthTests {
    @Test("Requests without bearer token are rejected with 401")
    func missingTokenRejected() async throws {
        let state = AppState(profile: "debug-auth-missing")
        state.client = MockMatrixClient()
        let server = DebugServer(appState: state, authToken: "correct-horse-battery-staple")
        let port = try server.start(port: 0)
        defer { server.stop() }
        let client = DebugClient(port: port) // no token
        let (status, _) = try await client.get("/state")
        #expect(status == 401)
    }

    @Test("Requests with the wrong token are rejected with 401")
    func wrongTokenRejected() async throws {
        let state = AppState(profile: "debug-auth-wrong")
        state.client = MockMatrixClient()
        let server = DebugServer(appState: state, authToken: "correct-horse")
        let port = try server.start(port: 0)
        defer { server.stop() }
        let client = DebugClient(port: port, authToken: "different")
        let (status, _) = try await client.get("/state")
        #expect(status == 401)
    }

    @Test("Requests with the correct token are accepted")
    func correctTokenAccepted() async throws {
        let state = AppState(profile: "debug-auth-ok")
        state.client = MockMatrixClient()
        let token = "correct-horse"
        let server = DebugServer(appState: state, authToken: token)
        let port = try server.start(port: 0)
        defer { server.stop() }
        let client = DebugClient(port: port, authToken: token)
        let (status, _) = try await client.get("/state")
        #expect(status == 200)
    }
}
#endif
