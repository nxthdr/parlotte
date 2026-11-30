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
            "messages": s.messages.map { message($0, hidden: hidden.contains($0.sender)) },
            "hasMoreMessages": s.hasMoreMessages,
            "isLoadingMoreMessages": s.isLoadingMoreMessages,
            "typingUsers": s.typingUsers,
            "currentRoomTypingUsers": s.currentRoomTypingUsers,
            "ignoredUsers": hidden.sorted(),
            "recovery": [
                "state": String(describing: s.recoveryState),
                "isUpdating": s.isUpdatingRecovery,
                "pendingKey": opt(s.pendingRecoveryKey),
                "error": opt(s.recoveryErrorMessage),
                "isPromptingEntry": s.isPromptingRecoveryEntry,
                "isConfirmingLastDeviceLogout": s.isConfirmingLastDeviceLogout,
                "resetApprovalUrl": opt(s.resetIdentityApprovalUrl),
            ] as [String: Any],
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
        ]
    }

    static func message(_ m: MessageInfo, hidden: Bool = false) -> [String: Any] {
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
            "mediaMimeType": opt(m.mediaMimeType),
            "mediaSize": opt(m.mediaSize),
        ]
    }

    static func member(_ m: RoomMemberInfo) -> [String: Any] {
        [
            "userId": m.userId,
            "displayName": opt(m.displayName),
            "powerLevel": m.powerLevel,
            "role": m.role,
        ]
    }

    static func user(_ u: UserSearchResult) -> [String: Any] {
        ["userId": u.userId, "displayName": opt(u.displayName)]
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
