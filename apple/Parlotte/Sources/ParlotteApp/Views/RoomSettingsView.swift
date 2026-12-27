import ParlotteLib
import ParlotteSDK
import SwiftUI

struct RoomSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let roomId: String

    @State private var name: String = ""
    @State private var topic: String = ""
    @State private var didInit = false
    /// The mode picked in this sheet; nil until the user picks one, so a change
    /// made on another device meanwhile still shows (and isn't undone by Save).
    @State private var pickedMode: RoomNotificationMode?

    private var room: RoomInfo? {
        appState.rooms.first { $0.id == roomId }
    }

    private var hasChanges: Bool {
        guard let room else { return false }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentTopic = room.topic ?? ""
        return (trimmedName != room.displayName && !trimmedName.isEmpty)
            || trimmedTopic != currentTopic
            || (pickedMode != nil && pickedMode != room.notificationMode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            Text("Room Settings")
                .font(.system(size: 16, weight: .semibold))

            VStack(alignment: .leading, spacing: Spacing.sm) {
                Text("Name")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AppColor.textTertiary)
                    .textCase(.uppercase)
                TextField("Room name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .font(.messageBody)
            }

            VStack(alignment: .leading, spacing: Spacing.sm) {
                Text("Topic")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AppColor.textTertiary)
                    .textCase(.uppercase)
                TextField("Room topic", text: $topic, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.messageBody)
                    .lineLimit(2...5)
            }

            if let mode = room?.notificationMode {
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    Text("Notifications")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AppColor.textTertiary)
                        .textCase(.uppercase)
                    Picker("Notifications", selection: Binding(
                        get: { pickedMode ?? mode },
                        set: { pickedMode = $0 }
                    )) {
                        ForEach(RoomNotificationMode.choices, id: \.self) { Text($0.label) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text("Applies to this room on all your devices.")
                        .font(.system(size: 11))
                        .foregroundStyle(AppColor.textTertiary)
                }
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Save") {
                    save()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!hasChanges || appState.isUpdatingRoomSettings)
            }
        }
        .padding(Spacing.xl)
        .frame(width: 380)
        .onAppear {
            guard !didInit, let room else { return }
            name = room.displayName
            topic = room.topic ?? ""
            didInit = true
        }
    }

    private func save() {
        guard let room else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentTopic = room.topic ?? ""
        let nameChanged = trimmedName != room.displayName && !trimmedName.isEmpty
        let topicChanged = trimmedTopic != currentTopic

        Task {
            if nameChanged {
                await appState.updateRoomName(roomId: roomId, name: trimmedName)
            }
            if topicChanged {
                await appState.updateRoomTopic(roomId: roomId, topic: trimmedTopic)
            }
            if let pickedMode {
                await appState.setNotificationMode(roomId: roomId, mode: pickedMode)
            }
            dismiss()
        }
    }
}
