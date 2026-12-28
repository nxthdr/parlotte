import Testing
import ParlotteSDK
@testable import ParlotteLib

@Suite("Quick switcher ranking")
struct QuickSwitcherTests {
    private func room(_ name: String, isDirect: Bool = false, isInvited: Bool = false) -> RoomInfo {
        RoomInfo(
            id: "!\(name)", displayName: name, isEncrypted: false, isPublic: false, isDirect: isDirect,
            topic: nil, isInvited: isInvited, unreadCount: 0
        )
    }

    private func search(_ query: String, _ names: [String]) -> [String] {
        var switcher = QuickSwitcher()
        switcher.query = query
        return switcher.results(in: names.map { room($0) }, current: nil).map(\.displayName)
    }

    @Test("Nothing typed: most recent first, without the open room or invites")
    func empty() {
        let rooms = [room("Open"), room("Bob", isDirect: true), room("Party", isInvited: true), room("Old")]
        #expect(QuickSwitcher().results(in: rooms, current: "!Open").map(\.displayName) == ["Bob", "Old"])
    }

    @Test("Typing also finds the open room, but no invites")
    func typed() {
        var switcher = QuickSwitcher()
        switcher.query = "p"
        let rooms = [room("Open"), room("Party", isInvited: true)]
        #expect(switcher.results(in: rooms, current: "!Open").map(\.displayName) == ["Open"])
    }

    @Test("Better kinds of match come first, whatever is most recent")
    func tiers() {
        #expect(search("des", ["Old dresses", "Modes", "Web design", "Design", "Des"])
            == ["Des", "Design", "Web design", "Modes", "Old dresses"])
    }

    @Test("Equally good matches stay most recent first")
    func ties() {
        #expect(search("dev", ["Dev ops", "Dev"]) == ["Dev", "Dev ops"])
        #expect(search("dev", ["Dev web", "Dev ops"]) == ["Dev web", "Dev ops"])
    }

    @Test("Forgiving matches", arguments: [
        ("cafe", "Café"), ("CAFÉ", "cafe"), ("ft", "Frontend Team"), ("gnrl", "General"),
        ("team front", "Frontend Team"), ("front  team ", "Frontend Team"), ("日本", "日本語"),
    ])
    func matches(query: String, name: String) {
        #expect(search(query, [name]) == [name])
    }

    @Test("Not matches", arguments: [("lareneg", "General"), ("generals", "General"), ("front ops", "Frontend Team")])
    func nonMatches(query: String, name: String) {
        #expect(search(query, [name]).isEmpty)
    }

    @Test("The tightest letters-with-gaps match wins")
    func gaps() {
        #expect(search("rst", ["r-long-s-long-t", "a r.s.t"]) == ["a r.s.t", "r-long-s-long-t"])
    }

    @Test("Arrows wrap around, and typing goes back to the first result")
    func highlight() {
        let rooms = ["A1", "A2", "A3"].map { room($0) }
        var switcher = QuickSwitcher()
        #expect(switcher.highlighted(in: rooms)?.displayName == "A1")
        switcher.moveHighlight(by: 1, in: rooms)
        #expect(switcher.highlighted(in: rooms)?.displayName == "A2")
        switcher.moveHighlight(by: -2, in: rooms)
        #expect(switcher.highlighted(in: rooms)?.displayName == "A3")
        switcher.moveHighlight(by: 1, in: rooms)
        #expect(switcher.highlighted(in: rooms)?.displayName == "A1")
        switcher.moveHighlight(by: 1, in: rooms)
        switcher.query = "a"
        #expect(switcher.highlighted(in: rooms)?.displayName == "A1")
        switcher.moveHighlight(by: 1, in: [])
        #expect(switcher.highlighted(in: []) == nil)
    }

    @Test("The highlight stays on its room when a sync reorders or removes rooms")
    func highlightFollowsRoom() {
        let a = room("A"), b = room("B"), c = room("C")
        var switcher = QuickSwitcher()
        switcher.moveHighlight(by: 1, in: [a, b, c])
        #expect(switcher.highlighted(in: [c, b, a])?.displayName == "B")
        #expect(switcher.highlighted(in: [c, a])?.displayName == "C")
    }
}

@MainActor
@Suite("AppState quick switcher")
struct AppStateQuickSwitcherTests {
    private let appState = AppState(profile: "test-quick-switcher")
    private let mock = MockMatrixClient()

    init() {
        appState.client = mock
        appState.isLoggedIn = true
        appState.rooms = ["A", "B"].map {
            RoomInfo(id: "!\($0)", displayName: $0, isEncrypted: false, isPublic: false, isDirect: false,
                     topic: nil, isInvited: false, unreadCount: 0)
        }
    }

    @Test("Return opens the room, closes the panel and hands the keyboard to the composer")
    func submit() {
        appState.selectedRoomId = "!A"
        appState.toggleQuickSwitcher()
        appState.openHighlightedRoom()
        #expect(appState.selectedRoomId == "!B")
        #expect(appState.quickSwitcher == nil)
        #expect(appState.composerToFocus == .room)
    }

    @Test("Return without a match keeps the panel open")
    func noMatch() {
        appState.toggleQuickSwitcher()
        appState.quickSwitcher?.query = "zzz"
        appState.openHighlightedRoom()
        #expect(appState.selectedRoomId == nil)
        #expect(appState.quickSwitcher != nil)
    }

    @Test("Choosing the room that is already open doesn't reload it")
    func sameRoom() {
        appState.selectedRoomId = "!A"
        appState.hasMoreMessages = false
        appState.toggleQuickSwitcher()
        appState.quickSwitcher?.query = "a"
        appState.openHighlightedRoom()
        #expect(appState.quickSwitcher == nil)
        #expect(appState.hasMoreMessages == false, "selecting a room resets this")
    }

    @Test("Cmd+K again closes it; logging out closes it; it can't open logged out")
    func lifecycle() async {
        appState.toggleQuickSwitcher()
        appState.toggleQuickSwitcher()
        #expect(appState.quickSwitcher == nil)
        appState.toggleQuickSwitcher()
        await appState.logout()
        #expect(appState.quickSwitcher == nil)
        #expect(appState.composerToFocus == nil)
        appState.toggleQuickSwitcher()
        #expect(appState.quickSwitcher == nil)
    }
}
