import ParlotteLib
import ParlotteSDK
import SwiftUI

/// Levels as bars, played up to `progress`.
private struct Waveform: View {
    let levels: [Float]
    var progress: Double = 0
    var color = AppColor.textTertiary

    static let barWidth: CGFloat = 3
    static let gap: CGFloat = 2

    static func width(bars: Int) -> CGFloat { CGFloat(bars) * (barWidth + gap) - gap }

    var body: some View {
        Canvas { context, size in
            for (index, level) in levels.enumerated() {
                let height = max(Self.barWidth, CGFloat(level) * size.height)
                let bar = CGRect(
                    x: CGFloat(index) * (Self.barWidth + Self.gap), y: (size.height - height) / 2,
                    width: Self.barWidth, height: height
                )
                let isPlayed = Double(index) / Double(max(levels.count, 1)) < progress
                context.fill(Path(roundedRect: bar, cornerRadius: Self.barWidth / 2), with: .color(isPlayed ? AppColor.accent : color))
            }
        }
        .accessibilityHidden(true)
    }
}

private func timeLabel(_ seconds: TimeInterval) -> String {
    Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .minuteSecond))
}

/// A voice message, or another audio file, with a button to play it.
struct AudioMessageView: View {
    @Environment(AppState.self) private var appState
    let message: MessageInfo
    let audio: AudioInfo

    /// For those that come without levels.
    private static let flat = [Float](repeating: 0, count: 48)

    private var player: AudioPlayer { appState.audioPlayer }
    private var isCurrent: Bool { player.current != nil && player.current == message.mediaSource }

    var body: some View {
        let levels = audio.waveform.isEmpty ? Self.flat : audio.waveform
        let known = Double(audio.durationMs ?? 0) / 1000
        let duration = isCurrent && player.duration > 0 ? player.duration : known
        let position = isCurrent ? player.position : 0
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if message.messageType == "audio" {
                Text(message.body)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            HStack(spacing: Spacing.sm) {
                playButton
                Waveform(levels: levels, progress: duration > 0 ? position / duration : 0)
                    .frame(width: Waveform.width(bars: levels.count), height: 26)
                    .contentShape(Rectangle())
                    .onTapGesture { point in seek(to: point.x / Waveform.width(bars: levels.count)) }
                    .help("Click to play from there")
                if position > 0 || duration > 0 {
                    Text(timeLabel(position > 0 ? position : duration))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(AppColor.textSecondary)
                        .frame(minWidth: 32, alignment: .leading)
                }
            }
            if player.failed != nil, player.failed == message.mediaSource {
                Text("This couldn't be played.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .background(AppColor.surfaceHover, in: RoundedRectangle(cornerRadius: Radius.lg))
        .padding(.vertical, Spacing.xxs)
    }

    private var playButton: some View {
        let isPlaying = isCurrent && player.isPlaying
        return Button {
            guard let source = message.mediaSource else { return }
            Task { await player.toggle(source) }
        } label: {
            ZStack {
                Circle().fill(AppColor.accent)
                if isCurrent, player.isLoading {
                    ProgressView().controlSize(.mini).tint(.white)
                } else {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 30, height: 30)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(message.mediaSource == nil || appState.voiceDraft != nil)
        .help(isPlaying ? "Pause" : "Play")
        .accessibilityLabel(isPlaying ? "Pause" : "Play \(message.messageType == "voice" ? "voice message" : message.body)")
    }

    private func seek(to fraction: Double) {
        guard let source = message.mediaSource else { return }
        Task { await player.seek(source, to: fraction) }
    }
}

/// Takes the composer's place while a voice message is recorded.
struct RecordingRow: View {
    @Environment(AppState.self) private var appState
    let draft: VoiceDraft
    @Binding var replyingTo: MessageInfo?

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Button { appState.cancelRecording() } label: {
                Image(systemName: "trash")
                    .font(.body)
                    .foregroundStyle(AppColor.textSecondary)
            }
            .buttonStyle(.plain)
            .disabled(draft.isSending)
            .help("Discard the recording")
            .accessibilityLabel("Discard the recording")

            Circle()
                .fill(.red)
                .frame(width: 8, height: 8)
                .opacity(draft.isSending || draft.problem != nil ? 0.3 : 1)
            Text(timeLabel(Double(draft.durationMs) / 1000))
                .font(.system(size: 13).monospacedDigit())

            // The latest at the right end.
            GeometryReader { geometry in
                let bars = max(0, Int(geometry.size.width / (Waveform.barWidth + Waveform.gap)))
                let levels = Array(draft.levels.suffix(bars))
                Waveform(levels: levels, color: AppColor.accent)
                    .frame(width: Waveform.width(bars: levels.count))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .frame(height: 20)

            if draft.isSending {
                ProgressView().controlSize(.small)
            } else {
                Button { 
                    let reply = replyingTo?.eventId
                    Task {
                        if await appState.sendRecording(replyingTo: reply), replyingTo?.eventId == reply { replyingTo = nil }
                    }
                 } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(AppColor.accent)
                }
                .buttonStyle(.plain)
                .help("Send the voice message")
                .accessibilityLabel("Send the voice message")
            }
        }
    }
}
