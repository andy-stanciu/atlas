import Foundation
import QuartzCore

extension VoiceAssistant {

    // MARK: - Turn bookkeeping (call under the lock)

    /// Stops `turn` for good: it can no longer speak, run tools, or commit.
    func supersede(_ turn: TurnContext) {
        let unspokenProactive =
            turn.kind == .proactive && !turn.utteranceStarted && !turn.finished
        turn.cancel()
        if activeTurn === turn {
            activeTurn = nil
        }
        if unspokenProactive {
            speakerEnrollment.rescheduleNameRequest()
        }
    }

    /// The user added words before Atlas responded: this attempt answered an
    /// incomplete request. A new attempt will cover the whole turn.
    func void(_ attempt: TurnContext, of turn: PendingUserTurn) {
        attempt.voided = true
        supersede(attempt)
        turn.lastVoided = attempt
        Log.system("[turn \(attempt.id)] voided: the user kept talking")
        if let handle = attempt.logHandle {
            PersistentLog.saveNote(handle, "voided: the user kept talking")
        }
    }

    /// Drops the in-flight turn, any recording, and the pending user turn.
    func abandonTurns() {
        if let turn = activeTurn {
            supersede(turn)
        }
        activeTurn = nil
        currentSegment?.cancel()
        currentSegment = nil
        pendingTurn = nil
        wakeLatched = false
    }

    /// Runs when a segment of the pending turn has been recognized (or was
    /// too short), once the user has stopped talking:
    /// - an attempt on hold resumes if the new speech had no words, or is
    ///   voided and replaced if it did;
    /// - otherwise a new attempt starts over everything said so far.
    func evaluatePendingTurn(_ turn: PendingUserTurn) {
        guard pendingTurn === turn, state != .recording, turn.finishingSegments == 0 else {
            return
        }
        wakeLatched = false

        if let attempt = turn.attempt, !attempt.voided {
            if turn.hasWordsSinceAttempt {
                void(attempt, of: turn)
            } else if attempt.failed || (attempt.finished && !attempt.committed) {
                // It gave up while on hold, and there's nothing new to say.
                if activeTurn === attempt {
                    activeTurn = nil
                }
                pendingTurn = nil
                enterListening()
                return
            } else {
                attempt.release()
                Log.system("[turn \(attempt.id)] resumed: no new words")
                return
            }
        }

        guard !turn.fullTranscript.isEmpty || turn.woke else {
            let input = PendingUserTurn.combinedInput(turn.recognized)
            Task {
                PersistentLog.saveDiscarded(
                    input, transcript: "", reason: "no speech recognized")
            }
            Log.blank()
            Log.system("No speech recognized.")
            pendingTurn = nil
            enterListening()
            return
        }

        startUserAttempt(turn)
    }

    private func startUserAttempt(_ turn: PendingUserTurn) {
        let attempt = TurnContext(id: nextTurnID, kind: .user)
        nextTurnID += 1

        var input = TurnContext.AttemptInput(segmentEnd: turn.segments.count)
        if let voided = turn.lastVoided {
            let prior = voided.attemptInput
            if voided.ranTools {
                // Its tools already ran: keep that context and send the new
                // words as a follow-up instead of starting over.
                input.carriedIn = prior.carriedIn + TurnContext.completedToolRounds(voided.progress)
                input.textStartSegment = prior.segmentEnd
            } else {
                input.carriedIn = prior.carriedIn
                input.textStartSegment = prior.textStartSegment
            }
        }
        attempt.setInput(input)

        turn.attempt = attempt
        turn.attemptSegmentCount = turn.segments.count
        if let running = activeTurn, !running.finished {
            supersede(running)
        }
        activeTurn = attempt
        state = .processing
        attempt.task = Task { [weak self] in
            await self?.runUserAttempt(attempt, turn: turn)
        }
    }

    /// The attempt's task is done. Call outside the lock.
    private func settleAttempt(_ attempt: TurnContext) {
        lock.withLock {
            attempt.finished = true
            guard activeTurn === attempt, !attempt.voided else {
                return
            }
            if attempt.isHeld {
                // The user is still adding to the turn; evaluatePendingTurn
                // decides what happens next.
                attempt.failed = !attempt.committed
                return
            }
            if pendingTurn?.attempt === attempt {
                pendingTurn = nil
            }
            if state == .processing {
                enterListening()
            }
        }
    }

    // MARK: - User turns

    private func runUserAttempt(_ attempt: TurnContext, turn: PendingUserTurn) async {
        do {
            try await respondToUserTurn(attempt, turn: turn)
        } catch is CancellationError {
        } catch {
            if isCurrentTurn(attempt) {
                let nsError = error as NSError
                Log.system(
                    """

                    [pipeline error]
                    type: \(String(reflecting: type(of: error)))
                    domain: \(nsError.domain)
                    code: \(nsError.code)
                    description: \(nsError.localizedDescription)
                    """
                )
            }
        }
        settleAttempt(attempt)
    }

    private func respondToUserTurn(_ attempt: TurnContext, turn: PendingUserTurn) async throws {
        let (segments, woke, alreadyStarted, interruptionNote) = lock.withLock {
            (turn.recognized, turn.woke, turn.startedConversation, turn.interruptionNote)
        }
        let input = attempt.attemptInput
        let fullText = PendingUserTurn.joined(segments)
        var newText = PendingUserTurn.joined(segments.dropFirst(input.textStartSegment))
        if newText.isEmpty {
            newText = fullText
        }
        let speech = PendingUserTurn.combinedInput(segments)

        if input.carriedIn.isEmpty {
            Log.transcript("You: \(fullText)")
        } else {
            Log.transcript("You (continued): \(newText)")
        }

        // Wake gating: outside a conversation, only a wake word opens one.
        var startedConversation = alreadyStarted
        if lock.withLock({ conversationActive }) {
            cancelConversationTimeout()
        } else {
            guard woke || isWakeGreeting(fullText) else {
                PersistentLog.saveDiscarded(speech, transcript: fullText, reason: "no wake word")
                return
            }
            guard isCurrentTurn(attempt) else {
                throw CancellationError()
            }
            lock.withLock { turn.startedConversation = true }
            beginConversation()
            startedConversation = true
        }
        lock.withLock { processingTurnIsLive = true }

        var userText = newText
        if startedConversation, input.textStartSegment == 0 {
            userText = firstTurnText(fullText)
        }
        let wakeOnly = userText == Config.wakeGreeting

        let logHandle = PersistentLog.beginTurn()
        if let logHandle {
            PersistentLog.saveSpeech(logHandle, input: speech, transcript: fullText)
        }
        lock.withLock { attempt.logHandle = logHandle }

        let speakerResponse = await identifySpeaker(speech)
        let speakerIdentity = speakerResponse?.identity

        // Everything below has side effects: wait out any hold first.
        try await whenReleased(attempt) {}

        var trailingInstructions: [String] = []
        if let interruptionNote {
            trailingInstructions.append(interruptionNote)
        }
        if !input.carriedIn.isEmpty {
            trailingInstructions.append(SystemPrompts.userContinuedInstruction)
        }

        let preparation = lock.withLock { turn.preparation }

        if preparation.nameInstruction != nil || speakerEnrollment.isAwaitingName {
            let instruction: String
            if let resolved = preparation.nameInstruction {
                instruction = resolved
            } else {
                instruction = await speakerEnrollment.resolveNameResponse(userText: userText)
                lock.withLock { turn.preparation.nameInstruction = instruction }
            }
            try await generate(
                attempt,
                userText: userText,
                speakerInstruction: nil,
                trailingInstructions: trailingInstructions + [instruction],
                playThinkingFiller: false
            )
            return
        }

        var shouldRequestName = preparation.shouldRequestName
        if !preparation.enrollmentDone {
            shouldRequestName = await enrollSpeaker(speech, response: speakerResponse)
            lock.withLock {
                turn.preparation.enrollmentDone = true
                turn.preparation.shouldRequestName = shouldRequestName
            }
        }

        let activeReminder = await notificationCoordinator?
            .acknowledgementEligibleReminderSnapshot()
        let evaluation = ConversationClosing.evaluate(
            userText: userText,
            normalizedText: normalizedText
        )
        let closing = startedConversation ? .none : evaluation.result
        var acknowledgedReminder = preparation.acknowledgedReminder
        if closing != .none, activeReminder != nil, !acknowledgedReminder {
            try await whenReleased(attempt) {}
            acknowledgedReminder =
                await notificationCoordinator?.acknowledgeActiveReminder() ?? false
            lock.withLock { turn.preparation.acknowledgedReminder = acknowledgedReminder }
        }

        let speakerInstruction = speakerContextInstruction(for: speakerIdentity)
        let endAfterSpeech: @Sendable () async -> Void = { [weak self] in
            self?.scheduleConversationEndAfterSpeech()
        }

        if closing == .closeNow, !acknowledgedReminder {
            try await generate(
                attempt,
                userText: userText,
                speakerInstruction: speakerInstruction,
                trailingInstructions: trailingInstructions + [SystemPrompts.farewellInstruction],
                playThinkingFiller: false,
                onCompletion: endAfterSpeech
            )
            return
        }

        var onCompletion: (@Sendable () async -> Void)?
        if closing != .none {
            trailingInstructions.append(
                acknowledgedReminder
                    ? SystemPrompts.conversationClosingWithReminderInstruction
                    : SystemPrompts.conversationClosingInstruction
            )
            onCompletion = endAfterSpeech
        } else if shouldRequestName || speakerEnrollment.hasPendingNameRequest {
            onCompletion = { [weak self] in
                await self?.speakNameRequestFollowUp()
            }
        }

        try await generate(
            attempt,
            userText: evaluation.requestRemainder ?? userText,
            speakerInstruction: speakerInstruction,
            trailingInstructions: trailingInstructions,
            playThinkingFiller: settings.playThinkingFillers && !wakeOnly
                && turn.lastVoided == nil,
            onCompletion: onCompletion
        )
    }

    private func identifySpeaker(_ speech: STTInput) async -> SpeakerIdentificationResponse? {
        guard let wavURL = try? writeTemporaryWAV(pcm: speech.pcm, sampleRate: speech.sampleRate)
        else {
            return nil
        }
        defer {
            try? FileManager.default.removeItem(at: wavURL)
        }

        let response: SpeakerIdentificationResponse?
        do {
            response = try await timed("Speaker ID") {
                try await speakerClient.identify(wavURL)
            }
        } catch {
            Log.speaker("identify request failed: \(error.localizedDescription)")
            response = nil
        }

        if let identity = response?.identity {
            Log.speaker(
                "known: \(identity.displayName) "
                    + "(similarity=\(String(format: "%.3f", identity.similarity)))"
            )
        } else if let response {
            Log.speaker(
                "status=\(response.status.rawValue) "
                    + "similarity="
                    + "\(response.similarity.map { String(format: "%.3f", $0) } ?? "n/a") "
                    + "duration="
                    + "\(response.durationSeconds.map { String(format: "%.2f", $0) } ?? "n/a")s"
            )
        } else {
            Log.speaker("identify unavailable this turn")
        }
        return response
    }

    /// Feeds the turn's audio to enrollment. Returns whether to ask for the
    /// speaker's name after replying.
    private func enrollSpeaker(
        _ speech: STTInput,
        response: SpeakerIdentificationResponse?
    ) async -> Bool {
        guard let response,
            let wavURL = try? writeTemporaryWAV(pcm: speech.pcm, sampleRate: speech.sampleRate)
        else {
            return false
        }
        defer {
            try? FileManager.default.removeItem(at: wavURL)
        }
        return await speakerEnrollment.processTurnResult(
            speakerResponse: response,
            wavURL: wavURL
        )
    }

    // MARK: - Generation

    /// LLM + tools → speech → history, for one attempt.
    func generate(
        _ attempt: TurnContext,
        userText: String,
        speakerInstruction: String?,
        trailingInstructions: [String],
        persistAssistantReply: Bool = true,
        purpose: PlaybackPurpose = .response,
        playThinkingFiller: Bool,
        onCompletion: (@Sendable () async -> Void)? = nil
    ) async throws {
        if playThinkingFiller {
            let filler = nextThinkingFiller()
            Task { [weak self] in
                await self?.speakFiller(filler, turn: attempt)
            }
        }

        let streamed = try await streamLLM(
            userText,
            turn: attempt,
            speakerInstruction: speakerInstruction,
            trailingInstructions: trailingInstructions,
            purpose: purpose
        )
        let result = streamed.result

        var spokenReply = result.reply
        if !streamed.printedAnyText, !result.reply.isEmpty {
            let speakable = ReplyPostProcessor.processReply(result.reply)
            if !speakable.isEmpty {
                Log.transcript("Atlas: " + speakable, terminator: "")
                let index = attempt.addSentence(speakable, yieldIndex: attempt.noteYield())
                try await speak(speakable, purpose: purpose, turn: attempt) {
                    attempt.markSentenceStarted(index)
                }
                spokenReply = speakable
            }
        }

        try await commit(attempt, result: result, persistAssistantReply: persistAssistantReply)

        if let logHandle = lock.withLock({ attempt.logHandle }) {
            PersistentLog.saveResponse(
                logHandle,
                toolCalls: result.toolCalls,
                toolResults: result.toolResults,
                reply: spokenReply
            )
        }

        guard isCurrentTurn(attempt) else {
            return
        }
        await onCompletion?()
    }

    /// Writes the attempt's messages to history, once it's current and not
    /// on hold.
    private func commit(
        _ attempt: TurnContext,
        result: ConversationResult,
        persistAssistantReply: Bool
    ) async throws {
        try await whenReleased(attempt) {
            var updated = result.finalMessages
            var replyIndex: Int?
            if let last = updated.last, last.role == "assistant",
                (last.toolCalls ?? []).isEmpty
            {
                if persistAssistantReply {
                    replyIndex = updated.count - 1
                } else {
                    updated.removeLast()
                }
            }
            history = updated
            let trimmed = trimHistory()
            replyIndex = replyIndex.map { $0 - trimmed }

            attempt.committed = true
            attempt.committedReplyIndex = replyIndex
            attempt.committedReply = replyIndex.map { history[$0].content }
            if pendingTurn?.attempt === attempt {
                pendingTurn = nil
            }
        }
    }

    /// Returns how many messages were removed. Call under the lock.
    @discardableResult
    func trimHistory() -> Int {
        guard history.count > Config.maxHistoryMessages + 1 else {
            return 0
        }
        let removed = history.count - Config.historyTrimTarget - 1
        history.removeSubrange(1..<(history.count - Config.historyTrimTarget))
        LLMPrefixStability.reset()
        return removed
    }

    /// The user cut `turn` off: keep only what they heard. Completed tool
    /// rounds stay (their effects happened); the final reply is trimmed to
    /// the sentences that started playing. Call under the lock.
    func recordInterruptedHistory(_ turn: TurnContext) {
        let heard = turn.spokenFinalReply

        if turn.committed {
            guard let index = turn.committedReplyIndex,
                history.indices.contains(index),
                history[index].content == turn.committedReply
            else {
                return
            }
            if heard.isEmpty {
                history.remove(at: index)
            } else {
                history[index] = Message(role: "assistant", content: heard)
            }
        } else {
            var messages =
                turn.attemptInput.carriedIn + TurnContext.completedToolRounds(turn.progress)
            guard messages.contains(where: { $0.role == "user" }) else {
                return
            }
            if !heard.isEmpty {
                messages.append(Message(role: "assistant", content: heard))
            }
            history.append(contentsOf: messages)
            trimHistory()
        }
        LLMPrefixStability.reset()

        Log.system("[turn \(turn.id)] interrupted after: \"\(heard)\"")
        if let handle = turn.logHandle {
            PersistentLog.saveNote(handle, "interrupted after: \(heard)")
        }
    }

    // MARK: - Proactive turns

    func speakNameRequestFollowUp() async {
        guard !hasActiveUserTurn() else {
            speakerEnrollment.rescheduleNameRequest()
            return
        }
        guard speakerEnrollment.beginNameRequest() else {
            return
        }

        let started = lock.withLock { () -> Bool in
            guard state != .recording, pendingTurn == nil else {
                return false
            }
            let attempt = TurnContext(id: nextTurnID, kind: .proactive)
            nextTurnID += 1
            // Usually the turn that asked for this follow-up, which has
            // already committed; it has nothing left to do.
            activeTurn = attempt
            if state == .listening {
                state = .processing
            }
            attempt.task = Task { [weak self] in
                await self?.runProactiveAttempt(attempt)
            }
            return true
        }
        if !started {
            speakerEnrollment.rescheduleNameRequest()
        }
    }

    private func runProactiveAttempt(_ attempt: TurnContext) async {
        do {
            // No user utterance exists, so the synthetic user message carries
            // the context and the instruction rides trailing.
            try await generate(
                attempt,
                userText: "(Proactive turn; the user has not spoken.)",
                speakerInstruction: nil,
                trailingInstructions: [SystemPrompts.speakerNameRequestInstruction],
                persistAssistantReply: false,
                purpose: .proactive,
                playThinkingFiller: false
            )
        } catch is CancellationError {
        } catch {
            if isCurrentTurn(attempt) {
                Log.system("\n[pipeline error] " + error.localizedDescription)
            }
        }
        settleAttempt(attempt)
    }

    func speakerContextInstruction(
        for speaker: SpeakerIdentity?
    ) -> String? {
        guard let speaker, !speaker.anonymous else {
            return nil
        }
        return SystemPrompts.speakerContextInstruction
            .replacingOccurrences(
                of: "{SPEAKER_NAME}",
                with: speaker.displayName
            )
    }
}
