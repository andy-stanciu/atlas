import Foundation
import QuartzCore

@testable import atlas

/// A thread-safe box.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }

    @discardableResult
    func mutate<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&value) }
    }
}

/// A one-shot latch a fake can wait on (cancellation-aware).
final class Gate: @unchecked Sendable {
    private let opened = Locked(false)

    func open() {
        opened.set(true)
    }

    func wait() async throws {
        while !opened.get() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

// MARK: - TTS

/// Encodes each sentence as PCM of a unique length, so the satellite fake
/// can tell which sentence a burst is.
final class FakeTTS: SpeechSynthesizing, @unchecked Sendable {
    private let texts = Locked<[String]>([])

    func synthesize(text: String) throws -> Data {
        let id = texts.mutate { texts -> Int in
            texts.append(text)
            return texts.count
        }
        return Data(count: 2 * (1_000 + id))
    }

    func text(forBytes count: Int) -> String? {
        let id = count / 2 - 1_000
        let texts = texts.get()
        return texts.indices.contains(id - 1) ? texts[id - 1] : nil
    }
}

// MARK: - Satellite

/// Plays bursts one at a time, each taking `burstSeconds` of wall time.
final class FakeSatellite: SatelliteOutput, @unchecked Sendable {
    struct Burst {
        let bytes: Int
        let onStart: (@Sendable () -> Void)?
        let completion: (Bool) -> Void
    }

    let burstSeconds: Double
    private let queue = DispatchQueue(label: "fake.satellite")
    private var pending: [Burst] = []
    private var playing: Burst?
    private var generation = 0

    private let log = Locked<(started: [Int], interrupts: Int)>(([], 0))

    init(burstSeconds: Double = 0.3) {
        self.burstSeconds = burstSeconds
    }

    /// Byte counts of bursts that started playing, in order.
    var startedBursts: [Int] {
        log.get().started
    }

    var interruptCount: Int {
        log.get().interrupts
    }

    func enqueue(
        pcm: Data,
        onStart: (@Sendable () -> Void)?,
        completion: @escaping (Bool) -> Void
    ) {
        queue.async {
            self.pending.append(Burst(bytes: pcm.count, onStart: onStart, completion: completion))
            self.playNextIfIdle()
        }
    }

    private func playNextIfIdle() {
        guard playing == nil, !pending.isEmpty else {
            return
        }
        let burst = pending.removeFirst()
        playing = burst
        log.mutate { $0.started.append(burst.bytes) }
        burst.onStart?()
        let generation = self.generation
        queue.asyncAfter(deadline: .now() + burstSeconds) {
            guard self.generation == generation else {
                return
            }
            self.playing = nil
            burst.completion(true)
            self.playNextIfIdle()
        }
    }

    func interruptPlayback() {
        queue.async {
            self.generation += 1
            self.log.mutate { $0.interrupts += 1 }
            let dropped = (self.playing.map { [$0] } ?? []) + self.pending
            self.playing = nil
            self.pending = []
            dropped.forEach { $0.completion(false) }
        }
    }

    func setLEDState(_ state: SatelliteLEDState) {}
    func setListening(_ on: Bool) {}
    func resync() {}
    func sendMusicDuck(gain: Float, cutoffHz: Double) {}
}

final class FakeSoundEffects: SoundEffectPlaying {
    let played = Locked<[String]>([])
    /// Effects that "exist"; others return false like a missing file.
    var available: Set<String> = ["startup", "shutdown", "tool_call", "reminder", "announcement"]

    func play(_ name: String, volume: Float) -> Bool {
        guard available.contains(name) || name.hasPrefix("tool_") else {
            return false
        }
        played.mutate { $0.append(name) }
        return true
    }
}

// MARK: - STT

/// Hands out scripted transcripts to recognizer sessions in creation order.
/// A session with words reports a word as soon as audio arrives.
final class RecognizerScript: @unchecked Sendable {
    private let transcripts = Locked<[String]>([])

    func enqueue(_ transcript: String) {
        transcripts.mutate { $0.append(transcript) }
    }

    fileprivate func next() -> String {
        transcripts.mutate { $0.isEmpty ? "" : $0.removeFirst() }
    }

    func makeFactory() -> SpeechRecognizerFactory {
        { [self] _, onWord in
            FakeRecognizerSession(transcript: next(), onWord: onWord)
        }
    }
}

actor FakeRecognizerSession: SpeechRecognitionSession {
    let transcript: String
    let onWord: @Sendable () -> Void
    private var pcm = Data()
    private var reportedWord = false

    init(transcript: String, onWord: @escaping @Sendable () -> Void) {
        self.transcript = transcript
        self.onWord = onWord
    }

    func begin() async throws {}

    func appendPCM16(_ pcm: Data, sourceSampleRate: Int) async throws {
        self.pcm.append(pcm)
        if !transcript.isEmpty, !reportedWord {
            reportedWord = true
            onWord()
        }
    }

    func finishWithInput() async throws -> (transcript: String, input: STTInput) {
        (transcript, STTInput(pcm: pcm, sampleRate: 16_000))
    }

    func cancel() async throws {}
}

// MARK: - LLM and tools

struct LLMStep {
    var text: String = ""
    var toolCalls: [String] = []
    /// Hold the response until the test opens this gate.
    var gate: Gate?
}

final class FakeLLM: AssistantLLM, @unchecked Sendable {
    private let steps = Locked<[LLMStep]>([])
    /// The messages of every chat request, in order.
    let requests = Locked<[[Message]]>([])
    /// Scripted end-check answers, then "no".
    let endAnswers = Locked<[EndAnswer]>([])
    let endChecks = Locked<[EndCheck]>([])
    let cancelledEndChecks = Locked(0)

    func canEnd(_ check: EndCheck) async throws -> Double {
        endChecks.mutate { $0.append(check) }
        let answer = endAnswers.mutate { $0.isEmpty ? EndAnswer(probability: 0) : $0.removeFirst() }
        do {
            try await answer.gate?.wait()
        } catch {
            cancelledEndChecks.mutate { $0 += 1 }
            throw error
        }
        guard let probability = answer.probability else {
            throw URLError(.timedOut)
        }
        return probability
    }

    func enqueue(_ step: LLMStep) {
        steps.mutate { $0.append(step) }
    }

    func chatStream(
        messages: [Message],
        tools: [ToolDefinition],
        toolChoice: LLMClient.ToolChoice?,
        onDelta: (String) -> Void
    ) async throws -> Message {
        requests.mutate { $0.append(messages) }
        let step = steps.mutate { $0.isEmpty ? LLMStep(text: "Okay.") : $0.removeFirst() }
        if let gate = step.gate {
            try await gate.wait()
        }
        try Task.checkCancellation()

        let calls = step.toolCalls.enumerated().map { index, name in
            ToolCall(
                id: "call_\(index)",
                function: ToolFunctionCall(index: index, name: name, arguments: [:])
            )
        }
        if calls.isEmpty {
            for word in step.text.split(separator: " ", omittingEmptySubsequences: false) {
                onDelta(String(word) + " ")
            }
        }
        return Message(role: "assistant", content: step.text, toolCalls: calls.isEmpty ? nil : calls)
    }

    func generateScheduledSpeech(
        text: String,
        kind: SpeechKind,
        announcementNumber: Int,
        isConversationInterruption: Bool
    ) async throws -> String {
        text
    }
}

final class FakeToolServer: SpeechQueueServing, @unchecked Sendable {
    let calls = Locked<[String]>([])
    let sessions = Locked<[String?]>([])

    func availableTools() async throws -> [ToolDefinition] {
        []
    }

    func runTool(_ call: ToolCall, speakerSession: String?) async throws -> String {
        sessions.mutate { $0.append(speakerSession) }
        calls.mutate { $0.append(call.function.name) }
        return #"{"ok":true}"#
    }

    func nextSpeech() async throws -> PendingSpeech? {
        nil
    }

    func markAnnouncementDelivered(speechID: Int) async throws {}
}

struct EndAnswer {
    /// nil fails the check.
    var probability: Double?
    var gate: Gate?
}

/// Records what's streamed and answers with scripted reports, then an empty one.
final class FakeSpeaker: SpeakerIdentifying, @unchecked Sendable {
    struct Identify {
        let sessionID: String
        let segmentIDs: [Int]
        /// Bytes received for those segments by the time of the call.
        let bytes: Int
    }

    let reports = Locked<[SpeakerReport]>([])
    let identifies = Locked<[Identify]>([])
    let ended = Locked<[String]>([])
    let asked = Locked<[Int]>([])
    private let audio = Locked<[Int: Int]>([:])

    func appendAudio(sessionID: String, segmentID: Int, pcm: Data) async throws {
        audio.mutate { $0[segmentID, default: 0] += pcm.count }
    }

    func identify(sessionID: String, segmentIDs: [Int]) async throws -> SpeakerReport {
        let received = audio.get()
        let bytes = segmentIDs.reduce(0) { $0 + received[$1, default: 0] }
        identifies.mutate {
            $0.append(Identify(sessionID: sessionID, segmentIDs: segmentIDs, bytes: bytes))
        }
        return reports.mutate {
            $0.isEmpty ? SpeakerReport(speakers: [], askNameVoice: nil) : $0.removeFirst()
        }
    }

    func endSession(_ sessionID: String) async throws -> Data {
        ended.mutate { $0.append(sessionID) }
        return Data()
    }

    func markNameAsked(sessionID: String, voice: Int) async throws {
        asked.mutate { $0.append(voice) }
    }
}
