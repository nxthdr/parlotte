import Foundation
import ParlotteLib

/// One running Parlotte instance (a real app process, headless) driven over
/// the debug IPC. Created by `E2EWorld.app(for:)`.
public final class E2EApp: @unchecked Sendable {
    public let user: E2EUser
    public let profile: String
    let binary: URL
    let logURL: URL
    private var process: Process?
    private var client: DebugClient?
    private let token = UUID().uuidString + UUID().uuidString

    init(user: E2EUser, profile: String, binary: URL, logURL: URL) {
        self.user = user
        self.profile = profile
        self.binary = binary
        self.logURL = logURL
    }

    // MARK: - Lifecycle

    /// Start the process. `fresh` wipes the profile first (new device on login).
    func launch(fresh: Bool) async throws {
        let p = Process()
        p.executableURL = binary
        var args = ["--profile", profile, "--debug-ipc-port", "0", "--headless", "--debug"]
        if fresh { args.append("--reset-profile") }
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PARLOTTE_DEBUG_TOKEN"] = token
        env["PARLOTTE_INSECURE_TEST_SECRETS"] = "1"
        p.environment = env
        // Append across restarts (createFile would truncate the earlier run).
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let log = try FileHandle(forWritingTo: logURL)
        let logStart = log.seekToEndOfFile()
        p.standardOutput = log
        p.standardError = log
        try p.run()
        process = p

        let port = try await waitForPort(p, after: Int(logStart))
        client = DebugClient(port: port, authToken: token)
    }

    /// Parse "Debug IPC listening on 127.0.0.1:<port>" from the log.
    /// Only output after `offset` counts: the log is appended across restarts,
    /// so an earlier launch's (stale) port line must be ignored.
    private func waitForPort(_ p: Process, after offset: Int) async throws -> UInt16 {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            guard p.isRunning else {
                throw E2EError.launch("\(profile) exited during launch:\n\(logTail(20))")
            }
            if let data = try? Data(contentsOf: logURL), data.count > offset,
               let recent = String(data: data.suffix(from: offset), encoding: .utf8) {
                if let line = recent.split(separator: "\n").last(where: { $0.contains("Debug IPC listening on 127.0.0.1:") }),
                   let portText = line.split(separator: ":").last?.split(separator: " ").first,
                   let port = UInt16(portText), port != 0 {
                    return port
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw E2EError.launch("\(profile) didn't open its IPC port within 15s:\n\(logTail(20))")
    }

    /// Quit and relaunch the same profile — the saved session is restored
    /// unless `fresh`.
    public func restart(fresh: Bool = false) async throws {
        terminate()
        try await launch(fresh: fresh)
    }

    /// Quit without logging out; `restart()` brings it back.
    public func quit() { terminate() }

    func terminate() {
        guard let p = process else { return }
        if p.isRunning {
            p.terminate()
            let deadline = Date().addingTimeInterval(3)
            while p.isRunning && Date() < deadline { usleep(20_000) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        process = nil
        client = nil
    }

    /// Log out (frees the device server-side, clears the local store) and quit.
    func shutdown() async {
        if process?.isRunning == true {
            // An empty room leaves the public directory, where they would
            // otherwise pile up.
            let rooms = (try? await state("rooms")) as? [[String: Any]] ?? []
            for room in rooms where room["isPublic"] as? Bool == true {
                if let id = room["id"] as? String { _ = try? await cmd("leave_room", ["room": id], timeout: 10) }
            }
            _ = try? await cmd("logout", timeout: 10)
        }
        terminate()
    }

    // MARK: - Driving

    private func api() throws -> DebugClient {
        guard let client, process?.isRunning == true else {
            throw E2EError.notRunning("\(profile) is not running:\n\(logTail(20))")
        }
        return client
    }

    /// Run one IPC call; if the connection drops because the app died, say
    /// so (with how it died and the log tail) instead of "connection lost".
    private func ipc<T>(_ what: String, _ call: (DebugClient) async throws -> T) async throws -> T {
        let client = try api()
        do {
            return try await call(client)
        } catch let error as URLError {
            // The socket can close a moment before the process is reaped.
            for _ in 0..<20 where process?.isRunning == true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let p = process, !p.isRunning else { throw error }
            let how = p.terminationReason == .uncaughtSignal
                ? "crashed (signal \(p.terminationStatus))"
                : "exited (status \(p.terminationStatus))"
            throw E2EError.notRunning("\(user.name): app \(how) during \(what):\n\(logTail(20))")
        }
    }

    /// Run a debug-IPC command; throws with the app's error on any non-2xx.
    @discardableResult
    public func cmd(_ op: String, _ args: [String: Any] = [:], timeout: Double? = nil) async throws -> [String: Any] {
        var body = args
        body["op"] = op
        if let timeout { body["timeout"] = timeout }
        let (status, json) = try await ipc(op) { try await $0.post("/cmd", body: body) }
        guard (200..<300).contains(status) else {
            throw E2EError.command("\(user.name): \(op) \(Self.describe(args)) → HTTP \(status): \(json["error"] ?? "?")")
        }
        return json
    }

    /// Log in as this app's user (password auth against the test homeserver).
    public func login() async throws {
        try await cmd("login", [
            "homeserver": E2EWorld.homeserver,
            "username": user.localpart,
            "password": user.password,
        ])
        try await wait("connectionState", "eq", "syncing", timeout: 30)
    }

    /// One value from the state snapshot (`nil` for JSON null).
    public func state(_ path: String) async throws -> Any? {
        let (status, json) = try await ipc("state \(path)") { try await $0.get("/state?path=\(path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? path)") }
        guard status == 200 else {
            throw E2EError.state("\(user.name): \(path) → HTTP \(status): \(json["error"] ?? "?")")
        }
        let v = json["value"]
        return v is NSNull ? nil : v
    }

    public func string(_ path: String) async throws -> String? { try await state(path) as? String }
    public func strings(_ path: String) async throws -> [String] { (try await state(path) as? [String]) ?? [] }
    public func bool(_ path: String) async throws -> Bool? { try await state(path) as? Bool }
    public func int(_ path: String) async throws -> Int? { (try await state(path) as? NSNumber)?.intValue }

    /// Block until `path <op> value` holds in this app's state; throws with
    /// the last observed value on timeout.
    public func wait(_ path: String, _ op: String = "exists", _ value: Any? = nil, timeout: Double = 15) async throws {
        var body: [String: Any] = ["path": path, "op": op, "timeout": timeout]
        if let value { body["value"] = value }
        let (status, json) = try await ipc("wait \(path)") { try await $0.post("/wait", body: body) }
        guard status == 200 else {
            let last = json["value"].map { Self.describe($0) } ?? "?"
            let appErr = (json["appError"] as? String).map { " (app error: \($0))" } ?? ""
            throw E2EError.timeout("\(user.name): waited \(timeout)s for \(path) \(op) \(value.map { Self.describe($0) } ?? "") — last value: \(last)\(appErr)")
        }
    }

    /// Select a room by name/id and wait until its timeline has loaded.
    public func open(_ room: String) async throws {
        try await cmd("select_room", ["room": room])
    }

    /// PNG bytes of the app window.
    public func screenshot(scale: Double = 1) async throws -> [UInt8] {
        let (status, _, data) = try await ipc("screenshot") { try await $0.getData("/screenshot?scale=\(scale)") }
        guard status == 200 else { throw E2EError.state("\(user.name): screenshot → HTTP \(status)") }
        return data
    }

    // MARK: - Diagnostics

    func logTail(_ lines: Int) -> String {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return "(no log)" }
        return text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
    }

    /// Write screenshot + full state next to the log (called on test failure).
    func captureArtifacts(into dir: URL) async {
        guard let client, process?.isRunning == true else { return }
        if let (status, _, png) = try? await client.getData("/screenshot"), status == 200 {
            try? Data(png).write(to: dir.appendingPathComponent("\(profile).png"))
        }
        if let (data, _) = try? await URLSession.shared.data(for: {
            var r = URLRequest(url: client.baseURL.appendingPathComponent("state"))
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return r
        }()) {
            try? data.write(to: dir.appendingPathComponent("\(profile).state.json"))
        }
    }

    static func describe(_ v: Any) -> String {
        if let s = v as? String { return "\"\(s)\"" }
        if JSONSerialization.isValidJSONObject(v) || v is NSNumber,
           let d = try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .sortedKeys]),
           let s = String(data: d, encoding: .utf8) {
            return s
        }
        return "\(v)"
    }
}

public enum E2EError: Error, CustomStringConvertible {
    case launch(String), notRunning(String), command(String), state(String), timeout(String), setup(String)

    public var description: String {
        switch self {
        case .launch(let m), .notRunning(let m), .command(let m), .state(let m), .timeout(let m), .setup(let m):
            return m
        }
    }
}
