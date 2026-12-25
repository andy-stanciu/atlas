import Foundation
import Testing

@testable import atlas

private func report(_ label: String, name: String?, ask: Int? = nil) -> SpeakerReport {
    SpeakerReport(
        speakers: [.init(label: label, name: name, confidence: "confident")],
        askNameVoice: ask
    )
}

@Suite(.serialized)
struct SpeakerTests {

    @Test func turnsStreamAllTheirAudioAndTellTheLLMWhoSpoke() async throws {
        let h = Harness()
        h.speaker.reports.set([report("Andy", name: "Andy")])
        h.llm.enqueue(LLMStep(toolCalls: ["set_user_name"]))
        h.llm.enqueue(LLMStep(text: "Hi Andy."))

        h.utterance("call me andy")
        try await h.waitUntil("the reply plays") { h.spoken == ["Hi Andy."] }

        let call = try #require(h.speaker.identifies.get().first)
        #expect(call.bytes >= (10 + Config.endSilenceFrames) * 640)
        let result = h.llm.requests.get()[0].last
        #expect(result?.role == "tool")
        #expect(result?.content.contains(#""name":"Andy""#) == true)
        #expect(result?.content.contains(#""voice_recognized":true"#) == true)
        #expect(h.tools.sessions.get() == [call.sessionID])
        // Who's speaking is per-turn only.
        #expect(!h.history.contains { $0.content.contains("voice_recognized") })
    }

    @Test func aContinuedTurnIdentifiesEverySegmentInOneSession() async throws {
        let h = Harness()
        let firstReply = Gate()
        h.llm.enqueue(LLMStep(text: "First.", gate: firstReply))
        h.utterance("turn on the lights")
        try await h.waitUntil("the first attempt calls the LLM") { h.llm.requests.get().count == 1 }
        h.utterance("in the kitchen")
        try await h.waitUntil("the merged attempt identifies") { h.speaker.identifies.get().count == 2 }
        firstReply.open()

        let calls = h.speaker.identifies.get()
        #expect(calls.map(\.segmentIDs.count) == [1, 2])
        #expect(calls[0].sessionID == calls[1].sessionID)
        try await h.waitUntilListening()
    }

    @Test func nameQuestionIsMarkedAskedAndStaysInHistory() async throws {
        let h = Harness()
        h.speaker.reports.set([report("Guest", name: nil, ask: 7)])
        h.llm.enqueue(LLMStep(text: "It's noon."))
        h.llm.enqueue(LLMStep(text: "Nice to meet you."))

        h.utterance("what time is it")
        try await h.waitUntil("the question plays") { h.spoken.last == Config.nameQuestion }
        try await h.waitUntil("it counts as asked") { h.speaker.asked.get() == [7] }
        try await h.waitUntilListening()

        h.utterance("sam")
        try await h.waitUntil("the answer reaches the LLM") { h.llm.requests.get().count == 2 }
        let contents = h.llm.requests.get()[1].map(\.content)
        #expect(contents.dropFirst().prefix(3) == [
            "what time is it", "It's noon.", Config.nameQuestion,
        ])
        #expect(contents[4].hasPrefix("sam\n\n{"))
        try await h.waitUntilListening()
    }

    @Test func givingANameSkipsTheNameQuestion() async throws {
        let h = Harness()
        h.speaker.reports.set([report("Guest", name: nil, ask: 0)])
        h.llm.enqueue(LLMStep(toolCalls: ["set_user_name"]))
        h.llm.enqueue(LLMStep(text: "Nice to meet you."))

        h.utterance("my name is sam")
        try await h.waitUntil("the reply plays") { h.spoken.last == "Nice to meet you." }
        try await h.waitUntilListening()
        #expect(h.speaker.asked.get().isEmpty)
        #expect(!h.history.contains { $0.content == Config.nameQuestion })
    }

    @Test func onlyTheLatestMessageSaysWhatTimeItIs() async throws {
        let h = Harness()
        h.llm.enqueue(LLMStep(text: "Hi."))
        h.llm.enqueue(LLMStep(text: "It's noon."))
        h.utterance("hello")
        try await h.waitUntil("the reply plays") { h.spoken == ["Hi."] }
        try await h.waitUntilListening()
        h.utterance("what time is it")
        try await h.waitUntil("the second reply plays") { h.spoken.last == "It's noon." }
        try await h.waitUntilListening()

        let timed = h.llm.requests.get()[1].filter { $0.content.contains("current_datetime") }
        #expect(timed.count == 1)
        #expect(timed.first?.content.hasPrefix("what time is it") == true)
        #expect(!h.history.contains { $0.content.contains("current_datetime") })
        #expect(
            CurrentDateTime.json(RegressionCase.now)
                == #"{"current_datetime":{"date":"2026-08-03","day_of_week":"Monday","time":"2:24 PM"}}"#)
    }

    @Test func interruptingTheReplyPostponesTheNameQuestion() async throws {
        let h = Harness(burstSeconds: 1)
        h.speaker.reports.set([report("Guest", name: nil, ask: 7)])
        h.llm.enqueue(LLMStep(text: "It's noon."))
        h.llm.enqueue(LLMStep(text: "Sure."))

        h.utterance("what time is it")
        try await h.waitUntil("the reply is committed") { h.history.count == 3 }
        h.stt.enqueue("wait")
        h.voice(Config.interruptSpeechFrames)
        h.quiet(Config.endSilenceFrames)
        try await h.waitUntil("the next reply plays") { h.spoken.last == "Sure." }
        try await h.waitUntilListening()

        #expect(h.speaker.asked.get().isEmpty)
        #expect(!h.history.contains { $0.content == Config.nameQuestion })
    }

    @Test func endingTheConversationEndsItsSession() async throws {
        let h = Harness()
        h.utterance("hello")
        try await h.waitUntil("the turn is identified") { !h.speaker.identifies.get().isEmpty }
        try await h.waitUntilListening()
        let session = h.speaker.identifies.get()[0].sessionID

        h.assistant.endConversation()
        try await h.waitUntil("the session ends") { h.speaker.ended.get() == [session] }
        #expect(h.assistant.speakerSessionID != session)
    }
}
