import ParlotteSDK

extension AppState {
    /// Members to offer for the "@name" being typed; empty when there is none.
    public var mentionSuggestions: [RoomMemberInfo] {
        guard composer.query != nil else { return [] }
        return composer.suggestions(excluding: ignoredUsers.union([loggedInUserId ?? ""]))
    }

    public var highlightedMention: RoomMemberInfo? {
        composer.highlighted(in: mentionSuggestions)
    }

    /// Load the room's members for the suggestions. The composer calls this
    /// each time a name starts being typed, so people who joined since the
    /// last one are there.
    public func loadMentionCandidates() async {
        guard let client, let roomId = selectedRoomId,
              let members = try? await client.roomMembers(roomId: roomId) else { return }
        let list = await Task.detached { MemberList(members) }.value
        guard selectedRoomId == roomId else { return }
        composer.members = list
    }

    /// Whether a name is being typed; changes when to load the candidates.
    public var isTypingMention: Bool { composer.query != nil }

    public func moveMentionHighlight(by offset: Int) {
        composer.moveHighlight(by: offset, in: mentionSuggestions)
    }

    public func pickMention(_ member: RoomMemberInfo) { composer.pick(member) }
    public func dismissMentionSuggestions() { composer.dismissSuggestions() }

    /// Send what's in the composer and empty it. Empties it right away, so
    /// that what's typed next isn't sent with it.
    @discardableResult
    public func sendComposer(replyingTo eventId: String? = nil) -> Task<Void, Never>? {
        guard selectedRoomId != nil else { return nil }
        let body = composer.text
        let mentions = composer.mentions { memberProfiles[$0] != nil }
        var emptied = Composer()
        emptied.members = composer.members
        composer = emptied
        return Task {
            if let eventId {
                await sendReply(eventId: eventId, body: body, mentions: mentions)
            } else {
                await sendMessage(body: body, mentions: mentions)
            }
        }
    }
}
