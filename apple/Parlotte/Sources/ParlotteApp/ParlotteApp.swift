import AppKit
import ParlotteLib
import ParlotteSDK
import SwiftUI

@main
struct ParlotteApp: App {
    @State private var appState: AppState
    #if DEBUG
    /// Retained so the listener stays alive for the lifetime of the app.
    private static var debugServer: DebugServer?
    #endif
    /// Retained so the UNUserNotificationCenter delegate isn't released mid-flight.
    private static var notificationDispatcher: LocalNotificationDispatcher?

    init() {
        Self.removeStaleWindowFrames()
        let profile = Self.parseProfile()
        if CommandLine.arguments.contains("--debug") {
            initLogging(level: "debug")
        }
        let state = AppState(profile: profile)
        _appState = State(initialValue: state)

        let dispatcher = LocalNotificationDispatcher()
        dispatcher.install()
        dispatcher.onTap = { [weak state] roomId in
            state?.openRoom(roomId)
        }
        state.notificationDispatcher = dispatcher
        Self.notificationDispatcher = dispatcher
        Task { _ = await dispatcher.requestAuthorization() }

        #if DEBUG
        if CommandLine.arguments.contains("--reset-profile") {
            // Start from a clean slate (saved session, tokens, SDK store) so
            // automated runs don't inherit a previous run's login.
            state.resetLocalData()
        }
        if let port = Self.parseDebugIpcPort() {
            // A bearer token guards the IPC: without it any local process (or
            // a DNS-rebinding web page) could read `pendingRecoveryKey` or
            // confirm SAS verification on the user's behalf. Scripts pass
            // their own via PARLOTTE_DEBUG_TOKEN; otherwise one is generated
            // per launch and printed to stderr.
            let envToken = ProcessInfo.processInfo.environment["PARLOTTE_DEBUG_TOKEN"] ?? ""
            let token = envToken.count >= 16 ? envToken : AppState.randomToken(byteCount: 24)
            if Self.isHeadless { state.useTestSound() }
            let server = DebugServer(appState: state, authToken: token)
            do {
                // Port 0 = OS-assigned; report the real one (the e2e harness
                // parses this line to run instances in parallel).
                let actual = try server.start(port: port)
                Self.debugServer = server
                let shown = envToken.count >= 16 ? "from PARLOTTE_DEBUG_TOKEN" : "token: \(token)"
                FileHandle.standardError.write(Data("Debug IPC listening on 127.0.0.1:\(actual) (\(shown))\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("Failed to start debug IPC server on port \(port): \(error)\n".utf8))
            }
        }
        if Self.isHeadless {
            // No Dock icon and never activate: an automated run must not steal
            // focus from whatever the developer is doing.
            NSApplication.shared.setActivationPolicy(.accessory)
            return
        }
        #endif

        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    /// `--headless` (DEBUG only): the window exists and renders — so
    /// `/screenshot` and the IPC work — but is fully transparent and ignores
    /// the mouse. Use a visible launch for `ax-inspect` (real clicks/keys).
    static var isHeadless: Bool {
        #if DEBUG
        return CommandLine.arguments.contains("--headless")
        #else
        return false
        #endif
    }

    var body: some Scene {
        // macOS remembers the window's frame under this id. Without one it uses
        // the root view's type name, which was different on every launch.
        WindowGroup(id: Self.isHeadless ? "headless" : "main") {
            ContentView()
                .environment(appState)
                .preferredColorScheme(appState.appearance.colorScheme)
                .tint(AppColor.accent)
                .background {
                    if Self.isHeadless { HeadlessWindowConfigurator() }
                }
        }
        .defaultSize(ContentView.initialSize(hasSavedSession: appState.hasSavedSession))
        .windowStyle(.hiddenTitleBar)
        .commands {
            QuickSwitcherCommands(appState: appState)
            SearchCommands(appState: appState)
        }
    }

    /// Before the window had an id, SwiftUI saved its frame under the root
    /// view's type name, and the name of a private type
    /// (`HeadlessWindowConfigurator`) includes its load address. So every
    /// launch left a frame no later launch could read, and thousands of them
    /// made each launch take seconds. This clears what those versions left.
    private static func removeStaleWindowFrames() {
        let (app, user, host) = (kCFPreferencesCurrentApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let keys = CFPreferencesCopyKeyList(app, user, host) as? [String] ?? []
        let stale = keys.filter { $0.hasPrefix("NSWindow Frame ") && $0.contains("(unknown context at $") }
        if !stale.isEmpty { CFPreferencesSetMultiple(nil, stale as CFArray, app, user, host) }
    }

    private static func parseProfile() -> String {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--profile"), idx + 1 < args.count else {
            return "default"
        }
        let raw = args[idx + 1]
        // The profile string becomes both a filesystem path component
        // (`~/.../Parlotte/<profile>`) and a UserDefaults key prefix. Reject
        // anything outside a conservative allowlist so `../` or `.` can't
        // escape the store dir or collide keys across profiles.
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let valid = !raw.isEmpty
            && raw.count <= 64
            && raw.unicodeScalars.allSatisfy { allowed.contains($0) }
        if !valid {
            FileHandle.standardError.write(Data("Invalid --profile: must match [A-Za-z0-9_-]{1,64}\n".utf8))
            exit(2)
        }
        return raw
    }

    #if DEBUG
    private static func parseDebugIpcPort() -> UInt16? {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--debug-ipc-port"), idx + 1 < args.count {
            return UInt16(args[idx + 1])
        }
        return nil
    }
    #endif
}

/// Makes the hosting window invisible and click-through as soon as it exists.
private struct HeadlessWindowConfigurator: NSViewRepresentable {
    final class Probe: NSView {
        private var configured = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !configured else { return }
            configured = true
            // Hide immediately so nothing flashes on screen...
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            // Park it on the next turn of the run loop: this callback runs
            // inside a layout pass.
            DispatchQueue.main.async { Self.park(window) }
        }

        private static func park(_ window: NSWindow) {
            window.hasShadow = false
            // Nothing to remember about a parked window.
            window.setFrameAutosaveName("")
            // Park it off every screen: SwiftUI `.onHover` tracking still fires
            // for a transparent click-through window, so whatever sat under the
            // developer's cursor showed hover chrome in screenshots.
            //
            // Never change the styleMask here (e.g. to .borderless to escape
            // AppKit's keep-titled-windows-on-screen clamp): that tears down
            // the title-bar views SwiftUI's toolbar lives in, and a later
            // layout pass (opening a room changes the toolbar) walked the freed
            // views — SIGSEGV in -[NSView _layoutSubtreeWithOldSize:], seen
            // intermittently locally and twice in one CI run. So the clamp
            // wins: an invisible ~40x32 pt corner stays in the bottom-left of
            // the screen, which is as far out of the cursor's way as it gets.
            window.orderBack(nil)
            let farLeft = NSScreen.screens.map(\.frame.minX).min() ?? 0
            let bottom = NSScreen.screens.map(\.frame.minY).min() ?? 0
            window.setFrameOrigin(NSPoint(x: farLeft - window.frame.width - 1000, y: bottom - window.frame.height - 1000))
            if ProcessInfo.processInfo.environment["PARLOTTE_LOG_WINDOW"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    FileHandle.standardError.write(Data("headless window frame: \(window.frame)\n".utf8))
                }
            }
        }
    }

    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension AppearanceMode {
    /// Maps to SwiftUI's `ColorScheme?`. `nil` means follow the system.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light:  return .light
        case .dark:   return .dark
        }
    }

    var displayLabel: String {
        switch self {
        case .system: return "System"
        case .light:  return "Light"
        case .dark:   return "Dark"
        }
    }
}
