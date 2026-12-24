import Foundation
import QuartzCore

extension VoiceAssistant {

    /// Starts recording a speech segment: a new user turn, or more of the
    /// pending one. Each segment gets its own STT session. Call under the lock.
    func startRecordingSegment(preRoll: Data? = nil) {
        let audio = preRoll ?? joinedPreRoll()

        if pendingTurn == nil {
            pendingTurn = PendingUserTurn(
                woke: wakeLatched,
                interruptionNote: pendingInterruptionNote
            )
            pendingInterruptionNote = nil
            processingTurnIsLive = false
        }
        guard let turn = pendingTurn else {
            return
        }

        let index = turn.addSegment()
        let segmentID = nextSegmentID
        nextSegmentID += 1
        let session = makeRecognizer(
            { [weak self] score in
                self?.updatePauseScore(score, segmentID: segmentID)
            },
            { [weak self, weak turn] in
                guard let turn else {
                    return
                }
                self?.handleWordReceived(turn: turn, segmentIndex: index)
            }
        )
        let segment = RecognizerSegment(id: segmentID, index: index, session: session)

        currentSegment = segment
        currentPauseScore = 0
        recording = audio
        speechFrames = 0
        silenceFrames = 0
        clearPreRoll()
        state = .recording
        segment.begin(preRoll: audio, sampleRate: Int(recordingSampleRate.rounded()))
    }

    /// End of speech: recognize the segment, then decide what the turn
    /// does next (see `evaluatePendingTurn`). Call under the lock.
    func endRecordingSegment() {
        guard let segment = currentSegment, let turn = pendingTurn else {
            enterListening()
            return
        }
        let pcm = recording
        let sampleRate = recordingSampleRate

        currentSegment = nil
        recording = Data()
        speechFrames = 0
        silenceFrames = 0
        clearPreRoll()
        state = .processing

        guard pcm.count >= Config.minimumRecordingBytes else {
            segment.cancel()
            turn.complete(segment.index, with: .empty)
            evaluatePendingTurn(turn)
            return
        }

        Task { [weak self] in
            if Config.debugTurnRecording {
                let url = URL(
                    fileURLWithPath:
                        Config.debugTurnRecordingPath
                        + "/atlas-turn-\(Int(Date().timeIntervalSince1970 * 1000)).wav"
                )
                try? writeWAV(pcm: pcm, sampleRate: Int(sampleRate), to: url)
            }
            guard let self else {
                return
            }
            let result = await self.timed("STT") {
                await segment.finish()
            }
            self.segmentFinished(turn: turn, index: segment.index, result: result)
        }
    }

    func segmentFinished(turn: PendingUserTurn, index: Int, result: SegmentResult) {
        lock.withLock {
            guard pendingTurn === turn else {
                return
            }
            turn.complete(index, with: result)
            evaluatePendingTurn(turn)
        }
    }

    private func updatePauseScore(_ score: Double, segmentID: Int) {
        lock.withLock {
            guard currentSegment?.id == segmentID else {
                return
            }
            currentPauseScore = score
        }
    }

    /// A word arrived from STT. Words keep an open conversation alive, and
    /// the first word of a continuation voids the attempt on hold (its reply
    /// is now for an incomplete request).
    private func handleWordReceived(turn: PendingUserTurn, segmentIndex: Int) {
        var resetTimeout = false
        lock.withLock {
            resetTimeout = conversationActive && state == .recording
            guard pendingTurn === turn,
                segmentIndex >= turn.attemptSegmentCount,
                let attempt = turn.attempt,
                attempt.isHeld,
                !attempt.voided
            else {
                return
            }
            void(attempt, of: turn)
        }
        if resetTimeout {
            resetConversationTimeout()
        }
    }

    func timed<T>(
        _ label: String,
        _ action: () async throws -> T
    ) async rethrows -> T {
        let startedAt = CACurrentMediaTime()
        let result = try await action()
        let elapsed = CACurrentMediaTime() - startedAt

        Log.timing(
            "\(label): "
                + "\(String(format: "%.3f", elapsed)) s"
        )

        return result
    }
}
