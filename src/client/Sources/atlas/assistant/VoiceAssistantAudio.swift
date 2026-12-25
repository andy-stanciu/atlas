import Foundation
import QuartzCore

extension VoiceAssistant {

    /// `samples` is the speech channel (recorded and sent to STT); `vad` is
    /// the channel used for the energy-based voice-activity decisions.
    func handleAudio(samples: UnsafePointer<Float>, vad: UnsafePointer<Float>, count: Int) {
        guard count > 0 else {
            return
        }

        let rmsValue = rms(vad, count: count)
        let peakValue = peak(vad, count: count)
        let voiced =
            rmsValue >= Config.speechThreshold
            || peakValue >= Config.speechPeakThreshold

        if Config.debugAudioLevels {
            micDebugFrames += 1
            micDebugMaxRMS = max(micDebugMaxRMS, rmsValue)
            micDebugMaxPeak = max(micDebugMaxPeak, peakValue)
            if micDebugFrames >= 100 {
                Log.system(
                    String(
                        format:
                            "mic levels: max rms %.4f (thr %.3f), "
                            + "max peak %.4f (thr %.3f)",
                        Double(micDebugMaxRMS),
                        Double(Config.speechThreshold),
                        Double(micDebugMaxPeak),
                        Double(Config.speechPeakThreshold)
                    )
                )
                micDebugFrames = 0
                micDebugMaxRMS = 0
                micDebugMaxPeak = 0
            }
        }

        let pcm = floatToPCM16(samples, count: count)
        let vadPCM = Config.persistentLogMode ? floatToPCM16(vad, count: count) : Data()

        lock.lock()
        defer {
            lock.unlock()
        }

        switch state {
        case .listening:
            appendToPreRoll(pcm, vad: vadPCM)
            speechFrames = voiced ? speechFrames + 1 : 0

            if speechFrames >= Config.startSpeechFrames {
                startRecordingSegment()
                Log.blank()
                Log.system("Listening...", terminator: "")
            }

        case .recording:
            recording.append(pcm)
            recordingVAD.append(vadPCM)
            pendingTurn?.speakerStreams.last?.append(pcm)
            currentSegment?.append(pcm, sampleRate: Int(recordingSampleRate.rounded()))

            if voiced {
                silenceFrames = 0
            } else {
                silenceFrames += 1
            }

            if wakeReplayFrames > 0 {
                wakeReplayFrames -= 1
                break
            }

            let reachedFallbackSilence = silenceFrames >= Config.endSilenceFrames
            let reachedSpeculativeSilence =
                Config.speculativeEndpointingEnabled
                && silenceFrames >= Config.speculativeEarlySilenceFrames
                && currentPauseScore >= Config.speculativePauseScoreThreshold

            if reachedSpeculativeSilence, !reachedFallbackSilence {
                Log.endpoint(
                    String(
                        format: "early trigger: pause score %.2f after %d silence frames (%.0fms)",
                        currentPauseScore,
                        silenceFrames,
                        Double(silenceFrames) * Config.audioFrameMilliseconds
                    )
                )
            } else if reachedFallbackSilence {
                Log.endpoint(
                    String(
                        format:
                            "fallback trigger: pause score %.2f never reached %.2f (%d silence frames, %.0fms)",
                        currentPauseScore,
                        Config.speculativePauseScoreThreshold,
                        silenceFrames,
                        Double(silenceFrames) * Config.audioFrameMilliseconds
                    )
                )
            }

            if reachedFallbackSilence || reachedSpeculativeSilence {
                endRecordingSegment()
            }

        case .processing, .speaking:
            appendToPreRoll(pcm, vad: vadPCM)
            speechFrames = voiced ? speechFrames + 1 : 0
            reactToSpeechWhileBusy()
        }
    }

    /// The user is talking while Atlas is working on or speaking a response.
    /// Call under the lock.
    ///
    /// - Before Atlas starts responding to the user's turn (thinking, or only
    ///   a filler playing), it's a continuation: the attempt is put on hold
    ///   and the new speech becomes another segment of the same turn.
    /// - Once Atlas has started responding (reply audio or a tool cue), it's
    ///   an immediate barge-in: no grace period, and a new turn.
    /// - When Atlas spoke unprompted (reminder, announcement, proactive
    ///   question), the barge-in waits out a short grace period.
    private func reactToSpeechWhileBusy() {
        let purpose = state == .speaking ? currentPlaybackPurpose : nil
        let turn = activeTurn.flatMap { $0.finished ? nil : $0 }
        let proactiveSpeech =
            purpose?.hasInterruptGracePeriod == true
            || (turn?.kind == .proactive && turn?.utteranceStarted == true)

        if proactiveSpeech {
            guard speechFrames >= Config.interruptSpeechFrames,
                now() - speakingStartedAt >= Config.interruptGracePeriodSeconds
            else {
                return
            }
            bargeIn()
            return
        }

        if turn?.utteranceStarted == true || purpose == .response {
            guard speechFrames >= Config.interruptSpeechFrames else {
                return
            }
            bargeIn()
            return
        }

        if let turn, turn.kind == .proactive {
            // Atlas was about to speak unprompted; the user comes first.
            guard speechFrames >= Config.startSpeechFrames else {
                return
            }
            supersede(turn)
            startRecordingSegment()
            Log.blank()
            Log.system("Listening...", terminator: "")
            return
        }

        guard speechFrames >= Config.startSpeechFrames else {
            return
        }
        if purpose == .thinkingFiller {
            flushPlayback()
        }
        if let attempt = pendingTurn?.attempt, !attempt.voided {
            attempt.hold()
        }
        startRecordingSegment()
        Log.blank()
        Log.system("Still listening...", terminator: "")
    }

    /// Cuts Atlas off and starts a new turn. Call under the lock.
    private func bargeIn() {
        let interrupted =
            speakingTurn
            ?? activeTurn.flatMap { $0.utteranceStarted ? $0 : nil }

        if let turn = activeTurn {
            supersede(turn)
        }
        if let interrupted, interrupted.kind == .user {
            recordInterruptedHistory(interrupted)
            pendingInterruptionNote = SystemPrompts.userInterruptedInstruction
        }

        flushPlayback()
        shouldEndConversationAfterSpeech = false
        conversationTimeoutWorkItem?.cancel()
        conversationTimeoutWorkItem = nil
        startRecordingSegment()

        Log.blank()
        Log.system("Interrupted. Listening...", terminator: "")
    }

    func handleSatelliteDisconnect() {
        lock.withLock {
            abandonTurns()
            playbackEpoch += 1
            queuedAudioBuffers = 0
            currentPlaybackPurpose = nil
            speakingTurn = nil
            state = .listening
            processingTurnIsLive = false
            recording = Data()
            recordingVAD = Data()
            speechFrames = 0
            silenceFrames = 0
            clearPreRoll()
            wakeReplayFrames = 0
        }
        if lock.withLock({ conversationActive }) {
            armConversationTimeoutIfNeeded()
        }
    }

    func appendToPreRoll(_ pcm: Data, vad: Data) {
        let maxBytes = Int(
            recordingSampleRate
                * Double(Config.preRollMilliseconds)
                / 1_000
                * 2
        )

        preRollBuffers.append((pcm, vad))
        preRollBytes += pcm.count

        while preRollBytes > maxBytes, !preRollBuffers.isEmpty {
            let removed = preRollBuffers.removeFirst()
            preRollBytes -= removed.speech.count
        }
    }

    func joinedPreRoll() -> (speech: Data, vad: Data) {
        preRollBuffers.reduce(into: (Data(), Data())) { result, buffer in
            result.0.append(buffer.speech)
            result.1.append(buffer.vad)
        }
    }

    func clearPreRoll() {
        preRollBuffers.removeAll(keepingCapacity: true)
        preRollBytes = 0
    }

    func rms(
        _ samples: UnsafePointer<Float>,
        count: Int
    ) -> Float {
        var sum: Float = 0

        for index in 0..<count {
            sum += samples[index] * samples[index]
        }

        return sqrt(sum / Float(count))
    }

    func peak(
        _ samples: UnsafePointer<Float>,
        count: Int
    ) -> Float {
        var value: Float = 0

        for index in 0..<count {
            value = max(value, abs(samples[index]))
        }

        return value
    }

    func floatToPCM16(
        _ samples: UnsafePointer<Float>,
        count: Int
    ) -> Data {
        var data = Data(capacity: count * 2)

        for index in 0..<count {
            let clipped = max(-1, min(1, samples[index]))
            var value = Int16(
                clipped * Float(Int16.max)
            ).littleEndian

            withUnsafeBytes(of: &value) {
                data.append(contentsOf: $0)
            }
        }

        return data
    }
}
