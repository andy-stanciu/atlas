import Foundation
import Testing

@testable import atlas

/// Drives a VoiceAssistant with fake audio, STT, LLM, TTS, and satellite.
final class Harness {
    let satellite: FakeSatellite
    let sounds = FakeSoundEffects()
    let tts = FakeTTS()
    let stt = RecognizerScript()
    let llm = FakeLLM()
    let tools = FakeToolServer()
    let speaker = FakeSpeaker()
    let clock = Locked<CFTimeInterval>(1_000)
    let assistant: VoiceAssistant

    init(settings: AssistantSettings = .quiet, burstSeconds: Double = 0.3) {
        PersistentLog.isEnabled = false
        satellite = FakeSatellite(burstSeconds: burstSeconds)
        let clock = self.clock
        assistant = VoiceAssistant(
            dependencies: AssistantDependencies(
                satellite: satellite,
                soundEffects: sounds,
                tts: tts,
                makeRecognizer: stt.makeFactory(),
                llm: llm,
                toolServer: tools,
                speaker: speaker,
                settings: settings,
                now: { clock.get() }
            )
        )
        assistant.beginConversation()
    }

    // MARK: Audio

    private static let frameSamples = 320  // 20 ms at 16 kHz

    func frames(_ count: Int, level: Float) {
        let samples = [Float](repeating: level, count: Self.frameSamples)
        samples.withUnsafeBufferPointer { buffer in
            for _ in 0..<count {
                assistant.handleAudio(
                    samples: buffer.baseAddress!,
                    vad: buffer.baseAddress!,
                    count: Self.frameSamples
                )
            }
        }
    }

    func voice(_ count: Int = 10) {
        frames(count, level: 0.5)
    }

    func quiet(_ count: Int) {
        frames(count, level: 0)
    }

    /// Speech followed by enough silence to end the segment.
    func utterance(_ transcript: String) {
        stt.enqueue(transcript)
        voice()
        quiet(Config.endSilenceFrames)
    }

    // MARK: Observations

    var state: AssistantState {
        assistant.lock.withLock { assistant.state }
    }

    var history: [Message] {
        assistant.lock.withLock { assistant.history }
    }

    /// Sentences that started playing on the satellite.
    var spoken: [String] {
        satellite.startedBursts.compactMap { tts.text(forBytes: $0) }
    }

    /// The text of the user-role messages of the nth LLM request, without
    /// the current time.
    func userMessages(ofRequest index: Int) -> [String] {
        llm.requests.get()[index].filter { $0.role == "user" }
            .map { $0.content.components(separatedBy: "\n\n{\"current_datetime\"")[0] }
    }

    func waitUntil(
        _ description: String,
        timeout: Double = 5,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                Issue.record("Timed out waiting until \(description)")
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func waitUntilListening() async throws {
        try await waitUntil("listening") {
            state == .listening
                && assistant.lock.withLock { assistant.pendingTurn == nil }
        }
    }
}

extension AssistantSettings {
    static let quiet = AssistantSettings(
        verboseToolCalling: false,
        enableToolCallSfx: false,
        playThinkingFillers: false
    )
}

@Suite(.serialized)
struct TurnTakingTests {

    @Test func continuationDuringProcessingMergesIntoOneTurn() async throws {
        let h = Harness()
        let firstReply = Gate()
        h.llm.enqueue(LLMStep(text: "Turning on the lights.", gate: firstReply))
        h.llm.enqueue(LLMStep(text: "Kitchen lights are on."))

        h.utterance("turn on the lights")
        try await h.waitUntil("the first attempt calls the LLM") { h.llm.requests.get().count == 1 }

        h.utterance("in the kitchen")
        try await h.waitUntil("a merged attempt calls the LLM") { h.llm.requests.get().count == 2 }
        firstReply.open()
        try await h.waitUntilListening()
        try await h.waitUntil("reply finishes") { h.satellite.startedBursts.count == 1 }

        #expect(h.userMessages(ofRequest: 1).first == "turn on the lights in the kitchen")
        #expect(h.spoken == ["Kitchen lights are on."])
        #expect(h.history.map(\.content).suffix(2) == [
            "turn on the lights in the kitchen", "Kitchen lights are on.",
        ])
    }

    @Test func wordlessNoiseDuringProcessingResumesTheHeldTurn() async throws {
        let h = Harness()
        let reply = Gate()
        h.llm.enqueue(LLMStep(text: "It's noon.", gate: reply))

        h.utterance("what time is it")
        try await h.waitUntil("the LLM is called") { h.llm.requests.get().count == 1 }

        // A noise starts a recording; the reply arrives meanwhile but must
        // not play while the user might still be talking.
        h.stt.enqueue("")
        h.voice()
        reply.open()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(h.satellite.startedBursts.isEmpty)

        h.quiet(Config.endSilenceFrames)
        try await h.waitUntil("the held reply plays") { h.spoken == ["It's noon."] }
        try await h.waitUntilListening()

        #expect(h.llm.requests.get().count == 1)
        #expect(h.history.map(\.content).suffix(2) == ["what time is it", "It's noon."])
    }

    @Test func bargeInDuringReplyIsImmediateAndKeepsOnlyWhatWasHeard() async throws {
        let h = Harness(burstSeconds: 2)
        h.llm.enqueue(LLMStep(text: "Here is the first sentence, long enough to be flushed on its own. And here is the second one, which the user never gets to hear."))
        h.llm.enqueue(LLMStep(text: "Sure."))

        h.utterance("tell me something")
        try await h.waitUntil("the reply starts") { h.satellite.startedBursts.count == 1 }
        try await h.waitUntil("the reply is committed") { h.history.count == 3 }

        // The clock doesn't advance, so any grace period would block this.
        h.stt.enqueue("actually never mind")
        h.voice(Config.interruptSpeechFrames)
        #expect(h.state == .recording)
        try await h.waitUntil("playback is flushed") { h.satellite.interruptCount == 1 }

        h.voice()
        h.quiet(Config.endSilenceFrames)
        try await h.waitUntil("the new turn calls the LLM") { h.llm.requests.get().count == 2 }

        let request = h.llm.requests.get()[1]
        let assistantReplies = request.filter { $0.role == "assistant" && !$0.content.isEmpty }
            .map(\.content)
        #expect(assistantReplies == ["Here is the first sentence, long enough to be flushed on its own."])
        let users = h.userMessages(ofRequest: 1)
        #expect(users.contains("actually never mind"))
        #expect(users.last?.contains("interrupted") == true)
        #expect(!users.contains { $0.contains("tell me something actually") })
    }

    @Test func reminderHasAGracePeriod() async throws {
        let h = Harness(burstSeconds: 3)
        let outcome = Locked<SpeechPlaybackOutcome?>(nil)
        Task {
            let result = try await h.assistant.speakScheduled("Time to stretch.") {}
            outcome.set(result)
        }
        try await h.waitUntil("the reminder plays") { h.satellite.startedBursts.count == 1 }

        h.voice(20)
        #expect(h.state == .speaking)
        #expect(h.satellite.interruptCount == 0)

        h.clock.mutate { $0 += Config.interruptGracePeriodSeconds + 0.1 }
        h.voice(Config.interruptSpeechFrames)
        #expect(h.state == .recording)
        try await h.waitUntil("the reminder reports the interruption") {
            outcome.get() == .interrupted
        }
        #expect(h.history.last?.content == "Time to stretch.")
    }

    @Test func continuationAfterAToolRanCarriesTheToolContext() async throws {
        let h = Harness()
        let finalReply = Gate()
        h.llm.enqueue(LLMStep(toolCalls: ["set_light"]))
        h.llm.enqueue(LLMStep(text: "Done.", gate: finalReply))
        h.llm.enqueue(LLMStep(text: "The kitchen light is on."))

        h.utterance("turn on the light")
        try await h.waitUntil("the tool runs") { h.tools.calls.get() == ["set_light"] }
        try await h.waitUntil("the second pass starts") { h.llm.requests.get().count == 2 }

        h.utterance("the kitchen one")
        try await h.waitUntil("the follow-up attempt calls the LLM") {
            h.llm.requests.get().count == 3
        }
        finalReply.open()
        try await h.waitUntilListening()
        try await h.waitUntil("reply finishes") { !h.spoken.isEmpty }

        let request = h.llm.requests.get()[2]
        let roles = request.dropFirst().map(\.role)
        #expect(roles.prefix(4) == ["user", "assistant", "tool", "user"])
        #expect(request[1].content == "turn on the light")
        #expect(request[4].content.hasPrefix("the kitchen one\n\n{"))
        #expect(request.last?.content.contains("kept talking") == true)
        #expect(h.tools.calls.get() == ["set_light"])
        #expect(h.spoken == ["The kitchen light is on."])
    }

    @Test func speechAfterAToolCueIsABargeIn() async throws {
        var settings = AssistantSettings.quiet
        settings.verboseToolCalling = true
        let h = Harness(settings: settings)
        let finalReply = Gate()
        h.llm.enqueue(LLMStep(toolCalls: ["set_light"]))
        h.llm.enqueue(LLMStep(text: "Done.", gate: finalReply))
        h.llm.enqueue(LLMStep(text: "Okay."))

        h.utterance("turn on the light")
        try await h.waitUntil("the cue plays") { h.sounds.played.get().contains("tool_set_light") }
        try await h.waitUntil("the second pass starts") { h.llm.requests.get().count == 2 }

        h.utterance("wait stop")
        try await h.waitUntil("a new turn calls the LLM") { h.llm.requests.get().count == 3 }
        finalReply.open()
        try await h.waitUntilListening()

        let users = h.userMessages(ofRequest: 2)
        #expect(users.contains("turn on the light"))
        #expect(users.contains("wait stop"))
        #expect(!users.contains { $0.contains("turn on the light wait stop") })
        // The interrupted turn keeps its tool round but no unheard reply.
        let request = h.llm.requests.get()[2]
        #expect(request.filter { $0.role == "tool" }.count == 2)  // set_light, identify_speaker
        #expect(!request.contains { $0.content == "Done." })
        #expect(!h.spoken.contains("Done."))
    }

    @Test func speechDuringAThinkingFillerContinuesTheTurn() async throws {
        var settings = AssistantSettings.quiet
        settings.playThinkingFillers = true
        let h = Harness(settings: settings, burstSeconds: 2)
        let firstReply = Gate()
        h.llm.enqueue(LLMStep(text: "First.", gate: firstReply))
        h.llm.enqueue(LLMStep(text: "Merged."))

        h.utterance("what is")
        try await h.waitUntil("the filler plays") { h.satellite.startedBursts.count == 1 }
        #expect(Config.thinkingFillers.contains(h.spoken.first ?? ""))

        h.utterance("the weather")
        try await h.waitUntil("the filler is flushed") { h.satellite.interruptCount == 1 }
        try await h.waitUntil("a merged attempt calls the LLM") { h.llm.requests.get().count == 2 }
        firstReply.open()
        try await h.waitUntil("the merged reply plays") { h.spoken.last == "Merged." }

        #expect(h.userMessages(ofRequest: 1).first == "what is the weather")
        #expect(!h.spoken.contains("First."))
    }

    @Test func historyHelperPadsUnfinishedToolRounds() {
        let call = ToolCall(
            id: "a", function: ToolFunctionCall(index: 0, name: "x", arguments: [:]))
        let call2 = ToolCall(
            id: "b", function: ToolFunctionCall(index: 1, name: "y", arguments: [:]))
        let progress = [
            Message(role: "user", content: "hi"),
            Message(role: "assistant", content: "", toolCalls: [call, call2]),
            Message(role: "tool", content: "ok"),
        ]
        let kept = TurnContext.completedToolRounds(progress)
        #expect(kept.map(\.role) == ["user", "assistant", "tool", "tool"])
        #expect(kept.last?.content == TurnContext.notRunToolResult)
    }
}
