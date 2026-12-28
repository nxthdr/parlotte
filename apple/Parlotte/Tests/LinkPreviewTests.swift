import Foundation
import ParlotteSDK
import Testing
@testable import ParlotteLib

@MainActor
@Suite("Link previews")
struct LinkPreviewTests {
    private let mock = MockMatrixClient()
    private let appState = AppState(profile: "link-previews")
    private let url = URL(string: "https://x.com/a")!

    init() async {
        appState.client = mock
        mock.roomsResult = [room("!open:x.com", isEncrypted: false), room("!secret:x.com", isEncrypted: true)]
        await appState.refreshRooms()
        appState.selectedRoomId = "!open:x.com"
        appState.linkPreviewsEnabled = true
    }

    private func room(_ id: String, isEncrypted: Bool) -> RoomInfo {
        RoomInfo(
            id: id, displayName: "R", isEncrypted: isEncrypted, isPublic: false, isDirect: false, topic: nil,
            isInvited: false, unreadCount: 0
        )
    }

    private func message(_ body: String, type: String = "text") -> MessageInfo {
        MessageInfo(
            eventId: "$1", sender: "@bob:x.com", body: body, formattedBody: nil, messageType: type, timestampMs: 1,
            isEdited: false, repliedToEventId: nil, mediaSource: nil, mediaMimeType: nil, mediaWidth: nil,
            mediaHeight: nil, mediaSize: nil, reactions: []
        )
    }

    @Test("Only when turned on, and never in an encrypted room")
    func consent() async {
        let link = message("see https://x.com/a")
        #expect(appState.linkToPreview(in: link) == url)
        #expect(appState.linkToPreview(in: message("https://x.com/a", type: "image")) == nil)
        appState.selectedRoomId = "!secret:x.com"
        #expect(appState.linkToPreview(in: link) == nil)
        appState.selectedRoomId = "!open:x.com"
        appState.linkPreviewsEnabled = false
        #expect(appState.linkToPreview(in: link) == nil)
        await appState.loadLinkPreview(for: url, roomId: "!open:x.com")
        #expect(mock.urlPreviewCalls.isEmpty)
        appState.linkPreviewsEnabled = true
        #expect(AppState(profile: "link-previews").linkPreviewsEnabled)
        appState.linkPreviewsEnabled = false
        #expect(!AppState(profile: "never-asked").linkPreviewsEnabled)
    }

    @Test("Asked once, again after a failure, and forgotten and off after a logout")
    func loading() async {
        mock.urlPreviewResult = .failure(ParlotteError.Network(message: "offline"))
        await appState.loadLinkPreview(for: url, roomId: "!open:x.com")
        mock.urlPreviewResult = .success(UrlPreview(title: "T", description: nil, image: nil))
        await appState.loadLinkPreview(for: url, roomId: "!open:x.com")
        await appState.loadLinkPreview(for: url, roomId: "!open:x.com")
        #expect(mock.urlPreviewCalls.count == 2)
        #expect(appState.linkPreview(for: url).page?.title == "T")
        await appState.logout()
        #expect(appState.linkPreview(for: url).page == nil)
        #expect(!AppState(profile: "link-previews").linkPreviewsEnabled, "the next account decides for itself")
    }

    @Test("Finds the first web link", arguments: [
        ("no link", nil),
        ("(https://x.com/a), and https://y.com", "https://x.com/a"),
        ("HTTPS://x.com/A.", "HTTPS://x.com/A"),
        ("https://matrix.to/#/@a:x.com then http://y.com", "http://y.com"),
        ("http is a protocol, me@x.com, ftp://x.com", nil),
    ])
    func finding(text: String, link: String?) {
        #expect(FirstLink.find(in: text)?.absoluteString == link)
    }
}
