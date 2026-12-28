import Foundation
import ParlotteSDK

/// Where a message is being written.
public enum ComposerPlace: Equatable, Sendable { case room, thread }

/// The thread shown next to the open room.
public struct OpenThread {
    /// Tells apart two openings of the same thread.
    public let id = UUID()
    /// The thread's first message, which can also be read in the room.
    public let rootEventId: String
    /// Oldest first, starting with that one once everything is loaded.
    var loaded: [MessageInfo] = []
    public internal(set) var hasMoreMessages = true
    var isLoadingMore = false
    public internal(set) var scrollTarget: JumpTarget?
}

extension AppState {
    /// The open thread's messages, without those of ignored people.
    public var threadMessages: [MessageInfo] {
        (thread?.loaded ?? []).filter { !ignoredUsers.contains($0.sender) }
    }

    /// Show the thread that starts with a message, which can be its first
    /// reply yet to be written. `eventId`: one of its messages to bring into
    /// view.
    public func openThread(rootEventId: String, showing eventId: String? = nil) async {
        guard let client, let roomId = selectedRoomId, !rootEventId.isEmpty else { return }
        if thread?.rootEventId != rootEventId {
            let opened = OpenThread(rootEventId: rootEventId)
            thread = opened
            if eventId == nil { composerToFocus = .thread }
            await closingThread?.value
            guard thread?.id == opened.id else { return }
            do {
                try await client.startThread(
                    roomId: roomId, rootEventId: rootEventId,
                    listener: ThreadUpdateHandler(appState: self, id: opened.id)
                )
            } catch {
                // Otherwise it was closed, or another one opened.
                if thread?.id == opened.id {
                    thread = nil
                    showProblem("Couldn't open the thread.")
                }
                return
            }
        }
        guard let eventId, let id = thread?.id else { return }
        // The first snapshot comes by itself, and may be all there is.
        while thread?.id == id, !hasInThread(eventId), await loadMoreThreadMessages() {}
        // What the last page brought is delivered separately.
        for _ in 0..<20 where thread?.id == id && !hasInThread(eventId) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if thread?.id == id, hasInThread(eventId) { scrollThread(to: eventId) }
    }

    public func closeThread() {
        guard thread != nil else { return }
        thread = nil
        if composerToFocus == .thread { composerToFocus = nil }
        let client = client
        closingThread = Task { await client?.stopThread() }
    }

    /// Returns whether a page was loaded.
    @discardableResult
    public func loadMoreThreadMessages() async -> Bool {
        guard let client, let roomId = selectedRoomId, let open = thread, open.hasMoreMessages else { return false }
        guard !open.isLoadingMore else {
            // Wait for the page being loaded rather than give up.
            try? await Task.sleep(for: .milliseconds(50))
            return thread?.id == open.id
        }
        thread?.isLoadingMore = true
        let reachedStart = try? await client.paginateThreadBack(
            roomId: roomId, rootEventId: open.rootEventId, numEvents: 50
        )
        guard thread?.id == open.id else { return false }
        thread?.isLoadingMore = false
        if let reachedStart { thread?.hasMoreMessages = !reachedStart }
        return reachedStart != nil
    }

    func handleThreadUpdate(id: UUID, messages: [MessageInfo]) {
        guard thread?.id == id else { return }
        // The SDK may drop all but the newest ones; see `handleTimelineUpdate`.
        if let oldest = thread?.loaded.first(where: { !$0.eventId.isEmpty }),
           !messages.contains(where: { $0.eventId == oldest.eventId }) {
            thread?.hasMoreMessages = true
        }
        let newest = thread?.loaded.last { !$0.eventId.isEmpty }?.eventId
        thread?.loaded = messages
        if let newest, let latest = messages.last(where: { !$0.eventId.isEmpty })?.eventId, latest != newest {
            acknowledgeThreadReply(latest)
        }
        if detailsEventId != nil, messageDetails == nil { detailsEventId = nil }
    }

    /// Whether a message is in the open thread and not (also) in the room.
    func isOnlyInThread(_ eventId: String) -> Bool {
        hasInThread(eventId) && !messages.contains { $0.eventId == eventId }
    }

    func hasInThread(_ eventId: String) -> Bool {
        thread?.loaded.contains { $0.eventId == eventId } == true
    }

    func scrollThread(to eventId: String) {
        let target = JumpTarget(eventId: eventId)
        thread?.scrollTarget = target
        highlightedEventId = eventId
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard thread?.scrollTarget == target else { return }
            thread?.scrollTarget = nil
            if highlightedEventId == eventId { highlightedEventId = nil }
        }
    }

    /// A reply that just appeared. Not left to `acknowledgeThreadReplies`,
    /// which waits for the room list: the user may be in another room by then.
    private func acknowledgeThreadReply(_ eventId: String) {
        guard isAppActiveProvider(), !isShowingHistory, let client, let roomId = selectedRoomId,
              eventId != lastThreadReceiptEventId else { return }
        lastThreadReceiptEventId = eventId
        Task {
            do {
                try await client.sendReadReceipt(roomId: roomId, eventId: eventId)
            } catch {
                if lastThreadReceiptEventId == eventId { lastThreadReceiptEventId = nil }
            }
        }
    }

    /// Replies in threads count as unread, but the room's timeline doesn't
    /// have them: mark them as read too, or the room would stay unread.
    public func acknowledgeThreadReplies() async {
        guard isAppActiveProvider(), !isShowingHistory, let client, let roomId = selectedRoomId,
              let latest = try? await client.latestMessageId(roomId: roomId),
              selectedRoomId == roomId, latest != lastReceiptEventId, latest != lastThreadReceiptEventId else { return }
        lastThreadReceiptEventId = latest
        do {
            try await client.sendReadReceipt(roomId: roomId, eventId: latest)
        } catch {
            // Tried again at the next sync.
            if lastThreadReceiptEventId == latest { lastThreadReceiptEventId = nil }
        }
    }
}

private final class ThreadUpdateHandler: ParlotteTimelineListener, @unchecked Sendable {
    private weak var appState: AppState?
    private let id: UUID

    init(appState: AppState, id: UUID) {
        self.appState = appState
        self.id = id
    }

    func onTimelineUpdate(messages: [MessageInfo]) {
        // Not on the main thread; see `TimelineUpdateHandler`.
        for message in messages { _ = MessageRenderCache.attributedString(for: message.formattedBody) }
        Task { @MainActor [weak appState, id] in
            appState?.handleThreadUpdate(id: id, messages: messages)
        }
    }
}
