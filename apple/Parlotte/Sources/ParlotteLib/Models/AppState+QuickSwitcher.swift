import ParlotteSDK

extension AppState {
    public var quickSwitcherResults: [RoomInfo] {
        quickSwitcher?.results(in: rooms, current: selectedRoomId) ?? []
    }

    /// Cmd+K: open the switcher, or close it when it's already open.
    public func toggleQuickSwitcher() {
        if quickSwitcher != nil {
            closeQuickSwitcher()
        } else if isLoggedIn {
            quickSwitcher = QuickSwitcher()
        }
    }

    public func closeQuickSwitcher() {
        quickSwitcher = nil
        // The keyboard goes back to writing.
        composerToFocus = selectedRoomId == nil ? nil : .room
    }

    public func moveQuickSwitcherHighlight(by offset: Int) {
        let results = quickSwitcherResults
        quickSwitcher?.moveHighlight(by: offset, in: results)
    }

    /// Return: go to the highlighted room. Does nothing without a match.
    public func openHighlightedRoom() {
        guard let room = quickSwitcher?.highlighted(in: quickSwitcherResults) else { return }
        openFromQuickSwitcher(roomId: room.id)
    }

    public func openFromQuickSwitcher(roomId: String) {
        // Selecting the open room again would reload it.
        if roomId != selectedRoomId { openRoom(roomId) }
        closeQuickSwitcher()
    }
}
