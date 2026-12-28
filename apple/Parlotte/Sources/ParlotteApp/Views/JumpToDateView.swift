import ParlotteLib
import SwiftUI

/// Pick a day to go to in the open room.
struct JumpToDateView: View {
    @Environment(AppState.self) private var appState
    @State private var date: Date

    init(date: Date) { _date = State(initialValue: date) }

    var body: some View {
        VStack(spacing: Spacing.lg) {
            Text("Jump to Date")
                .font(.system(size: 15, weight: .semibold))

            DatePicker("Date", selection: $date, in: ...Date(), displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()

            HStack {
                Button("Cancel") { appState.jumpDate = nil }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Jump") {
                    appState.jumpDate = nil
                    Task { await appState.jumpToDate(date) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(Spacing.xl)
        .fixedSize()
    }
}

/// Shown while the place to jump to is loading.
struct JumpingIndicator: View {
    var body: some View {
        HStack(spacing: Spacing.sm) {
            ProgressView().controlSize(.small)
            Text("Loading that part of the conversation…")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AppColor.textSecondary)
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .background(AppColor.surfaceRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(AppColor.border))
        .padding(.top, Spacing.md)
    }
}

/// Points out the message that was jumped to. A view of its own, so that the
/// messages themselves aren't updated when this changes.
struct JumpHighlight: View {
    @Environment(AppState.self) private var appState
    let eventId: String

    var body: some View {
        let isShown = !eventId.isEmpty && appState.highlightedEventId == eventId
        RoundedRectangle(cornerRadius: Radius.sm)
            .fill(AppColor.accent.opacity(isShown ? 0.22 : 0))
            .animation(.easeOut(duration: 0.4), value: isShown)
    }
}
