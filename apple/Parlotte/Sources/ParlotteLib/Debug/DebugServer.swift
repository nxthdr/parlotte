#if DEBUG
import Foundation
import Network
import ParlotteSDK

/// Local-only HTTP/JSON IPC for driving and observing the app from scripts
/// and AI agents (`scripts/pctl` wraps it). DEBUG builds only.
///
/// Routes (all require `Authorization: Bearer <token>` when a token is set):
/// - `GET  /state`              full AppState snapshot (see `DebugJSON`)
/// - `GET  /state?path=a.b`     just one value from it (see `DebugQuery`)
/// - `POST /cmd`                `{"op": "...", ...args}` — see `DebugCommands`
/// - `POST /wait`               `{"path", "op", "value"?, "timeout"?}` — block
///                              until the predicate holds (408 on timeout)
/// - `GET  /screenshot?scale=1` PNG of the app window (in-process render)
/// - `GET  /help`               list of ops with their args
///
/// Binds to loopback only. The token stops other local processes (or a
/// DNS-rebinding web page) from reading the recovery key or confirming SAS.
public final class DebugServer: @unchecked Sendable {
    private let appState: AppState
    private let queue = DispatchQueue(label: "parlotte.debug-ipc")
    private var listener: NWListener?
    /// Required bearer token. Empty disables auth (test suite only).
    private let authToken: String

    public init(appState: AppState, authToken: String = "") {
        self.appState = appState
        self.authToken = authToken
    }

    /// Start listening on `127.0.0.1:port`. Pass `0` for an OS-assigned port.
    /// Returns the actual port once the listener is ready.
    @discardableResult
    public func start(port: UInt16) throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredInterfaceType = .loopback

        let listener: NWListener
        if port == 0 {
            listener = try NWListener(using: params)
        } else {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw DebugServerError.invalidPort(port)
            }
            listener = try NWListener(using: params, on: nwPort)
        }
        self.listener = listener

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var readyPort: UInt16 = 0
        nonisolated(unsafe) var listenerError: Error?

        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                readyPort = listener.port?.rawValue ?? port
                semaphore.signal()
            case .failed(let error):
                listenerError = error
                semaphore.signal()
            default:
                break
            }
        }

        listener.start(queue: queue)
        semaphore.wait()

        if let err = listenerError { throw err }
        return readyPort
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Routing

    struct Response {
        var status: Int
        var body: Data
        var contentType = "application/json"

        static func json(_ obj: Any, status: Int = 200) -> Response {
            let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]))
                ?? Data(#"{"ok":false,"error":"serialization failed"}"#.utf8)
            return Response(status: status, body: data)
        }

        static func ok(_ extra: [String: Any] = [:]) -> Response {
            json(extra.merging(["ok": true]) { _, new in new })
        }

        static func error(_ status: Int, _ message: String, _ extra: [String: Any] = [:]) -> Response {
            json(extra.merging(["ok": false, "error": message]) { _, new in new }, status: status)
        }
    }

    private func handle(_ request: HTTPRequest) async -> Response {
        switch (request.method, request.path) {
        case ("GET", "/state"):
            return await MainActor.run {
                let snapshot = DebugJSON.snapshot(self.appState)
                guard let path = request.query["path"] else { return .json(snapshot) }
                let value = DebugQuery.resolve(path, in: snapshot)
                if value is DebugQuery.Missing { return .error(404, "path not found: \(path)") }
                return .json(["value": value])
            }

        case ("POST", "/cmd"):
            guard let obj = Self.jsonObject(request.body), let op = obj["op"] as? String else {
                return .error(400, "invalid command: expected JSON object with \"op\"")
            }
            do {
                let result = try await DebugCommands.run(op: op, args: DebugArgs(raw: obj), state: appState)
                return .ok(result)
            } catch let e as DebugError {
                return .error(e.status, e.message)
            } catch {
                return .error(500, "\(error)")
            }

        case ("POST", "/wait"):
            return await handleWait(request.body)

        case ("GET", "/screenshot"):
            let scale = request.query["scale"].flatMap(Double.init) ?? 1
            guard (0.25...4).contains(scale) else { return .error(400, "scale must be within 0.25...4") }
            let png = await MainActor.run { DebugScreenshot.pngData(scale: CGFloat(scale)) }
            guard let png else { return .error(500, "no window to capture") }
            return Response(status: 200, body: png, contentType: "image/png")

        case ("GET", "/help"):
            return await MainActor.run { .ok(["ops": DebugCommands.help]) }

        default:
            return .error(404, "not found")
        }
    }

    private func handleWait(_ body: Data) async -> Response {
        guard let obj = Self.jsonObject(body), let path = obj["path"] as? String else {
            return .error(400, "expected {\"path\": ..., \"op\": ..., \"value\": ...}")
        }
        let op = obj["op"] as? String ?? "exists"
        let expected = obj["value"]
        let timeout = DebugArgs(raw: obj).timeout
        let start = Date()
        var last: Any = DebugQuery.Missing()
        while true {
            let snapshot = await MainActor.run { DebugJSON.snapshot(self.appState) }
            last = DebugQuery.resolve(path, in: snapshot)
            do {
                if try DebugQuery.evaluate(last, op: op, expected: expected) {
                    return .ok(["value": Self.jsonSafe(last), "elapsedMs": Int(Date().timeIntervalSince(start) * 1000)])
                }
            } catch {
                return .error(400, "\(error)")
            }
            if Date().timeIntervalSince(start) >= timeout {
                // Report the last value so the caller sees *why* it didn't match,
                // plus any error the app surfaced meanwhile.
                let err = await MainActor.run { self.appState.errorMessage }
                // JSON-render the expected value: `"\(NSNumber(false))"` prints "0".
                let shown = expected
                    .flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }
                    .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                return .error(408, "timed out after \(timeout)s: \(path) \(op) \(shown)",
                              ["value": Self.jsonSafe(last), "appError": DebugJSON.opt(err)])
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func jsonSafe(_ v: Any) -> Any { v is DebugQuery.Missing ? "<missing>" : v }

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // MARK: - Connection handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, accumulated: Data())
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil { connection.cancel(); return }

            var buffer = accumulated
            if let data { buffer.append(data) }

            if let request = Self.parseRequest(buffer) {
                self.dispatch(request: request, connection: connection)
                return
            }
            if isComplete {
                self.respond(connection, .error(400, "bad request"))
                return
            }
            self.receive(connection, accumulated: buffer)
        }
    }

    private func dispatch(request: HTTPRequest, connection: NWConnection) {
        Task { [weak self] in
            guard let self else { connection.cancel(); return }
            guard self.isAuthorized(request) else {
                self.respond(connection, .error(401, "unauthorized"))
                return
            }
            self.respond(connection, await self.handle(request))
        }
    }

    /// Constant-time comparison of `Authorization: Bearer <token>`.
    private func isAuthorized(_ request: HTTPRequest) -> Bool {
        guard !authToken.isEmpty else { return true }
        guard let header = request.headers["authorization"], header.hasPrefix("Bearer ") else { return false }
        let a = Array(header.dropFirst("Bearer ".count).utf8)
        let e = Array(authToken.utf8)
        guard a.count == e.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ e[i] }
        return diff == 0
    }

    private func respond(_ connection: NWConnection, _ response: Response) {
        let header =
            "HTTP/1.1 \(response.status) \(Self.reasonPhrase(for: response.status))\r\n"
            + "Content-Type: \(response.contentType)\r\n"
            + "Content-Length: \(response.body.count)\r\n"
            + "Connection: close\r\n"
            + "\r\n"
        var data = Data(header.utf8)
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: - HTTP parsing

    struct HTTPRequest {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private static func parseRequest(_ data: Data) -> HTTPRequest? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let headerText = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return nil }

        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        let target = URLComponents(string: String(parts[1]))
        var query: [String: String] = [:]
        for item in target?.queryItems ?? [] { query[item.name] = item.value ?? "" }

        var headers: [String: String] = [:]
        var contentLength = 0
        for line in lines.dropFirst() {
            guard let sep = line.firstIndex(of: ":") else { continue }
            let name = line[..<sep].lowercased()
            let value = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
            if name == "content-length" { contentLength = Int(value) ?? 0 }
        }

        let bodyStart = headerEnd.upperBound
        if data.count - bodyStart < contentLength { return nil } // need more data
        return HTTPRequest(
            method: String(parts[0]),
            path: target?.path ?? String(parts[1]),
            query: query,
            headers: headers,
            body: data.subdata(in: bodyStart..<(bodyStart + contentLength))
        )
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 408: return "Request Timeout"
        default: return "Internal Server Error"
        }
    }
}

public enum DebugServerError: Error, CustomStringConvertible {
    case invalidPort(UInt16)

    public var description: String {
        switch self {
        case .invalidPort(let p): return "Invalid port: \(p)"
        }
    }
}
#endif
