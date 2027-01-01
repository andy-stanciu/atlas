import Foundation

struct Config {
    // Servers
    static let llmURL = URL(
        string: ProcessInfo.processInfo.environment["ATLAS_LLM_URL"]
            ?? "http://192.168.1.232:8000/v1"
    )!
    static let ttsServerHost =
        ProcessInfo.processInfo.environment["ATLAS_TTS_HOST"]
        ?? "192.168.1.232"
    static let ttsServerPort = 8767
    static let sttServerHost =
        ProcessInfo.processInfo.environment["ATLAS_STT_HOST"]
        ?? "192.168.1.232"
    static let sttServerPort = 8080
    static let sttServerAPIKey = "public_token"
    static let toolServerURL = URL(string: "http://127.0.0.1:8090")!
    static let toolServerTimeout: TimeInterval = 5
    static let satellitePort = 8765
    static let satelliteDownlinkSampleRate: Double = 24_000
    static let speakerIdentificationTimeout: TimeInterval = 2
    static let speechPollIntervalSeconds: TimeInterval = 2

    // Satellite link
    static let musicBacklogFrames = 10  // 200 ms at 20 ms/frame; older music is dropped
    static let linkWritePatienceMs: Int32 = 2_000

    // LLM / tool loop
    static let llmModel = "qwen3.8:27b"
    static let llmDefaultTemperature = 0.2
    static let llmMaxTokens = 400
    static let maxToolLoopSteps = 16
    static let lowLatencyMode = true
    static let verboseToolCalling = false
    static let enableToolCallSfx = false
    static let llmPrefixStabilityCheck = false
    static let maxHistoryMessages = 24
    static let historyTrimTarget = 14

    // Reminders
    static let reminderRepeatIntervalSeconds: TimeInterval = 30
    static let reminderMaxAnnouncements = 20

    // Music
    static let musicFIFOPath = "/tmp/atlas-music.fifo"
    static let musicSourceSampleRate: Double = 44_100
    static let musicDownlinkSampleRate: Double = 48_000
    static let musicMaxVolume: Float = 0.5
    static let musicDuckGain: Float = 0.1
    static let musicDuckLowPassHz: Double = 1_500
    static let musicOpenLowPassHz: Double = musicDownlinkSampleRate / 2

    // Audio / VAD
    static let audioFrameMilliseconds: Double = 20
    static let speechThreshold: Float = 0.035
    static let speechPeakThreshold: Float = 0.08
    static let startSpeechFrames = 4
    static let interruptSpeechFrames = 4
    static let endSilenceFrames = 125  // 2.5s at 20ms/frame
    static let minimumRecordingBytes = 2_000
    static let preRollMilliseconds = 800
    static let speculativeEndpointingEnabled = true
    static let speculativePauseScoreThreshold: Double = 0.7
    static let speculativeEarlySilenceFrames = 15  // ~300ms at 20ms/frame

    // Conversation timing
    /// End the conversation when `EndCheck` is at least this sure. Lower means
    /// Atlas closes more eagerly.
    static let endCheckThreshold = 0.5
    static let endCheckTimeoutSeconds: TimeInterval = 3.0
    /// Fallback when the check didn't end it.
    static let conversationTimeoutSeconds: TimeInterval = 5.0
    static let interruptGracePeriodSeconds: CFTimeInterval = 1.0
    static let conversationRetrySeconds: TimeInterval = 0.25

    // Wake word. The satellite detects "hey atlas" on-device; these names are
    // matched in transcripts (normalized, lowercase) to recognize a wake
    // greeting. "alice" is a common STT mishearing of "atlas".
    static let wakeGreeting = "Hey Atlas"
    static let wakeWords: Set<String> = ["atlas", "alice"]

    /// User-facing times. Same as TIMEZONE in the tool server.
    static let timeZone = TimeZone(identifier: "America/Los_Angeles")!

    // Speaker identification
    static let speakerChunkBytes = 16_000  // 0.5 s at 16 kHz
    static let nameQuestion =
        "By the way, I don't know your name yet. "
        + "What should I call you? No worries if you'd rather not say."

    // Spoken feedback
    static let thinkingFillers = [
        "One second, please.",
        "One moment, please.",
        "Let me think.",
        "I'm thinking, one second.",
        "I'm thinking, one moment.",
        "Give me a moment.",
        "Give me a second.",
        "One second.",
        "One moment.",
        "Just a moment.",
        "Just a second.",
        "Just a moment, please.",
        "Give me a second.",
    ]
    static let sfxVolume: Float = 0.3
    static let speakingVolume: Float = 0.4

    // Persistent logging
    static let persistentLogMode = true
    static let logRootPath: String = {
        let raw =
            ProcessInfo.processInfo.environment["ATLAS_LOG_ROOT"]
            ?? "~/workplace/atlas/logs"
        return (raw as NSString).expandingTildeInPath
    }()

    // Debug logging
    static let debugAudioLevels = false
    static let debugMicRecording = false
    static let debugTurnRecording = false
    static let debugDownlinkStats = false
    static let printTimingDebug = false
    static let printPostprocessDebug = false
    static let printSpeakerDebug = true
    static let printToolCallDebug = true
    static let printEndpointDebug = false
    static let printMusicDebug = false
    static let printLinkDebug = false
    static let printLinkStalls = true
    static let printConnectionDebug = true
    static let linkStallMs: Double = 60
    static let debugMicRecordingPath = "/tmp/atlas-mic-debug.wav"
    static let debugMicRecordingSeconds = 60
    static let debugTurnRecordingPath: String = "/tmp"
}
