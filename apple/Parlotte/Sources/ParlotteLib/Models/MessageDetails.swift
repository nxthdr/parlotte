import ParlotteSDK

/// Who reacted to a message, and who has read it.
public struct MessageDetails {
    public struct Reaction: Identifiable {
        public let key: String
        public let senders: [String]
        public var id: String { key }
    }

    public struct Reader: Identifiable {
        public let userId: String
        /// Nil when they've read further since, so that when they read this
        /// message isn't known any more.
        public let timestampMs: UInt64?
        public var id: String { userId }
    }

    public let message: MessageInfo
    public let reactions: [Reaction]
    /// Nil for a reply in a thread, and in an older part of the room, which doesn't follow new messages:
    /// receipts say up to where someone has read, so theirs may be on one of
    /// those.
    public let readers: [Reader]?

    /// `messages` is the timeline from the message on.
    init?(_ messages: ArraySlice<MessageInfo>, isComplete: Bool, ownUserId: String?, hidden: Set<String>) {
        guard let message = messages.first else { return nil }
        self.message = message
        reactions = Self.group(message.reactions, hidden: hidden)

        guard isComplete else {
            readers = nil
            return
        }
        var seen = hidden.union([message.sender, ownUserId ?? ""])
        var found = message.readBy.filter { seen.insert($0.userId).inserted }
            .map { Reader(userId: $0.userId, timestampMs: $0.timestampMs) }
        for later in messages.dropFirst() {
            // Whoever wrote after it has read it too.
            for userId in later.readBy.map(\.userId) + [later.sender] where seen.insert(userId).inserted {
                found.append(Reader(userId: userId, timestampMs: nil))
            }
        }
        readers = found
    }

    /// Reactions by emoji, the most used first.
    public static func group(_ reactions: [ReactionInfo], hidden: Set<String> = []) -> [Reaction] {
        Dictionary(grouping: reactions.filter { !hidden.contains($0.sender) }, by: \.key)
            .map { Reaction(key: $0, senders: $1.map(\.sender)) }
            .sorted { ($1.senders.count, $0.key) < ($0.senders.count, $1.key) }
    }
}

extension AppState {
    /// The details of the message they're open for, kept up to date.
    public var messageDetails: MessageDetails? {
        guard let detailsEventId else { return nil }
        func details(in messages: [MessageInfo], isComplete: Bool) -> MessageDetails? {
            guard let index = messages.firstIndex(where: { $0.eventId == detailsEventId }) else { return nil }
            return MessageDetails(
                messages[index...], isComplete: isComplete, ownUserId: loggedInUserId, hidden: ignoredUsers
            )
        }
        // Who has read a reply in a thread isn't known: apps differ in how
        // they tell.
        return details(in: messages, isComplete: !isShowingHistory)
            ?? details(in: thread?.loaded ?? [], isComplete: false)
    }
}
