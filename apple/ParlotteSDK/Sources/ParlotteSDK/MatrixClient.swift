import Foundation
@_exported import ParlotteFFI

/// Thread-safe async wrapper around the blocking UniFFI ParlotteClientFfi.
///
/// Blocking Rust calls run on a dedicated concurrent dispatch queue rather than
/// `Task.detached`. `Task.detached` runs on Swift's cooperative thread pool
/// (width ≈ core count); a blocking network round-trip there parks a pool
/// thread for its whole duration, and a roomful of parallel media downloads can
/// starve the entire pool — stalling unrelated Swift concurrency, including the
/// MainActor continuations that update the UI. GCD manages its own thread pool
/// for the blocking work, keeping the cooperative pool free.
public actor MatrixClient {
    private let ffi: ParlotteClientFfi

    /// Dedicated queue for blocking FFI work, off the cooperative pool.
    private static let ffiQueue = DispatchQueue(
        label: "dev.nxthdr.parlotte.ffi", attributes: .concurrent
    )

    /// Run a blocking FFI call on `ffiQueue` and bridge it to async. Awaiting
    /// the continuation only suspends (never blocks) the calling executor.
    private nonisolated func runBlocking<T: Sendable>(
        _ work: @Sendable @escaping () throws -> T
    ) -> Task<T, Error> {
        Task {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                Self.ffiQueue.async {
                    do { cont.resume(returning: try work()) }
                    catch { cont.resume(throwing: error) }
                }
            }
        }
    }

    public init(homeserverURL: String, storePath: String?) throws {
        self.ffi = try ParlotteClientFfi(homeserverUrl: homeserverURL, storePath: storePath)
    }

    public func login(username: String, password: String) async throws -> SessionInfo {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.login(username: username, password: password)
        }.value
    }

    public func session() -> MatrixSessionData? {
        ffi.session()
    }

    public func restoreSession(_ sessionData: MatrixSessionData) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.restoreSession(sessionData: sessionData)
        }.value
    }

    public func logout() async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.logout()
        }.value
    }

    public func rooms() async throws -> [RoomInfo] {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.rooms()
        }.value
    }

    public func syncOnce() async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.syncOnce()
        }.value
    }

    public func createRoom(name: String, isPublic: Bool = false) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.createRoom(name: name, isPublic: isPublic)
        }.value
    }

    public func createDm(userId: String) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.createDm(userId: userId)
        }.value
    }

    public func searchUsers(term: String, limit: UInt64 = 10) async throws -> [UserSearchResult] {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.searchUsers(term: term, limit: limit)
        }.value
    }

    public func publicRooms(search: String, since: String?, limit: UInt32) async throws -> PublicRoomsPage {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.publicRooms(search: search, since: since, limit: limit)
        }.value
    }

    public func searchMessages(query: String, roomId: String?, limit: UInt32) async throws -> [SearchResult] {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.searchMessages(query: query, roomId: roomId, limit: limit)
        }.value
    }

    public func searchCoverage(roomId: String) async throws -> SearchCoverage {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.searchCoverage(roomId: roomId)
        }.value
    }

    public func searchOlderMessages(roomId: String) async throws -> SearchCoverage {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.searchOlderMessages(roomId: roomId)
        }.value
    }

    public func joinRoom(room: String) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.joinRoom(room: room)
        }.value
    }

    public func leaveRoom(roomId: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.leaveRoom(roomId: roomId)
        }.value
    }

    public func roomMembers(roomId: String) async throws -> [RoomMemberInfo] {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.roomMembers(roomId: roomId)
        }.value
    }

    public func inviteUser(roomId: String, userId: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.inviteUser(roomId: roomId, userId: userId)
        }.value
    }

    @discardableResult
    public func sendMessage(roomId: String, body: String) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.sendMessage(roomId: roomId, body: body)
        }.value
    }

    @discardableResult
    public func sendReply(roomId: String, eventId: String, body: String) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.sendReply(roomId: roomId, eventId: eventId, body: body)
        }.value
    }

    public func editMessage(roomId: String, eventId: String, newBody: String, images: [PackImage]) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.editMessage(roomId: roomId, eventId: eventId, newBody: newBody, images: images)
        }.value
    }

    public func redactMessage(roomId: String, eventId: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.redactMessage(roomId: roomId, eventId: eventId)
        }.value
    }

    public func reportContent(roomId: String, eventId: String, reason: String?) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.reportContent(roomId: roomId, eventId: eventId, reason: reason)
        }.value
    }

    public func sendReaction(roomId: String, eventId: String, key: String) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.sendReaction(roomId: roomId, eventId: eventId, key: key)
        }.value
    }

    public func redactReaction(roomId: String, reactionEventId: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.redactReaction(roomId: roomId, reactionEventId: reactionEventId)
        }.value
    }

    public func sendReadReceipt(roomId: String, eventId: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.sendReadReceipt(roomId: roomId, eventId: eventId)
        }.value
    }

    public func setPresence(_ presence: Presence?, now: Bool) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.setPresence(presence: presence, now: now)
        }.value
    }

    public func sendTypingNotice(roomId: String, isTyping: Bool) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.sendTypingNotice(roomId: roomId, isTyping: isTyping)
        }.value
    }

    @discardableResult
    public func sendVoiceMessage(
        roomId: String, thread: String?, inReplyTo: String?, recording: Data, durationMs: UInt64, waveform: [Float]
    ) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.sendVoiceMessage(
                roomId: roomId, thread: thread, inReplyTo: inReplyTo,
                recording: recording, durationMs: durationMs, waveform: waveform
            )
        }.value
    }

    public func sendAttachment(
        roomId: String,
        thread: String?,
        filename: String,
        mimeType: String,
        data: Data,
        width: UInt32? = nil,
        height: UInt32? = nil
    ) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.sendAttachment(
                roomId: roomId,
                thread: thread,
                filename: filename,
                mimeType: mimeType,
                data: data,
                width: width,
                height: height
            )
        }.value
    }

    public func urlPreview(roomId: String, url: String) async throws -> UrlPreview? {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.urlPreview(roomId: roomId, url: url)
        }.value
    }

    public func downloadMedia(mxcUri: String) async throws -> Data {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.downloadMedia(mxcUri: mxcUri)
        }.value
    }

    public func downloadThumbnail(mxcUri: String, pixels: UInt32) async throws -> Data {
        let ffi = self.ffi
        return try await runBlocking { try ffi.downloadThumbnail(mxcUri: mxcUri, pixels: pixels) }.value
    }

    public func messages(roomId: String, limit: UInt64 = 50, from: String? = nil) async throws -> MessageBatch {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.messages(roomId: roomId, limit: limit, from: from)
        }.value
    }

    public func loginMethods() async throws -> LoginMethods {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.loginMethods()
        }.value
    }

    public func ssoLoginUrl(redirectUrl: String, idpId: String? = nil) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.ssoLoginUrl(redirectUrl: redirectUrl, idpId: idpId)
        }.value
    }

    public func loginSsoCallback(callbackUrl: String) async throws -> SessionInfo {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.loginSsoCallback(callbackUrl: callbackUrl)
        }.value
    }

    public func oidcLoginUrl(redirectUri: String) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.oidcLoginUrl(redirectUri: redirectUri)
        }.value
    }

    public func oidcFinishLogin(callbackUrl: String) async throws -> SessionInfo {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.oidcFinishLogin(callbackUrl: callbackUrl)
        }.value
    }

    public func oidcSession() -> OidcSessionData? {
        ffi.oidcSession()
    }

    public func oidcRestoreSession(_ sessionData: OidcSessionData) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.oidcRestoreSession(sessionData: sessionData)
        }.value
    }

    public nonisolated func setSessionChangeListener(_ listener: ParlotteSessionChangeListener) {
        ffi.setSessionChangeListener(listener: listener)
    }

    public func getProfile() async throws -> UserProfile {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.getProfile()
        }.value
    }

    public func setDisplayName(name: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.setDisplayName(name: name)
        }.value
    }

    public func setAvatar(mimeType: String, data: Data) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.setAvatar(mimeType: mimeType, data: data)
        }.value
    }

    public func removeAvatar() async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.removeAvatar()
        }.value
    }

    public func setRoomName(roomId: String, name: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.setRoomName(roomId: roomId, name: name)
        }.value
    }

    public func setRoomTopic(roomId: String, topic: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.setRoomTopic(roomId: roomId, topic: topic)
        }.value
    }

    public func setRoomNotificationMode(roomId: String, mode: RoomNotificationMode) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.setRoomNotificationMode(roomId: roomId, mode: mode)
        }.value
    }

    public func setUserPowerLevel(roomId: String, userId: String, level: Int64) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.setUserPowerLevel(roomId: roomId, userId: userId, level: level)
        }.value
    }

    public func kickUser(roomId: String, userId: String, reason: String?) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.kickUser(roomId: roomId, userId: userId, reason: reason)
        }.value
    }

    public func banUser(roomId: String, userId: String, reason: String?) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.banUser(roomId: roomId, userId: userId, reason: reason)
        }.value
    }

    public func unbanUser(roomId: String, userId: String, reason: String?) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.unbanUser(roomId: roomId, userId: userId, reason: reason)
        }.value
    }

    public func ignoreUser(userId: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.ignoreUser(userId: userId)
        }.value
    }

    public func unignoreUser(userId: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.unignoreUser(userId: userId)
        }.value
    }

    public func ignoredUsers() async throws -> [String] {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.ignoredUsers()
        }.value
    }

    public nonisolated func startSync(listener: ParlotteSyncListener) throws {
        try ffi.startSync(listener: listener)
    }

    public nonisolated func stopSync() {
        ffi.stopSync()
    }

    public nonisolated var isSyncing: Bool {
        ffi.isSyncing()
    }

    // -- Timeline (active room) --

    public nonisolated func startTimeline(roomId: String, listener: ParlotteTimelineListener) throws {
        try ffi.startTimeline(roomId: roomId, listener: listener)
    }

    public nonisolated func stopTimeline() {
        ffi.stopTimeline()
    }

    public nonisolated func isTimelineActive(roomId: String) -> Bool {
        ffi.isTimelineActive(roomId: roomId)
    }

    @discardableResult
    public func paginateTimelineBack(roomId: String, numEvents: UInt16) async throws -> Bool {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.paginateTimelineBack(roomId: roomId, numEvents: numEvents)
        }.value
    }

    public func startTimelineAt(roomId: String, eventId: String, listener: ParlotteTimelineListener) async throws -> String? {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.startTimelineAt(roomId: roomId, eventId: eventId, listener: listener)
        }.value
    }

    public func startThread(roomId: String, rootEventId: String, listener: ParlotteTimelineListener) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.startThread(roomId: roomId, rootEventId: rootEventId, listener: listener)
        }.value
    }

    public func stopThread() async {
        let ffi = self.ffi
        try? await runBlocking { ffi.stopThread() }.value
    }

    public func paginateThreadBack(roomId: String, rootEventId: String, numEvents: UInt16) async throws -> Bool {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.paginateThreadBack(roomId: roomId, rootEventId: rootEventId, numEvents: numEvents)
        }.value
    }

    public func latestMessageId(roomId: String) async throws -> String? {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.latestMessageId(roomId: roomId)
        }.value
    }

    public func paginateTimelineForward(roomId: String, numEvents: UInt16) async throws -> Bool {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.paginateTimelineForward(roomId: roomId, numEvents: numEvents)
        }.value
    }

    public func startPinnedTimeline(roomId: String, listener: ParlotteTimelineListener) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.startPinnedTimeline(roomId: roomId, listener: listener)
        }.value
    }

    public func setMessagePinned(roomId: String, eventId: String, pinned: Bool) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.setMessagePinned(roomId: roomId, eventId: eventId, pinned: pinned)
        }.value
    }

    public func canPinMessages(roomId: String) async throws -> Bool {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.canPinMessages(roomId: roomId)
        }.value
    }

    public func eventAtTime(roomId: String, timestampMs: UInt64) async throws -> EventAtTime? {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.eventAtTime(roomId: roomId, timestampMs: timestampMs)
        }.value
    }

    public func timelineSendMessage(roomId: String, thread: String?, body: String, isEmote: Bool, mentions: [String], images: [PackImage]) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.timelineSendMessage(roomId: roomId, thread: thread, body: body, isEmote: isEmote, mentions: mentions, images: images)
        }.value
    }

    public func timelineSendReply(roomId: String, thread: String?, inReplyTo: String, body: String, isEmote: Bool, mentions: [String], images: [PackImage]) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.timelineSendReply(roomId: roomId, thread: thread, inReplyTo: inReplyTo, body: body, isEmote: isEmote, mentions: mentions, images: images)
        }.value
    }

    public func timelineSendSticker(roomId: String, thread: String?, inReplyTo: String?, image: PackImage) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.timelineSendSticker(roomId: roomId, thread: thread, inReplyTo: inReplyTo, image: image)
        }.value
    }

    public func imagePacks(roomId: String) async throws -> [ImagePack] {
        let ffi = self.ffi
        return try await runBlocking { try ffi.imagePacks(roomId: roomId) }.value
    }

    public func timelineToggleReaction(roomId: String, thread: String?, targetEventId: String, key: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.timelineToggleReaction(roomId: roomId, thread: thread, targetEventId: targetEventId, key: key)
        }.value
    }

    public func recoveryState() async -> RecoveryState {
        let ffi = self.ffi
        return await Task.detached {
            ffi.recoveryState()
        }.value
    }

    public func enableRecovery(passphrase: String?) async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.enableRecovery(passphrase: passphrase)
        }.value
    }

    public func disableRecovery() async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.disableRecovery()
        }.value
    }

    public func recover(recoveryKey: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.recover(recoveryKey: recoveryKey)
        }.value
    }

    public func resetRecoveryKey() async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.resetRecoveryKey()
        }.value
    }

    public func downloadRoomKeys(roomId: String) async throws {
        let ffi = self.ffi
        try await runBlocking {
            try ffi.downloadRoomKeys(roomId: roomId)
        }.value
    }

    public func beginResetIdentity() async throws -> String? {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.beginResetIdentity()
        }.value
    }

    public func finishResetIdentity() async throws -> String {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.finishResetIdentity()
        }.value
    }

    public func cancelResetIdentity() async {
        let ffi = self.ffi
        await Task.detached {
            ffi.cancelResetIdentity()
        }.value
    }

    public func isLastDevice() async throws -> Bool? {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.isLastDevice()
        }.value
    }

    // MARK: - Devices

    public func devices() async throws -> [DeviceInfo] {
        let ffi = self.ffi
        return try await runBlocking { try ffi.devices() }.value
    }

    public func renameDevice(deviceId: String, name: String) async throws {
        let ffi = self.ffi
        try await runBlocking { try ffi.renameDevice(deviceId: deviceId, name: name) }.value
    }

    public func signOutDevices(deviceIds: [String], auth: SignOutAuth?) async throws -> SignOutOutcome {
        let ffi = self.ffi
        return try await runBlocking { try ffi.signOutDevices(deviceIds: deviceIds, auth: auth) }.value
    }

    // MARK: - Verification

    public nonisolated func setVerificationListener(_ listener: ParlotteVerificationListener) {
        ffi.setVerificationListener(listener: listener)
    }

    public func requestSelfVerification() async throws -> VerificationRequestInfo {
        let ffi = self.ffi
        return try await runBlocking {
            try ffi.requestSelfVerification()
        }.value
    }

    public func acceptVerification() async throws {
        let ffi = self.ffi
        try await runBlocking { try ffi.acceptVerification() }.value
    }

    public func startSasVerification() async throws {
        let ffi = self.ffi
        try await runBlocking { try ffi.startSasVerification() }.value
    }

    public func confirmSasVerification() async throws {
        let ffi = self.ffi
        try await runBlocking { try ffi.confirmSasVerification() }.value
    }

    public func sasMismatch() async throws {
        let ffi = self.ffi
        try await runBlocking { try ffi.sasMismatch() }.value
    }

    public func cancelVerification() async throws {
        let ffi = self.ffi
        try await runBlocking { try ffi.cancelVerification() }.value
    }

    public func verificationState() async -> VerificationState? {
        let ffi = self.ffi
        return await Task.detached { ffi.verificationState() }.value
    }

    public func clearVerification() async {
        let ffi = self.ffi
        await Task.detached { ffi.clearVerification() }.value
    }
}
