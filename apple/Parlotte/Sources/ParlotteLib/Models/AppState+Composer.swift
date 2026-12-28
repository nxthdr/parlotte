import ParlotteSDK

extension AppState {
    /// What's being written in the open room, or in the thread next to it.
    public subscript(composer place: ComposerPlace) -> Composer {
        get { place == .room ? composer : threadComposer }
        set { if place == .room { composer = newValue } else { threadComposer = newValue } }
    }

    /// What to offer for the "@name", ":emoji" or "/command" being typed;
    /// empty when there is none.
    public func composerSuggestions(in place: ComposerPlace = .room) -> [Composer.Suggestion] {
        let composer = self[composer: place]
        guard composer.query != nil else { return [] }
        return composer.suggestions(excluding: ignoredUsers.union([loggedInUserId ?? ""]))
    }

    public func highlightedSuggestion(in place: ComposerPlace = .room) -> Composer.Suggestion? {
        self[composer: place].highlighted(in: composerSuggestions(in: place))
    }

    /// Load the room's members for the suggestions. The composer calls this
    /// each time a name starts being typed, so people who joined since the
    /// last one are there.
    public func loadMentionCandidates(in place: ComposerPlace = .room) async {
        guard let client, let roomId = selectedRoomId,
              let members = try? await client.roomMembers(roomId: roomId) else { return }
        let list = await Task.detached { MemberList(members) }.value
        guard selectedRoomId == roomId else { return }
        self[composer: place].members = list
    }

    /// Whether a name is being typed; changes when to load the candidates.
    public func isTypingMention(in place: ComposerPlace = .room) -> Bool { self[composer: place].query?.kind == .member }

    public func moveSuggestionHighlight(by offset: Int, in place: ComposerPlace = .room) {
        self[composer: place].moveHighlight(by: offset, in: composerSuggestions(in: place))
    }

    public func pickSuggestion(_ suggestion: Composer.Suggestion, in place: ComposerPlace = .room) {
        self[composer: place].pick(suggestion)
    }

    /// Put an emoji after the text.
    public func insert(_ emoji: String, in place: ComposerPlace = .room) { self[composer: place].insert(emoji) }

    public func insert(_ image: PackImage, in place: ComposerPlace = .room) { self[composer: place].insert(image) }

    public func dismissSuggestions(in place: ComposerPlace = .room) { self[composer: place].dismissSuggestions() }

    /// Call after each change of the text.
    public func finishShortcode(in place: ComposerPlace = .room) { self[composer: place].finishShortcode() }

    /// What Return does first: pick the highlighted suggestion. False when
    /// there's nothing to pick, so the text is to be sent.
    public func completeSuggestion(in place: ComposerPlace = .room) -> Bool {
        guard !self[composer: place].hasWholeCommand, let suggestion = highlightedSuggestion(in: place) else { return false }
        self[composer: place].pick(suggestion)
        return true
    }

    /// Send what's in the composer, or run the command in it, and empty it.
    /// Empties it right away, so that what's typed next isn't sent with it.
    /// Nil when there's nothing to send, or the composer's `problem` says why not.
    @discardableResult
    public func sendComposer(in place: ComposerPlace = .room, replyingTo eventId: String? = nil) -> Task<Void, Never>? {
        let threadId = thread?.id
        let root = place == .thread ? thread?.rootEventId : nil
        guard let roomId = selectedRoomId, place == .room || root != nil,
              self[composer: place].text.contains(where: { !$0.isWhitespace }) else { return nil }
        self[composer: place].finishShortcode()
        let parsed = SlashCommand.parse(self[composer: place].text)
        if case .problem(let problem) = parsed {
            self[composer: place].dismissSuggestions()
            self[composer: place].problem = problem
            return nil
        }
        let sent = self[composer: place]
        self[composer: place] = emptyComposer()
        self[composer: place].members = sent.members
        return Task {
            let mentions = sent.mentions { memberProfiles[$0] != nil }
            let images = sent.images
            func send(_ body: String, isEmote: Bool = false) async {
                if let eventId {
                    await sendReply(eventId: eventId, body: body, isEmote: isEmote, mentions: mentions, images: images, inThread: root)
                } else {
                    await sendMessage(body: body, isEmote: isEmote, mentions: mentions, images: images, inThread: root)
                }
            }
            switch parsed {
            case .message(let body): await send(body)
            case .command(.me, let argument): await send(argument, isEmote: true)
            case .command(.shrug, let argument): await send("\(argument) ¯\\_(ツ)_/¯")
            case .command(let command, let argument):
                errorMessage = nil
                await run(command, argument, in: roomId)
                guard let error = errorMessage, selectedRoomId == roomId else { return }
                // Give the text back, unless something else was written since,
                // or the thread it was in is closed.
                guard self[composer: place].text.isEmpty, place == .room || thread?.id == threadId else {
                    return showProblem("/\(command.rawValue): \(error)")
                }
                self[composer: place] = sent
                self[composer: place].dismissSuggestions()
                self[composer: place].problem = error
            case .problem: break
            }
        }
    }

    private func run(_ command: SlashCommand, _ argument: String, in roomId: String) async {
        switch command {
        case .join:
            guard let joined = await joinRoom(argument) else { return }
            await refreshRooms()
            // Unless they went elsewhere in the meantime.
            if selectedRoomId == roomId { selectedRoomId = joined }
        case .invite: await inviteUser(userId: argument)
        case .leave: isConfirmingLeave = true
        case .topic: await updateRoomTopic(roomId: roomId, topic: argument)
        case .nick: await updateDisplayName(argument)
        case .me, .shrug: break
        }
    }
}
