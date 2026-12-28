import AVFoundation
import ParlotteSDK

/// Plays the audio of messages, one at a time.
@Observable
@MainActor
public final class AudioPlayer {
    /// The media source of the message that is playing or paused.
    public private(set) var current: String?
    public private(set) var isPlaying = false
    public private(set) var isLoading = false
    public private(set) var position: TimeInterval = 0
    public private(set) var duration: TimeInterval = 0
    /// The one that couldn't be played.
    public private(set) var failed: String?

    /// Downloads a media source.
    @ObservationIgnored var load: (String) async -> Data? = { _ in nil }
    /// Not while recording: the microphone would pick it up.
    @ObservationIgnored var canPlay: () -> Bool = { true }
    /// For tests: no sound comes out.
    @ObservationIgnored public var isMuted = false
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var progress: Task<Void, Never>?
    /// Tells apart requests to play, to drop one that was overtaken.
    @ObservationIgnored private var request = 0

    /// Play it, or pause it if it's playing, or give up loading it.
    public func toggle(_ source: String) async {
        if current == source, let player {
            if isPlaying { pause() } else { resume(player) }
            return
        }
        if current == source, isLoading { return stop() }
        await play(source)
    }

    /// Go to a place in it, from 0 to 1, and play from there.
    public func seek(_ source: String, to fraction: Double) async {
        if current != source || player == nil { await play(source) }
        guard current == source, let player else { return }
        // Right at the end, there would be nothing to hear.
        player.currentTime = min(max(fraction, 0), 0.99) * player.duration
        position = player.currentTime
        if !isPlaying { resume(player) }
    }

    public func pause() {
        player?.pause()
        progress?.cancel()
        isPlaying = false
    }

    public func stop() {
        request += 1
        player?.stop()
        player = nil
        progress?.cancel()
        current = nil
        isPlaying = false
        isLoading = false
        position = 0
        duration = 0
        failed = nil
    }

    private func play(_ source: String) async {
        guard canPlay() else { return }
        stop()
        let request = request
        current = source
        isLoading = true
        let data = await load(source)
        let playable = await Task.detached { data.flatMap { try? playableAudio(data: $0) } }.value
        guard request == self.request else { return }
        isLoading = false
        guard let playable, let player = try? AVAudioPlayer(data: playable) else {
            current = nil
            failed = source
            return
        }
        player.volume = isMuted ? 0 : 1
        self.player = player
        duration = player.duration
        resume(player)
    }

    private func resume(_ player: AVAudioPlayer) {
        guard canPlay() else { return }
        guard player.play() else {
            failed = current
            return
        }
        failed = nil
        isPlaying = true
        progress = Task {
            while player.isPlaying, !Task.isCancelled {
                position = player.currentTime
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled else { return }
            // It's over, and starts again with the next click.
            isPlaying = false
            position = 0
        }
    }
}
