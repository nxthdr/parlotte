import ParlotteLib
import SwiftUI

/// Sidebar card suggesting to set up recovery; empty when there's no need.
struct RecoveryNudge: View {
    @Environment(AppState.self) private var appState
    let onSetUp: () -> Void

    var body: some View {
        if appState.isSuggestingRecovery {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Keep your messages safe", systemImage: "lock.shield")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AppColor.textPrimary)
                    Spacer()
                    Button { appState.dismissRecoverySuggestion() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(AppColor.textSecondary)
                            .padding(Spacing.xs)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Don't suggest this again")
                    .accessibilityLabel("Dismiss")
                }
                Text("Without a recovery key, losing this device could mean losing your encrypted messages.")
                    .font(.system(size: 11))
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Set Up Recovery…", action: onSetUp)
                    .controlSize(.small)
            }
            .padding(Spacing.md)
            .background(AppColor.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(AppColor.borderSubtle))
            .padding(.horizontal, Spacing.md)
            .padding(.bottom, Spacing.md)
        }
    }
}
