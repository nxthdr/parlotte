import ParlotteLib
import ParlotteSDK
import SwiftUI

struct RoomListView: View {
    @Environment(AppState.self) private var appState
    @State private var showCreateRoom = false
    @State private var showNewDM = false
    @State private var showExploreRooms = false
    @State private var showProfile = false
    @State private var showRecovery = false

    var body: some View {
        @Bindable var appState = appState

        VStack(spacing: 0) {
            // User header
            Button { showProfile = true } label: {
                HStack(spacing: Spacing.md) {
                    if let userId = appState.loggedInUserId {
                        MemberAvatar(userId: userId, size: AvatarSize.sidebarHeader)

                        VStack(alignment: .leading, spacing: Spacing.xxs) {
                            Text(appState.displayName ?? localpart(from: userId))
                                .font(.sidebarDisplayName)
                                .foregroundStyle(AppColor.textPrimary)
                                .lineLimit(1)

                            HStack(spacing: Spacing.xs) {
                                Text(serverName(from: userId))
                                    .font(.sidebarHandle)
                                    .foregroundStyle(AppColor.textTertiary)
                                    .lineLimit(1)

                                Circle()
                                    .fill(connectionDotColor)
                                    .frame(width: 6, height: 6)
                                    .help(connectionDotHelp)
                            }
                        }

                        Spacer()
                    }
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Spacing.lg)
            .padding(.vertical, Spacing.md)

            Divider()
                .opacity(0.3)

            // Room list
            List(selection: $appState.selectedRoomId) {
                let invites = appState.rooms.filter { $0.isInvited }
                let directs = appState.rooms.filter { !$0.isInvited && $0.isDirect }
                let rooms = appState.rooms.filter { !$0.isInvited && !$0.isDirect }

                if !invites.isEmpty {
                    Section("Invites") {
                        ForEach(invites, id: \.id) { room in
                            roomRow(room)
                        }
                    }
                }

                if !directs.isEmpty {
                    Section("Direct messages") {
                        ForEach(directs, id: \.id) { room in
                            roomRow(room)
                        }
                    }
                }

                Section("Rooms") {
                    if rooms.isEmpty {
                        if appState.connectionState == .connecting {
                            // Initial /sync after login hasn't returned yet — the
                            // list is empty because we haven't received it, not
                            // because the account has no rooms.
                            HStack(spacing: Spacing.sm) {
                                ProgressView().controlSize(.small)
                                Text("Connecting…")
                                    .font(.roomPreview)
                                    .foregroundStyle(AppColor.textTertiary)
                            }
                        } else {
                            Text("No rooms yet")
                                .font(.roomPreview)
                                .foregroundStyle(AppColor.textTertiary)
                        }
                    } else {
                        ForEach(rooms, id: \.id) { room in
                            roomRow(room)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            // Without a top inset the first section header ("Direct messages")
            // renders flush against the divider above and gets clipped under the
            // scroll view's top edge on initial appearance. A small margin keeps
            // it visible.
            .contentMargins(.top, Spacing.sm, for: .scrollContent)

            RecoveryNudge { showRecovery = true }

            Divider()
                .opacity(0.3)

            // Bottom action bar
            HStack(spacing: Spacing.lg) {
                Button { showCreateRoom = true } label: {
                    Image(systemName: "plus.circle")
                        .font(.body)
                        .foregroundStyle(AppColor.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Create Room")

                Button { showNewDM = true } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.body)
                        .foregroundStyle(AppColor.textSecondary)
                }
                .buttonStyle(.plain)
                .help("New Direct Message")

                Button { showExploreRooms = true } label: {
                    Image(systemName: "globe")
                        .font(.body)
                        .foregroundStyle(AppColor.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Explore Public Rooms")

                Button { Task { await appState.refreshRooms() } } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.body)
                        .foregroundStyle(AppColor.textSecondary)
                }
                .buttonStyle(.plain)

                Spacer()

                Button { Task { await appState.requestLogout() } } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.body)
                        .foregroundStyle(AppColor.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Logout")
            }
            .padding(.horizontal, Spacing.lg)
            .padding(.vertical, Spacing.md)
        }
        .sheet(isPresented: $showProfile) {
            ProfileView()
                .environment(appState)
        }
        .sheet(isPresented: $showRecovery) {
            ProfileView(opensAtRecovery: true)
                .environment(appState)
        }
        .sheet(isPresented: $showCreateRoom) {
            CreateRoomView()
                .environment(appState)
        }
        .sheet(isPresented: $showNewDM) {
            NewDirectMessageView()
                .environment(appState)
        }
        .sheet(isPresented: $showExploreRooms) {
            ExploreRoomsView()
                .environment(appState)
        }
    }

    @ViewBuilder
    private func roomRow(_ room: RoomInfo) -> some View {
        RoomRow(room: room, isSelected: room.id == appState.selectedRoomId)
            .tag(room.id)
            .listRowInsets(EdgeInsets(
                top: Spacing.xs,
                leading: Spacing.sm,
                bottom: Spacing.xs,
                trailing: Spacing.sm
            ))
            .contextMenu {
                if let mode = room.notificationMode {
                    Picker("Notifications", selection: Binding(
                        get: { mode },
                        set: { new in Task { await appState.setNotificationMode(roomId: room.id, mode: new) } }
                    )) {
                        ForEach(RoomNotificationMode.choices, id: \.self) { Text($0.label) }
                    }
                    .pickerStyle(.menu)
                }
            }
    }

    private func localpart(from userId: String) -> String {
        if userId.hasPrefix("@"), let colon = userId.firstIndex(of: ":") {
            return String(userId[userId.index(after: userId.startIndex)..<colon])
        }
        return userId
    }

    private func serverName(from userId: String) -> String {
        if let colon = userId.firstIndex(of: ":") {
            return String(userId[userId.index(after: colon)...])
        }
        return ""
    }

    // Sidebar connection dot, derived from the single `connectionState` rather
    // than re-interpreting the raw sync flags.
    private var connectionDotColor: Color {
        switch appState.connectionState {
        case .syncing: return AppColor.online
        case .connecting, .checkingSession: return AppColor.connecting
        case .offline, .loggedOut: return AppColor.offline
        }
    }

    private var connectionDotHelp: String {
        switch appState.connectionState {
        case .syncing: return "Connected"
        case .connecting, .checkingSession: return "Connecting…"
        case .offline, .loggedOut: return "Disconnected"
        }
    }
}

// MARK: - Room Row

private struct RoomRow: View {
    let room: RoomInfo
    let isSelected: Bool

    private var isMuted: Bool { room.notificationMode == .muted }

    var body: some View {
        HStack(spacing: Spacing.md) {
            RoomAvatar(
                roomName: room.displayName,
                roomId: room.id,
                isPublic: room.isPublic,
                size: AvatarSize.roomList
            )
            .presenceBadge(room.presence, size: 11, background: AppColor.sidebarBackground)

            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack {
                    Text(room.displayName)
                        .font(.roomName)
                        .foregroundStyle(isMuted ? AppColor.textSecondary : AppColor.textPrimary)
                        .lineLimit(1)

                    Spacer()

                    if isMuted {
                        Image(systemName: "bell.slash.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(AppColor.textTertiary)
                            .help("Muted")
                            .accessibilityLabel("Muted")
                    }

                    if room.isInvited {
                        Text("Invite")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, Spacing.sm)
                            .padding(.vertical, Spacing.xxs)
                            .background(AppColor.accent.opacity(0.15))
                            .foregroundStyle(AppColor.accent)
                            .clipShape(Capsule())
                    }
                }

                HStack {
                    if let topic = room.topic, !topic.isEmpty {
                        Text(topic)
                            .font(.roomPreview)
                            .foregroundStyle(AppColor.textTertiary)
                            .lineLimit(1)
                    } else {
                        Text(room.isEncrypted ? "Encrypted room" : (room.isPublic ? "Public room" : "Private room"))
                            .font(.roomPreview)
                            .foregroundStyle(AppColor.textTertiary)
                            .lineLimit(1)
                    }

                    Spacer()

                    if room.unreadCount > 0 {
                        Text("\(room.unreadCount)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, Spacing.sm)
                            .padding(.vertical, Spacing.xxs)
                            .background(AppColor.unreadBadge)
                            .clipShape(Capsule())
                    }
                }
            }
        }
        .padding(.vertical, Spacing.xs)
    }
}
