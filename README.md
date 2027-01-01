# Atlas

A self-hosted voice assistant for the home. Say "Hey Atlas" to a small satellite speaker, then talk to it naturally. Atlas streams your speech to a local speech-recognition model, reasons with a local LLM that can call tools (lights, reminders, scheduled sequences, Spotify), and speaks back through a local TTS model. Nothing goes to a cloud service except Spotify for music.

## What it does

- **Conversation:** "Hey Atlas" opens a conversation. Follow-ups don't need the wake word until the conversation times out (5 s of silence after a reply) or you close it with a phrase addressed to Atlas ("thanks Atlas", "that's all Atlas", "bye Atlas"). Replies are streamed and spoken sentence by sentence, and you can interrupt them at any time (barge-in).
- **Tools:** lights by room, one-off and recurring reminders, scheduled sequences of actions (lights, announcements, reminders), and Spotify playback. Tools are declared in [`tools.json`](src/tool-server/tools.json) and run by the tool server. Lights are currently an in-memory stub; no real light hardware is connected yet.
- **Reminders that persist:** a due reminder is spoken and repeated every 30 s until you tell Atlas it's done. Announcements are spoken once, word for word.
- **Speaker recognition:** Atlas tells voices apart while it listens, even several in one conversation, and addresses people it knows by name. Tell it your name, correct it, or ask it to forget you at any time. It asks a new voice for a name after three turns, even across conversations, once ever; no means no.
- **Music:** Spotify plays through the satellite and is automatically ducked and low-passed while Atlas is listening or speaking.

## Devices

Atlas runs on three machines on the home LAN:

```mermaid
flowchart LR
    subgraph SAT["Satellite: ESP32-S3 + ReSpeaker XVF3800"]
        WW["micro_wake_word<br/>'hey atlas'"]
        LINK["atlas_link<br/>(ESPHome component)"]
        HW["4-mic array + AEC/beamforming<br/>speaker · LED ring · mute switch"]
    end

    subgraph MAC["Mac: orchestration"]
        CLIENT["Atlas client (Swift)<br/>:8765"]
        TOOLS["Tool server (Flask)<br/>127.0.0.1:8090<br/>SQLite"]
        LIBRE["go-librespot<br/>Spotify Connect :3678"]
    end

    subgraph GPU["Ubuntu desktop: RTX 3090"]
        LLM["vLLM<br/>Qwen3.8-27B AWQ :8000"]
        STT["Kyutai STT<br/>moshi-server :8080"]
        TTS["Kokoro TTS<br/>:8767"]
    end

    LINK -- "TCP :8765: mic up,<br/>voice/music/control down" --> CLIENT
    CLIENT -- "OpenAI chat API (streaming, tools)" --> LLM
    CLIENT -- "WebSocket, MessagePack" --> STT
    CLIENT -- "TCP, framed PCM" --> TTS
    CLIENT -- "HTTP: tools, speech queue,<br/>speaker ID" --> TOOLS
    TOOLS -- "HTTP" --> LIBRE
    LIBRE -- "PCM via /tmp/atlas-music.fifo" --> CLIENT
```

| Device | Address | Runs |
|---|---|---|
| **Satellite** (`atlas-sat-1`) | DHCP; connects out to the Mac | ESPHome firmware with the custom [`atlas_link`](src/satellite) component. Wake-word detection, audio I/O, music mixing and ducking, LED ring. No conversational logic. |
| **Mac** | `192.168.1.76` | The [client](src/client) (the brain), the [tool server](src/tool-server), and `go-librespot`. |
| **Desktop** (Ubuntu, RTX 3090) | `192.168.1.232` | The [LLM](llm-server), [STT](stt-server) and [TTS](tts-server) servers as systemd services. |

The satellite is a TCP **client** of the Mac: it connects to `<mac>:8765` and reconnects automatically. The Mac never connects to the satellite.

## How a turn works

```mermaid
sequenceDiagram
    autonumber
    participant S as Satellite
    participant C as Client (Mac)
    participant STT as Kyutai STT
    participant T as Tool server
    participant L as vLLM
    participant K as Kokoro TTS

    S->>C: EV_WAKE + ~1.5 s of buffered mic audio
    C->>S: CTRL_LISTEN hold, LED = recording, duck music
    loop every 20 ms
        S->>C: mic frame [speech, vad] @ 16 kHz
        C->>STT: audio (resampled to 24 kHz)
        STT-->>C: words + pause score
    end
    Note over C: end of turn: pause score ≥ 0.7 after ~300 ms of silence,<br/>or 2.5 s of silence
    C->>T: POST /speaker/sessions/<id>/identify<br/>(audio was streamed while listening)
    T-->>C: known / uncertain / unknown
    loop tool loop (≤ 16 steps)
        C->>L: chat/completions (stream, tools)
        L-->>C: tool calls or reply text
        C->>T: POST /tools/call
    end
    loop each sentence as it streams
        C->>K: synthesize
        K-->>C: 24 kHz PCM
        C->>S: TTS frames, paced at real time
    end
    Note over C: 5 s of silence → conversation ends
```

A few details that shape the behavior:

- **Wake gating happens on the device.** The satellite sends nothing upstream until it hears "hey atlas" or the client holds the uplink open (`CTRL_LISTEN`), which the client does for as long as a conversation is active.
- **Two mic channels.** The XVF3800 provides a "comms" channel and an "ASR" channel. Each uplink frame carries both: one is sent to STT and recorded; the other drives the client's energy-based voice-activity detection and barge-in. The channel assignment is set by `MIC_STT_CHANNEL`/`MIC_VAD_CHANNEL` in the firmware (STT currently uses the ASR channel).
- **Turn-taking.** The client runs a small state machine (`listening → recording → processing → speaking`). If you keep talking before Atlas starts answering, your words join the same turn and the half-finished answer is thrown away. Once Atlas has started answering (reply audio or a tool cue), speaking interrupts it right away and starts a new turn. Reminders, announcements, and questions Atlas asks on its own get a 1 s grace period first. Details are in the [client README](src/client/README.md#turn-taking).
- **Knowing when to stop.** After each reply, a small separate LLM request decides whether anything is still open. If not, the conversation closes as soon as Atlas finishes speaking, so music and light commands don't leave it listening. Talking over the reply keeps it open; background noise doesn't. Details are in the [client README](src/client/README.md#ending-a-conversation).
- **Prompt layout for prefix caching.** The system prompt and conversation history stay byte-stable between requests. Who is speaking and per-turn instructions ride in trailing messages, so vLLM's prefix cache keeps prefill fast.
- **Scheduled speech.** The tool server's scheduler queues due reminders and announcements; the client polls `/speech/next` every 2 s and speaks them when Atlas is idle.

## Repository layout

| Path | What it is |
|---|---|
| [`src/client`](src/client) | Swift package `atlas` (macOS). Satellite link, turn-taking, STT/TTS/LLM clients, conversation engine, reminder delivery, music streaming, regression suite. |
| [`src/tool-server`](src/tool-server) | Python/Flask service. Tool registry, scheduler, speech queue, speaker identification, Spotify control, SQLite persistence. |
| [`src/satellite`](src/satellite) | ESPHome config and the custom `atlas_link` C++ component for the ESP32-S3 satellite, plus a bench test harness. |
| [`llm-server`](llm-server) | systemd unit for vLLM serving the chat model. |
| [`stt-server`](stt-server) | systemd unit and config for Kyutai's streaming STT. |
| [`tts-server`](tts-server) | Kokoro TTS server and its systemd unit. |
| [`wakeword`](wakeword) | Offline training pipeline (and recorder firmware) that produced the "hey atlas" wake-word model. Not part of the running system. |
| `start-atlas.sh` | Starts the Mac-side processes in VS Code terminals. |
| `logs/` | Per-session transcripts, per-turn audio, and regression results (gitignored). |

## Running it

1. **Desktop:** make sure the GPU services are up:
   ```bash
   sudo systemctl status vllm atlas-stt atlas-tts
   ```
   Setup for each is in [`llm-server`](llm-server/README.md), [`stt-server`](stt-server/README.md) and [`tts-server`](tts-server/README.md).
2. **Mac:** start everything else:
   ```bash
   ./start-atlas.sh
   ```
   This checks that the desktop services are reachable, then opens VS Code and starts `go-librespot`, the tool server (`uv run python app.py`) and the client (`swift run atlas`) in separate terminals. The client exits immediately if it can't reach the STT server.
3. **Satellite:** power it on. It connects to the Mac within a second or two; the LED ring breathes red while disconnected.

See each component's README for configuration and manual start-up.

## Testing

`swift run atlas --test` (from `src/client`) runs the regression suite: scripted prompts sent through the real conversation engine and LLM, with tool execution faked, checking which tools were called and with what arguments. Results are written to `logs/regression/`. See the [client README](src/client/README.md#regression-suite).
