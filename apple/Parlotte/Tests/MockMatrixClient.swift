import Foundation
import ParlotteSDK

extension MessageInfo {
    /// Test convenience matching the pre-timeline field set. Defaults `itemId`
    /// to the event ID and `sendState` to "" (a confirmed remote message), so
    /// existing test constructions keep working without spelling out the
    /// timeline-only fields.
    init(
        eventId: String,
        sender: String,
        body: String,
        formattedBody: String?,
        messageType: String,
        timestampMs: UInt64,
        isEdited: Bool,
        repliedToEventId: String?,
        mediaSource: String?,
        mediaMimeType: String?,
        mediaWidth: UInt32?,
        mediaHeight: UInt32?,
        mediaSize: UInt64?,
        reactions: [ReactionInfo]
    ) {
        self.init(
            itemId: eventId,
            sendState: "",
            eventId: eventId,
            sender: sender,
            body: body,
            formattedBody: formattedBody,
            messageType: messageType,
            timestampMs: timestampMs,
            isEdited: isEdited,
            repliedToEventId: repliedToEventId,
            mediaSource: mediaSource,
            mediaMimeType: mediaMimeType,
            mediaWidth: mediaWidth,
            mediaHeight: mediaHeight,
            mediaSize: mediaSize,
            reactions: reactions
        )
    }
}

/// A mock MatrixClient for unit testing AppState state transitions.
/// Methods record calls and return configurable results.
///
/// Error injection: set per-method error properties (e.g. `editMessageError`)
/// for targeted failures, or set `shouldThrow` as a catch-all for any method.
@MainActor
final class MockMatrixClient: @preconcurrency MatrixClientProtocol {
    // MARK: - Call tracking

    var editMessageCalls: [(roomId: String, eventId: String, newBody: String, images: [PackImage])] = []
    var redactMessageCalls: [(roomId: String, eventId: String)] = []
    var sendReadReceiptCalls: [(roomId: String, eventId: String)] = []
    var sendTypingNoticeCalls: [(roomId: String, isTyping: Bool)] = []
    var sendAttachmentCalls: [(roomId: String, filename: String, mimeType: String, data: Data, width: UInt32?, height: UInt32?)] = []
    var downloadMediaCalls: [String] = []
    var messagesCalls: [(roomId: String, limit: UInt64, from: String?)] = []
    var leaveRoomCalls: [String] = []
    var inviteUserCalls: [(roomId: String, userId: String)] = []
    var logoutCalls = 0
    var getProfileCalls = 0
    var setDisplayNameCalls: [String] = []
    var setAvatarCalls: [(mimeType: String, data: Data)] = []
    var removeAvatarCalls = 0
    var roomMembersCalls: [String] = []
    var setRoomNameCalls: [(roomId: String, name: String)] = []
    var setRoomTopicCalls: [(roomId: String, topic: String)] = []
    var setUserPowerLevelCalls: [(roomId: String, userId: String, level: Int64)] = []
    var kickUserCalls: [(roomId: String, userId: String, reason: String?)] = []
    var banUserCalls: [(roomId: String, userId: String, reason: String?)] = []
    var unbanUserCalls: [(roomId: String, userId: String, reason: String?)] = []
    var ignoreUserCalls: [String] = []
    var unignoreUserCalls: [String] = []

    // MARK: - Configurable behavior

    var messagesResult: MessageBatch = MessageBatch(messages: [], endToken: nil)
    var roomsResult: [RoomInfo] = []

    /// Catch-all error — thrown by any method if its per-method error is nil.
    var shouldThrow: Error?

    /// Per-method errors — take precedence over shouldThrow.
    var editMessageError: Error?
    var redactMessageError: Error?
    var reportContentError: Error?
    var sendReactionResult: String = "$reaction:example.com"
    var sendTypingNoticeError: Error?
    var setPresenceCalls: [Presence?] = []
    /// Those that were only for the syncs that follow.
    var preparedPresences: [Presence?] = []
    var sendAttachmentError: Error?
    var downloadMediaError: Error?
    var downloadMediaResult: Data = Data()
    var messagesError: Error?
    var roomsError: Error?
    var leaveRoomError: Error?
    var inviteUserError: Error?
    var createRoomError: Error?
    var createRoomResult: String = "!new:example.com"
    var publicRoomsError: Error?
    /// What `publicRooms` answers, by `since` token (nil is the first page).
    var publicRoomsPages: [String?: PublicRoomsPage] = [:]
    var publicRoomsCalls: [(search: String, since: String?)] = []
    /// Awaited before `publicRooms` answers a search, to reorder responses.
    var publicRoomsGate: (@Sendable (String) async -> Void)?
    var getProfileError: Error?
    var getProfileResult: UserProfile = UserProfile(displayName: nil, avatarUrl: nil)
    var setDisplayNameError: Error?
    var setAvatarError: Error?
    var setAvatarResult: String = "mxc://example.com/avatar123"
    var removeAvatarError: Error?
    var roomMembersResult: [RoomMemberInfo] = []
    var setRoomNameError: Error?
    var setRoomTopicError: Error?
    var setUserPowerLevelError: Error?
    var banUserError: Error?
    var ignoreUserError: Error?
    var unignoreUserError: Error?
    var ignoredUsersError: Error?
    var ignoredUsersResult: [String] = []

    // Recovery
    var recoveryStateResult: RecoveryState = .disabled
    var enableRecoveryCalls: [String?] = []
    var enableRecoveryResult: String = "Es Tb TEST RECOVERY KEY"
    var enableRecoveryError: Error?
    /// Runs while enabling or disabling recovery is in flight.
    var duringRecoveryCall: (@MainActor () async -> Void)?
    var disableRecoveryCalls = 0
    var recoverError: Error?
    var beginResetIdentityCalls = 0
    var beginResetIdentityResult: String? = "https://example.com/approve"
    var beginResetIdentityError: Error?
    var finishResetIdentityCalls = 0
    var finishResetIdentityResult: String = "Es Tb FRESH RECOVERY KEY"
    var finishResetIdentityError: Error?
    var cancelResetIdentityCalls = 0
    var isLastDeviceResult: Bool? = nil

    private func errorFor(_ specific: Error?) throws {
        if let err = specific ?? shouldThrow { throw err }
    }

    // MARK: - MatrixClientProtocol

    /// Event IDs returned by sendMessage/sendReply; defaults if unset.
    var sendMessageResult = "$sent:example.com"
    var sendReplyResult = "$reply:example.com"

    @discardableResult
    func sendMessage(roomId: String, body: String) async throws -> String {
        return sendMessageResult
    }

    @discardableResult
    func sendReply(roomId: String, eventId: String, body: String) async throws -> String {
        return sendReplyResult
    }

    func editMessage(roomId: String, eventId: String, newBody: String, images: [PackImage]) async throws {
        try errorFor(editMessageError)
        editMessageCalls.append((roomId, eventId, newBody, images))
    }

    func reportContent(roomId: String, eventId: String, reason: String?) async throws {
        try errorFor(reportContentError)
    }

    func redactMessage(roomId: String, eventId: String) async throws {
        try errorFor(redactMessageError)
        redactMessageCalls.append((roomId, eventId))
    }

    func sendReaction(roomId: String, eventId: String, key: String) async throws -> String {
        return sendReactionResult
    }

    func redactReaction(roomId: String, reactionEventId: String) async throws {
    }

    func sendReadReceipt(roomId: String, eventId: String) async throws {
        sendReadReceiptCalls.append((roomId, eventId))
    }

    func setPresence(_ presence: Presence?, now: Bool) async throws {
        if now { setPresenceCalls.append(presence) } else { preparedPresences.append(presence) }
        try errorFor(nil)
    }

    func sendTypingNotice(roomId: String, isTyping: Bool) async throws {
        try errorFor(sendTypingNoticeError)
        sendTypingNoticeCalls.append((roomId, isTyping))
    }

    var sendAttachmentResult = "$attachment:example.com"

    var sendVoiceMessageCalls: [(roomId: String, thread: String?, inReplyTo: String?, recording: Data, durationMs: UInt64, waveform: [Float])] = []
    var sendVoiceMessageError: Error?
    func sendVoiceMessage(roomId: String, thread: String?, inReplyTo: String?, recording: Data, durationMs: UInt64, waveform: [Float]) async throws -> String {
        try errorFor(sendVoiceMessageError)
        sendVoiceMessageCalls.append((roomId, thread, inReplyTo, recording, durationMs, waveform))
        return "$voice"
    }

    @discardableResult
    func sendAttachment(roomId: String, thread: String?, filename: String, mimeType: String, data: Data, width: UInt32?, height: UInt32?) async throws -> String {
        try errorFor(sendAttachmentError)
        sendAttachmentCalls.append((roomId, filename, mimeType, data, width, height))
        return sendAttachmentResult
    }

    var urlPreviewCalls: [String] = []
    var urlPreviewResult: Result<UrlPreview?, Error> = .success(nil)
    func urlPreview(roomId: String, url: String) async throws -> UrlPreview? {
        urlPreviewCalls.append(url)
        return try urlPreviewResult.get()
    }

    var downloadThumbnailCalls: [String] = []
    /// Runs while one is being loaded.
    var duringDownloadThumbnail: (() async -> Void)?
    func downloadThumbnail(mxcUri: String, pixels: UInt32) async throws -> Data {
        downloadThumbnailCalls.append(mxcUri)
        await duringDownloadThumbnail?()
        try errorFor(downloadMediaError)
        return downloadMediaResult
    }

    func downloadMedia(mxcUri: String) async throws -> Data {
        try errorFor(downloadMediaError)
        downloadMediaCalls.append(mxcUri)
        return downloadMediaResult
    }

    /// Per-room canned results; falls back to `messagesResult` when absent.
    var messagesResultByRoom: [String: MessageBatch] = [:]
    /// When set, the first `messages(roomId:)` call for this room suspends
    /// until `releaseGate()` is called — lets tests interleave a room switch
    /// between a fetch starting and its result being applied.
    var gatedRoom: String?
    private var gateContinuation: CheckedContinuation<Void, Never>?
    var isGateArmed: Bool { gateContinuation != nil }
    func releaseGate() {
        gateContinuation?.resume()
        gateContinuation = nil
    }

    func messages(roomId: String, limit: UInt64, from: String?) async throws -> MessageBatch {
        try errorFor(messagesError)
        messagesCalls.append((roomId, limit, from))
        if gatedRoom == roomId {
            gatedRoom = nil  // gate only the first matching call
            await withCheckedContinuation { gateContinuation = $0 }
        }
        return messagesResultByRoom[roomId] ?? messagesResult
    }

    func rooms() async throws -> [RoomInfo] {
        try errorFor(roomsError)
        return roomsResult
    }

    func leaveRoom(roomId: String) async throws {
        try errorFor(leaveRoomError)
        leaveRoomCalls.append(roomId)
    }

    func logout() async throws {
        logoutCalls += 1
    }

    func stopSync() {
    }

    func getProfile() async throws -> UserProfile {
        try errorFor(getProfileError)
        getProfileCalls += 1
        return getProfileResult
    }

    func setDisplayName(name: String) async throws {
        try errorFor(setDisplayNameError)
        setDisplayNameCalls.append(name)
    }

    func setAvatar(mimeType: String, data: Data) async throws -> String {
        try errorFor(setAvatarError)
        setAvatarCalls.append((mimeType, data))
        return setAvatarResult
    }

    func removeAvatar() async throws {
        try errorFor(removeAvatarError)
        removeAvatarCalls += 1
    }

    func setRoomName(roomId: String, name: String) async throws {
        try errorFor(setRoomNameError)
        setRoomNameCalls.append((roomId, name))
    }

    func setRoomTopic(roomId: String, topic: String) async throws {
        try errorFor(setRoomTopicError)
        setRoomTopicCalls.append((roomId, topic))
    }

    var setRoomNotificationModeCalls: [(roomId: String, mode: RoomNotificationMode)] = []
    var setRoomNotificationModeError: Error?
    /// Runs while a mode change is "in flight", for tests that interleave a
    /// sync tick, another choice or a logout with it.
    var duringSetRoomNotificationMode: (@MainActor (RoomNotificationMode) async -> Void)?

    func setRoomNotificationMode(roomId: String, mode: RoomNotificationMode) async throws {
        setRoomNotificationModeCalls.append((roomId, mode))
        await duringSetRoomNotificationMode?(mode)
        try errorFor(setRoomNotificationModeError)
    }

    func setUserPowerLevel(roomId: String, userId: String, level: Int64) async throws {
        try errorFor(setUserPowerLevelError)
        setUserPowerLevelCalls.append((roomId, userId, level))
    }

    func kickUser(roomId: String, userId: String, reason: String?) async throws {
        kickUserCalls.append((roomId, userId, reason))
    }

    func banUser(roomId: String, userId: String, reason: String?) async throws {
        try errorFor(banUserError)
        banUserCalls.append((roomId, userId, reason))
    }

    func unbanUser(roomId: String, userId: String, reason: String?) async throws {
        unbanUserCalls.append((roomId, userId, reason))
    }

    func ignoreUser(userId: String) async throws {
        try errorFor(ignoreUserError)
        ignoreUserCalls.append(userId)
    }

    func unignoreUser(userId: String) async throws {
        try errorFor(unignoreUserError)
        unignoreUserCalls.append(userId)
    }

    func ignoredUsers() async throws -> [String] {
        try errorFor(ignoredUsersError)
        return ignoredUsersResult
    }

    // MARK: - Stubs (not needed for state management tests)

    func login(username: String, password: String) async throws -> SessionInfo {
        SessionInfo(userId: "@test:example.com", deviceId: "TESTDEV")
    }

    var sessionResult: MatrixSessionData?
    var syncOnceError: Error?

    func session() async -> MatrixSessionData? { sessionResult }
    func restoreSession(_ sessionData: MatrixSessionData) async throws {
    }
    /// Runs while `syncOnce` is in flight, off the main actor like the SDK.
    var duringSyncOnce: (@Sendable (ParlotteSessionChangeListener?) -> Void)?
    func syncOnce() async throws {
        if let duringSyncOnce {
            let listener = sessionChangeListener
            await Task.detached { duringSyncOnce(listener) }.value
        }
        try errorFor(syncOnceError)
    }
    func createRoom(name: String, isPublic: Bool) async throws -> String {
        try errorFor(createRoomError)
        return createRoomResult
    }

    var createDmCalls: [String] = []
    var createDmError: Error?
    var createDmResult = "!dm:example.com"
    var searchUsersCalls: [(term: String, limit: UInt64)] = []
    var searchUsersError: Error?
    var searchUsersResult: [UserSearchResult] = []

    func createDm(userId: String) async throws -> String {
        try errorFor(createDmError)
        createDmCalls.append(userId)
        return createDmResult
    }
    func searchUsers(term: String, limit: UInt64) async throws -> [UserSearchResult] {
        try errorFor(searchUsersError)
        searchUsersCalls.append((term, limit))
        return searchUsersResult
    }

    func publicRooms(search: String, since: String?, limit: UInt32) async throws -> PublicRoomsPage {
        publicRoomsCalls.append((search, since))
        await publicRoomsGate?(search)
        try errorFor(publicRoomsError)
        return publicRoomsPages[since] ?? PublicRoomsPage(rooms: [], nextBatch: nil)
    }
    var searchCalls: [(query: String, roomId: String?, limit: UInt32)] = []
    /// What's found; the calls to `searchOlderMessages` add to it.
    var searchResults: [SearchResult] = []
    var olderSearchResults: [[SearchResult]] = []
    var searchOlderError: Error?
    /// Runs once a search has its results, before it returns them.
    var duringSearch: (() async -> Void)?
    func searchMessages(query: String, roomId: String?, limit: UInt32) async throws -> [SearchResult] {
        searchCalls.append((query, roomId, limit))
        let found = Array(searchResults.prefix(Int(limit)))
        await duringSearch?()
        return found
    }
    func searchCoverage(roomId: String) async throws -> SearchCoverage {
        SearchCoverage(sinceMs: nil, isComplete: olderSearchResults.isEmpty, hasUndecrypted: false)
    }
    func searchOlderMessages(roomId: String) async throws -> SearchCoverage {
        try errorFor(searchOlderError)
        searchResults += olderSearchResults.removeFirst()
        return SearchCoverage(sinceMs: 1, isComplete: olderSearchResults.isEmpty, hasUndecrypted: false)
    }

    var joinRoomCalls: [String] = []
    var joinRoomError: Error?
    var joinRoomResult = "!joined:x.com"
    func joinRoom(room: String) async throws -> String {
        try errorFor(joinRoomError)
        joinRoomCalls.append(room)
        return joinRoomResult
    }
    func roomMembers(roomId: String) async throws -> [RoomMemberInfo] {
        roomMembersCalls.append(roomId)
        return roomMembersResult
    }
    func inviteUser(roomId: String, userId: String) async throws {
        try errorFor(inviteUserError)
        inviteUserCalls.append((roomId, userId))
    }
    /// Delay `loginMethods()` to simulate a slow homeserver probe.
    var loginMethodsDelay: Duration?
    func loginMethods() async throws -> LoginMethods {
        if let loginMethodsDelay { try? await Task.sleep(for: loginMethodsDelay) }
        return LoginMethods(supportsPassword: true, supportsSso: false, ssoProviders: [], supportsOidc: false)
    }
    func ssoLoginUrl(redirectUrl: String, idpId: String?) async throws -> String { "" }
    func loginSsoCallback(callbackUrl: String) async throws -> SessionInfo {
        SessionInfo(userId: "@test:example.com", deviceId: "TESTDEV")
    }
    func oidcLoginUrl(redirectUri: String) async throws -> String { "" }
    func oidcFinishLogin(callbackUrl: String) async throws -> SessionInfo {
        SessionInfo(userId: "@test:example.com", deviceId: "TESTDEV")
    }
    func oidcSession() async -> OidcSessionData? { nil }
    func oidcRestoreSession(_ sessionData: OidcSessionData) async throws {}
    var sessionChangeListener: ParlotteSessionChangeListener?
    func setSessionChangeListener(_ listener: ParlotteSessionChangeListener) {
        sessionChangeListener = listener
    }
    func startSync(listener: ParlotteSyncListener) throws {}
    var isSyncing: Bool { false }

    // -- Timeline --

    /// The listener handed to `startTimeline`, retained so tests can push
    /// snapshots through `emitTimeline`.
    var timelineListener: ParlotteTimelineListener?
    var activeTimelineRoom: String?
    var startTimelineCount = 0
    /// Snapshot delivered synchronously when `startTimeline` is called.
    var timelineInitialSnapshot: [MessageInfo] = []
    var paginateTimelineBackCalls: [(roomId: String, numEvents: UInt16)] = []
    /// Return value for `paginateTimelineBack` (true = reached start of room).
    var paginateReachedStart = true
    var timelineSendMessageCalls: [(roomId: String, thread: String?, body: String, isEmote: Bool, mentions: [String], images: [PackImage])] = []
    var timelineSendReplyCalls: [(roomId: String, inReplyTo: String, body: String, isEmote: Bool, mentions: [String], images: [PackImage])] = []
    var timelineToggleReactionCalls: [(roomId: String, thread: String?, targetEventId: String, key: String)] = []
    var timelineSendMessageError: Error?
    var timelineToggleReactionError: Error?

    func startTimeline(roomId: String, listener: ParlotteTimelineListener) throws {
        startTimelineCount += 1
        activeTimelineRoom = roomId
        timelineListener = listener
        listener.onTimelineUpdate(messages: timelineInitialSnapshot)
    }

    func stopTimeline() {
        activeTimelineRoom = nil
        timelineListener = nil
    }

    func isTimelineActive(roomId: String) -> Bool {
        activeTimelineRoom == roomId
    }

    /// Push a snapshot through the active timeline listener, as the real
    /// timeline would on a change.
    func emitTimeline(_ messages: [MessageInfo]) {
        timelineListener?.onTimelineUpdate(messages: messages)
    }

    var paginateTimelineBackError: Error?
    func paginateTimelineBack(roomId: String, numEvents: UInt16) async throws -> Bool {
        try errorFor(paginateTimelineBackError)
        paginateTimelineBackCalls.append((roomId, numEvents))
        return paginateReachedStart
    }

    var startTimelineAtCalls: [String] = []
    var startTimelineAtError: Error?
    /// The thread that the event to start at is in.
    var threadAtEvent: String?
    /// Runs while `startTimelineAt` is loading.
    var duringStartTimelineAt: (@MainActor () -> Void)?
    func startTimelineAt(roomId: String, eventId: String, listener: ParlotteTimelineListener) async throws -> String? {
        startTimelineAtCalls.append(eventId)
        duringStartTimelineAt?()
        try errorFor(startTimelineAtError)
        if let threadAtEvent { return threadAtEvent }
        startTimelineCount += 1
        activeTimelineRoom = roomId
        timelineListener = listener
        listener.onTimelineUpdate(messages: timelineInitialSnapshot)
        return nil
    }

    var threadListener: ParlotteTimelineListener?
    var startThreadCalls: [String] = []
    var startThreadError: Error?
    var stopThreadCalls = 0
    /// What each page of an open thread shows once it's loaded.
    var threadPages: [[MessageInfo]] = []
    func startThread(roomId: String, rootEventId: String, listener: ParlotteTimelineListener) async throws {
        startThreadCalls.append(rootEventId)
        try errorFor(startThreadError)
        threadListener = listener
        listener.onTimelineUpdate(messages: [])
    }
    func stopThread() async { stopThreadCalls += 1 }
    func paginateThreadBack(roomId: String, rootEventId: String, numEvents: UInt16) async throws -> Bool {
        if !threadPages.isEmpty { threadListener?.onTimelineUpdate(messages: threadPages.removeFirst()) }
        return threadPages.isEmpty
    }
    var latestMessageIdResult: String?
    func latestMessageId(roomId: String) async throws -> String? { latestMessageIdResult }

    var paginateReachedEnd = true
    func paginateTimelineForward(roomId: String, numEvents: UInt16) async throws -> Bool { paginateReachedEnd }

    var pinnedListener: ParlotteTimelineListener?
    var startPinnedTimelineCalls: [String] = []
    var startPinnedTimelineError: Error?
    func startPinnedTimeline(roomId: String, listener: ParlotteTimelineListener) async throws {
        startPinnedTimelineCalls.append(roomId)
        try errorFor(startPinnedTimelineError)
        pinnedListener = listener
    }

    func setMessagePinned(roomId: String, eventId: String, pinned: Bool) async throws {}
    var canPinResult = false
    func canPinMessages(roomId: String) async throws -> Bool { canPinResult }

    var eventAtTimeCalls: [UInt64] = []
    var eventAtTimeResult: EventAtTime?
    func eventAtTime(roomId: String, timestampMs: UInt64) async throws -> EventAtTime? {
        eventAtTimeCalls.append(timestampMs)
        return eventAtTimeResult
    }

    func timelineSendMessage(roomId: String, thread: String?, body: String, isEmote: Bool, mentions: [String], images: [PackImage]) async throws {
        try errorFor(timelineSendMessageError)
        timelineSendMessageCalls.append((roomId, thread, body, isEmote, mentions, images))
    }

    func timelineSendReply(roomId: String, thread: String?, inReplyTo: String, body: String, isEmote: Bool, mentions: [String], images: [PackImage]) async throws {
        timelineSendReplyCalls.append((roomId, inReplyTo, body, isEmote, mentions, images))
    }

    var timelineSendStickerCalls: [(thread: String?, inReplyTo: String?, image: PackImage)] = []
    var timelineSendStickerError: Error?
    func timelineSendSticker(roomId: String, thread: String?, inReplyTo: String?, image: PackImage) async throws {
        try errorFor(timelineSendStickerError)
        timelineSendStickerCalls.append((thread, inReplyTo, image))
    }

    var imagePacksResult: [String: [ImagePack]] = [:]
    /// Runs while they are being loaded.
    var duringImagePacks: (() -> Void)?
    func imagePacks(roomId: String) async throws -> [ImagePack] {
        let packs = imagePacksResult[roomId] ?? []
        duringImagePacks?()
        return packs
    }

    func timelineToggleReaction(roomId: String, thread: String?, targetEventId: String, key: String) async throws {
        try errorFor(timelineToggleReactionError)
        timelineToggleReactionCalls.append((roomId, thread, targetEventId, key))
    }

    func recoveryState() async -> RecoveryState {
        return recoveryStateResult
    }

    func enableRecovery(passphrase: String?) async throws -> String {
        enableRecoveryCalls.append(passphrase)
        await duringRecoveryCall?()
        try errorFor(enableRecoveryError)
        return enableRecoveryResult
    }

    func disableRecovery() async throws {
        disableRecoveryCalls += 1
        await duringRecoveryCall?()
    }

    func recover(recoveryKey: String) async throws {
        try errorFor(recoverError)
    }

    var resetRecoveryKeyResult = "Es Tb NEW RECOVERY KEY"

    func resetRecoveryKey() async throws -> String {
        return resetRecoveryKeyResult
    }

    func downloadRoomKeys(roomId: String) async throws {
    }

    func beginResetIdentity() async throws -> String? {
        beginResetIdentityCalls += 1
        try errorFor(beginResetIdentityError)
        return beginResetIdentityResult
    }

    func finishResetIdentity() async throws -> String {
        finishResetIdentityCalls += 1
        try errorFor(finishResetIdentityError)
        return finishResetIdentityResult
    }

    func cancelResetIdentity() async {
        cancelResetIdentityCalls += 1
    }

    func isLastDevice() async throws -> Bool? {
        return isLastDeviceResult
    }

    // Devices
    var devicesResult: [DeviceInfo] = []
    var devicesError: Error?
    var renameDeviceError: Error?
    var signOutDevicesCalls: [(deviceIds: [String], auth: SignOutAuth?)] = []
    /// One result per call, in order; the last one repeats.
    var signOutDevicesResults: [Result<SignOutOutcome, Error>] = [.success(.done)]
    /// Runs while a devices call is in flight, after it read its result.
    var duringDevicesCall: (@MainActor () async -> Void)?

    func devices() async throws -> [DeviceInfo] {
        let result = devicesResult
        if let hook = duringDevicesCall {
            duringDevicesCall = nil
            await hook()
        }
        try errorFor(devicesError)
        return result
    }

    func renameDevice(deviceId: String, name: String) async throws {
        try errorFor(renameDeviceError)
    }

    func signOutDevices(deviceIds: [String], auth: SignOutAuth?) async throws -> SignOutOutcome {
        signOutDevicesCalls.append((deviceIds, auth))
        let result = signOutDevicesResults.count > 1
            ? signOutDevicesResults.removeFirst() : signOutDevicesResults[0]
        if let hook = duringDevicesCall {
            duringDevicesCall = nil
            await hook()
        }
        return try result.get()
    }

    // Verification
    var verificationListener: ParlotteVerificationListener?
    var requestSelfVerificationResult = VerificationRequestInfo(
        flowId: "$flow:example.com",
        otherUserId: "@test:example.com",
        isSelfVerification: true,
        weStarted: true
    )
    var verificationStateResult: VerificationState?

    func setVerificationListener(_ listener: ParlotteVerificationListener) {
        verificationListener = listener
    }

    func requestSelfVerification() async throws -> VerificationRequestInfo {
        return requestSelfVerificationResult
    }

    func acceptVerification() async throws {
    }

    func startSasVerification() async throws {
    }

    func confirmSasVerification() async throws {
    }

    func sasMismatch() async throws {
    }

    func cancelVerification() async throws {
    }

    func verificationState() async -> VerificationState? {
        return verificationStateResult
    }

    func clearVerification() async {
    }
}

/// Whether `profile` has an SDK store on disk (here, as tests can't import
/// Foundation).
func storeExists(profile: String) -> Bool {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return FileManager.default.fileExists(atPath: support.appendingPathComponent("Parlotte/\(profile)").path)
}
