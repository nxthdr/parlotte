#if DEBUG
import Foundation
import ParlotteSDK

/// JSON views of AppState and FFI records for the debug IPC.
///
/// Built as plain `[String: Any]` (not Encodable DTOs) so the same object
/// serves `GET /state`, command results, and `/wait` predicate evaluation
/// without an encode/decode round-trip. `nil` is encoded as `NSNull` so keys
/// are always present — a predicate on a missing key is a typo, not "null".
enum DebugJSON {
    static func opt(_ v: Any?) -> Any { v ?? NSNull() }

    @MainActor
    static func snapshot(_ s: AppState) -> [String: Any] {
        let hidden = s.ignoredUsers
        return [
            "profile": s.profile,
            "connectionState": String(describing: s.connectionState),
            "isLoggedIn": s.isLoggedIn,
            "isLoading": s.isLoading,
            "isCheckingSession": s.isCheckingSession,
            "isSyncActive": s.isSyncActive,
            "hasCompletedInitialSync": s.hasCompletedInitialSync,
            "loggedInUserId": opt(s.loggedInUserId),
            "homeserverURL": s.homeserverURL,
            "displayName": opt(s.displayName),
            "avatarUrl": opt(s.avatarUrl),
            "errorMessage": opt(s.errorMessage),
            "appearance": s.appearance.rawValue,
            "notificationsEnabled": s.notificationsEnabled,
            "selectedRoomId": opt(s.selectedRoomId),
            "selectedRoomName": opt(s.rooms.first { $0.id == s.selectedRoomId }?.displayName),
            "rooms": s.rooms.map(room),
            "quickSwitcher": [
                "isOpen": s.quickSwitcher != nil,
                "query": opt(s.quickSwitcher?.query),
                "results": s.quickSwitcherResults.map(\.displayName),
                "highlighted": opt(s.quickSwitcher?.highlighted(in: s.quickSwitcherResults)?.displayName),
            ] as [String: Any],
            "composer": composer(s),
            "messages": s.messages.map { message($0, s, hidden: hidden.contains($0.sender)) },
            "hasMoreMessages": s.hasMoreMessages,
            "isLoadingMoreMessages": s.isLoadingMoreMessages,
            // After jump_to: an older part of the room is shown.
            "isShowingHistory": s.isShowingHistory,
            "hasNewerMessages": s.hasNewerMessages,
            "highlightedEventId": opt(s.highlightedEventId),
            "details": details(s.messageDetails),
            "search": search(s.search),
            "imagePacks": s.imagePacks.map { pack in
                ["name": pack.name, "images": pack.images.map(\.shortcode)] as [String: Any]
            },
            "recording": recording(s.voiceDraft),
            "playback": playback(s.audioPlayer),
            "thread": s.thread.map { thread in
                [
                    "rootEventId": thread.rootEventId,
                    "messages": thread.loaded.map { message($0, s, hidden: s.ignoredUsers.contains($0.sender)) },
                    "hasMoreMessages": thread.hasMoreMessages,
                    "scrollTarget": opt(thread.scrollTarget?.eventId),
                ] as [String: Any]
            } ?? NSNull(),
            "linkPreviewsEnabled": s.linkPreviewsEnabled,
            "linkPreviews": s.visibleMessages.compactMap { message -> [String: Any]? in
                guard let url = s.linkToPreview(in: message), let page = s.linkPreview(for: url).page else { return nil }
                return ["eventId": message.eventId, "url": url.absoluteString, "title": page.title, "image": opt(page.image)]
            },
            "pins": [
                "messages": s.pinnedMessages.map { message($0, s) },
                "shown": opt(s.shownPin?.eventId),
                "canPin": s.pins.canPin,
            ] as [String: Any],
            "typingUsers": s.typingUsers,
            "currentRoomTypingUsers": s.currentRoomTypingUsers,
            // By presence, since a path can't have a user ID (it has dots).
            "memberPresences": [
                "online": s.memberPresences.filter { $0.value == .online }.keys.sorted(),
                "away": s.memberPresences.filter { $0.value == .away }.keys.sorted(),
            ],
            "sharesPresence": s.sharesPresence,
            "ownPresence": opt(s.ownPresence.map { String(describing: $0) }),
            "ignoredUsers": hidden.sorted(),
            "recovery": [
                "state": String(describing: s.recoveryState),
                "isUpdating": s.isUpdatingRecovery,
                "pendingKey": opt(s.pendingRecoveryKey),
                "error": opt(s.recoveryErrorMessage),
                "isPromptingEntry": s.isPromptingRecoveryEntry,
                "isSuggested": s.isSuggestingRecovery,
                "isConfirmingLastDeviceLogout": s.isConfirmingLastDeviceLogout,
                "resetApprovalUrl": opt(s.resetIdentityApprovalUrl),
            ] as [String: Any],
            "devices": devices(s.devices),
            "verification": verification(s),
            // Also top-level: a failed `request_verification` sets this
            // without ever creating an active verification.
            "verificationError": opt(s.verificationErrorMessage),
        ]
    }

    static func room(_ r: RoomInfo) -> [String: Any] {
        [
            "id": r.id,
            "displayName": r.displayName,
            "unreadCount": r.unreadCount,
            "isEncrypted": r.isEncrypted,
            "isPublic": r.isPublic,
            "isDirect": r.isDirect,
            "isInvited": r.isInvited,
            "topic": opt(r.topic),
            // online or away; null for offline, unknown, or not a direct message.
            "presence": opt(r.presence.map { String(describing: $0) }),
            "lastActivityTs": opt(r.lastActivityTs),
            // all, mentions or muted; null for an invite.
            "notificationMode": opt(r.notificationMode.map(notificationMode)),
        ]
    }

    static func notificationMode(_ m: RoomNotificationMode) -> String {
        switch m {
        case .allMessages: return "all"
        case .mentionsOnly: return "mentions"
        case .muted: return "muted"
        }
    }

    @MainActor static func message(_ m: MessageInfo, _ s: AppState, hidden: Bool = false) -> [String: Any] {
        [
            "eventId": m.eventId,
            "sender": m.sender,
            "body": m.body,
            "formattedBody": opt(m.formattedBody),
            "messageType": m.messageType,
            "timestampMs": m.timestampMs,
            "isEdited": m.isEdited,
            // Local echo: the event hasn't been acknowledged by the server yet.
            "isLocalEcho": m.eventId.isEmpty,
            // Sender is ignored — present in `messages` but not rendered.
            "isHidden": hidden,
            "repliedToEventId": opt(m.repliedToEventId),
            "reactions": m.reactions.map { ["eventId": $0.eventId, "key": $0.key, "sender": $0.sender] },
            // Up to here they've read; not the sender nor the user.
            "readBy": m.readBy.map(\.userId),
            "thread": m.thread.map {
                ["replyCount": $0.replyCount, "latestSender": opt($0.latestSender), "latestBody": opt($0.latestBody)] as [String: Any]
            } ?? NSNull(),
            "images": images(in: m, s),
            "audio": m.audio.map {
                ["durationMs": opt($0.durationMs), "waveform": $0.waveform.map(Double.init)] as [String: Any]
            } ?? NSNull(),
            "mediaMimeType": opt(m.mediaMimeType),
            "mediaSize": opt(m.mediaSize),
        ]
    }

    /// A message's custom emoji, or its sticker.
    @MainActor private static func images(in m: MessageInfo, _ s: AppState) -> [[String: Any]] {
        if m.messageType == "sticker", let source = m.mediaSource {
            return [["name": m.body, "isLoaded": s.remoteImage(source, size: .sticker).image != nil]]
        }
        let emotes = MessageRenderCache.attributedString(for: m.formattedBody)?.emotes ?? []
        return emotes.map { ["name": $0.name, "isLoaded": s.remoteImage($0.url, size: .emoji).image != nil] }
    }

    static func recording(_ draft: VoiceDraft?) -> Any {
        guard let draft else { return NSNull() }
        return [
            "place": draft.place == .thread ? "thread" : "room",
            "durationMs": draft.durationMs,
            "isSending": draft.isSending,
            "problem": opt(draft.problem),
        ] as [String: Any]
    }

    @MainActor static func playback(_ player: AudioPlayer) -> [String: Any] {
        [
            "isPlaying": player.isPlaying,
            "isLoading": player.isLoading,
            "positionMs": Int(player.position * 1000),
            "durationMs": Int(player.duration * 1000),
            "failed": player.failed != nil,
        ]
    }

    static func search(_ search: MessageSearch?) -> Any {
        guard let search else { return NSNull() }
        return [
            "text": search.text,
            "resultsText": search.resultsText,
            "roomId": opt(search.roomId),
            "results": search.results.map {
                ["eventId": $0.eventId, "roomId": $0.roomId, "sender": $0.sender, "body": $0.body] as [String: Any]
            },
            "hasMore": search.hasMore,
            "isComplete": opt(search.coverage?.isComplete),
            "hasUndecrypted": opt(search.coverage?.hasUndecrypted),
            "problem": opt(search.problem),
        ] as [String: Any]
    }

    static func details(_ d: MessageDetails?) -> Any {
        guard let d else { return NSNull() }
        return [
            "eventId": d.message.eventId,
            "reactions": d.reactions.map { ["key": $0.key, "senders": $0.senders] as [String: Any] },
            "readers": opt(d.readers?.map(\.userId)),
        ] as [String: Any]
    }

    static func member(_ m: RoomMemberInfo) -> [String: Any] {
        [
            "userId": m.userId,
            "displayName": opt(m.displayName),
            "powerLevel": m.powerLevel,
            "role": m.role,
            "presence": opt(m.presence.map { String(describing: $0) }),
        ]
    }

    static func user(_ u: UserSearchResult) -> [String: Any] {
        ["userId": u.userId, "displayName": opt(u.displayName)]
    }

    @MainActor
    static func composer(_ s: AppState, in place: ComposerPlace = .room) -> [String: Any] {
        [
            "text": s[composer: place].text,
            "isPickingImage": s[composer: place].isPickingImage,
            "suggestions": s.composerSuggestions(in: place).map(\.id),
            "highlighted": opt(s.highlightedSuggestion(in: place)?.id),
            "problem": opt(s[composer: place].problem ?? s.problem),
            "isConfirmingLeave": s.isConfirmingLeave,
        ]
    }

    static func publicRoom(_ r: PublicRoomInfo) -> [String: Any] {
        [
            "id": r.id,
            "name": opt(r.name),
            "topic": opt(r.topic),
            "alias": opt(r.alias),
            "memberCount": r.memberCount,
        ]
    }

    static func devices(_ d: DevicesState) -> [String: Any] {
        var signOut: Any = NSNull()
        if let request = d.signOut {
            var url: URL?
            let step: String
            switch request.step {
            case .confirm: step = "confirm"
            case .password: step = "password"
            case .browser(let page, _): step = "browser"; url = page
            case .accountPage(let page): step = "accountPage"; url = page
            }
            signOut = [
                "deviceIds": request.devices.map(\.deviceId),
                "step": step,
                "url": opt(url?.absoluteString),
                "error": opt(request.errorMessage),
            ] as [String: Any]
        }
        return [
            "list": (d.list ?? []).map { device in
                [
                    "id": device.deviceId,
                    "name": opt(device.displayName),
                    "lastSeenMs": opt(device.lastSeenTs),
                    "isCurrent": device.isCurrent,
                    "isVerified": device.isVerified,
                ] as [String: Any]
            },
            "isLoading": d.isLoading,
            "isWorking": d.isWorking,
            "error": opt(d.errorMessage),
            "signOut": signOut,
        ]
    }

    @MainActor
    static func verification(_ s: AppState) -> Any {
        guard let req = s.activeVerification else { return NSNull() }
        var state: Any = NSNull()
        var emojis: Any = NSNull()
        if let v = s.verificationStateValue {
            switch v {
            case .pending: state = "pending"
            case .ready: state = "ready"
            case .sasStarted: state = "sasStarted"
            case .sasReadyToCompare(let e):
                state = "sasReadyToCompare"
                emojis = e.map { ["symbol": $0.symbol, "description": $0.description] }
            case .sasConfirmed: state = "sasConfirmed"
            case .done: state = "done"
            case .cancelled(let reason): state = "cancelled:\(reason)"
            }
        }
        return [
            "flowId": req.flowId,
            "otherUserId": req.otherUserId,
            "isSelfVerification": req.isSelfVerification,
            "weStarted": req.weStarted,
            "state": state,
            "emojis": emojis,
            "isProcessing": s.isProcessingVerification,
            "error": opt(s.verificationErrorMessage),
        ] as [String: Any]
    }
}
#endif
