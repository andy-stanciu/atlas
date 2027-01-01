# Atlas client

The Swift executable `atlas` is the brain of Atlas. It runs on the Mac and owns everything in a conversation: the satellite connection, turn-taking, speech recognition, the LLM tool loop, speech synthesis, scheduled speech (reminders and announcements), asking for names, and music streaming to the satellite.

It's a SwiftPM executable target (`Package.swift`, macOS 14+) with no external dependencies, plus a unit-test target (`Tests/atlasTests`).

## Running

```bash
swift build
swift run atlas                 # normal operation
swift run atlas --test          # regression suite (see below)
swift run atlas --test Names    # only cases whose name contains "Names"
./test.sh                       # turn-taking unit tests (see below)
```

On start-up the client:
1. Opens a test session with the STT server and exits with a fatal error if it isn't reachable.
2. Listens for the satellite on TCP `:8765`.
3. Creates `/tmp/atlas-music.fifo` and starts reading music from it.
4. Starts polling the tool server for scheduled speech.

It expects the tool server on `127.0.0.1:8090` and the LLM/STT/TTS servers on the desktop.

### Configuration

All tuning lives in [`Config.swift`](Sources/atlas/Config.swift) as static constants: server endpoints, LLM model and limits, VAD and endpointing thresholds, conversation timeouts, wake words, volumes, music ducking, logging and debug switches. A few values can be overridden with environment variables:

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
        SS[SpeakerStream]
        PP["SentenceAccumulator · ReplyPostProcessor<br/>TranscriptCorrection · EndCheck"]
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
    VA -- "TTS frames" --> SAT
    SFX --> SAT
    MS -- "music frames" --> SAT
    NC -- "poll /speech/next" --> TSC
    NC -- "deliver" --> VA
```

### Source map

| Path | Responsibility |
|---|---|
| `main.swift` | Entry point: runs the assistant, or the regression suite with `--test`. |
| `AtlasRuntime.swift` | Wires the live satellite link, STT/TTS/LLM/tool/speaker clients, and music stream into a `VoiceAssistant`. |
| `Config.swift` | All constants and env overrides. |
| `Models.swift`, `JSONValue.swift` | OpenAI chat/tool wire types; tool-server and speaker response types. |
| `Log.swift`, `PersistentLog.swift` | Colored console logging with per-category switches; session/conversation/turn logs on disk. |
| `assistant/VoiceAssistant.swift` | Core object: state, injected dependencies, LED state mapping. Behavior is split into extensions: |
| `assistant/Turn.swift` | `TurnContext` (one generation attempt: ID, hold gate, progress, spoken sentences), `PendingUserTurn` (the segments of one user turn), `RecognizerSegment` (one STT session). |
| `assistant/VoiceAssistantAudio.swift` | Per-frame VAD, pre-roll, endpointing; continuation vs. barge-in while Atlas is busy. |
| `assistant/VoiceAssistantWake.swift` | Wake events from the satellite, uplink hold, first-turn text. |
| `assistant/VoiceAssistantSTT.swift` | Recording segments: one STT session each, word events, end of segment. |
| `assistant/VoiceAssistantTurns.swift` | Turn lifecycle: start/hold/void/supersede attempts; transcript → speaker ID → generation → history commit → end check; trimming history on barge-in; proactive turns. |
| `assistant/ToolLoop.swift` | Runs `ConversationEngine` for an attempt and streams its sentences to TTS. |
| `assistant/VoiceAssistantConversation.swift` | Conversation start/end, the end check, timeouts, per-conversation tool cache, wake-word matching. |
| `assistant/VoiceAssistantPlayback.swift` | Playback bookkeeping (epochs, the hold gate), thinking fillers, tool cues, reminder/announcement delivery. |
| `assistant/VoiceAssistantMusic.swift` | Music duck target from assistant state. |
| `assistant/ConversationEngine.swift` | LLM ↔ tool loop (≤ `maxToolLoopSteps`). Also used by the regression suite. |
| `assistant/ConversationDependencies.swift` | Protocols for everything the assistant talks to (satellite, sfx, TTS, STT sessions, LLM, tool server, speaker service), so the engine and the assistant can run against fakes. |
| `assistant/CurrentDateTime.swift` | The date and time added to the latest user message. |
| `assistant/SystemPrompts.swift` | The main system prompt and every per-turn instruction. |
| `assistant/SentenceAccumulator.swift` | Splits the streamed reply into speakable chunks (≥ 50 chars per sentence, forced split near 300). |
| `assistant/ReplyPostProcessor.swift` | Drops emoji and trailing "anything else?" offers; spells clock times as words. |
| `assistant/TranscriptCorrection.swift` | Fixes common STT mishearings ("alice"/"alex" → "Atlas", "buy Atlas" → "Bye, Atlas"). |
| `assistant/EndCheck.swift` | The small LLM request that decides whether the conversation can end. |
| `assistant/SpeakerStream.swift` | Streams a recorded segment to the tool server for speaker ID while the user talks. |
| `networking/SatelliteLink.swift` | TCP server for the satellite: frame parsing, paced TTS bursts, music backlog, control frames. |
| `networking/LinkStats.swift` | Link write/stall diagnostics. |
| `networking/STTClient.swift`, `MsgPack.swift` | Kyutai streaming STT over WebSocket + MessagePack; 16 → 24 kHz resampling; pause-score smoothing. |
| `networking/LLMClient.swift`, `LLMPrefixStability.swift` | Streaming chat completions with tool calls; one-shot generators for scheduled speech; optional prefix-cache regression check. |
| `networking/TTSClient.swift` | Kokoro TTS client (one request at a time, auto-reconnect). |
| `networking/ToolServerClient.swift`, `SpeakerClient.swift` | Tool server HTTP API. |
| `notifications/` | `NotificationCoordinator` (actor): polls the speech queue, repeats reminders, tracks acknowledgement. |
| `audio/AudioPlayback.swift` | Playback purposes; serialized TTS synthesis that skips sentences whose turn went stale. |
| `audio/SoundEffects.swift` | Bundled MP3/WAV cues decoded to 24 kHz PCM. |
| `audio/MusicStream.swift` | Reads 44.1 kHz stereo PCM from the librespot FIFO, resamples to 48 kHz, paces 20 ms frames. |
| `audio/WAVUtilities.swift` | WAV writing. |
| `resources/sfx/` | Startup/shutdown/reminder/announcement sounds and per-tool spoken cues. |
| `test/` | Regression suite. |
| `../Tests/atlasTests/` | Turn-taking unit tests with fakes for every dependency. |

## Turn-taking

```mermaid
stateDiagram-v2
    [*] --> listening
    listening --> recording: wake event, or 4 voiced frames<br/>while a conversation is open
    recording --> processing: end of segment
    processing --> recording: more speech before Atlas responds<br/>(continuation: attempt on hold)
    processing --> speaking: first audio queued
    processing --> listening: no wake word / no speech / nothing to say / error
    speaking --> processing: playback drained, turn still working
    speaking --> recording: barge-in
    processing --> recording: barge-in after a tool cue
    speaking --> listening: playback drained, turn done
    listening --> [*]: 5 s idle → conversation ends
```

- **VAD:** a frame counts as voiced when the VAD channel's RMS ≥ 0.035 or peak ≥ 0.08. An 800 ms pre-roll is kept so the start of a follow-up turn isn't clipped. Wake turns use the satellite's own replayed pre-roll instead.
- **Endpointing:** Kyutai's pause score is smoothed (fast rise, slow fall). A segment ends early when the score is ≥ 0.7 after 15 silent frames (~300 ms); otherwise it ends after 125 silent frames (2.5 s).
- **Wake vs. follow-up:** outside a conversation, a turn is only accepted if the satellite reported a wake word or the transcript contains a wake word (`Config.wakeWords`). The wake word itself is stripped and the first turn is sent to the LLM as "Hey Atlas, …".
- **Conversation lifetime:** it closes once the [end check](#ending-a-conversation) says nothing is left open. Otherwise a 5 s timeout does it: each recognized word resets it, and it starts again when playback drains. When the conversation ends, history is reset and the shutdown sound plays.

### Turns and attempts

A **user turn** (`PendingUserTurn`) is one or more recorded **segments**, each with its own STT session. Atlas answers it with an **attempt** (`TurnContext`): speaker ID → LLM and tools → TTS → history commit. Every attempt gets a new, increasing turn ID, and `activeTurn` is the only attempt allowed to act. Superseding an attempt cancels its task (STT finishing, speaker ID, the tool loop, the sentence speaker), stale TTS requests are skipped before synthesis, and completions from flushed audio are ignored by playback epoch. Each step with a side effect checks the attempt is still current, under the lock.

An attempt can be **on hold**. A held attempt keeps generating but waits at its gates: before side effects, before each tool batch, before playing any audio, and before committing history (`whenReleased`).

The line between continuing a turn and interrupting it is the moment Atlas audibly starts responding: the first reply audio or a tool cue. A thinking filler doesn't count.

- **Continuation (before Atlas responds):** new speech puts the attempt on hold and records another segment of the same turn. A playing filler is flushed. On the segment's first STT word the attempt is voided. When the user stops, a new attempt runs over the whole turn ("turn on the lights" + "in the kitchen"). If the voided attempt had already run tools, their calls and results are carried forward and the new words go in as a follow-up message, so nothing runs twice. If the segment had no words (noise), the held attempt resumes.
- **Barge-in (after Atlas responds):** immediate, with no grace period. Playback is flushed, the attempt is superseded, and a new turn starts. History keeps what the user heard: completed tool rounds plus only the reply sentences that started playing. The next turn's trailing instructions tell the model it was interrupted.
- **Proactive speech** (reminders, announcements, and turns Atlas starts itself, such as asking a new voice for a name) can only be barged into after `Config.interruptGracePeriodSeconds` (1 s). A proactive turn that hasn't spoken yet gives way as soon as the user talks: it's cancelled, and the name question waits for a later turn.

## Conversation engine and prompts

`ConversationEngine.respond` appends the user message with the current date and time at its end (dropped again before the message joins the history, so there's never an old time to confuse it with), plus a trailing user message with any per-turn instructions (interrupted, kept talking), then loops: stream a completion → run any tool calls against the tool server → repeat until the model produces text.

- History is capped at 24 messages and trimmed to the most recent 14 (the system prompt is always kept).
- Prompts are deliberately prefix-stable for vLLM's prefix cache: the system prompt and history never change mid-conversation, and JSON is encoded with sorted keys. Set `Config.llmPrefixStabilityCheck = true` to log whenever the shared prefix between consecutive requests shrinks.
- While a reminder is active, its text rides along in the `identify_speaker` result. The LLM calls `address_reminder` only if the user is done with it and otherwise answers normally. Saying goodbye doesn't turn it off; it ends the conversation and the reminder comes back.
- Tool definitions are fetched from the tool server at the start of each conversation, so edits to `tools.json` apply to the next conversation.

## Scheduled speech

`NotificationCoordinator` polls `GET /speech/next` every 2 s. Delivery only starts when the assistant is idle (state `listening`, no audio queued).

- **Announcements** are phrased by the LLM (verbatim, maybe with "Heads up"), played once, then marked delivered.
- **Reminders** are phrased by the LLM (with "reminder number N" on repeats), played every 30 s up to 20 times, and open a conversation so you can reply. "Done", "cancel it" and similar replies go through `address_reminder`; a polite "thanks" keeps the reminder active. What Atlas said joins the history, so you can ask about it.

## Ending a conversation

After a reply is written, while it's still playing, `EndCheck` asks the LLM whether the conversation can end. The request is separate from the conversation: a short prompt (`SystemPrompts.endCheck`) with only Atlas's previous line, what the user said, and the reply. It takes about 0.3 s and doesn't touch the conversation's cached prefix or history. The answer is one token; `logprobs` gives the probability of "yes", which is compared with `Config.endCheckThreshold` (0.5; lower closes more eagerly).

- **Yes:** `endWhenQuiet` is set, and the conversation ends when playback drains. The microphone doesn't reopen.
- **Interrupted:** new words cancel it (`cancelEnding`), and so does a reminder, an announcement or the name question. A barge-in without words doesn't, so noise can't hold the conversation open.
- **Late:** if the reply has already finished, a yes ends the conversation unless someone is talking.
- **No, or the check failed:** Atlas keeps listening until the 5 s timeout.

The prompt leans towards closing: finished commands, music and reminders close; questions, chat, and anything Atlas asked stay open. Each decision is logged as `turn-N-end-check.json`.

## Speaker recognition

The [tool server](../tool-server/README.md#speaker-identification) does the work; the client streams it audio and acts on the answer.

- Each conversation has a **speaker session**. Segments are streamed to it in 0.5 s chunks as they're recorded, so asking who spoke at the end of a turn is quick. Name tool calls carry the session ID, so the LLM never handles profile IDs.
- The LLM is told **who is speaking** through a finished `identify_speaker` tool call that the client adds after the latest user message (`SpeakerReport.toolMessages`). It isn't a real tool and isn't kept in history. A plain note doesn't work: once Atlas has said "I don't have your name", the model believes that over a note, but it trusts tool results. Tentative matches use the name too.
- When the server says it's time to ask a voice for its name (`ask_name_voice`), Atlas asks `Config.nameQuestion` once its reply has **finished playing**. The question joins the history and counts as asked the moment it starts; if the user talks first, it waits for a later turn, and if they gave their name in that same turn, it's skipped. It goes before ending: that turn has no end check, so there's time to answer. The answer is an ordinary turn: the LLM calls `set_user_name` or moves on.
- Ending the conversation ends the session, and that's when the server learns voices.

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
│   ├── turn-1-speech-vad.wav    # second mic channel
│   ├── turn-1-speech.txt
│   ├── turn-1-speakers.json     # speaker decision: scores, voices, windows, reasons
│   ├── speaker-learning.json    # what profiles learned at the end
│   └── turn-1-response.txt      # tool calls, tool results, spoken reply
└── unattached/                  # turns outside a conversation (e.g. no wake word)
```

The `print*Debug` / `debug*` switches in `Config.swift` enable extra console categories (timing, endpointing, tool calls, speaker ID, link stats) and debug WAV dumps under `/tmp`.

## Regression suite

`swift run atlas --test` sends each case in `test/RegressionCases+*.swift` through `ConversationEngine` with the real LLM and a fake tool server (`RegressionToolServer`) that records calls and returns canned results. Tool definitions are loaded from `../tool-server/tools.json`, so the suite always tests the real schemas. Cases with `ends` also run the real end check on Atlas's reply.

Each case can assert required/forbidden tools, argument values or substrings, call counts and call order. The process exits non-zero if any case fails, and the full output is saved to `logs/regression/regression-<timestamp>.txt`.

To add a case, append to the relevant `RegressionCases+<Area>.swift` file. If it uses a new tool, give the tool a canned result in `RegressionToolServer`.

## Unit tests

`./test.sh` runs `Tests/atlasTests` with swift-testing. It's a wrapper for `swift test`: with only the Command Line Tools installed, it adds the framework search paths swift-testing needs. The tests drive a real `VoiceAssistant` through `handleAudio`, with fakes for the satellite (timed playback), STT (scripted transcripts), LLM (scripted steps that can wait on a gate), TTS, tools, and the speaker service. A test takes about a second and needs no network. They cover continuation, noise during processing, barge-in timing and history trimming, the reminder grace period, tool-context carry-over, tool cues and fillers, the speaker session and name question, and when a conversation ends.

## Tool cues

`resources/sfx/tool_<name>.mp3` are short spoken cues ("Adjusting the lights.") played when `Config.verboseToolCalling` is on. To regenerate them with Kokoro (needs `uv` and `ffmpeg`):

```bash
./regenerate_tool_cues.sh
```

The cue text lives in `render_tool_cues.py`. `pyproject.toml` in this directory exists only for that script.
