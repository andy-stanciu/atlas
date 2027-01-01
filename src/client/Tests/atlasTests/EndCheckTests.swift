import Foundation
import Testing

@testable import atlas

extension Harness {
    var conversationActive: Bool {
        assistant.lock.withLock { assistant.conversationActive }
    }

    var shutdowns: Int {
        sounds.played.get().filter { $0 == "shutdown" }.count
    }
}

@Suite(.serialized)
struct EndCheckTests {

    @Test func aYesEndsTheConversationOnceTheReplyHasPlayed() async throws {
        let h = Harness(burstSeconds: 0.6)
        h.llm.enqueue(LLMStep(text: "You're welcome."))
        h.llm.endAnswers.set([EndAnswer(probability: 0.9)])

        h.utterance("thanks")
        try await h.waitUntil("the check says yes") {
            h.assistant.lock.withLock { h.assistant.endWhenQuiet }
        }
        #expect(h.state == .speaking)
        #expect(h.conversationActive)

        try await h.waitUntil("the conversation ends") { !h.conversationActive }
        #expect(h.spoken == ["You're welcome."])
        #expect(h.satellite.interruptCount == 0)
        #expect(h.shutdowns == 1)
        #expect(h.history.count == 1)
        #expect(h.llm.endChecks.get() == [EndCheck(user: "thanks", reply: "You're welcome.")])
        // The check never becomes part of the conversation.
        #expect(h.llm.requests.get().count == 1)
    }

    @Test func aNoKeepsListening() async throws {
        let h = Harness()
        h.llm.endAnswers.set([EndAnswer(probability: 0.2)])
        h.utterance("what time is it")
        try await h.waitUntil("the check runs") { h.llm.endChecks.get().count == 1 }
        try await h.waitUntilListening()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(h.conversationActive)
        #expect(h.shutdowns == 0)
    }

    @Test func aFailedCheckKeepsListening() async throws {
        let h = Harness()
        h.llm.endAnswers.set([EndAnswer(probability: nil)])
        h.utterance("thanks")
        try await h.waitUntil("the check runs") { h.llm.endChecks.get().count == 1 }
        try await h.waitUntilListening()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(h.conversationActive)
    }

    @Test func interruptingWithWordsCancelsTheEnding() async throws {
        let h = Harness(burstSeconds: 1)
        h.llm.enqueue(LLMStep(text: "Playing Ferrari."))
        h.llm.enqueue(LLMStep(text: "Playing Losing It."))
        h.llm.endAnswers.set([EndAnswer(probability: 1), EndAnswer(probability: 0)])

        h.utterance("play james hype")
        try await h.waitUntil("the check says yes") {
            h.assistant.lock.withLock { h.assistant.endWhenQuiet }
        }
        h.utterance("no play fisher")
        try await h.waitUntil("the next reply plays") { h.spoken.last == "Playing Losing It." }
        try await h.waitUntilListening()

        #expect(h.conversationActive)
        #expect(h.shutdowns == 0)
        #expect(h.llm.endChecks.get().last?.before == "Playing Ferrari.")
    }

    @Test func noiseDoesNotKeepAnEndingConversationOpen() async throws {
        let h = Harness(burstSeconds: 1)
        h.llm.enqueue(LLMStep(text: "Goodbye."))
        h.llm.endAnswers.set([EndAnswer(probability: 1)])

        h.utterance("bye")
        try await h.waitUntil("the check says yes") {
            h.assistant.lock.withLock { h.assistant.endWhenQuiet }
        }
        h.utterance("")
        try await h.waitUntil("the conversation ends") { !h.conversationActive }
        #expect(h.satellite.interruptCount == 1)
        #expect(h.llm.requests.get().count == 1)
        #expect(h.shutdowns == 1)
    }

    @Test func aLateYesEndsAQuietConversation() async throws {
        let h = Harness()
        let gate = Gate()
        h.llm.endAnswers.set([EndAnswer(probability: 1, gate: gate)])
        h.utterance("thanks")
        try await h.waitUntil("the check runs") { h.llm.endChecks.get().count == 1 }
        try await h.waitUntilListening()
        #expect(h.conversationActive)
        gate.open()
        try await h.waitUntil("the conversation ends") { !h.conversationActive }
        #expect(h.shutdowns == 1)
    }

    @Test func aLateYesWaitsForSomeoneTalkingAndTheirWordsCancelIt() async throws {
        let h = Harness()
        let gate = Gate()
        h.llm.endAnswers.set([EndAnswer(probability: 1, gate: gate)])
        h.utterance("thanks")
        try await h.waitUntil("the check runs") { h.llm.endChecks.get().count == 1 }
        try await h.waitUntilListening()

        h.stt.enqueue("one more thing")
        h.voice()
        #expect(h.state == .recording)
        gate.open()
        try await h.waitUntil("the check says yes") {
            h.assistant.lock.withLock { h.assistant.endWhenQuiet }
        }
        #expect(h.conversationActive)
        h.quiet(Config.endSilenceFrames)
        try await h.waitUntil("the new turn is answered") { h.spoken.count == 2 }
        try await h.waitUntilListening()
        #expect(h.conversationActive)
        #expect(h.shutdowns == 0)
    }

    @Test func aNewTurnCancelsACheckInFlight() async throws {
        let h = Harness()
        h.llm.endAnswers.set([EndAnswer(probability: 1, gate: Gate())])
        h.utterance("thanks")
        try await h.waitUntil("the check runs") { h.llm.endChecks.get().count == 1 }
        try await h.waitUntilListening()
        h.utterance("and the lights")
        try await h.waitUntil("the check is cancelled") { h.llm.cancelledEndChecks.get() == 1 }
        try await h.waitUntil("the new turn is answered") { h.spoken.count == 2 }
        #expect(h.conversationActive)
    }

    @Test func aReminderKeepsTheConversationOpenForAReply() async throws {
        let h = Harness()
        let gate = Gate()
        h.llm.endAnswers.set([EndAnswer(probability: 1, gate: gate)])
        h.utterance("thanks")
        try await h.waitUntil("the check runs") { h.llm.endChecks.get().count == 1 }
        try await h.waitUntilListening()
        let outcome = try await h.assistant.speakScheduled("Time to stretch.", onStarted: {})
        gate.open()
        #expect(outcome == .completed)
        try await h.waitUntilListening()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(h.conversationActive)
    }

    @Test func theNameQuestionComesBeforeEnding() async throws {
        let h = Harness()
        h.speaker.reports.set([
            SpeakerReport(
                speakers: [.init(label: "Guest", name: nil, confidence: "unknown")],
                askNameVoice: 0)
        ])
        h.llm.enqueue(LLMStep(text: "Playing Ferrari."))
        h.llm.enqueue(LLMStep(text: "Nice to meet you, Sam."))
        h.llm.endAnswers.set([EndAnswer(probability: 1)])

        h.utterance("play james hype")
        try await h.waitUntil("the question plays") { h.spoken.last == Config.nameQuestion }
        #expect(h.llm.endChecks.get().isEmpty)
        try await h.waitUntilListening()
        #expect(h.conversationActive)

        h.utterance("sam")
        try await h.waitUntil("the conversation ends") { !h.conversationActive }
        #expect(h.spoken.last == "Nice to meet you, Sam.")
        #expect(h.llm.endChecks.get().first?.before == Config.nameQuestion)
    }

    @Test func aBareWakeWordIsNotChecked() async throws {
        let h = Harness()
        h.utterance(Config.wakeGreeting)
        try await h.waitUntil("the reply plays") { h.spoken.count == 1 }
        try await h.waitUntilListening()
        #expect(h.llm.endChecks.get().isEmpty)
        #expect(h.conversationActive)
    }

    @Test func confidenceComesFromTheTokenProbabilities() {
        let sure = EndCheck.probability(of: [("yes", log(0.6)), (" Yes", log(0.2)), ("no", log(0.2))])
        #expect(abs(sure! - 0.8) < 0.001)
        #expect(EndCheck.probability(of: [("no", 0)]) == 0)
        #expect(EndCheck.probability(of: [("maybe", 0)]) == nil)
    }

    @Test func theExchangeSkipsToolCallsAndIncludesWhatCameBefore() {
        let call = ToolCall(function: ToolFunctionCall(index: 0, name: "music_play", arguments: [:]))
        let messages = [
            Message(role: "system", content: "prompt"),
            Message(role: "assistant", content: "What would you like to hear?"),
            Message(role: "user", content: "fisher"),
            Message(role: "assistant", content: "", toolCalls: [call]),
            Message(role: "tool", content: "{}"),
            Message(role: "assistant", content: "Playing Losing It."),
        ]
        #expect(
            EndCheck(messages: messages)
                == EndCheck(
                    before: "What would you like to hear?", user: "fisher",
                    reply: "Playing Losing It."))
        #expect(EndCheck(messages: Array(messages.dropLast())) == nil)
    }
}
