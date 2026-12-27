import Foundation
import ParlotteSDK

/// The account's sessions, and the sign-out the user is going through.
public struct DevicesState {
    /// Current session first. `nil` until loaded once.
    public internal(set) var list: [DeviceInfo]?
    public internal(set) var isLoading = false
    /// A rename or a sign-out is in flight.
    public internal(set) var isWorking = false
    /// Why loading or renaming failed. Sign-out errors are on `signOut`.
    public internal(set) var errorMessage: String?
    public internal(set) var signOut: SignOutRequest?

    /// Bumped by every load, so only the latest one's answer counts.
    fileprivate var loadCount = 0

    public var others: [DeviceInfo] { (list ?? []).filter { !$0.isCurrent } }
}

/// Sessions the user asked to sign out, and what's needed from them next.
public struct SignOutRequest: Identifiable, Equatable {
    public enum Step: Equatable {
        /// "Are you sure?" Nothing has been sent yet.
        case confirm
        case password(session: String?)
        /// Legacy SSO: confirm on the homeserver's page, then come back.
        case browser(url: URL, session: String)
        /// OIDC: sessions are signed out on the account provider's website.
        case accountPage(url: URL)
    }

    public let id = UUID()
    public let devices: [DeviceInfo]
    public internal(set) var step = Step.confirm
    public internal(set) var errorMessage: String?
}

extension AppState {
    public func refreshDevices() async {
        guard let client else { return }
        let epoch = sessionEpoch
        devices.loadCount += 1
        let load = devices.loadCount
        devices.isLoading = true
        devices.errorMessage = nil
        let result: Result<[DeviceInfo], Error>
        do { result = .success(try await client.devices()) } catch { result = .failure(error) }

        guard !isStaleEpoch(epoch), load == devices.loadCount else { return }
        devices.isLoading = false
        switch result {
        case .success(let list): devices.list = list
        case .failure(let error): devices.errorMessage = error.displayMessage
        }
    }

    @discardableResult
    public func renameDevice(deviceId: String, name: String) async -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let client, !name.isEmpty, !devices.isWorking else { return false }
        let epoch = sessionEpoch
        devices.isWorking = true
        devices.errorMessage = nil
        do {
            try await client.renameDevice(deviceId: deviceId, name: name)
        } catch {
            guard !isStaleEpoch(epoch) else { return false }
            devices.isWorking = false
            devices.errorMessage = error.displayMessage
            return false
        }
        guard !isStaleEpoch(epoch) else { return false }
        devices.isWorking = false
        if let index = devices.list?.firstIndex(where: { $0.deviceId == deviceId }) {
            devices.list?[index].displayName = name
        }
        // Also supersedes a load that read the old name.
        await refreshDevices()
        return true
    }

    /// Ask the user to confirm signing out these sessions. The one we're
    /// running in is never included: that's `logout()`.
    public func requestSignOut(deviceIds: [String]) {
        let targets = devices.others.filter { deviceIds.contains($0.deviceId) }
        guard !targets.isEmpty, !devices.isWorking else { return }
        devices.signOut = SignOutRequest(devices: targets)
    }

    public func requestSignOutOfOthers() {
        requestSignOut(deviceIds: devices.others.map(\.deviceId))
    }

    public func cancelSignOut() {
        devices.signOut = nil
    }

    public func confirmSignOut() async {
        guard devices.signOut?.step == .confirm else { return }
        await continueSignOut(auth: nil)
    }

    /// The password goes straight to the core; it is never kept in state.
    public func submitSignOutPassword(_ password: String) async {
        guard case .password(let session) = devices.signOut?.step, !password.isEmpty else { return }
        await continueSignOut(auth: .password(password: password, session: session))
    }

    public func finishSignOutInBrowser() async {
        guard case .browser(_, let session) = devices.signOut?.step else { return }
        await continueSignOut(auth: .browser(session: session))
    }

    private func continueSignOut(auth: SignOutAuth?) async {
        guard let client, let request = devices.signOut, !devices.isWorking else { return }
        let epoch = sessionEpoch
        let ids = request.devices.map(\.deviceId)
        devices.isWorking = true
        devices.signOut?.errorMessage = nil
        let result: Result<SignOutOutcome, Error>
        do {
            result = .success(try await client.signOutDevices(deviceIds: ids, auth: auth))
        } catch {
            result = .failure(error)
        }

        guard !isStaleEpoch(epoch) else { return }
        devices.isWorking = false
        // The user may have cancelled meanwhile: don't bring the request back.
        let isCurrent = devices.signOut?.id == request.id
        if case .success(.done) = result {
            devices.list?.removeAll { ids.contains($0.deviceId) }
            if isCurrent { devices.signOut = nil }
            await refreshDevices()
            return
        }
        guard isCurrent else { return }
        switch result {
        case .success(.done):
            break
        case .success(.passwordRequired(let session)):
            devices.signOut?.step = .password(session: session)
        case .success(.browserRequired(let url, let session)):
            showPage(url) { .browser(url: $0, session: session) }
        case .success(.accountPage(let url)):
            showPage(url) { .accountPage(url: $0) }
        case .failure(let error):
            devices.signOut?.errorMessage = error.displayMessage
        }
    }

    /// The server chose this URL and we're about to offer opening it: only
    /// web pages, never `file:` or another app's scheme.
    private func showPage(_ string: String, step: (URL) -> SignOutRequest.Step) {
        guard let url = URL(string: string), ["https", "http"].contains(url.scheme?.lowercased()) else {
            devices.signOut?.errorMessage = "The server sent an invalid address."
            return
        }
        devices.signOut?.step = step(url)
    }
}
