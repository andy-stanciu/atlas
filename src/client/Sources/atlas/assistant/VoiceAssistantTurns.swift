import Foundation
import QuartzCore

extension VoiceAssistant {

    // MARK: - Turn bookkeeping (call under the lock)

    /// Stops `turn` for good: it can no longer speak, run tools, or commit.
    func supersede(_ turn: TurnContext) {
        turn.cancel()
        if activeTurn === turn {
            activeTurn = nil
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

        let speakers = await identifySpeakers(in: turn)
        if let logHandle {
            let vad = segments.reduce(into: Data()) { $0.append($1.vad) }
            PersistentLog.saveSpeakers(
                logHandle,
                report: speakers,
                vad: STTInput(pcm: vad, sampleRate: speech.sampleRate)
            )
        }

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

        let endAfterSpeech: @Sendable (ConversationResult) async -> Void = { [weak self] _ in
            self?.scheduleConversationEndAfterSpeech()
        }

        if closing == .closeNow, !acknowledgedReminder {
            try await generate(
                attempt,
                userText: userText,
                speakers: speakers,
                trailingInstructions: trailingInstructions + [SystemPrompts.farewellInstruction],
                playThinkingFiller: false,
                onCompletion: endAfterSpeech
            )
            return
        }

        var onCompletion: (@Sendable (ConversationResult) async -> Void)?
        if closing != .none {
            trailingInstructions.append(
                acknowledgedReminder
                    ? SystemPrompts.conversationClosingWithReminderInstruction
                    : SystemPrompts.conversationClosingInstruction
            )
            onCompletion = endAfterSpeech
        } else if let voice = speakers?.askNameVoice {
            onCompletion = { [weak self] result in
                // They may have just told us.
                guard !result.successfulToolNames.contains("set_user_name") else { return }
                self?.lock.withLock { self?.pendingNameQuestion = voice }
            }
        }

        try await generate(
            attempt,
            userText: evaluation.requestRemainder ?? userText,
            speakers: speakers,
            trailingInstructions: trailingInstructions,
            playThinkingFiller: settings.playThinkingFillers && !wakeOnly
                && turn.lastVoided == nil,
            onCompletion: onCompletion
        )
    }

    private func identifySpeakers(in turn: PendingUserTurn) async -> SpeakerReport? {
        let (streams, sessionID) = lock.withLock { (turn.speakerStreams, speakerSessionID) }
        do {
            let report = try await timed("Speaker ID") {
                for stream in streams {
                    await stream.finish()
                }
                return try await speakerClient.identify(
                    sessionID: sessionID, segmentIDs: streams.map(\.segmentID))
            }
            Log.speaker(
                report.speakers.map { "\($0.label) (\($0.confidence))" }
                    .joined(separator: ", "))
            return report
        } catch {
            Log.speaker("identify failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Generation

    /// LLM + tools → speech → history, for one attempt.
    func generate(
        _ attempt: TurnContext,
        userText: String,
        speakers: SpeakerReport?,
        trailingInstructions: [String],
        purpose: PlaybackPurpose = .response,
        playThinkingFiller: Bool,
        onCompletion: (@Sendable (ConversationResult) async -> Void)? = nil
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
            speakers: speakers,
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

        try await commit(attempt, result: result)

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
        await onCompletion?(result)
    }

    /// Writes the attempt's messages to history, once it's current and not
    /// on hold.
    private func commit(
        _ attempt: TurnContext,
        result: ConversationResult
    ) async throws {
        try await whenReleased(attempt) {
            let updated = result.finalMessages
            var replyIndex: Int?
            if let last = updated.last, last.role == "assistant",
                (last.toolCalls ?? []).isEmpty
            {
                replyIndex = updated.count - 1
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

    /// Asks an unnamed voice for a name, once ever. Counts as asked as soon as
    /// the question starts playing, and joins the history then, so the answer
    /// is just the next user turn. Call under the lock.
    func askForName(voice: Int) {
        let sessionID = speakerSessionID
        let attempt = TurnContext(id: nextTurnID, kind: .proactive)
        nextTurnID += 1
        attempt.onUtteranceStarted = { [weak self, speakerClient] in
            self?.history.append(Message(role: "assistant", content: Config.nameQuestion))
            self?.trimHistory()
            Task {
                do {
                    try await speakerClient.markNameAsked(sessionID: sessionID, voice: voice)
                } catch {
                    Log.speaker("marking as asked failed: \(error.localizedDescription)")
                }
            }
        }
        activeTurn = attempt
        state = .processing
        attempt.task = Task { [weak self] in
            await self?.speakNameQuestion(attempt)
        }
    }

    private func speakNameQuestion(_ attempt: TurnContext) async {
        do {
            try await speak(Config.nameQuestion, purpose: .proactive, turn: attempt)
            Log.transcript("Atlas: " + Config.nameQuestion)
        } catch is CancellationError {
        } catch {
            Log.system("\n[pipeline error] " + error.localizedDescription)
        }
        settleAttempt(attempt)
    }
}
