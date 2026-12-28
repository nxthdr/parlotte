import Foundation
import ParlotteSDK

/// The pinned messages of the open room.
public struct PinnedMessages {
    /// As the room lists them now.
    var eventIds: [String] = []
    /// What the core last loaded. It can still hold unpinned messages.
    var loaded: [MessageInfo] = []
    var isFollowing = false
    /// The one the banner shows, once the user has stepped through them.
    var shownEventId: String?
    var isListOpen = false
    /// Whether the user may pin messages here.
    public internal(set) var canPin = false

    public func contains(_ eventId: String) -> Bool { eventIds.contains(eventId) }
}

extension AppState {
    /// The open room's pinned messages, oldest first.
    public var pinnedMessages: [MessageInfo] {
        pins.loaded.filter { pins.contains($0.eventId) && !ignoredUsers.contains($0.sender) }
    }

    /// What the banner above the messages shows: the newest pinned message,
    /// until the user steps to an older one.
    public var shownPin: MessageInfo? {
        let messages = pinnedMessages
        return messages.first { $0.eventId == pins.shownEventId } ?? messages.last
    }

    /// Go to the message in the banner, which then shows the one before it.
    public func openShownPin() async {
        guard let pin = shownPin else { return }
        let messages = pinnedMessages
        let index = messages.firstIndex { $0.eventId == pin.eventId } ?? 0
        pins.shownEventId = messages[index > 0 ? index - 1 : messages.count - 1].eventId
        await jumpToMessage(eventId: pin.eventId)
    }

    public func setPinned(_ pinned: Bool, eventId: String) async {
        guard let client, let roomId = selectedRoomId, !eventId.isEmpty else { return }
        do {
            try await client.setMessagePinned(roomId: roomId, eventId: eventId, pinned: pinned)
        } catch {
            if selectedRoomId == roomId { showProblem(error.displayMessage) }
        }
    }

    /// Bring the pins up to date with the room list.
    func refreshPins() {
        guard let client, let roomId = selectedRoomId,
              let room = rooms.first(where: { $0.id == roomId }), !room.isInvited else { return }
        if pins.eventIds != room.pinnedEventIds { pins.eventIds = room.pinnedEventIds }
        Task {
            // Changes with the user's power level.
            guard let canPin = try? await client.canPinMessages(roomId: roomId),
                  roomId == selectedRoomId, canPin != pins.canPin else { return }
            pins.canPin = canPin
        }
        // Most rooms have none.
        guard !room.pinnedEventIds.isEmpty, !pins.isFollowing else { return }
        pins.isFollowing = true
        Task {
            do {
                try await client.startPinnedTimeline(
                    roomId: roomId, listener: PinnedMessagesHandler(appState: self, roomId: roomId)
                )
            } catch {
                // Tried again at the next sync.
                if roomId == selectedRoomId { pins.isFollowing = false }
            }
        }
    }

    func handlePinnedUpdate(roomId: String, messages: [MessageInfo]) {
        guard roomId == selectedRoomId else { return }
        pins.loaded = messages
    }
}

private final class PinnedMessagesHandler: ParlotteTimelineListener, @unchecked Sendable {
    private weak var appState: AppState?
    private let roomId: String

    init(appState: AppState, roomId: String) {
        self.appState = appState
        self.roomId = roomId
    }

    func onTimelineUpdate(messages: [MessageInfo]) {
        Task { @MainActor [weak appState, roomId] in
            appState?.handlePinnedUpdate(roomId: roomId, messages: messages)
        }
    }
}
