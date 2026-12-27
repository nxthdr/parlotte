import ParlotteLib
import ParlotteSDK
import SwiftUI

struct ExploreRoomsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var directory: PublicRoomDirectory?
    @State private var query = ""
    @State private var joinedRoomIds: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Explore Public Rooms")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.plain)
            }
            .padding(Spacing.lg)

            Divider()
                .opacity(0.5)

            TextField("Search by name, topic or address", text: $query)
                .textFieldStyle(.roundedBorder)
                .overlay(alignment: .trailing) {
                    if directory?.isSearching == true {
                        ProgressView()
                            .controlSize(.mini)
                            .padding(.trailing, Spacing.sm)
                    }
                }
                .padding(.horizontal, Spacing.lg)
                .padding(.vertical, Spacing.sm)

            let rooms = directory?.rooms ?? []
            if rooms.isEmpty {
                Spacer()
                if let error = directory?.errorMessage {
                    failure(error) { await directory?.search(query) }
                } else if let directory, !directory.isSearching {
                    Text(query.isEmpty ? "No public rooms found" : "No public rooms match your search")
                        .foregroundStyle(AppColor.textTertiary)
                }
                Spacer()
            } else {
                List {
                    ForEach(rooms, id: \.id) { room in
                        row(room)
                    }
                    footer
                }
                .listStyle(.plain)
            }
        }
        .frame(minWidth: 460, minHeight: 420)
        .task(id: query) {
            if directory == nil {
                joinedRoomIds = Set(appState.rooms.map(\.id))
                directory = appState.publicRoomDirectory()
            } else {
                // Search once the typing pauses.
                guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            }
            await directory?.search(query)
        }
    }

    /// The end of the list: the next page loads when it comes into view.
    @ViewBuilder
    private var footer: some View {
        if let directory {
            if let error = directory.errorMessage {
                failure(error) { await directory.loadMore() }
                    .frame(maxWidth: .infinity)
            } else if directory.hasMore {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    // Again after each page: a short one may leave this in view.
                    .task(id: directory.rooms.count) { await directory.loadMore() }
            }
        }
    }

    private func failure(_ message: String, retry: @escaping () async -> Void) -> some View {
        VStack(spacing: Spacing.sm) {
            Text(message)
                .font(.roomPreview)
                .foregroundStyle(AppColor.textSecondary)
                .multilineTextAlignment(.center)
            Button("Try Again") { Task { await retry() } }
        }
        .padding(Spacing.md)
    }

    private func row(_ room: PublicRoomInfo) -> some View {
        HStack(spacing: Spacing.md) {
            RoomAvatar(
                roomName: room.name ?? "?",
                roomId: room.id,
                isPublic: true,
                size: 32
            )

            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(room.name ?? room.id)
                    .font(.roomName)

                if let topic = room.topic, !topic.isEmpty {
                    Text(topic)
                        .font(.roomPreview)
                        .foregroundStyle(AppColor.textTertiary)
                        .lineLimit(2)
                }

                HStack(spacing: Spacing.sm) {
                    Label("\(room.memberCount)", systemImage: "person.2")
                        .font(.system(size: 10))
                        .foregroundStyle(AppColor.textTertiary)

                    if let alias = room.alias {
                        Text(alias)
                            .font(.system(size: 10))
                            .foregroundStyle(AppColor.textTertiary)
                    }
                }
            }

            Spacer()

            if joinedRoomIds.contains(room.id) {
                Text("Joined")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AppColor.textTertiary)
            } else {
                Button("Join") {
                    Task {
                        appState.errorMessage = nil
                        await appState.joinRoom(roomId: room.id)
                        if appState.errorMessage == nil { joinedRoomIds.insert(room.id) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(.vertical, Spacing.xs)
    }
}
