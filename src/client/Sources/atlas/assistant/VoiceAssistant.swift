import Foundation
import QuartzCore

/// The turn-taking brain. Audio arrives through `handleAudio`; everything
/// else it talks to is behind `AssistantDependencies`, so tests can drive it
/// with fakes. `AtlasRuntime` wires up the live dependencies.
///
/// Turn model (see Turn.swift):
/// - A *user turn* (`pendingTurn`) is one or more recorded speech segments.
///   It stays open until Atlas starts audibly responding to it.
/// - Each user turn runs as one or more *attempts* (`activeTurn`), each with a
///   new monotonically increasing turn ID. Speech before Atlas starts
///   responding holds the attempt; if the new speech has words, the attempt
///   is voided and a new one runs over all of the turn's segments.
/// - Speech after Atlas started responding is a barge-in: the attempt is
///   interrupted, history keeps only what the user heard, and a new turn
///   starts.
final class VoiceAssistant {
    let lock = NSRecursiveLock()

    let ttsQueue = DispatchQueue(
        label: "atlas.tts",
        qos: .userInitiated
    )
    let lifecycleQueue = DispatchQueue(
        label: "atlas.lifecycle",
        qos: .userInitiated
    )

    let satellite: any SatelliteOutput
    let soundEffects: any SoundEffectPlaying
    let llm: any AssistantLLM
    let toolServer: any SpeechQueueServing
    let speakerClient: any SpeakerIdentifying
    let makeRecognizer: SpeechRecognizerFactory
    let settings: AssistantSettings
    let now: @Sendable () -> CFTimeInterval
    let playback: AudioPlayback
    var notificationCoordinator: NotificationCoordinator?

    var state: AssistantState = .listening {
        didSet {
            updateLEDState()
            updateMusicDuck()
            updateSatelliteListening()
        }
    }
    var conversationActive = false {
        didSet {
            updateLEDState()
            updateMusicDuck()
            updateSatelliteListening()
        }
    }
    var recording = Data()
    /// The VAD channel of `recording`, kept only for the logs.
    var recordingVAD = Data()
    var recordingSampleRate: Double = 16_000

    var preRollBuffers = [(speech: Data, vad: Data)]()
    var preRollBytes = 0

    var speechFrames = 0
    var silenceFrames = 0
    var queuedAudioBuffers = 0
    var speakingStartedAt: CFTimeInterval = 0

    var wakeLatched = false {
        didSet { updateMusicDuck() }
    }
    var wakeReplayFrames = 0

    // Debug metering; only touched on the satellite audio queue
    var micDebugFrames = 0
    var micDebugMaxRMS: Float = 0
    var micDebugMaxPeak: Float = 0

    var conversationTimeoutWorkItem: DispatchWorkItem?
    /// The end check said yes: end as soon as Atlas and the user are quiet.
    /// Survives noise, but new words clear it (see `cancelEnding`).
    var endWhenQuiet = false
    var endCheckTask: Task<Void, Never>?

    // MARK: Turns

    /// The tool server's speaker session for this conversation. Outside a
    /// conversation, every new turn gets its own.
    var speakerSessionID = UUID().uuidString
    var nextTurnID = 1
    var nextSegmentID = 1
    /// The generation attempt that may currently speak, run tools, and commit.
    var activeTurn: TurnContext?
    /// The user turn being collected; nil once Atlas starts responding to it.
    var pendingTurn: PendingUserTurn?
    /// The STT session for the segment being recorded.
    var currentSegment: RecognizerSegment?
    var currentPauseScore: Double = 0
    /// Set by a barge-in; carried into the next user turn's instructions.
    var pendingInterruptionNote: String?

    /// Voice to ask for a name once the current reply has finished playing.
    var pendingNameQuestion: Int?

    // MARK: Playback

    /// Bumped whenever playback is flushed, so completions of dropped
    /// buffers are ignored.
    var playbackEpoch = 0
    /// The attempt whose response audio is playing (for trimming history to
    /// what was heard on barge-in).
    var speakingTurn: TurnContext?
    var currentPlaybackPurpose: PlaybackPurpose? {
        didSet {
            updateLEDState()
        }
    }
    var processingTurnIsLive = false {
        didSet {
            updateLEDState()
        }
    }
    var lastThinkingFiller: String?

    var history = [
        Message(role: "system", content: SystemPrompts.mainSystemPrompt)
    ]
    var cachedTools: [ToolDefinition]?

    init(dependencies: AssistantDependencies) {
        satellite = dependencies.satellite
        soundEffects = dependencies.soundEffects
        llm = dependencies.llm
        toolServer = dependencies.toolServer
        speakerClient = dependencies.speaker
        makeRecognizer = dependencies.makeRecognizer
        settings = dependencies.settings
        now = dependencies.now

        playback = AudioPlayback(tts: dependencies.tts, queue: ttsQueue)
    }

    deinit {
        notificationCoordinator = nil
    }

    func isCurrentTurn(_ turn: TurnContext) -> Bool {
        lock.withLock {
            activeTurn === turn && !turn.voided
        }
    }

    func updateLEDState() {
        let ledState: SatelliteLEDState = lock.withLock {
            switch state {
            case .listening:
                return conversationActive ? .conversationOpen : .idle
            case .recording:
                return .recording
            case .processing:
                return processingTurnIsLive ? .processing : .idle
            case .speaking:
                return currentPlaybackPurpose == .thinkingFiller
                    ? .processing
                    : .speaking
            }
        }
        satellite.setLEDState(ledState)
    }
}
