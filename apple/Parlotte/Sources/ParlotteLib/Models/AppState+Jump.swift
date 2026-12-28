import Foundation
import ParlotteSDK

/// A place in the room to scroll to.
public struct JumpTarget: Equatable, Sendable {
    public let eventId: String
    /// Tells apart two jumps to the same message.
    let request = UUID()
}

/// A timeline that was asked for and hasn't delivered its messages yet.
struct PendingTimeline {
    enum Place {
        case latest
        case event(String)
        /// The first message from then on; the event found there may be one
        /// that isn't displayed.
        case time(UInt64)
    }

    let id: Int
    let place: Place
}

extension AppState {
    /// Whether another part of the room is being loaded to jump to.
    public var isJumping: Bool {
        switch pendingTimeline?.place {
        case nil, .latest: false
        case .event, .time: true
        }
    }

    /// Bring a message of the open room into view, however old it is. Returns
    /// whether it was found. `place`: where a message in both is to be shown.
    @discardableResult
    public func jumpToMessage(eventId: String, from place: ComposerPlace = .room) async -> Bool {
        guard selectedRoomId != nil, !eventId.isEmpty else { return false }
        if place == .thread, hasInThread(eventId) {
            scrollThread(to: eventId)
            return true
        }
        // While another jump is loading, only a new one overtakes it.
        if pendingTimeline == nil, visibleMessages.contains(where: { $0.eventId == eventId }) {
            scroll(to: eventId)
            return true
        }
        if hasInThread(eventId) {
            scrollThread(to: eventId)
            return true
        }
        return await openTimeline(at: eventId, place: .event(eventId))
    }

    /// Bring the first message of a day into view; if there is none, the next
    /// one, or else the last one before it.
    @discardableResult
    public func jumpToDate(_ date: Date, calendar: Calendar = .current) async -> Bool {
        guard let client, let roomId = selectedRoomId else { return false }
        let start = UInt64(max(0, calendar.startOfDay(for: date).timeIntervalSince1970 * 1000))

        // What is loaded has no gaps, so its first message from that day on is
        // the one, unless earlier ones may be missing.
        let loaded = visibleMessages
        if let index = loaded.firstIndex(where: { $0.timestampMs >= start }), index > 0 || !hasMoreMessages {
            return await jumpToMessage(eventId: loaded[index].eventId)
        }
        if let last = loaded.last, last.timestampMs < start, !isShowingHistory {
            return await jumpToMessage(eventId: last.eventId)
        }

        let timelineId = self.timelineId
        do {
            guard let found = try await client.eventAtTime(roomId: roomId, timestampMs: start) else {
                showProblem("There are no messages around that date.")
                return false
            }
            guard roomId == selectedRoomId, timelineId == self.timelineId else { return false }
            return await openTimeline(at: found.eventId, place: .time(found.timestampMs))
        } catch {
            if roomId == selectedRoomId { showProblem(error.displayMessage) }
            return false
        }
    }

    /// Go back from an older part of the room to its latest messages.
    public func returnToLatest() {
        guard let roomId = selectedRoomId, isShowingHistory || pendingTimeline != nil else { return }
        if case .latest = pendingTimeline?.place { return }
        pendingTimeline = PendingTimeline(id: startTimeline(roomId: roomId), place: .latest)
    }

    /// While showing an older part of the room, load the messages after it.
    /// Returns whether a page was loaded.
    @discardableResult
    public func loadNewerMessages() async -> Bool {
        guard let client, let roomId = selectedRoomId,
              isShowingHistory, hasNewerMessages, !isLoadingNewerMessages else { return false }
        isLoadingNewerMessages = true
        defer { isLoadingNewerMessages = false }
        let timelineId = self.timelineId
        guard let reachedEnd = try? await client.paginateTimelineForward(roomId: roomId, numEvents: 50) else {
            return false
        }
        if roomId == selectedRoomId, timelineId == self.timelineId { hasNewerMessages = !reachedEnd }
        return true
    }

    private func openTimeline(at eventId: String, place: PendingTimeline.Place) async -> Bool {
        guard let client, let roomId = selectedRoomId else { return false }
        let handler = makeTimelineHandler(roomId: roomId)
        pendingTimeline = PendingTimeline(id: handler.timelineId, place: place)
        do {
            guard let thread = try await client.startTimelineAt(
                roomId: roomId, eventId: eventId, listener: handler
            ) else { return true }
            // It's in a thread, so the room stays where it is.
            guard pendingTimeline?.id == handler.timelineId else { return false }
            pendingTimeline = nil
            await openThread(rootEventId: thread, showing: eventId)
            return hasInThread(eventId)
        } catch {
            // Otherwise the user has gone elsewhere since.
            if pendingTimeline?.id == handler.timelineId {
                pendingTimeline = nil
                showProblem("Couldn't load that part of the conversation.")
            }
            return false
        }
    }

    /// Switch the list to a timeline whose first snapshot arrived.
    func show(_ timeline: PendingTimeline, messages newMessages: [MessageInfo]) {
        pendingTimeline = nil
        timelineId = timeline.id
        messages = newMessages
        hasMoreMessages = true
        scrollTarget = nil
        switch timeline.place {
        case .latest:
            isShowingHistory = false
            hasNewerMessages = false
            acknowledgeLatestMessage()
        case .event(let eventId):
            isShowingHistory = true
            hasNewerMessages = true
            if visibleMessages.contains(where: { $0.eventId == eventId }) { scroll(to: eventId) }
        case .time(let time):
            isShowingHistory = true
            hasNewerMessages = true
            let visible = visibleMessages
            if let message = visible.first(where: { $0.timestampMs >= time }) ?? visible.last {
                scroll(to: message.eventId)
            }
        }
    }

    private func scroll(to eventId: String) {
        let target = JumpTarget(eventId: eventId)
        if isThreadCoveringRoom { closeThread() }
        scrollTarget = target
        highlightedEventId = eventId
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard scrollTarget == target else { return }
            highlightedEventId = nil
            // Or the list would go there again if the message were to leave
            // it and come back.
            scrollTarget = nil
        }
    }
}
