import Foundation
import QuartzCore

private enum ReleaseGate<T> {
    case stale
    case held
    case passed(T)
}

extension VoiceAssistant {

    // MARK: - Turn audio

    /// Synthesizes `text` and plays it for `turn`. Waits while the turn is on
    /// hold; throws CancellationError once the turn is stale.
    func speak(
        _ text: String,
        purpose: PlaybackPurpose,
        turn: TurnContext,
        onStart: (@Sendable () -> Void)? = nil
    ) async throws {
        let pcm = try await playback.synthesize(text) { [weak self] in
            self?.isCurrentTurn(turn) ?? false
        }
        try await whenReleased(turn) {
            startPlayback(pcm, purpose: purpose, turn: turn, onStart: onStart)
        }
    }

    /// A filler never waits: it's dropped if the turn is on hold or has
    /// already started responding.
    func speakFiller(_ text: String, turn: TurnContext) async {
        guard let pcm = try? await playback.synthesize(text, isCurrent: { [weak self] in
            self?.isCurrentTurn(turn) ?? false
        }) else {
            return
        }
        lock.withLock {
            guard isCurrentTurn(turn), !turn.isHeld, !turn.utteranceStarted,
                state == .processing
            else {
                return
            }
            startPlayback(pcm, purpose: .thinkingFiller, turn: turn, onStart: nil)
        }
    }

    /// Runs `body` under the lock once `turn` is current and not on hold.
    /// The check and `body` are atomic with respect to the audio handler,
    /// so nothing plays or runs after new speech has put the turn on hold.
    @discardableResult
    func whenReleased<T>(
        _ turn: TurnContext,
        _ body: () throws -> T
    ) async throws -> T {
        while true {
            await turn.waitUntilReleased()
            try Task.checkCancellation()
            let gate: ReleaseGate<T> = try lock.withLock {
                guard isCurrentTurn(turn) else {
                    return .stale
                }
                guard !turn.isHeld else {
                    return .held
                }
                return .passed(try body())
            }
            switch gate {
            case .stale:
                throw CancellationError()
            case .held:
                continue
            case .passed(let value):
                return value
            }
        }
    }

    /// Atlas audibly starts responding to `turn` (first reply audio or a
    /// tool cue). From here on, new speech interrupts instead of continuing
    /// the user's turn. Call under the lock.
    func markUtteranceStarted(_ turn: TurnContext) {
        guard !turn.utteranceStarted else {
            return
        }
        turn.utteranceStarted = true
        turn.onUtteranceStarted?()
        turn.onUtteranceStarted = nil
        if pendingTurn?.attempt === turn {
            pendingTurn = nil
        }
        if turn.kind == .proactive {
            speakingStartedAt = now()
        }
    }

    /// Call under the lock, with the turn current and not on hold.
    func startPlayback(
        _ pcm: Data,
        purpose: PlaybackPurpose,
        turn: TurnContext,
        onStart: (@Sendable () -> Void)?
    ) {
        guard state != .recording else {
            return
        }
        if purpose != .thinkingFiller {
            markUtteranceStarted(turn)
            speakingTurn = turn
        }
        let wasSpeaking = state == .speaking
        currentPlaybackPurpose = purpose
        state = .speaking
        if !wasSpeaking {
            speechFrames = 0
            silenceFrames = 0
        }
        queuedAudioBuffers += 1
        let epoch = playbackEpoch
        if conversationActive {
            conversationTimeoutWorkItem?.cancel()
            conversationTimeoutWorkItem = nil
        }

        satellite.enqueue(pcm: pcm, onStart: onStart) { [weak self] _ in
            DispatchQueue.global(qos: .userInitiated).async {
                self?.bufferFinished(purpose: purpose, epoch: epoch)
            }
        }
    }

    func bufferFinished(purpose: PlaybackPurpose, epoch: Int) {
        lock.withLock {
            // Completions of buffers dropped by a flush are stale.
            guard epoch == playbackEpoch else {
                return
            }
            queuedAudioBuffers = max(0, queuedAudioBuffers - 1)

            guard queuedAudioBuffers == 0 else {
                return
            }

            currentPlaybackPurpose = nil

            guard state == .speaking else {
                return
            }

            speechFrames = 0
            silenceFrames = 0

            // The turn is still working (filler done, between sentences, or
            // running tools): wait for it rather than reopening the mic.
            if let turn = activeTurn, !turn.finished {
                state = .processing
                return
            }

            speakingTurn = nil
            enterListening()
        }
    }

    /// Back to idle listening after a turn or playback ends normally.
    /// Call under the lock.
    func enterListening() {
        if let profileID = pendingNameQuestion {
            pendingNameQuestion = nil
            if conversationActive, !shouldEndConversationAfterSpeech {
                askForName(profileID: profileID)
                return
            }
        }
        state = .listening
        speechFrames = 0
        silenceFrames = 0
        if shouldEndConversationAfterSpeech {
            shouldEndConversationAfterSpeech = false
            lifecycleQueue.async { [weak self] in
                self?.endConversation()
            }
        } else if conversationActive {
            lifecycleQueue.async { [weak self] in
                self?.resetConversationTimeout()
            }
        }
    }

    /// Drops everything queued on the satellite. Call under the lock.
    func flushPlayback() {
        playbackEpoch += 1
        queuedAudioBuffers = 0
        currentPlaybackPurpose = nil
        speakingTurn = nil
        satellite.interruptPlayback()
    }

    func nextThinkingFiller() -> String {
        lock.withLock {
            let choices = Config.thinkingFillers.filter {
                $0 != lastThinkingFiller
            }

            let filler =
                (choices.isEmpty
                ? Config.thinkingFillers
                : choices).randomElement()!

            lastThinkingFiller = filler
            return filler
        }
    }

    /// Plays the cue for a tool batch, if it has one. An audible cue counts
    /// as Atlas responding. Waits while the turn is on hold (so no tool runs
    /// while the user is still talking); throws once the turn is stale.
    func playToolCue(for toolName: String?, turn: TurnContext) async throws {
        try await whenReleased(turn) {
            var played = false
            if settings.verboseToolCalling, let toolName {
                played =
                    soundEffects.play(
                        "tool_\(toolName)",
                        volume: Config.speakingVolume
                    ) || played
            }
            if settings.enableToolCallSfx {
                played = soundEffects.play("tool_call") || played
            }
            if played {
                markUtteranceStarted(turn)
            }
        }
    }

    // MARK: - Scheduled speech

    /// Claims the speaker for a reminder or announcement. Returns the
    /// playback epoch, or nil if Atlas is busy.
    func beginScheduledSpeech() -> Int? {
        let epoch = lock.withLock { () -> Int? in
            guard state == .listening, queuedAudioBuffers == 0, pendingTurn == nil
            else {
                return nil
            }
            if let turn = activeTurn, !turn.finished {
                return nil
            }

            state = .speaking
            currentPlaybackPurpose = .scheduledSpeech
            speechFrames = 0
            silenceFrames = 0
            queuedAudioBuffers = 1
            speakingStartedAt = now()
            return playbackEpoch
        }
        if epoch != nil {
            cancelConversationTimeout()
        }
        return epoch
    }

    func speakScheduled(
        _ text: String,
        onStarted: @escaping @Sendable () async -> Void
    ) async throws -> SpeechPlaybackOutcome {
        let pcm = try await playback.synthesize(text)

        guard let epoch = beginScheduledSpeech() else {
            return .notStarted
        }
        await onStarted()
        // So the user can ask about what Atlas just said.
        lock.withLock {
            if conversationActive {
                history.append(Message(role: "assistant", content: text))
                trimHistory()
            }
        }

        return await withCheckedContinuation { continuation in
            let started = lock.withLock { () -> Bool in
                guard epoch == playbackEpoch, state == .speaking else {
                    return false
                }
                satellite.enqueue(pcm: pcm, onStart: nil) { [weak self] played in
                    DispatchQueue.global(qos: .userInitiated).async {
                        self?.bufferFinished(purpose: .scheduledSpeech, epoch: epoch)
                        continuation.resume(returning: played ? .completed : .interrupted)
                    }
                }
                return true
            }
            if !started {
                continuation.resume(returning: .interrupted)
            }
        }
    }

    func startNotificationCoordinator() {
        notificationCoordinator = NotificationCoordinator(
            toolServer: toolServer,
            pollInterval: Config.speechPollIntervalSeconds,
            repeatInterval: Config.reminderRepeatIntervalSeconds,
            deliveryContext: { [weak self] in
                self?.scheduledSpeechDeliveryContext()
            },
            deliver: { [weak self] speech, number, wasConversationActive, onStarted in
                guard let self else {
                    return .notStarted
                }

                let spokenText = try await self.llm.generateScheduledSpeech(
                    text: speech.text,
                    kind: speech.kind,
                    announcementNumber: number,
                    isConversationInterruption: wasConversationActive
                )

                guard !spokenText.isEmpty else {
                    return .failed
                }
                return try await self.speakScheduled(
                    spokenText,
                    onStarted: { [weak self] in
                        guard let self else {
                            return
                        }

                        let effectName: String
                        switch speech.kind {
                        case .reminder:
                            effectName = "reminder"
                        case .announcement:
                            effectName = "announcement"
                        }
                        self.soundEffects.play(effectName)
                        Log.system(
                            "[\(speech.kind.rawValue) \(number)] "
                                + speech.text
                        )
                        Log.transcript("Atlas: \(spokenText)")

                        if speech.kind == .reminder,
                            !wasConversationActive
                        {
                            self.beginReminderConversation()
                        }

                        await onStarted()
                    }
                )
            }
        )

        Task {
            await notificationCoordinator?.start()
        }
    }

    func scheduledSpeechDeliveryContext() -> Bool? {
        lock.withLock {
            guard state == .listening, queuedAudioBuffers == 0, pendingTurn == nil else {
                return nil
            }

            return conversationActive
        }
    }

    /// The user is talking, or Atlas hasn't answered them yet.
    func hasActiveUserTurn() -> Bool {
        lock.withLock {
            state == .recording || pendingTurn != nil
        }
    }
}
