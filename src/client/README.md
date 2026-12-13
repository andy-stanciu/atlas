# Atlas client

The Swift executable `atlas` is the brain of Atlas. It runs on the Mac and owns everything in a conversation: the satellite connection, turn-taking, speech recognition, the LLM tool loop, speech synthesis, scheduled speech (reminders and announcements), speaker enrollment, and music streaming to the satellite.

It's a single SwiftPM target (`Package.swift`, macOS 14+) with no external dependencies.

## Running

```bash
swift build
swift run atlas                 # normal operation
swift run atlas --test          # regression suite (see below)
```

On start-up the client:
1. Opens a test session with the STT server and exits with a fatal error if it isn't reachable.
2. Listens for the satellite on TCP `:8765`.
3. Creates `/tmp/atlas-music.fifo` and starts reading music from it.
4. Starts polling the tool server for scheduled speech.

It expects the tool server on `127.0.0.1:8090` and the LLM/STT/TTS servers on the desktop.

### Configuration

All tuning lives in [`Config.swift`](Sources/atlas/Config.swift) as static constants: server endpoints, LLM model and limits, VAD and endpointing thresholds, conversation timeouts, wake words, speaker-recognition thresholds, volumes, music ducking, logging and debug switches. A few values can be overridden with environment variables:

| Variable | Default | Purpose |
|---|---|---|
| `ATLAS_LLM_URL` | `http://192.168.1.232:8000/v1` | OpenAI-compatible base URL |
| `ATLAS_STT_HOST` | `192.168.1.232` | Kyutai STT host (port 8080) |
| `ATLAS_TTS_HOST` | `192.168.1.232` | Kokoro TTS host (port 8767) |
| `ATLAS_LOG_ROOT` | `~/workplace/atlas/logs` | Persistent log directory |
| `ATLAS_LOG_COLOR` | auto | `0` disables ANSI colors |

## Architecture

```mermaid
flowchart TB
    subgraph Net["networking/"]
        SAT[SatelliteLink<br/>TCP server :8765]
        STTC[STTClient<br/>WebSocket]
        LLMC[LLMClient<br/>SSE streaming]
        TTSC[TTSClient<br/>TCP]
        TSC[ToolServerClient]
        SPK[SpeakerClient]
    end

    subgraph Asst["assistant/"]
        VA["VoiceAssistant<br/>(state machine, split across VoiceAssistant*.swift)"]
        CE[ConversationEngine<br/>tool loop]
        SEC[SpeakerEnrollmentCoordinator]
        PP["SentenceAccumulator · ReplyPostProcessor<br/>TranscriptCorrection · ConversationClosing"]
    end

    subgraph Audio["audio/"]
        PB[AudioPlayback]
        SFX[SoundEffects]
        MS[MusicStream]
    end

    NC[notifications/<br/>NotificationCoordinator]

    SAT -- "mic frames, wake events" --> VA
    VA -- "PCM" --> STTC
    VA --> CE --> LLMC
    CE --> TSC
    VA --> SEC --> SPK
    VA --> PP
    VA --> PB --> TTSC
    PB -- "TTS frames" --> SAT
    SFX --> SAT
    MS -- "music frames" --> SAT
    NC -- "poll /speech/next" --> TSC
    NC -- "deliver" --> VA
```

### Source map

| Path | Responsibility |
|---|---|
| `main.swift` | Entry point: runs the assistant, or the regression suite with `--test`. |
| `Config.swift` | All constants and env overrides. |
| `Models.swift`, `JSONValue.swift` | OpenAI chat/tool wire types; tool-server and speaker response types. |
| `Log.swift`, `PersistentLog.swift` | Colored console logging with per-category switches; session/conversation/turn logs on disk. |
| `assistant/VoiceAssistant.swift` | Core object: state, dependencies, LED state mapping. Behavior is split into extensions: |
| `assistant/VoiceAssistantAudio.swift` | Per-frame VAD, pre-roll, endpointing, barge-in. |
| `assistant/VoiceAssistantWake.swift` | Wake events from the satellite, uplink hold, first-turn text. |
| `assistant/VoiceAssistantSTT.swift` | Serialized feeding of the STT session. |
| `assistant/VoiceAssistantTurns.swift` | A finished recording → transcript → speaker ID → closing detection → generation turn. |
| `assistant/ToolLoop.swift` | Runs `ConversationEngine` for a turn, streams sentences to TTS, updates and trims history. |
| `assistant/VoiceAssistantConversation.swift` | Conversation start/end, timeouts, per-conversation tool cache, wake-word matching. |
| `assistant/VoiceAssistantPlayback.swift` | Playback bookkeeping, thinking fillers, tool cues, reminder/announcement delivery. |
| `assistant/VoiceAssistantMusic.swift` | Music duck target from assistant state. |
| `assistant/ConversationEngine.swift` | LLM ↔ tool loop (≤ `maxToolLoopSteps`), forced `address_reminder` when a reminder is active. Also used by the regression suite. |
| `assistant/ConversationDependencies.swift` | `LLMServing`/`ToolServing` protocols so the engine can run against fakes. |
| `assistant/SystemPrompts.swift` | The main system prompt and every per-turn instruction. |
| `assistant/SentenceAccumulator.swift` | Splits the streamed reply into speakable chunks (≥ 50 chars per sentence, forced split near 300). |
| `assistant/ReplyPostProcessor.swift` | Drops emoji and trailing "anything else?" offers; spells clock times as words. |
| `assistant/TranscriptCorrection.swift` | Fixes common STT mishearings ("alice"/"alex" → "Atlas", "buy Atlas" → "Bye, Atlas"). |
| `assistant/ConversationClosing.swift` | Detects closing phrases addressed to Atlas ("thanks Atlas", "that's all Atlas"). |
| `assistant/SpeakerEnrollmentCoordinator.swift` | Anonymous enrollment, reinforcement, asking for and applying a name. |
| `networking/SatelliteLink.swift` | TCP server for the satellite: frame parsing, paced TTS bursts, music backlog, control frames. |
| `networking/LinkStats.swift` | Link write/stall diagnostics. |
| `networking/STTClient.swift`, `MsgPack.swift` | Kyutai streaming STT over WebSocket + MessagePack; 16 → 24 kHz resampling; pause-score smoothing. |
| `networking/LLMClient.swift`, `LLMPrefixStability.swift` | Streaming chat completions with tool calls; one-shot generators for scheduled speech and name extraction; optional prefix-cache regression check. |
| `networking/TTSClient.swift` | Kokoro TTS client (one request at a time, auto-reconnect). |
| `networking/ToolServerClient.swift`, `SpeakerClient.swift` | Tool server HTTP API. |
| `notifications/` | `NotificationCoordinator` (actor): polls the speech queue, repeats reminders, tracks acknowledgement. |
| `audio/AudioPlayback.swift` | Synthesize → scale → enqueue on the satellite, with turn-ID checks so stale audio is dropped. |
| `audio/SoundEffects.swift` | Bundled MP3/WAV cues decoded to 24 kHz PCM. |
| `audio/MusicStream.swift` | Reads 44.1 kHz stereo PCM from the librespot FIFO, resamples to 48 kHz, paces 20 ms frames. |
| `audio/WAVUtilities.swift` | WAV writing. |
| `resources/sfx/` | Startup/shutdown/reminder/announcement sounds and per-tool spoken cues. |
| `test/` | Regression suite. |

## Turn-taking

```mermaid
stateDiagram-v2
    [*] --> listening
    listening --> recording: wake event, or 4 voiced frames<br/>while a conversation is open
    recording --> processing: end of turn
    recording --> listening: too short
    processing --> speaking: first audio queued
    processing --> listening: no wake word / no speech / error
    speaking --> recording: barge-in (4 voiced frames after 1 s)
    speaking --> listening: playback drained
    listening --> [*]: 5 s idle → conversation ends
```

- **VAD:** a frame counts as voiced when the VAD channel's RMS ≥ 0.035 or peak ≥ 0.08. An 800 ms pre-roll is kept so the start of a follow-up turn isn't clipped. Wake turns use the satellite's own replayed pre-roll instead.
- **Endpointing:** Kyutai's pause score is smoothed (fast rise, slow fall). A turn ends early when the score is ≥ 0.7 after 15 silent frames (~300 ms); otherwise it ends after 125 silent frames (2.5 s).
- **Wake vs. follow-up:** outside a conversation, a turn is only accepted if the satellite reported a wake word or the transcript contains a wake word (`Config.wakeWords`). The wake word itself is stripped and the first turn is sent to the LLM as "Hey Atlas, …".
- **Conversation lifetime:** each recognized word resets a 5 s timeout. The timeout starts again when playback drains. When the conversation ends, history is reset and the shutdown sound plays.
- **Barge-in:** stops playback on the satellite (`CTRL_FLUSH`) and cancels the generation task. If the interrupted audio was a thinking filler, the pending user text is merged into the new turn.

## Conversation engine and prompts

`ConversationEngine.respond` appends the user message, plus a trailing user message with any per-turn instructions (speaker name, active-reminder rules, closing/farewell, name request), then loops: stream a completion → run any tool calls against the tool server → repeat until the model produces text.

- History is capped at 24 messages and trimmed to the most recent 14 (the system prompt is always kept).
- Prompts are deliberately prefix-stable for vLLM's prefix cache: the system prompt and history never change mid-conversation, and JSON is encoded with sorted keys. Set `Config.llmPrefixStabilityCheck = true` to log whenever the shared prefix between consecutive requests shrinks.
- While a reminder is active, the first step uses `tool_choice` to force `address_reminder`. A closing phrase acknowledges the reminder directly, without the LLM.
- Tool definitions are fetched from the tool server at the start of each conversation, so edits to `tools.json` apply to the next conversation.

## Scheduled speech

`NotificationCoordinator` polls `GET /speech/next` every 2 s. Delivery only starts when the assistant is idle (state `listening`, no audio queued).

- **Announcements** are phrased by the LLM (verbatim, maybe with "Heads up"), played once, then marked delivered.
- **Reminders** are phrased by the LLM (with "reminder number N" on repeats), played every 30 s up to 20 times, and open a conversation so you can reply. "Done", "cancel it" and similar replies go through `address_reminder`; a polite "thanks" keeps the reminder active.

## Speaker recognition

Each turn's WAV goes to `POST /speaker/identify` (2 s timeout).

- **Known, named** speakers get a speaker-context instruction ("the current user's name is …").
- **Unknown/uncertain** clips of 3 s or more trigger an anonymous enrollment, once per anonymous speaker.
- **Confident matches** (similarity ≥ 0.6, ≥ 3 s of audio) are sent to `/reinforce` to improve the profile. For anonymous profiles, the server sets `ask_identification` every third accepted sample. The client then speaks a "By the way…" name request after the reply, extracts the name from the answer with a one-shot LLM call, and calls `/promote`.

## Satellite link

`SatelliteLink` is a raw TCP server (one satellite at a time; a new connection replaces the old one). The wire protocol is shared with the firmware; see the [satellite README](../satellite/README.md#wire-protocol). TTS audio is sent as 20 ms frames on absolute deadlines. Music frames go through a small backlog (200 ms) and are dropped rather than blocking when the socket is full.

## Logs

With `Config.persistentLogMode` on, each run writes to `$ATLAS_LOG_ROOT/session-<timestamp>/`:

```
session-2026-10-24T15-22-03/
├── full-transcript.txt
├── conversation-1/
│   ├── conversation-transcript.txt
│   ├── turn-1-speech.wav
│   ├── turn-1-speech.txt
│   └── turn-1-response.txt      # tool calls, tool results, spoken reply
└── unattached/                  # turns outside a conversation (e.g. no wake word)
```

The `print*Debug` / `debug*` switches in `Config.swift` enable extra console categories (timing, endpointing, tool calls, speaker ID, link stats) and debug WAV dumps under `/tmp`.

## Regression suite

`swift run atlas --test` sends each case in `test/RegressionCases+*.swift` through `ConversationEngine` with the real LLM and a fake tool server (`RegressionToolServer`) that records calls and returns canned results. Tool definitions are loaded from `../tool-server/tools.json`, so the suite always tests the real schemas.

Each case can assert required/forbidden tools, argument values or substrings, call counts and call order. The process exits non-zero if any case fails, and the full output is saved to `logs/regression/regression-<timestamp>.txt`.

To add a case, append to the relevant `RegressionCases+<Area>.swift` file. If it uses a new tool, give the tool a canned result in `RegressionToolServer`.

## Tool cues

`resources/sfx/tool_<name>.mp3` are short spoken cues ("Adjusting the lights.") played when `Config.verboseToolCalling` is on. To regenerate them with Kokoro (needs `uv` and `ffmpeg`):

```bash
./regenerate_tool_cues.sh
```

The cue text lives in `render_tool_cues.py`. `pyproject.toml` in this directory exists only for that script.
