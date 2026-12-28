import ParlotteSDK

extension AppState {
    /// What to offer for the "@name", ":emoji" or "/command" being typed;
    /// empty when there is none.
    public var composerSuggestions: [Composer.Suggestion] {
        guard composer.query != nil else { return [] }
        return composer.suggestions(excluding: ignoredUsers.union([loggedInUserId ?? ""]))
    }

    public var highlightedSuggestion: Composer.Suggestion? {
        composer.highlighted(in: composerSuggestions)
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
    public var isTypingMention: Bool { composer.query?.kind == .member }

    public func moveSuggestionHighlight(by offset: Int) {
        composer.moveHighlight(by: offset, in: composerSuggestions)
    }

    public func pickSuggestion(_ suggestion: Composer.Suggestion) { composer.pick(suggestion) }
    public func dismissSuggestions() { composer.dismissSuggestions() }

    /// Call after each change of the text.
    public func finishShortcode() { composer.finishShortcode() }

    /// What Return does first: pick the highlighted suggestion. False when
    /// there's nothing to pick, so the text is to be sent.
    public func completeSuggestion() -> Bool {
        guard !composer.hasWholeCommand, let suggestion = highlightedSuggestion else { return false }
        composer.pick(suggestion)
        return true
    }

    /// Send what's in the composer, or run the command in it, and empty it.
    /// Empties it right away, so that what's typed next isn't sent with it.
    /// Nil when there's nothing to send, or `composer.problem` says why not.
    @discardableResult
    public func sendComposer(replyingTo eventId: String? = nil) -> Task<Void, Never>? {
        guard let roomId = selectedRoomId, composer.text.contains(where: { !$0.isWhitespace }) else { return nil }
        composer.finishShortcode()
        let parsed = SlashCommand.parse(composer.text)
        if case .problem(let problem) = parsed {
            composer.dismissSuggestions()
            composer.problem = problem
            return nil
        }
        let sent = composer
        composer = Composer()
        composer.members = sent.members
        return Task {
            let mentions = sent.mentions { memberProfiles[$0] != nil }
            func send(_ body: String, isEmote: Bool = false) async {
                if let eventId {
                    await sendReply(eventId: eventId, body: body, isEmote: isEmote, mentions: mentions)
                } else {
                    await sendMessage(body: body, isEmote: isEmote, mentions: mentions)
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
                // Give the text back, unless something else was written since.
                guard composer.text.isEmpty else { return showProblem("/\(command.rawValue): \(error)") }
                composer = sent
                composer.dismissSuggestions()
                composer.problem = error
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
