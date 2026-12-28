import AVFoundation

/// Where recorded sound comes from.
@MainActor
protocol SoundSource: AnyObject, Sendable {
    /// Calls `onSound` from any thread, one call at a time, until stopped; and
    /// `onEnd` if no more will come, without having been stopped.
    func start(
        onSound: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @MainActor () -> Void
    ) async throws
    func stop()
}

enum RecordingError: Error {
    case notAllowed, noMicrophone

    var message: String {
        switch self {
        case .notAllowed: "Parlotte isn't allowed to use the microphone. You can change that in System Settings, under Privacy & Security."
        case .noMicrophone: "No microphone was found."
        }
    }
}

final class Microphone: SoundSource {
    private var engine: AVAudioEngine?
    private var observer: (any NSObjectProtocol)?
    private var restart: Task<Void, Never>?

    /// The first time, macOS asks the user for permission.
    func start(
        onSound: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @MainActor () -> Void
    ) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw RecordingError.notAllowed }
        try listen(onSound: onSound, onEnd: onEnd)
    }

    private func listen(
        onSound: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @MainActor () -> Void
    ) throws {
        let engine = AVAudioEngine()
        self.engine = engine
        // First, as starting can already change a headset's format. Return at
        // once: the engine waits for this, and must not be stopped from it.
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { @Sendable [weak self, weak engine] _ in
            Task { @MainActor in
                guard let self, let engine, self.engine === engine else { return }
                self.listenAgain(onSound: onSound, onEnd: onEnd)
            }
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // The tap crashes if its format isn't the microphone's.
        guard format.sampleRate > 0, format.channelCount > 0,
              format.sampleRate == input.inputFormat(forBus: 0).sampleRate else {
            release()
            throw RecordingError.noMicrophone
        }
        input.installTap(onBus: 0, bufferSize: 2400, format: format) { @Sendable buffer, _ in onSound(buffer) }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            release()
            throw error
        }
    }

    /// Another microphone was plugged in, or this one unplugged: go on with
    /// what there is now, which can take a moment to be ready.
    private func listenAgain(
        onSound: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @MainActor () -> Void
    ) {
        release()
        restart?.cancel()
        restart = Task {
            for _ in 0..<10 {
                if (try? listen(onSound: onSound, onEnd: onEnd)) != nil { return }
                guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }
            }
            onEnd()
        }
    }

    func stop() {
        restart?.cancel()
        release()
    }

    private func release() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }
}

/// Records speech as Opus.
final class VoiceRecorder: @unchecked Sendable {
    struct Recording: Sendable {
        /// Opus in a CAF file.
        let data: Data
        let durationMs: UInt64
        /// From 0 (silence) to 1, at least 10 a second.
        let levels: [Float]
    }

    private let source: any SoundSource
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID().uuidString).caf")
    private let lock = NSLock()
    // Under the lock: sound arrives on a thread of its own.
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    /// How much was heard on each of the microphone's channels.
    private var loudness: [Float] = []
    private var levels: [Float] = []
    private var frames: AVAudioFramePosition = 0

    init(source: any SoundSource) { self.source = source }

    /// `onLevel` gets the length so far and the latest level, on the thread
    /// the sound comes from; `onEnd` is called if the source gives up.
    @MainActor
    func start(onLevel: @escaping @Sendable (UInt64, Float) -> Void, onEnd: @escaping @MainActor () -> Void = {}) async throws {
        file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 24000,
            ],
            commonFormat: .pcmFormatFloat32, interleaved: false
        )
        do {
            try await source.start(onSound: { @Sendable [weak self] buffer in
                guard let (durationMs, level) = self?.append(buffer) else { return }
                onLevel(durationMs, level)
            }, onEnd: onEnd)
        } catch {
            cancel()
            throw error
        }
    }

    @MainActor
    func finish() throws -> Recording {
        source.stop()
        defer { cancel() }
        return try lock.withLock {
            // Closes it, writing what's left.
            file = nil
            return Recording(data: try Data(contentsOf: url), durationMs: Self.milliseconds(frames), levels: levels)
        }
    }

    @MainActor
    func cancel() {
        source.stop()
        lock.withLock { file = nil }
        try? FileManager.default.removeItem(at: url)
    }

    private func append(_ buffer: AVAudioPCMBuffer) -> (UInt64, Float)? {
        lock.withLock {
            guard let file, let mono = mono(buffer), let sound = convert(mono, to: file.processingFormat), sound.frameLength > 0,
                  (try? file.write(from: sound)) != nil else { return nil }
            frames += AVAudioFramePosition(sound.frameLength)
            let level = Self.level(of: sound)
            levels.append(level)
            return (Self.milliseconds(frames), level)
        }
    }

    /// The channel with the most sound: microphones can be on any one of an
    /// audio interface's inputs, and `AVAudioConverter` would take the first,
    /// or none.
    private func mono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let count = Int(buffer.format.channelCount), frames = Int(buffer.frameLength)
        if count == 1 { return buffer }
        guard let channels = buffer.floatChannelData,
              let format = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameCapacity) else { return nil }
        if loudness.count != count { loudness = Array(repeating: 0, count: count) }
        for channel in 0..<count {
            for frame in 0..<frames {
                let sample = channels[channel][frame * buffer.stride]
                loudness[channel] += sample * sample
            }
        }
        let loudest = loudness.indices.max { loudness[$0] < loudness[$1] } ?? 0
        mono.frameLength = buffer.frameLength
        for frame in 0..<frames { mono.floatChannelData![0][frame] = channels[loudest][frame * buffer.stride] }
        return mono
    }

    private func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: format) }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
        guard let converter, let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var isUsed = false
        // Called right away, on this thread.
        nonisolated(unsafe) let input = buffer
        let status = converter.convert(to: converted, error: nil) { _, status in
            status.pointee = isUsed ? .noDataNow : .haveData
            defer { isUsed = true }
            return isUsed ? nil : input
        }
        return status == .error ? nil : converted
    }

    private static func milliseconds(_ frames: AVAudioFramePosition) -> UInt64 { UInt64(frames) / 48 }

    /// Loudness as it's heard: 0 at -50 dB and below.
    static func level(of sound: AVAudioPCMBuffer) -> Float {
        guard let samples = sound.floatChannelData?[0], sound.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<Int(sound.frameLength) { sum += samples[index] * samples[index] }
        let decibels = 10 * log10(max(sum / Float(sound.frameLength), 1e-10))
        return min(max((decibels + 50) / 50, 0), 1)
    }
}
