import AppKit
import ParlotteLib
import ParlotteSDK
import SwiftUI

/// The account's sessions: rename them, sign out the others.
struct SessionsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var editingDeviceId: String?
    @State private var editingName = ""

    private var state: DevicesState { appState.devices }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Sessions")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                if state.isLoading || state.isWorking {
                    ProgressView().controlSize(.small)
                }
                Button { refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppColor.textSecondary)
                .help("Refresh")
                .accessibilityLabel("Refresh")
                .disabled(state.isLoading)
            }
            .padding(Spacing.lg)

            Divider().opacity(0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.lg) {
                    if let error = state.errorMessage {
                        ErrorText(error)
                    }
                    if let list = state.list {
                        if list.contains(where: { $0.isCurrent && !$0.isVerified }) {
                            Text("This session isn't verified, so it can't check whether your others are.")
                                .font(.system(size: 11))
                                .foregroundStyle(AppColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(list, id: \.deviceId) { row($0) }
                    } else if state.errorMessage == nil {
                        Text("Loading your sessions…")
                            .font(.messageBody)
                            .foregroundStyle(AppColor.textSecondary)
                    }
                }
                .padding(Spacing.lg)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider().opacity(0.5)

            HStack {
                if state.others.count > 1 {
                    Button("Sign Out All Others…", role: .destructive) {
                        appState.requestSignOutOfOthers()
                    }
                    .disabled(state.isWorking)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(Spacing.lg)
        }
        .frame(width: 460, height: 480)
        .task { await appState.refreshDevices() }
        // The user may be back from signing out a session in the browser.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
        .onDisappear { appState.cancelSignOut() }
        .sheet(isPresented: Binding(
            get: { appState.devices.signOut != nil },
            set: { if !$0 { appState.cancelSignOut() } }
        )) {
            SignOutSheet()
                .environment(appState)
        }
    }

    private func refresh() {
        Task { await appState.refreshDevices() }
    }

    @ViewBuilder
    private func row(_ device: DeviceInfo) -> some View {
        HStack(alignment: .top, spacing: Spacing.md) {
            Image(systemName: device.isVerified ? "checkmark.shield.fill" : "shield")
                .font(.system(size: 18))
                .foregroundStyle(device.isVerified ? AppColor.online : AppColor.textTertiary)
                .frame(width: 24)
                .help(device.isVerified ? "Verified" : "Not verified")
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Spacing.xxs) {
                if editingDeviceId == device.deviceId {
                    HStack {
                        TextField("Session name", text: $editingName)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { save(device) }
                        Button("Save") { save(device) }
                            .disabled(trimmedName.isEmpty || state.isWorking)
                        Button("Cancel") { editingDeviceId = nil }
                    }
                } else {
                    HStack(spacing: Spacing.sm) {
                        Text(device.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Button {
                            editingName = device.displayName ?? ""
                            editingDeviceId = device.deviceId
                        } label: {
                            Image(systemName: "pencil")
                                .font(.caption)
                                .foregroundStyle(AppColor.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .help("Rename")
                        .accessibilityLabel("Rename \(device.name)")
                    }
                }

                Text(details(device))
                    .font(.system(size: 11))
                    .foregroundStyle(AppColor.textSecondary)

                Text(device.deviceId)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(AppColor.textTertiary)
                    .textSelection(.enabled)
            }

            Spacer(minLength: Spacing.sm)

            if !device.isCurrent {
                Button("Sign Out…", role: .destructive) {
                    appState.requestSignOut(deviceIds: [device.deviceId])
                }
                .disabled(state.isWorking)
            }
        }
    }

    private func details(_ device: DeviceInfo) -> String {
        let verified = device.isVerified ? "Verified" : "Not verified"
        if device.isCurrent { return "This session · \(verified)" }
        guard let ms = device.lastSeenTs else { return "Never seen · \(verified)" }
        // The server's clock may be a little ahead of ours: no "in 2 seconds".
        let seen = min(Date(timeIntervalSince1970: Double(ms) / 1000), .now)
        return "Last seen \(seen.formatted(.relative(presentation: .named))) · \(verified)"
    }

    private var trimmedName: String { editingName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save(_ device: DeviceInfo) {
        guard !trimmedName.isEmpty else { return }
        Task {
            if await appState.renameDevice(deviceId: device.deviceId, name: trimmedName) {
                editingDeviceId = nil
            }
        }
    }
}

/// One sheet for the whole sign-out: are you sure, then whatever proof the
/// server asks for.
private struct SignOutSheet: View {
    @Environment(AppState.self) private var appState

    @State private var password = ""
    @State private var hasOpenedPage = false
    @FocusState private var isPasswordFocused: Bool

    private var isWorking: Bool { appState.devices.isWorking }

    var body: some View {
        if let request = appState.devices.signOut {
            VStack(alignment: .leading, spacing: Spacing.lg) {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(title(request))
                        .font(.system(size: 16, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(explanation(request))
                        .font(.system(size: 12))
                        .foregroundStyle(AppColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                switch request.step {
                case .confirm:
                    EmptyView()
                case .password:
                    SecureField("Password", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .focused($isPasswordFocused)
                        .onSubmit(submitPassword)
                        .onAppear { isPasswordFocused = true }
                        .disabled(isWorking)
                case .browser(let url, _), .accountPage(let url):
                    // Shown so the user can tell where they're being sent.
                    Text(url.host() ?? url.absoluteString)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(AppColor.textSecondary)
                    Button {
                        NSWorkspace.shared.open(url)
                        hasOpenedPage = true
                    } label: {
                        Label(hasOpenedPage ? "Reopen in Browser" : "Open in Browser", systemImage: "safari")
                    }
                }

                if let error = request.errorMessage {
                    ErrorText(error)
                }

                HStack(spacing: Spacing.sm) {
                    Button("Cancel", role: .cancel) { appState.cancelSignOut() }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    if isWorking {
                        ProgressView().controlSize(.small)
                    }
                    actionButton(request)
                        // Return shouldn't answer "are you sure?".
                        .keyboardShortcut(request.step == .confirm ? nil : .defaultAction)
                }
            }
            .padding(Spacing.xxl)
            .frame(width: 400)
        }
    }

    @ViewBuilder
    private func actionButton(_ request: SignOutRequest) -> some View {
        switch request.step {
        case .confirm:
            Button("Sign Out", role: .destructive) { Task { await appState.confirmSignOut() } }
                .disabled(isWorking)
        case .password:
            Button("Sign Out", role: .destructive, action: submitPassword)
                .disabled(isWorking || password.isEmpty)
        case .browser:
            Button("Continue") { Task { await appState.finishSignOutInBrowser() } }
                .disabled(isWorking || !hasOpenedPage)
        case .accountPage:
            Button("Done") {
                appState.cancelSignOut()
                Task { await appState.refreshDevices() }
            }
            .disabled(!hasOpenedPage)
        }
    }

    private func submitPassword() {
        let entered = password
        password = ""
        Task {
            await appState.submitSignOutPassword(entered)
            isPasswordFocused = true
        }
    }

    private func title(_ request: SignOutRequest) -> String {
        guard request.devices.count == 1, let device = request.devices.first else {
            return "Sign out \(request.devices.count) other sessions?"
        }
        return "Sign out “\(device.name)”?"
    }

    private func explanation(_ request: SignOutRequest) -> String {
        switch request.step {
        case .confirm:
            return request.devices.count == 1
                ? "It will need to sign in again to use your account."
                : "Every session but this one will need to sign in again to use your account."
        case .password:
            return "Enter your account password to confirm."
        case .browser:
            return "Your server needs you to confirm in the browser. Come back here and press Continue once you have."
        case .accountPage:
            return "Your account's sessions are managed on its website. Sign out there, then come back here."
        }
    }
}

private struct ErrorText: View {
    let message: String

    init(_ message: String) { self.message = message }

    var body: some View {
        Text(message)
            .font(.system(size: 12))
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

private extension DeviceInfo {
    var name: String { displayName ?? "Unnamed session" }
}
