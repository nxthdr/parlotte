import Foundation
import ParlotteSDK

/// A voice message being recorded or sent.
public struct VoiceDraft {
    let id = UUID()
    public let place: ComposerPlace
    public internal(set) var durationMs: UInt64 = 0
    /// The latest levels, from 0 to 1.
    public internal(set) var levels: [Float] = []
    public internal(set) var isSending = false
    /// Why it couldn't be sent; it can be tried again.
    public internal(set) var problem: String?

    static let shownLevels = 200
    static let shortestMs: UInt64 = 500
}

extension AppState {
    /// Start recording a voice message, once the user allows it.
    public func startRecording(in place: ComposerPlace = .room) async {
        guard selectedRoomId != nil, voiceDraft == nil, place == .room || thread != nil else { return }
        audioPlayer.stop()
        let draft = VoiceDraft(place: place)
        let recorder = VoiceRecorder(source: makeSoundSource())
        voiceDraft = draft
        voiceRecorder = recorder
        self[composer: place].problem = nil
        do {
            try await recorder.start(onLevel: { durationMs, level in
                Task { @MainActor [weak self] in self?.heard(level, durationMs: durationMs, id: draft.id) }
            }, onEnd: { [weak self] in
                // What was recorded can still be sent.
                if self?.voiceDraft?.id == draft.id { self?.voiceDraft?.problem = "The microphone stopped working." }
            })
            // Given up while macOS was asking.
            if voiceDraft?.id != draft.id { recorder.cancel() }
        } catch {
            guard voiceDraft?.id == draft.id else { return }
            cancelRecording()
            self[composer: place].problem = (error as? RecordingError)?.message ?? "Recording didn't work."
        }
    }

    public func cancelRecording() {
        voiceDraft = nil
        voiceRecorder?.cancel()
        voiceRecorder = nil
        finishedRecording = nil
    }

    /// Stop recording and send it. If that fails it's kept, to try again.
    /// Returns whether it was sent.
    @discardableResult
    public func sendRecording(replyingTo eventId: String? = nil) async -> Bool {
        guard let client, let roomId = selectedRoomId, let draft = voiceDraft, !draft.isSending else { return false }
        if let recorder = voiceRecorder {
            finishedRecording = try? recorder.finish()
            voiceRecorder = nil
        }
        guard let recording = finishedRecording, recording.durationMs >= VoiceDraft.shortestMs else {
            cancelRecording()
            self[composer: draft.place].problem = "That was too short to send."
            return false
        }
        voiceDraft?.durationMs = recording.durationMs
        voiceDraft?.isSending = true
        voiceDraft?.problem = nil
        let root = draft.place == .thread ? thread?.rootEventId : nil
        do {
            _ = try await client.sendVoiceMessage(
                roomId: roomId, thread: root, inReplyTo: eventId, recording: recording.data,
                durationMs: recording.durationMs, waveform: recording.levels
            )
            guard voiceDraft?.id == draft.id else { return true }
            cancelRecording()
            if root == nil { returnToLatest() }
            return true
        } catch {
            guard voiceDraft?.id == draft.id else {
                // They went elsewhere since.
                showProblem("The voice message couldn't be sent.")
                return false
            }
            voiceDraft?.isSending = false
            voiceDraft?.problem = "It couldn't be sent. Try again?"
            return false
        }
    }

    private func heard(_ level: Float, durationMs: UInt64, id: UUID) {
        guard voiceDraft?.id == id, voiceRecorder != nil else { return }
        voiceDraft?.durationMs = durationMs
        voiceDraft?.levels.append(level)
        if let count = voiceDraft?.levels.count, count > VoiceDraft.shownLevels { voiceDraft?.levels.removeFirst() }
    }
}
