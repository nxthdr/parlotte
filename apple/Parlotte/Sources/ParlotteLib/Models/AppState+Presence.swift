import CoreGraphics
import Foundation
import ParlotteSDK

/// Telling others whether we're around.
///
/// Being connected isn't being there: the app keeps syncing while the Mac sits
/// unused, and the server takes every sync at its word. So the user is away
/// once they haven't touched the Mac for a while, whichever app is in front.
extension AppState {
    static let awayAfter: TimeInterval = 5 * 60

    static func systemIdleSeconds() -> TimeInterval {
        // `~0` is kCGAnyInputEventType, which has no Swift name.
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    func startReportingPresence() {
        presenceTask?.cancel()
        presenceTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.reportPresence()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func stopReportingPresence() {
        presenceTask?.cancel()
        presenceTask = nil
        ownPresence = .online
    }

    private var presenceToReport: Presence? {
        guard sharesPresence else { return nil }
        return idleSecondsProvider() >= Self.awayAfter ? .away : .online
    }

    /// Have the first sync say the right thing: a new client says "online",
    /// which would show, at each launch, someone who chose not to be seen.
    func preparePresence() async {
        guard let client else { return }
        let presence = presenceToReport
        ownPresence = presence
        try? await client.setPresence(presence, now: false)
    }

    /// Tell the server what changed: we left, came back, or the setting. One
    /// change at a time, so that the last one sent is the latest.
    func reportPresence() async {
        guard !isReportingPresence else { return }
        isReportingPresence = true
        defer { isReportingPresence = false }
        while let client, isLoggedIn {
            let presence = presenceToReport
            guard presence != ownPresence else { return }
            ownPresence = presence
            // Best-effort: if this fails, the next sync still says it.
            try? await client.setPresence(presence, now: true)
        }
    }
}
