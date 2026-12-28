import Foundation
import ParlotteSDK

/// What's known about one link. Each row observes only its own, so that a
/// preview arriving redraws one message.
@Observable @MainActor
public final class LinkPreview {
    public internal(set) var page: UrlPreview?
    @ObservationIgnored fileprivate var isRequested = false
}

/// The previews of this session. Not observed: see `LinkPreview`.
@MainActor
final class LinkPreviewStore {
    private var previews: [String: LinkPreview] = [:]

    func preview(for url: String) -> LinkPreview {
        if let preview = previews[url] { return preview }
        let preview = LinkPreview()
        previews[url] = preview
        return preview
    }

    func removeAll() { previews = [:] }
}

extension AppState {
    /// The link to preview below a message: its first one, and only if the
    /// user wants previews and the room isn't encrypted, because the homeserver
    /// is asked about it.
    public func linkToPreview(in message: MessageInfo) -> URL? {
        // The room last: every row without a link would otherwise be redrawn
        // with each change to the room list.
        guard linkPreviewsEnabled, ["text", "notice", "emote"].contains(message.messageType),
              let url = FirstLink.find(in: message.body),
              rooms.first(where: { $0.id == selectedRoomId })?.isEncrypted == false else { return nil }
        return url
    }

    public func linkPreview(for url: URL) -> LinkPreview {
        linkPreviewStore.preview(for: url.absoluteString)
    }

    /// Ask for the preview of a link in a room, once per session.
    public func loadLinkPreview(for url: URL, roomId: String) async {
        let preview = linkPreview(for: url)
        guard let client, linkPreviewsEnabled, !preview.isRequested else { return }
        preview.isRequested = true
        do {
            preview.page = try await client.urlPreview(roomId: roomId, url: url.absoluteString)
        } catch {
            // Offline, say: the view asks again once connected.
            preview.isRequested = false
        }
    }
}

/// Finds the first web link in a message.
public enum FirstLink {
    private final class Box { let url: URL?; init(_ url: URL?) { self.url = url } }
    private static let cache = NSCache<NSString, Box>()
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    public static func find(in text: String) -> URL? {
        // Most messages have none, and looking properly is slow.
        guard text.range(of: "http", options: .caseInsensitive) != nil else { return nil }
        if let known = cache.object(forKey: text as NSString) { return known.url }
        var link: URL?
        detector?.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, stop in
            // Links between rooms and people aren't pages.
            guard let url = match?.url, ["http", "https"].contains(url.scheme?.lowercased()),
                  let host = url.host(), host != "matrix.to" else { return }
            link = url
            stop.pointee = true
        }
        cache.setObject(Box(link), forKey: text as NSString)
        return link
    }
}
