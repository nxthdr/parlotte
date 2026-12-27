import Foundation

/// The quiet suggestion, in the sidebar, to set up recovery.
///
/// Dismissing it is final for that account in this profile: the state stays
/// visible in Profile, and logging out of the last device still warns. The
/// choice outlives a logout, so logging back in doesn't nag either.
extension AppState {
    /// Shown only once we know that recovery is off (`.unknown` says nothing),
    /// and that there is something to lose: an encrypted room.
    public var isSuggestingRecovery: Bool {
        guard isLoggedIn, hasCompletedInitialSync, recoveryState == .disabled,
              let userId = loggedInUserId, !recoveryNudgeDismissedBy.contains(userId)
        else { return false }
        return rooms.contains { $0.isEncrypted && !$0.isInvited }
    }

    public func dismissRecoverySuggestion() {
        guard let userId = loggedInUserId else { return }
        recoveryNudgeDismissedBy.insert(userId)
    }
}
