import AppKit
import ParlotteLib
import SwiftUI

struct ContentView: View {
    @Environment(AppState.self) private var appState

    /// Which state the window is currently sized for (`nil` before launch sizing).
    @State private var sizedForLoggedIn: Bool?

    private static let loginSize    = NSSize(width: 360, height: 560)
    private static let loginMinSize = NSSize(width: 360, height: 560)
    private static let mainSize     = NSSize(width: 1100, height: 750)
    private static let mainMinSize  = NSSize(width: 700, height: 450)

    var body: some View {
        Group {
            if appState.isCheckingSession {
                Color.clear
            } else if appState.isLoggedIn {
                MainView()
            } else {
                LoginView()
            }
        }
        .onAppear {
            // Size for the expected outcome before anything is shown, so
            // restoring a session doesn't visibly resize the window.
            applyLaunchSize()
        }
        .task {
            await appState.restoreSession()
        }
        .onChange(of: appState.isCheckingSession) { _, checking in
            guard !checking else { return }
            applyWindowSize(loggedIn: appState.isLoggedIn)
        }
        .onChange(of: appState.isLoggedIn) { _, loggedIn in
            guard !appState.isCheckingSession else { return }
            applyWindowSize(loggedIn: loggedIn)
        }
    }

    static func initialSize(hasSavedSession: Bool) -> CGSize {
        hasSavedSession ? mainSize : loginSize
    }

    private func applyLaunchSize() {
        let loggedIn = appState.isCheckingSession ? appState.hasSavedSession : appState.isLoggedIn
        sizedForLoggedIn = loggedIn
        guard let window else { return }
        let minSize = loggedIn ? Self.mainMinSize : Self.loginMinSize
        window.minSize = minSize
        // Keep the frame macOS restored from the last run (the user may have
        // resized the window) unless it belongs to the other screen.
        let current = window.frame.size
        let fits = loggedIn
            ? current.width >= minSize.width && current.height >= minSize.height
            : current == Self.loginSize
        if !fits {
            resize(window, to: loggedIn ? Self.mainSize : Self.loginSize, animate: false)
        }
    }

    /// Switch between the login and main window sizes. No-op when the window
    /// is already sized for that state, so it never overrides the user's size.
    private func applyWindowSize(loggedIn: Bool) {
        guard sizedForLoggedIn != loggedIn, let window else { return }
        sizedForLoggedIn = loggedIn
        window.minSize = loggedIn ? Self.mainMinSize : Self.loginMinSize
        resize(window, to: loggedIn ? Self.mainSize : Self.loginSize, animate: true)
    }

    private var window: NSWindow? {
        NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first
    }

    private func resize(_ window: NSWindow, to size: NSSize, animate: Bool) {
        let oldFrame = window.frame
        let newOrigin = NSPoint(
            x: oldFrame.midX - size.width / 2,
            y: oldFrame.midY - size.height / 2
        )
        window.setFrame(NSRect(origin: newOrigin, size: size), display: true, animate: animate)
    }
}

/// The room, and the open thread next to it; or over it, in a narrow window.
private struct RoomWithThread: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        GeometryReader { geometry in
            let isNarrow = geometry.size.width < ThreadView.width + 360
            ZStack(alignment: .trailing) {
                RoomDetailView()
                    .padding(.trailing, appState.thread == nil || isNarrow ? 0 : ThreadView.width)
                if let thread = appState.thread {
                    ThreadView(thread: thread)
                        .frame(width: isNarrow ? geometry.size.width : ThreadView.width)
                        .overlay(alignment: .leading) {
                            if !isNarrow { Rectangle().fill(AppColor.border).frame(width: 1) }
                        }
                        .id(thread.id)
                }
            }
            .onChange(of: isNarrow, initial: true) { appState.isThreadCoveringRoom = isNarrow }
        }
    }
}

struct MainView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        HStack(spacing: 0) {
            RoomListView()
                .padding(.top, 28)
                .frame(width: Layout.sidebarWidth)
                .background(AppColor.sidebarBackground)

            Divider()
                .opacity(0.3)

            if let roomId = appState.selectedRoomId {
                RoomWithThread()
                    .id(roomId)
            } else {
                // Empty state
                VStack(spacing: Spacing.md) {
                    Spacer()
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(AppColor.textTertiary)
                    Text("No Room Selected")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(AppColor.textSecondary)
                    Text("Select a room from the sidebar to start chatting.")
                        .font(.system(size: 13))
                        .foregroundStyle(AppColor.textTertiary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(isPresented: Binding(
            get: { appState.search != nil },
            set: { if !$0 { appState.closeSearch() } }
        )) {
            SearchView()
                .environment(appState)
        }
        // What arrived meanwhile is on screen now.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.acknowledgeLatestMessage()
            Task { await appState.acknowledgeThreadReplies() }
        }
        .overlay {
            if appState.quickSwitcher != nil { QuickSwitcherView() }
        }
        .ignoresSafeArea()
        .sheet(isPresented: Binding(
            get: { appState.isPromptingRecoveryEntry },
            set: { appState.isPromptingRecoveryEntry = $0 }
        )) {
            RecoveryKeyEntrySheet {
                appState.isPromptingRecoveryEntry = false
            }
            .environment(appState)
        }
        .confirmationDialog(
            "Log out without encrypted backup?",
            isPresented: Binding(
                get: { appState.isConfirmingLastDeviceLogout },
                set: { appState.isConfirmingLastDeviceLogout = $0 }
            ),
            titleVisibility: .visible
        ) {
            Button("Log Out Anyway", role: .destructive) {
                Task { await appState.logout() }
            }
            Button("Cancel", role: .cancel) {
                appState.isConfirmingLastDeviceLogout = false
            }
        } message: {
            Text("This is your only device. Without encrypted backup enabled, you'll permanently lose access to encrypted messages when you log out.")
        }
        .sheet(isPresented: Binding(
            get: { appState.activeVerification != nil },
            set: { newValue in
                if !newValue {
                    Task { await appState.dismissVerification() }
                }
            }
        )) {
            VerificationSheet()
        }
    }
}
