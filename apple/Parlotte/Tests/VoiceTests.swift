import AVFoundation
import Foundation
import ParlotteSDK
import Testing
@testable import ParlotteLib

/// Makes its whole sound at once.
private final class FakeSource: SoundSource {
    var seconds: Double
    var format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
    /// The other channels are silent.
    var onlyChannel: Int?
    var end: (@MainActor () -> Void)?
    var error: Error?
    var whileAsking: (@MainActor () -> Void)?
    var isRunning = false

    init(seconds: Double) { self.seconds = seconds }

    func start(
        onSound: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @MainActor () -> Void
    ) async throws {
        end = onEnd
        whileAsking?()
        if let error { throw error }
        isRunning = true
        // On another thread, as a microphone's: the main one has other tests.
        let format = format
        await Task.detached { [seconds, onlyChannel] in
            var time = 0
            for _ in 0..<Int(seconds * 20) {
                let sound = TestTone.tone(at: &time, format: format)
                for channel in 0..<Int(format.channelCount) where channel != onlyChannel ?? channel {
                    sound.floatChannelData![channel].update(repeating: 0, count: Int(sound.frameLength))
                }
                onSound(sound)
            }
        }.value
    }
    func stop() { isRunning = false }
}

@Suite("Voice messages")
@MainActor
struct VoiceTests {
    private let mock = MockMatrixClient()
    private let appState: AppState
    private let source = FakeSource(seconds: 2)

    init() {
        appState = AppState(profile: "voice-tests-\(UUID().uuidString)")
        appState.client = mock
        appState.makeSoundSource = { [source] in source }
        appState.audioPlayer.isMuted = true
        appState.selectedRoomId = "!room:example.com"
    }


    @Test("What was heard is what is sent, with its length and levels")
    func send() async throws {
        await appState.startRecording()
        await appState.sendRecording()
        let sent = try #require(mock.sendVoiceMessageCalls.first)
        #expect(abs(Int(sent.durationMs) - 2000) < 20)
        #expect(sent.waveform.count == 40 && sent.waveform.max()! > 0.7 && sent.waveform.min()! < 0.5)
        let player = try AVAudioPlayer(data: sent.recording)
        #expect(abs(player.duration - 2) < 0.02)
        #expect(appState.voiceDraft == nil && !source.isRunning)
    }

    @Test("Any kind of microphone is heard", arguments: [(1, 16000.0), (2, 48000), (4, 44100), (9, 48000)])
    func microphones(channels: AVAudioChannelCount, rate: Double) async throws {
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels)!
        source.format = AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
        source.onlyChannel = Int(channels) - 1
        await appState.startRecording()
        await appState.sendRecording()
        let sent = try #require(mock.sendVoiceMessageCalls.first)
        #expect(abs(Int(sent.durationMs) - 2000) < 20 && sent.waveform.max()! > 0.7)
    }

    @Test("If the microphone stops working the user is told, and can send what there is")
    func microphoneStops() async throws {
        await appState.startRecording()
        source.end?()
        #expect(appState.voiceDraft?.problem != nil)
        #expect(await appState.sendRecording(replyingTo: "$question"))
        #expect(mock.sendVoiceMessageCalls.map(\.inReplyTo) == ["$question"])
    }

    @Test("Opening the open room again, from a notification, keeps the recording")
    func openedAgain() async {
        appState.rooms = [RoomInfo(
            id: "!room:example.com", displayName: "R", isEncrypted: false, isPublic: false, isDirect: false,
            topic: nil, isInvited: false, unreadCount: 0
        )]
        await appState.startRecording()
        appState.openRoom("!room:example.com")
        #expect(appState.voiceDraft != nil && source.isRunning)
    }

    @Test("Nothing plays while recording")
    func noPlaybackWhileRecording() async throws {
        let recorder = VoiceRecorder(source: FakeSource(seconds: 2))
        try await recorder.start { _, _ in }
        let recording = try recorder.finish().data
        let player = appState.audioPlayer
        player.load = { [appState] _ in
            await appState.startRecording()
            return recording
        }
        await player.toggle("one")
        #expect(!player.isPlaying && appState.voiceDraft != nil)
        await player.toggle("two")
        #expect(player.current == nil)
        appState.cancelRecording()
        player.load = { _ in recording }
        await player.toggle("two")
        #expect(player.current == "two" && player.duration > 1.9)
    }

    @Test("When it can't be sent it's kept, and can be sent again")
    func retry() async {
        mock.sendVoiceMessageError = ParlotteError.Network(message: "offline")
        await appState.startRecording()
        await appState.sendRecording()
        #expect(appState.voiceDraft?.problem != nil && appState.voiceDraft?.isSending == false)
        mock.sendVoiceMessageError = nil
        await appState.sendRecording()
        #expect(mock.sendVoiceMessageCalls.count == 1 && appState.voiceDraft == nil)
    }

    @Test("A click by mistake isn't sent")
    func tooShort() async {
        source.seconds = 0.2
        await appState.startRecording()
        await appState.sendRecording()
        #expect(mock.sendVoiceMessageCalls.isEmpty && appState.voiceDraft == nil)
        #expect(appState.composer.problem != nil)
    }

    @Test("Without permission the user is told why")
    func notAllowed() async {
        source.error = RecordingError.notAllowed
        await appState.startRecording()
        #expect(appState.voiceDraft == nil && appState.composer.problem?.contains("System Settings") == true)
    }

    @Test("Leaving the room, closing the thread or logging out ends the recording", arguments: ["room", "thread", "logout"])
    func leaving(by way: String) async {
        if way == "thread" { await appState.openThread(rootEventId: "$root") }
        await appState.startRecording(in: way == "thread" ? .thread : .room)
        #expect(source.isRunning)
        switch way {
        case "room": appState.selectedRoomId = "!other:example.com"
        case "thread": appState.closeThread()
        default: await appState.logout()
        }
        #expect(appState.voiceDraft == nil && !source.isRunning)
        await appState.sendRecording()
        #expect(mock.sendVoiceMessageCalls.isEmpty)
    }

    @Test("Giving up while macOS asks for permission leaves nothing running")
    func cancelledWhileAsking() async {
        source.whileAsking = { [appState] in appState.cancelRecording() }
        await appState.startRecording()
        #expect(appState.voiceDraft == nil && !source.isRunning)
    }

    @Test("In a thread, it goes to the thread")
    func inThread() async {
        await appState.openThread(rootEventId: "$root")
        await appState.startRecording(in: .thread)
        await appState.sendRecording()
        #expect(mock.sendVoiceMessageCalls.map(\.thread) == ["$root"])
    }

    @Test("Audio that can't be played or loaded says so, and only the last one asked for plays")
    func player() async throws {
        let recorder = VoiceRecorder(source: source)
        try await recorder.start { _, _ in }
        let good = try recorder.finish().data
        let player = appState.audioPlayer
        player.load = { source in
            switch source {
            case "good": return good
            case "slow":
                // Another one is asked for while this one loads.
                await player.toggle("good")
                return good
            case "bad": return Data("OggS nonsense".utf8)
            default: return nil
            }
        }
        for source in ["bad", "missing"] {
            await player.toggle(source)
            #expect(player.failed == source && player.current == nil && !player.isLoading)
        }
        await player.toggle("slow")
        #expect(player.current == "good" && abs(player.duration - 2) < 0.02)
        await player.seek("good", to: 0.5)
        #expect(abs(player.position - 1) < 0.1)
        appState.selectedRoomId = nil
        #expect(player.current == nil && player.failed == nil)
    }
}
