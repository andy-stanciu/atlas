import Foundation
import QuartzCore

// Protocols for everything VoiceAssistant talks to, so the turn logic can be
// driven by fakes in tests. The live implementations are wired up in
// AtlasRuntime.

protocol LLMServing: Sendable {
    func chatStream(
        messages: [Message],
        tools: [ToolDefinition],
        toolChoice: LLMClient.ToolChoice?,
        onDelta: (String) -> Void
    ) async throws -> Message
}

/// The conversational LLM plus the one-shot generators the assistant uses.
protocol AssistantLLM: LLMServing {
    func generateScheduledSpeech(
        text: String,
        kind: SpeechKind,
        announcementNumber: Int,
        isConversationInterruption: Bool
    ) async throws -> String

    /// How likely it is (0 to 1) that the conversation can end.
    func canEnd(_ check: EndCheck) async throws -> Double
}

protocol ToolServing: Sendable {
    func availableTools() async throws -> [ToolDefinition]
    /// `speakerSession` tells the name tools whose voices are in the room.
    func runTool(_ call: ToolCall, speakerSession: String?) async throws -> String
}

/// Tool server endpoints for scheduled speech (reminders, announcements).
protocol SpeechQueueServing: ToolServing {
    func nextSpeech() async throws -> PendingSpeech?
    func markAnnouncementDelivered(speechID: Int) async throws
}

protocol SpeakerIdentifying: Sendable {
    func appendAudio(sessionID: String, segmentID: Int, pcm: Data) async throws
    func identify(sessionID: String, segmentIDs: [Int]) async throws -> SpeakerReport
    func endSession(_ sessionID: String) async throws -> Data
    func markNameAsked(sessionID: String, voice: Int) async throws
}

/// Synthesizes one sentence to 24 kHz s16le mono PCM. Blocking.
protocol SpeechSynthesizing: Sendable {
    func synthesize(text: String) throws -> Data
}

/// One streaming STT session (one recorded speech segment).
protocol SpeechRecognitionSession: Sendable {
    func begin() async throws
    func appendPCM16(_ pcm: Data, sourceSampleRate: Int) async throws
    func finishWithInput() async throws -> (transcript: String, input: STTInput)
    func cancel() async throws
}

/// Creates a session that reports smoothed pause scores and word arrivals.
typealias SpeechRecognizerFactory =
    @Sendable (
        _ onPauseScore: @escaping @Sendable (Double) -> Void,
        _ onWord: @escaping @Sendable () -> Void
    ) -> any SpeechRecognitionSession

/// The downlink side of the satellite link.
protocol SatelliteOutput: AnyObject, Sendable {
    /// Queues a TTS/sfx burst. `onStart` fires when the burst starts going out
    /// on the wire; `completion(true)` after it has played, `false` if dropped.
    func enqueue(
        pcm: Data,
        onStart: (@Sendable () -> Void)?,
        completion: @escaping (Bool) -> Void
    )
    func interruptPlayback()
    func setLEDState(_ state: SatelliteLEDState)
    func setListening(_ on: Bool)
    func resync()
    func sendMusicDuck(gain: Float, cutoffHz: Double)
}

protocol SoundEffectPlaying: AnyObject {
    /// Returns false when the effect doesn't exist (nothing plays).
    @discardableResult
    func play(_ name: String, volume: Float) -> Bool
}

extension SoundEffectPlaying {
    @discardableResult
    func play(_ name: String) -> Bool {
        play(name, volume: Config.sfxVolume)
    }
}

/// Behavior switches that tests need to pin regardless of Config.
struct AssistantSettings {
    var verboseToolCalling = Config.verboseToolCalling
    var enableToolCallSfx = Config.enableToolCallSfx
    var playThinkingFillers = !Config.lowLatencyMode
}

struct AssistantDependencies {
    var satellite: any SatelliteOutput
    var soundEffects: any SoundEffectPlaying
    var tts: any SpeechSynthesizing
    var makeRecognizer: SpeechRecognizerFactory
    var llm: any AssistantLLM
    var toolServer: any SpeechQueueServing
    var speaker: any SpeakerIdentifying
    var settings = AssistantSettings()
    var now: @Sendable () -> CFTimeInterval = { CACurrentMediaTime() }
}

// MARK: - Live conformances

extension LLMClient: AssistantLLM {
    func chatStream(
        messages: [Message],
        tools: [ToolDefinition],
        toolChoice: ToolChoice?,
        onDelta: (String) -> Void
    ) async throws -> Message {
        try await chatStream(
            messages: messages,
            tools: tools,
            temperature: Config.llmDefaultTemperature,
            toolChoice: toolChoice,
            onDelta: onDelta
        )
    }
}

extension ToolServerClient: SpeechQueueServing {}
extension SpeakerClient: SpeakerIdentifying {}
extension TTSClient: SpeechSynthesizing {}
extension STTClient: SpeechRecognitionSession {}
extension SatelliteLink: SatelliteOutput {}
extension SoundEffects: SoundEffectPlaying {}
