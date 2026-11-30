#if DEBUG
import Foundation

/// Thin HTTP client for driving `DebugServer` from Swift Testing, which can't
/// `import Foundation` in the command-line toolchain (the `_Testing_Foundation`
/// shim module has no swiftmodule there). Living inside ParlotteLib gives tests
/// a Foundation-free surface.
public struct DebugClient: Sendable {
    public let baseURL: URL
    public let authToken: String?

    public init(port: UInt16, authToken: String? = nil) {
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.authToken = authToken
    }

    public func get(_ path: String) async throws -> (status: Int, body: [String: Any]) {
        let (data, response) = try await send(path, method: "GET", body: nil)
        return (Self.statusCode(response), Self.decodeJSON(data))
    }

    /// Raw bytes + content type (for `/screenshot`).
    public func getData(_ path: String) async throws -> (status: Int, contentType: String?, data: [UInt8]) {
        let (data, response) = try await send(path, method: "GET", body: nil)
        let type = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
        return (Self.statusCode(response), type, [UInt8](data))
    }

    public func post(_ path: String, body: [String: Any]) async throws -> (status: Int, body: [String: Any]) {
        let payload = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await send(path, method: "POST", body: payload)
        return (Self.statusCode(response), Self.decodeJSON(data))
    }

    /// Post a raw string body. Used to test malformed-JSON handling.
    public func postText(_ path: String, text: String) async throws -> Int {
        let (_, response) = try await send(path, method: "POST", body: Data(text.utf8))
        return Self.statusCode(response)
    }

    private func send(_ path: String, method: String, body: Data?) async throws -> (Data, URLResponse) {
        // `URL(string:relativeTo:)` keeps any `?query` intact, unlike
        // `appendingPathComponent`, which would percent-encode the `?`.
        var req = URLRequest(url: URL(string: path, relativeTo: baseURL)!)
        req.httpMethod = method
        req.httpBody = body
        if let token = authToken {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return try await URLSession.shared.data(for: req)
    }

    private static func statusCode(_ response: URLResponse) -> Int {
        (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    private static func decodeJSON(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}
#endif
