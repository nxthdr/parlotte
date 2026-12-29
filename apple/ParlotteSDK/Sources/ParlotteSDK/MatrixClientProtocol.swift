import Foundation
@_exported import ParlotteFFI

/// Protocol abstracting MatrixClient for testability.
/// AppState depends on this protocol, allowing mock injection in tests.
public protocol MatrixClientProtocol: Sendable {
    func login(username: String, password: String) async throws -> SessionInfo
    func session() async -> MatrixSessionData?
    func restoreSession(_ sessionData: MatrixSessionData) async throws
    func logout() async throws
    func rooms() async throws -> [RoomInfo]
    func syncOnce() async throws
    func createRoom(name: String, isPublic: Bool) async throws -> String
    func createDm(userId: String) async throws -> String
    func searchUsers(term: String, limit: UInt64) async throws -> [UserSearchResult]
    func publicRooms(search: String, since: String?, limit: UInt32) async throws -> PublicRoomsPage
    /// Search the messages this Mac knows, newest first; in all rooms if
    /// `roomId` is nil.
    func searchMessages(query: String, roomId: String?, limit: UInt32) async throws -> [SearchResult]
    /// How much of a room's history `searchMessages` covers.
    func searchCoverage(roomId: String) async throws -> SearchCoverage
    /// Extend `searchMessages` to the next page of a room's history.
    func searchOlderMessages(roomId: String) async throws -> SearchCoverage

    /// Join a room by its ID or alias. Returns its ID.
    func joinRoom(room: String) async throws -> String
    func leaveRoom(roomId: String) async throws
    func roomMembers(roomId: String) async throws -> [RoomMemberInfo]
    func inviteUser(roomId: String, userId: String) async throws
    @discardableResult
    func sendMessage(roomId: String, body: String) async throws -> String
    @discardableResult
    func sendReply(roomId: String, eventId: String, body: String) async throws -> String
    func editMessage(roomId: String, eventId: String, newBody: String, images: [PackImage]) async throws
    func redactMessage(roomId: String, eventId: String) async throws
    func reportContent(roomId: String, eventId: String, reason: String?) async throws
    func sendReaction(roomId: String, eventId: String, key: String) async throws -> String
    func redactReaction(roomId: String, reactionEventId: String) async throws
    func sendReadReceipt(roomId: String, eventId: String) async throws
    /// Tell others whether the user is around, with every sync that follows, and
    /// also right away if `now`. Nil shows them as offline.
    func setPresence(_ presence: Presence?, now: Bool) async throws
    func sendTypingNotice(roomId: String, isTyping: Bool) async throws
    @discardableResult
    /// `recording` is Opus in a CAF file, `waveform` its levels from 0 to 1.
    func sendVoiceMessage(roomId: String, thread: String?, inReplyTo: String?, recording: Data, durationMs: UInt64, waveform: [Float]) async throws -> String
    func sendAttachment(roomId: String, thread: String?, filename: String, mimeType: String, data: Data, width: UInt32?, height: UInt32?) async throws -> String
    func downloadMedia(mxcUri: String) async throws -> Data
    /// A small version of an image, or the image itself if there is none.
    func downloadThumbnail(mxcUri: String, pixels: UInt32) async throws -> Data
    /// Ask the homeserver about a link in a room; nil if there is nothing to
    /// show. Refused in encrypted rooms.
    func urlPreview(roomId: String, url: String) async throws -> UrlPreview?
    func messages(roomId: String, limit: UInt64, from: String?) async throws -> MessageBatch
    func loginMethods() async throws -> LoginMethods
    func ssoLoginUrl(redirectUrl: String, idpId: String?) async throws -> String
    func loginSsoCallback(callbackUrl: String) async throws -> SessionInfo
    func oidcLoginUrl(redirectUri: String) async throws -> String
    func oidcFinishLogin(callbackUrl: String) async throws -> SessionInfo
    func oidcSession() async -> OidcSessionData?
    func oidcRestoreSession(_ sessionData: OidcSessionData) async throws
    func setSessionChangeListener(_ listener: ParlotteSessionChangeListener)
    func getProfile() async throws -> UserProfile
    func setDisplayName(name: String) async throws
    func setAvatar(mimeType: String, data: Data) async throws -> String
    func removeAvatar() async throws
    func setRoomName(roomId: String, name: String) async throws
    func setRoomTopic(roomId: String, topic: String) async throws
    func setRoomNotificationMode(roomId: String, mode: RoomNotificationMode) async throws
    func setUserPowerLevel(roomId: String, userId: String, level: Int64) async throws
    func kickUser(roomId: String, userId: String, reason: String?) async throws
    func banUser(roomId: String, userId: String, reason: String?) async throws
    func unbanUser(roomId: String, userId: String, reason: String?) async throws
    func ignoreUser(userId: String) async throws
    func unignoreUser(userId: String) async throws
    func ignoredUsers() async throws -> [String]
    func startSync(listener: ParlotteSyncListener) throws
    func stopSync()
    var isSyncing: Bool { get }
    func startTimeline(roomId: String, listener: ParlotteTimelineListener) throws
    func stopTimeline()
    func isTimelineActive(roomId: String) -> Bool
    @discardableResult
    func paginateTimelineBack(roomId: String, numEvents: UInt16) async throws -> Bool
    /// If the event is in a thread, nothing changes, and the ID of the thread's
    /// first message is returned.
    func startTimelineAt(roomId: String, eventId: String, listener: ParlotteTimelineListener) async throws -> String?
    /// Follow the thread that starts with a message, next to the open room.
    func startThread(roomId: String, rootEventId: String, listener: ParlotteTimelineListener) async throws
    func stopThread() async
    /// Returns whether the thread's first message is loaded.
    func paginateThreadBack(roomId: String, rootEventId: String, numEvents: UInt16) async throws -> Bool
    /// The newest message known in a room, threads included.
    func latestMessageId(roomId: String) async throws -> String?
    func paginateTimelineForward(roomId: String, numEvents: UInt16) async throws -> Bool
    func startPinnedTimeline(roomId: String, listener: ParlotteTimelineListener) async throws
    func setMessagePinned(roomId: String, eventId: String, pinned: Bool) async throws
    func canPinMessages(roomId: String) async throws -> Bool
    func eventAtTime(roomId: String, timestampMs: UInt64) async throws -> EventAtTime?
    func timelineSendMessage(roomId: String, thread: String?, body: String, isEmote: Bool, mentions: [String], images: [PackImage]) async throws
    func timelineSendReply(roomId: String, thread: String?, inReplyTo: String, body: String, isEmote: Bool, mentions: [String], images: [PackImage]) async throws
    func timelineSendSticker(roomId: String, thread: String?, inReplyTo: String?, image: PackImage) async throws
    /// The custom emoji and stickers that can be sent in a room.
    func imagePacks(roomId: String) async throws -> [ImagePack]
    func timelineToggleReaction(roomId: String, thread: String?, targetEventId: String, key: String) async throws
    func recoveryState() async -> RecoveryState
    func enableRecovery(passphrase: String?) async throws -> String
    func disableRecovery() async throws
    func recover(recoveryKey: String) async throws
    func resetRecoveryKey() async throws -> String
    func downloadRoomKeys(roomId: String) async throws
    func beginResetIdentity() async throws -> String?
    func finishResetIdentity() async throws -> String
    func cancelResetIdentity() async
    func isLastDevice() async throws -> Bool?
    func devices() async throws -> [DeviceInfo]
    func renameDevice(deviceId: String, name: String) async throws
    func signOutDevices(deviceIds: [String], auth: SignOutAuth?) async throws -> SignOutOutcome
    func setVerificationListener(_ listener: ParlotteVerificationListener)
    func requestSelfVerification() async throws -> VerificationRequestInfo
    func acceptVerification() async throws
    func startSasVerification() async throws
    func confirmSasVerification() async throws
    func sasMismatch() async throws
    func cancelVerification() async throws
    func verificationState() async -> VerificationState?
    func clearVerification() async
}

extension MatrixClient: MatrixClientProtocol {}
