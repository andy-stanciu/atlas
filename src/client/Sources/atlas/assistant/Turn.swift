import Foundation

enum TurnKind {
    /// Responding to something the user said.
    case user
    /// Atlas speaking unprompted (e.g. asking an unknown speaker's name).
    case proactive
}

/// One generation attempt: speaker ID → LLM/tool loop → TTS → history commit.
///
/// Every attempt gets a monotonically increasing `id`. VoiceAssistant tracks
/// the current one in `activeTurn`; superseding it cancels its task, and every
/// step with a side effect re-checks that the attempt is still current, so a
/// stale attempt can never play audio, run tools, or touch history.
///
/// An attempt can be *held* while the user keeps talking before Atlas has
/// started responding. A held attempt keeps generating but waits at its gates
/// (before running tools, before playing audio, before committing history)
/// until the continuation either voids it or releases it.
///
/// Fields marked "assistant lock" are only touched under VoiceAssistant.lock.
final class TurnContext: @unchecked Sendable {
    let id: Int
    let kind: TurnKind

    // MARK: Assistant lock

    var task: Task<Void, Never>?
    /// Atlas audibly started responding (first reply audio or a tool cue).
    /// After this, new speech is a barge-in rather than a continuation.
    var utteranceStarted = false
    /// History has been committed for this attempt.
    var committed = false
    /// The task has run to completion (successfully or not).
    var finished = false
    /// The task failed while held; the continuation decides what happens next.
    var failed = false
    /// Superseded by a continuation of the same user turn.
    var voided = false
    /// Index and content of this attempt's final assistant message in history,
    /// so a later barge-in can trim it to what was actually heard.
    var committedReplyIndex: Int?
    var committedReply: String?
    var logHandle: PersistentLog.TurnHandle?
    /// Runs when Atlas audibly starts this turn.
    var onUtteranceStarted: (() -> Void)?

    // MARK: Own lock

    private let lock = NSLock()
    private var held = false
    private var cancelled = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var progressMessages: [Message] = []
    private var sentences: [SentenceRecord] = []
    private var yieldCount = 0
    private var finalRoundStartYield = 0
    private var input = AttemptInput()

    private struct SentenceRecord {
        let text: String
        let yieldIndex: Int
        var started = false
    }

    /// What this attempt was generated from, relative to its user turn's
    /// segments. Set once by the attempt's task.
    struct AttemptInput {
        var carriedIn: [Message] = []
        var textStartSegment = 0
        var segmentEnd = 0
    }

    init(id: Int, kind: TurnKind) {
        self.id = id
        self.kind = kind
    }

    // MARK: - Hold gate

    var isHeld: Bool {
        lock.withLock { held }
    }

    func hold() {
        lock.withLock { held = true }
    }

    func release() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            held = false
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        pending.forEach { $0.resume() }
    }

    /// Returns once the attempt is not held, or immediately when it's
    /// cancelled (callers re-check cancellation afterwards).
    func waitUntilReleased() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock { () -> Bool in
                    if !held || cancelled || Task.isCancelled {
                        return true
                    }
                    waiters[id] = continuation
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            let continuation = lock.withLock { waiters.removeValue(forKey: id) }
            continuation?.resume()
        }
    }

    /// Cancels the task and wakes anything waiting at a gate.
    /// Call under the assistant lock (it reads `task`).
    func cancel() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            cancelled = true
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        pending.forEach { $0.resume() }
        task?.cancel()
    }

    // MARK: - Input

    func setInput(_ value: AttemptInput) {
        lock.withLock { input = value }
    }

    var attemptInput: AttemptInput {
        lock.withLock { input }
    }

    // MARK: - Progress (durable messages from the conversation engine)

    func recordProgress(_ message: Message) {
        lock.withLock { progressMessages.append(message) }
    }

    var progress: [Message] {
        lock.withLock { progressMessages }
    }

    /// At least one tool actually ran (its result is in progress).
    var ranTools: Bool {
        lock.withLock { progressMessages.contains { $0.role == "tool" } }
    }

    // MARK: - Spoken sentences

    /// Counts a sentence handed to the speech queue; returns its yield index.
    func noteYield() -> Int {
        lock.withLock {
            defer { yieldCount += 1 }
            return yieldCount
        }
    }

    /// A tool batch is about to run: sentences yielded after this belong to
    /// the next (possibly final) round.
    func markToolRound() {
        lock.withLock { finalRoundStartYield = yieldCount }
    }

    func addSentence(_ text: String, yieldIndex: Int) -> Int {
        lock.withLock {
            sentences.append(SentenceRecord(text: text, yieldIndex: yieldIndex))
            return sentences.count - 1
        }
    }

    func markSentenceStarted(_ index: Int) {
        lock.withLock {
            guard sentences.indices.contains(index) else { return }
            sentences[index].started = true
        }
    }

    /// The final reply as far as the user heard it: sentences of the last
    /// round that started playing (the last one possibly cut off).
    var spokenFinalReply: String {
        lock.withLock {
            sentences
                .filter { $0.started && $0.yieldIndex >= finalRoundStartYield }
                .map(\.text)
                .joined(separator: " ")
        }
    }

    // MARK: - History helpers

    /// The parts of `progress` worth keeping when the attempt didn't finish:
    /// the user message and every tool round. Unfinished rounds are padded
    /// with "not run" results so each tool call has a result; unspoken reply
    /// text and retry prompts are dropped.
    static func completedToolRounds(_ progress: [Message]) -> [Message] {
        var output: [Message] = []
        var openCalls: [ToolCall] = []
        var resultsSeen = 0

        func closeRound() {
            for _ in resultsSeen..<max(resultsSeen, openCalls.count) {
                output.append(Message(role: "tool", content: notRunToolResult))
            }
            openCalls = []
            resultsSeen = 0
        }

        for message in progress {
            switch message.role {
            case "user":
                if output.isEmpty {
                    output.append(message)
                }
            case "assistant":
                guard let calls = message.toolCalls, !calls.isEmpty else {
                    continue
                }
                closeRound()
                output.append(message)
                openCalls = calls
            case "tool":
                output.append(message)
                resultsSeen += 1
            default:
                continue
            }
        }
        closeRound()
        return output
    }

    static let notRunToolResult =
        #"{"ok":false,"error":"Not run: the user interrupted before this tool ran."}"#
}

/// The result of recognizing one recorded speech segment.
struct SegmentResult: Sendable {
    let transcript: String
    let input: STTInput
    /// The VAD channel, for the logs.
    var vad = Data()

    static let empty = SegmentResult(
        transcript: "", input: STTInput(pcm: Data(), sampleRate: 16_000))
}

/// One user turn as it accumulates: the user may pause and keep talking
/// before Atlas responds, so a turn is a list of speech segments. Generation
/// attempts are started over the segments recognized so far; an attempt is
/// voided and restarted when the user adds more words before Atlas speaks.
///
/// Only touched under the assistant lock.
final class PendingUserTurn {
    let woke: Bool
    let interruptionNote: String?
    /// This turn opened the conversation (first-turn text rewrite applies;
    /// closing phrases don't).
    var startedConversation = false

    private(set) var segments: [SegmentResult?] = []
    var attempt: TurnContext?
    /// Segments covered by `attempt` when it started.
    var attemptSegmentCount = 0
    /// The most recently voided attempt; the next attempt carries over any
    /// tool rounds it completed.
    var lastVoided: TurnContext?
    /// One per segment that was long enough to use.
    var speakerStreams: [SpeakerStream] = []
    /// Side effects already applied for this turn, so a re-attempt doesn't
    /// repeat them.
    var preparation = Preparation()

    struct Preparation {
        var acknowledgedReminder = false
    }

    init(woke: Bool, interruptionNote: String?) {
        self.woke = woke
        self.interruptionNote = interruptionNote
    }

    var finishingSegments: Int {
        segments.filter { $0 == nil }.count
    }

    func addSegment() -> Int {
        segments.append(nil)
        return segments.count - 1
    }

    func complete(_ index: Int, with result: SegmentResult) {
        guard segments.indices.contains(index) else { return }
        segments[index] = result
    }

    var recognized: [SegmentResult] {
        segments.compactMap { $0 }
    }

    var fullTranscript: String {
        Self.joined(recognized)
    }

    /// Words recognized since the current attempt started.
    var hasWordsSinceAttempt: Bool {
        segments.dropFirst(attemptSegmentCount)
            .contains { !($0?.transcript.isEmpty ?? true) }
    }

    static func joined(_ results: some Sequence<SegmentResult>) -> String {
        results.map(\.transcript)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func combinedInput(_ results: [SegmentResult]) -> STTInput {
        var pcm = Data()
        for result in results {
            pcm.append(result.input.pcm)
        }
        let rate = results.first { $0.input.sampleRate > 0 }?.input.sampleRate ?? 16_000
        return STTInput(pcm: pcm, sampleRate: rate)
    }
}

/// One streaming STT session for one recorded segment. Feeds are serialized
/// so audio reaches the server in order.
final class RecognizerSegment: @unchecked Sendable {
    let id: Int
    let index: Int
    private let session: any SpeechRecognitionSession
    private let lock = NSLock()
    private var chain: Task<Void, Never> = Task {}

    init(id: Int, index: Int, session: any SpeechRecognitionSession) {
        self.id = id
        self.index = index
        self.session = session
    }

    private func enqueue(
        _ operation: @escaping @Sendable (any SpeechRecognitionSession) async -> Void
    ) {
        let session = self.session
        lock.withLock {
            let previous = chain
            chain = Task {
                await previous.value
                await operation(session)
            }
        }
    }

    func begin(preRoll: Data, sampleRate: Int) {
        enqueue { session in
            try? await session.begin()
            if !preRoll.isEmpty {
                try? await session.appendPCM16(preRoll, sourceSampleRate: sampleRate)
            }
        }
    }

    func append(_ pcm: Data, sampleRate: Int) {
        enqueue { session in
            try? await session.appendPCM16(pcm, sourceSampleRate: sampleRate)
        }
    }

    func cancel() {
        enqueue { session in
            try? await session.cancel()
        }
    }

    func finish() async -> SegmentResult {
        let pending = lock.withLock { chain }
        await pending.value
        do {
            let result = try await session.finishWithInput()
            return SegmentResult(
                transcript: TranscriptCorrection.apply(result.transcript),
                input: result.input
            )
        } catch {
            Log.system("\n[stt error] \(error.localizedDescription)")
            return .empty
        }
    }
}
