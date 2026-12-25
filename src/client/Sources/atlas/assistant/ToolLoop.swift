import Foundation
import QuartzCore

extension VoiceAssistant {
    struct StreamedTurnResult {
        let result: ConversationResult
        /// At least one sentence was spoken while streaming.
        let printedAnyText: Bool
    }

    /// Runs the LLM/tool loop for `turn`, speaking sentences as they complete.
    /// History is not touched here; the caller commits.
    func streamLLM(
        _ userText: String,
        turn: TurnContext,
        speakers: SpeakerReport? = nil,
        trailingInstructions: [String] = [],
        purpose: PlaybackPurpose
    ) async throws -> StreamedTurnResult {
        let activeReminder = await notificationCoordinator?
            .acknowledgementEligibleReminderSnapshot()

        let snapshot = lock.withLock { history } + turn.attemptInput.carriedIn

        let accumulator = SentenceAccumulator()

        // Sentences flush to speech in order as they complete, without
        // blocking the LLM stream on TTS synthesis. The speaker is a child
        // task, so cancelling the turn stops it too.
        let (sentences, sink) = AsyncStream.makeStream(of: (String, Int).self)
        defer { sink.finish() }
        async let printedAnyText = speakSentences(sentences, turn: turn, purpose: purpose)

        let tools = try await toolsForTurn()
        let engine = ConversationEngine(
            llm: llm,
            toolServer: toolServer,
            speakerSession: lock.withLock { speakerSessionID },
            preloadedTools: tools,
            onToolBatch: { [weak self] calls in
                // A pass that calls tools: drop any unflushed preamble
                // fragment so it never prepends the final answer.
                accumulator.discardPending()
                turn.markToolRound()
                guard let self else {
                    throw CancellationError()
                }
                try await self.playToolCue(for: calls.first?.function.name, turn: turn)
            },
            onTextDelta: { delta in
                for sentence in accumulator.append(delta) {
                    sink.yield((sentence, turn.noteYield()))
                }
            },
            onMessage: { message in
                turn.recordProgress(message)
            }
        )

        let generationStart = CACurrentMediaTime()
        let result = try await engine.respond(
            to: userText,
            history: snapshot,
            activeReminderText: activeReminder?.text,
            speakers: speakers ?? .unrecognized,
            trailingInstructions: trailingInstructions
        )
        Log.timing(
            "LLM complete: "
                + String(
                    format: "%.3f",
                    CACurrentMediaTime() - generationStart
                ) + "s"
        )

        if activeReminder != nil || !trailingInstructions.isEmpty {
            LLMPrefixStability.reset()
        }

        // address_reminder already ran, so record its outcome even if the
        // turn is later voided (a re-attempt carries the call forward).
        if result.successfulToolNames.contains("address_reminder") {
            await notificationCoordinator?.markReminderAcknowledged()
        } else if activeReminder != nil {
            await notificationCoordinator?.markReminderStillActive()
        }

        if let remaining = accumulator.finish() {
            sink.yield((remaining, turn.noteYield()))
        }
        sink.finish()
        let printed = await printedAnyText

        try Task.checkCancellation()
        guard isCurrentTurn(turn) else {
            throw CancellationError()
        }

        return StreamedTurnResult(result: result, printedAnyText: printed)
    }

    private func speakSentences(
        _ sentences: AsyncStream<(String, Int)>,
        turn: TurnContext,
        purpose: PlaybackPurpose
    ) async -> Bool {
        var printedAnyText = false
        for await (sentence, yieldIndex) in sentences {
            guard !Task.isCancelled, isCurrentTurn(turn) else {
                break
            }
            guard
                let speakable = ReplyPostProcessor.process(
                    sentence, hasPriorSentence: printedAnyText)
            else {
                continue
            }

            Log.transcript(
                (printedAnyText ? " " : "Atlas: ") + speakable,
                terminator: ""
            )
            printedAnyText = true

            let index = turn.addSentence(speakable, yieldIndex: yieldIndex)
            do {
                try await speak(speakable, purpose: purpose, turn: turn) {
                    turn.markSentenceStarted(index)
                }
            } catch {
                break
            }
        }
        return printedAnyText
    }
}
