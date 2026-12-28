#if DEBUG
import AVFoundation

/// Stands in for the microphone in tests: a tone that rises and falls.
final class TestTone: SoundSource {
    private var timer: (any DispatchSourceTimer)?

    func start(
        onSound: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @MainActor () -> Void
    ) async throws {
        // Not what is recorded, as with most microphones.
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "test tone"))
        nonisolated(unsafe) var time = 0
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler { @Sendable in onSound(Self.tone(at: &time, format: format)) }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    /// The next 50 ms.
    nonisolated static func tone(at time: inout Int, format: AVAudioFormat) -> AVAudioPCMBuffer {
        let count = Int(format.sampleRate / 20)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for index in 0..<count {
            let seconds = Float(time + index) / Float(format.sampleRate)
            let volume = 0.02 + 0.4 * pow(sin(.pi * seconds * 0.7), 2) * pow(sin(.pi * seconds * 2.3), 2)
            for channel in 0..<Int(format.channelCount) {
                buffer.floatChannelData![channel][index] = volume * sin(2 * .pi * 440 * seconds)
            }
        }
        time += count
        return buffer
    }
}

extension AppState {
    /// No microphone and no sound, for tests in the background.
    public func useTestSound() {
        makeSoundSource = { TestTone() }
        audioPlayer.isMuted = true
    }
}
#endif
