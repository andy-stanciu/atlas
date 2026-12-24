import Foundation

/// Wires the live services into a VoiceAssistant and starts them.
final class AtlasRuntime {
    let link: SatelliteLink
    let assistant: VoiceAssistant
    let musicStream: MusicStream

    init() {
        link = SatelliteLink(port: UInt16(Config.satellitePort))
        assistant = VoiceAssistant(
            dependencies: AssistantDependencies(
                satellite: link,
                soundEffects: SoundEffects(satellite: link),
                tts: TTSClient(),
                makeRecognizer: { onPauseScore, onWord in
                    STTClient(onPauseScoreUpdate: onPauseScore, onWordReceived: onWord)
                },
                llm: LLMClient(),
                toolServer: ToolServerClient(),
                speaker: SpeakerClient()
            )
        )
        musicStream = MusicStream(satellite: link)

        link.onAudio = { [weak assistant] speech, vad, count in
            assistant?.handleAudio(samples: speech, vad: vad, count: count)
        }
        link.onDisconnect = { [weak assistant] in
            assistant?.handleSatelliteDisconnect()
        }
        link.onWake = { [weak assistant] replay in
            assistant?.armWake(replayFrames: replay)
        }
    }

    func start() async throws {
        Log.system("Checking connectivity to the Atlas STT server...")
        do {
            try await STTClient().verifyReachable()
            Log.system("Atlas STT server is reachable.")
        } catch {
            fatalError(
                "Could not reach the Atlas STT server — make sure the "
                    + "'atlas-stt' systemd service is running on the desktop: "
                    + error.localizedDescription
            )
        }

        try link.start()
        musicStream.start()
        assistant.startNotificationCoordinator()

        Log.system(
            """
            Satellite listener started on port \(Config.satellitePort).
            Waiting for the satellite to connect...
            """
        )
    }
}
