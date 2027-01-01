# CLAUDE.md

Guidance for working in the Atlas repo. Start with [README.md](README.md) for the architecture; each component has its own README with details.

## Orientation

- **Three machines.** Satellite (ESP32-S3 + XVF3800, ESPHome) ↔ Mac (Swift client, Python tool server, go-librespot) ↔ Ubuntu desktop with a 3090 (vLLM, Kyutai STT, Kokoro TTS as systemd services). The desktop services aren't reachable from a dev sandbox unless you're on the LAN; don't assume they're up.
- **The client (`src/client`) is the brain.** The satellite only does I/O. The tool server is the system of record (SQLite) and is only called by the client.
- **Lights are an in-memory stub** (`src/tool-server/lights.py`). No real light hardware is integrated yet.
- `wakeword/` is an offline training pipeline for the "hey atlas" model, not part of the running system.

## Checking your work

| Component | Command | Notes |
|---|---|---|
| Client | `cd src/client && swift build` | |
| Client turn-taking | `cd src/client && ./test.sh` | Unit tests with fakes; seconds, no network. Add a scenario here when changing turn-taking. |
| Client behavior | `cd src/client && swift run atlas --test` | Regression suite. Hits the **real LLM** on the desktop with a fake tool server; takes minutes; results in `logs/regression/`. `--test Names` runs only the cases whose name contains "Names". |
| Firmware | `cd src/satellite && esphome compile atlas-satellite.yaml` | Needs `secrets.yaml` (gitignored). Flashing (`esphome run`) is the user's call. |
| Tool server | `cd src/tool-server && uv run python -c "import app; app.create_app()"` | Importing loads the speaker model. |
| Speaker ID | `cd src/tool-server && uv run python -m unittest discover tests` | Voices, profiles and name tools with synthetic voices; no model. To try thresholds on real audio, run `speaker_replay.py ../../logs`. |

Running the full system (`./start-atlas.sh`) takes over the satellite and speaks out loud. Ask before doing it.

## Things that must stay in sync

- **Satellite wire protocol:** `src/satellite/components/atlas_link/atlas_link.h` (`FrameType`, `ControlCmd`, `EventCode`, `LEDState`) ↔ `src/client/Sources/atlas/networking/SatelliteLink.swift` ↔ the protocol tables in `src/satellite/README.md`. `sat_harness.py` speaks the same protocol.
- **Tools:** `src/tool-server/tools.json` (schema) ↔ `ToolRegistry.run` in `registry.py` (handler) ↔ `RegressionToolServer.swift` (canned result for the regression suite). The suite reads `tools.json` directly; don't copy tool definitions into Swift.
- **Wake words:** `Config.wakeWords` is the single list used for wake-greeting detection. `TranscriptCorrection` separately maps STT mishearings to "Atlas".
- **LLM model name:** `Config.llmModel` ↔ `--served-model-name` in `llm-server/vllm.service`.
- **Time zone:** `TIMEZONE` in `config.py` ↔ `Config.timeZone` in the client.
- **TTS voice:** `VOICE` in `tts-server/tts_server.py` ↔ `src/client/render_tool_cues.py` (and regenerate the cues).
- **LAN addresses** are hard-coded in several places: the Mac in `atlas-satellite.yaml` (`atlas_link.host`); the desktop in `Config.swift` defaults and `start-atlas.sh`. Change them together.

## Conventions and gotchas

- **Prefix-stable prompts.** vLLM prefix caching is a big part of latency. Never put per-turn data (names, timestamps, reminder text) in the system prompt or earlier history. Per-turn instructions go in the trailing user message built in `ConversationEngine.respond`; who is speaking goes in the synthetic `identify_speaker` result next to it. Prompt text lives in `SystemPrompts.swift`. `Config.llmPrefixStabilityCheck` logs any request whose shared prefix shrank.
- **Tool results** are JSON with `ok: true|false`. On failure, return `{"ok": false, "error": "<message the LLM can act on>"}` instead of raising; the system prompt tells the model to repair and retry from the error.
- **The current date and time** is added to the end of the latest user message (`CurrentDateTime`) and isn't kept in history. There's no tool for it, and tool results shouldn't include it.
- **Ending a conversation** is decided by `EndCheck`, a small separate LLM request sent after each reply. Don't fold it into the conversation: that's slower and puts it in history. Tune it with `Config.endCheckThreshold` and `SystemPrompts.endCheck`, and cover changes in `RegressionCases+Ending.swift`.
- **User-facing times** are Pacific. Tools return a `speakable_time`; the model is told never to mention time zones.
- **Concurrency in the client:** `VoiceAssistant` state is guarded by its `NSRecursiveLock`. Satellite I/O is confined to `SatelliteLink`'s serial queue; `NotificationCoordinator` and `STTClient` are actors. Turn work runs in an attempt (`TurnContext`, monotonically increasing ID) that can be superseded or put on hold. After an `await`, check `isCurrentTurn` before any side effect, or use `whenReleased`, which also waits out a hold; see the client README's turn-taking section.
- **Firmware:** audio runs in FreeRTOS tasks with PSRAM rings and spinlocks. Avoid per-frame heap allocation (internal SRAM is shared with I2S DMA and lwIP). Keep sends bounded so a dead peer costs a reconnect, not a hang.
- **Tunables** belong in `Config.swift` (client) or `config.py` (tool server), not inline.
- **Runtime artifacts** are gitignored: `logs/`, `src/tool-server/data/`, `.env`, `secrets.yaml`, `.esphome/`.
