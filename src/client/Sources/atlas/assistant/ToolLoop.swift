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
        speakerInstruction: String? = nil,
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
            speakerInstruction: speakerInstruction,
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
        if let status = addressReminderStatus(result) {
            switch status {
            case "acknowledged":
                await notificationCoordinator?.markReminderAcknowledged()
            case "still_active":
                await notificationCoordinator?.markReminderStillActive()
            default:
                break
            }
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

    private func addressReminderStatus(_ result: ConversationResult) -> String? {
        struct AddressReminderResult: Decodable { let status: String? }

        for (call, resultText) in zip(result.toolCalls, result.toolResults) {
            guard call.function.name == "address_reminder",
                let data = resultText.data(using: .utf8),
                let decoded = try? JSONDecoder().decode(AddressReminderResult.self, from: data)
            else { continue }
            return decoded.status
        }
        return nil
    }
}
