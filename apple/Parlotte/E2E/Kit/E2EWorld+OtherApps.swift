import Foundation

/// What another app does, or sees, through the plain Matrix API: what
/// Parlotte has no command for.
extension E2EWorld {
    /// Add custom emoji and stickers to a room.
    public func makeImagePack(in roomId: String, by user: E2EUser, emoji: [String], stickers: [String]) async throws {
        let token = try await token(for: user)
        let png = try Data(contentsOf: URL(fileURLWithPath: pngFile(named: "pack.png", size: 64)))
        let upload = try await call("POST", "/_matrix/media/v3/upload?filename=pack.png", token: token, body: png, type: "image/png")
        guard let url = upload["content_uri"] as? String else { throw E2EError.setup("upload failed: \(upload)") }
        var images: [String: Any] = [:]
        for name in emoji { images[name] = ["url": url, "usage": ["emoticon"]] }
        for name in stickers { images[name] = ["url": url, "body": "Sticker \(name)", "usage": ["sticker"]] }
        let content = try JSONSerialization.data(withJSONObject: ["images": images, "pack": ["display_name": "Test pack"]])
        _ = try await call("PUT", "/_matrix/client/v3/rooms/\(escape(roomId))/state/im.ponies.room_emotes/test", token: token, body: content)
    }

    /// An event as the server has it, so not from an encrypted room.
    public func event(_ eventId: String, in roomId: String, as user: E2EUser) async throws -> [String: Any] {
        try await call("GET", "/_matrix/client/v3/rooms/\(escape(roomId))/event/\(escape(eventId))", token: token(for: user))
    }

    private func token(for user: E2EUser) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [
            "type": "m.login.password", "password": user.password,
            "identifier": ["type": "m.id.user", "user": user.localpart],
        ] as [String: Any])
        guard let token = try await call("POST", "/_matrix/client/v3/login", body: body)["access_token"] as? String else {
            throw E2EError.setup("login of \(user.localpart) failed")
        }
        return token
    }

    private func escape(_ part: String) -> String {
        part.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? part
    }

    private func call(
        _ method: String, _ path: String, token: String? = nil, body: Data? = nil, type: String = "application/json"
    ) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: Self.homeserver + path)!)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw E2EError.setup("\(method) \(path) failed: \(String(data: data, encoding: .utf8) ?? "?")")
        }
        return json
    }
}
