import Testing
import ParlotteSDK
@testable import ParlotteLib

private func device(_ id: String, name: String? = nil, current: Bool = false) -> DeviceInfo {
    DeviceInfo(deviceId: id, displayName: name, lastSeenTs: 1, isCurrent: current, isVerified: false)
}

private let failure = ParlotteError.Auth(message: "Wrong password.")

@MainActor
@Suite("AppState devices")
struct AppStateDevicesTests {
    private let appState: AppState
    private let mock: MockMatrixClient

    init() async {
        mock = MockMatrixClient()
        mock.devicesResult = [device("MINE", current: true), device("PHONE"), device("TABLET")]
        appState = AppState(profile: "test-devices")
        appState.isLoggedIn = true
        appState.client = mock
        await appState.refreshDevices()
    }

    private var listed: [String]? { appState.devices.list?.map(\.deviceId) }

    @Test("A wrong password keeps the sessions and can be retried")
    func wrongPassword() async {
        mock.signOutDevicesResults = [
            .success(.passwordRequired(session: "uia")), .failure(failure), .success(.done),
        ]
        appState.requestSignOut(deviceIds: ["PHONE"])
        #expect(mock.signOutDevicesCalls.isEmpty)
        await appState.confirmSignOut()
        #expect(appState.devices.signOut?.step == .password(session: "uia"))

        await appState.submitSignOutPassword("nope")
        #expect(appState.devices.signOut?.errorMessage == "Wrong password.")
        #expect(appState.devices.signOut?.step == .password(session: "uia"))
        #expect(listed == ["MINE", "PHONE", "TABLET"])
        #expect(appState.devices.isWorking == false)

        mock.devicesResult = [device("MINE", current: true), device("TABLET")]
        await appState.submitSignOutPassword("right")
        #expect(appState.devices.signOut == nil)
        #expect(listed == ["MINE", "TABLET"])
        #expect(mock.signOutDevicesCalls.allSatisfy { $0.deviceIds == ["PHONE"] })
    }

    @Test("The current session is never among those to sign out")
    func neverCurrent() {
        appState.requestSignOut(deviceIds: ["MINE"])
        #expect(appState.devices.signOut == nil)
        appState.requestSignOutOfOthers()
        #expect(appState.devices.signOut?.devices.map(\.deviceId) == ["PHONE", "TABLET"])
    }

    @Test("Cancelling mid-request doesn't bring the prompt back")
    func cancelInFlight() async {
        mock.signOutDevicesResults = [.success(.passwordRequired(session: nil))]
        let appState = appState
        mock.duringDevicesCall = { appState.cancelSignOut() }
        appState.requestSignOut(deviceIds: ["PHONE"])
        await appState.confirmSignOut()
        #expect(appState.devices.signOut == nil)
        #expect(appState.devices.isWorking == false)
    }

    @Test("A session that ends mid-request leaves nothing behind", arguments: [true, false])
    func sessionEndsInFlight(byUser: Bool) async {
        let appState = appState
        let endSession: @MainActor () async -> Void = {
            if byUser { await appState.logout() } else { appState.handleUnknownToken(softLogout: false) }
        }
        mock.duringDevicesCall = endSession
        await appState.refreshDevices()
        #expect(appState.devices.list == nil)
        #expect(appState.devices.isLoading == false)

        appState.client = mock
        await appState.refreshDevices()
        mock.duringDevicesCall = endSession
        appState.requestSignOutOfOthers()
        await appState.confirmSignOut()
        #expect(appState.devices.list == nil)
        #expect(appState.devices.signOut == nil)
        #expect(appState.devices.isWorking == false)
    }

    @Test("A slow load doesn't overwrite what happened since")
    func staleLoad() async {
        let (appState, mock) = (appState, mock)
        mock.duringDevicesCall = {
            mock.devicesResult = [device("MINE", current: true)]
            appState.requestSignOutOfOthers()
            await appState.confirmSignOut()
        }
        await appState.refreshDevices()
        #expect(listed == ["MINE"])
        #expect(appState.devices.isLoading == false)
    }

    @Test("A failed rename or reload says why and keeps the list")
    func failuresKeepList() async {
        mock.renameDeviceError = ParlotteError.Network(message: "offline")
        #expect(await appState.renameDevice(deviceId: "PHONE", name: "Pixel") == false)
        #expect(appState.devices.errorMessage == "offline")
        #expect(appState.devices.isWorking == false)

        mock.devicesError = ParlotteError.Network(message: "still offline")
        await appState.refreshDevices()
        #expect(appState.devices.errorMessage == "still offline")
        #expect(appState.devices.list?.allSatisfy { $0.displayName == nil } == true)
        #expect(listed == ["MINE", "PHONE", "TABLET"])
    }

    @Test("Browser steps only ever offer web pages")
    func pagesAreWebPages() async {
        for (url, accepted) in [
            ("https://account.example.com/?action=x", true),
            ("file:///etc/passwd", false),
            ("tel:123", false),
            ("", false),
        ] {
            mock.signOutDevicesResults = [.success(.accountPage(url: url))]
            appState.requestSignOut(deviceIds: ["PHONE"])
            await appState.confirmSignOut()
            #expect((appState.devices.signOut?.step != .confirm) == accepted, "\(url)")
            #expect((appState.devices.signOut?.errorMessage == nil) == accepted, "\(url)")
        }
    }

    @Test("SSO confirmation continues with the session it started with")
    func browserConfirmation() async {
        mock.signOutDevicesResults = [
            .success(.browserRequired(url: "https://example.com/sso", session: "uia")), .success(.done),
        ]
        appState.requestSignOut(deviceIds: ["PHONE"])
        await appState.confirmSignOut()
        await appState.finishSignOutInBrowser()
        guard case .browser(let session)? = mock.signOutDevicesCalls.last?.auth else {
            Issue.record("expected browser auth")
            return
        }
        #expect(session == "uia")
        #expect(appState.devices.signOut == nil)
    }

    @Test("Local data goes when the device was signed out, not when the token expired")
    func storeOnUnknownToken() {
        for (softLogout, survives) in [(true, true), (false, false)] {
            _ = appState.storePath()
            appState.handleUnknownToken(softLogout: softLogout)
            #expect(storeExists(profile: "test-devices") == survives)
        }
    }
}
