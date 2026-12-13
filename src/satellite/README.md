# Atlas satellite

The satellite is the microphone and speaker in the room. It runs ESPHome on an ESP32-S3 paired with a Seeed ReSpeaker XVF3800 (4-mic array with on-board echo cancellation and beamforming, AIC3104 DAC, 12-LED ring, hardware mute switch).

It has no conversational logic. It detects the wake word, streams mic audio to the Atlas client on the Mac, plays the voice and music the client sends back, and draws the LED ring for the state the client reports.

## Files

| Path | Purpose |
|---|---|
| `atlas-satellite.yaml` | ESPHome device config (`atlas-sat-1`): board, I2S, XVF3800, wake word, `atlas_link`. |
| `components/atlas_link/` | Custom ESPHome component implementing the Atlas link (C++). |
| `wakeword/hey_atlas.{json,tflite}` | micro_wake_word model, trained by [`/wakeword`](../../wakeword). |
| `sat_harness.py` | Bench harness that stands in for the client (see [Testing](#testing-without-the-client)). |
| `secrets.yaml` | `wifi_ssid`, `wifi_password`, `ota_password` (gitignored). |

## Flashing

```bash
cd src/satellite
esphome run atlas-satellite.yaml          # compile + flash (USB the first time, OTA after)
esphome logs atlas-satellite.yaml         # logs over the API
```

Before building, check these settings in the YAML:
- **`atlas_link.host`:** the Mac's LAN address (currently `192.168.1.76`). `port` must match the client's `Config.satellitePort` (8765).
- **`beam_offset`:** rotates the beam-direction LED so it points at the speaker for how the device is mounted.
- **External components:** pulled from GitHub. formatBCE's `i2s_audio` fork supports the XVF3800 mic; the `respeaker_xvf3800`/`aic3104` integration flashes XVF3800 firmware 1.0.7 if needed.

Logs go over native USB (`USB_SERIAL_JTAG`), because GPIO43/44 are used for I2S. `log_stats`, `log_stalls` and `log_events` turn on periodic link statistics, gap warnings, and connect/uplink events.

## How it works

```mermaid
flowchart LR
    subgraph Device
        MIC["XVF3800 mics<br/>16 kHz stereo<br/>(comms, ASR)"] --> CB[mic callback]
        CB --> RING[(mic ring<br/>128 × 20 ms, PSRAM)]
        MIC --> MWW[micro_wake_word]
        MWW -- on_wake --> SOCK
        RING -- "while uplink open" --> SOCK[socket task]
        SOCK -- TTS --> VUP["2× FIR upsample<br/>24 → 48 kHz"] --> VR[(voice ring)]
        SOCK -- music --> MR[(music ring)]
        SOCK -- control --> CTRL[duck / LED / flush / listen]
        VR --> OUT[output task<br/>mix + pace]
        MR --> LP[duck gain + low-pass] --> OUT
        OUT --> SPK[I2S speaker 48 kHz]
        LED[main loop<br/>LED render 25 Hz]
    end
    SOCK <-- "TCP :8765" --> MAC[(Atlas client)]
```

The component runs three FreeRTOS contexts:

- **Socket task (`atlas_link.cpp`, `_protocol.cpp`, `_wake.cpp`):** connects to the client, reconnecting every second on failure. It reads every downlink frame available each tick, and pumps the mic ring upstream while the uplink is open.
- **Output task (`_output.cpp`):** at most one 20 ms frame per 20 ms. It mixes `voice + lowpass(music) × duck` and waits up to 40 ms for a stream that is late but still live, so voice and music don't chop each other. If more than 500 ms of music builds up, it drops whole frames to get back to real time.
- **ESPHome main loop (`atlas_link.cpp`, `_led.cpp`):** starts the mic and renders the LED ring at 25 Hz.

### Wake-gated uplink

The mic runs continuously into a PSRAM ring of `[stt, vad]` s16le sample pairs. Each pair takes one channel from the comms side and one from the ASR side, as set by `MIC_STT_CHANNEL` and `MIC_VAD_CHANNEL` (STT currently uses the right/ASR channel and VAD the left/comms channel). Nothing is sent while idle.

```mermaid
sequenceDiagram
    participant W as micro_wake_word
    participant S as atlas_link
    participant C as Atlas client
    W->>S: on_wake()
    S->>C: EV_WAKE [replay=75]
    S->>C: 75 buffered frames (~1.5 s), then live frames
    C->>S: CTRL_LISTEN 1 (hold open)
    Note over S,C: conversation…
    C->>S: CTRL_LISTEN 0
    Note over S: uplink closed, wake re-armed after 1.5 s
```

If the client doesn't hold or close the stream within 10 s of a wake, the satellite closes it on its own. The client can also open the uplink without a wake (`CTRL_LISTEN 1`). Wakes are ignored while streaming and for 1.5 s after a close.

### Audio formats

| Path | Format |
|---|---|
| Uplink (`0x06`) | 16 kHz, s16le, interleaved `[stt, vad]`, 320 pairs (20 ms) per frame |
| TTS downlink (`0x02`) | 24 kHz s16le mono, 20 ms frames, paced at real time by the client; upsampled to 48 kHz stereo on the device |
| Music downlink (`0x05`) | 48 kHz s16le stereo, exactly 3840 bytes (20 ms) per frame |
| Speaker / AEC reference | 48 kHz stereo I2S, secondary mode |

The duck gain falls fast (full range in ~80 ms) and rises slowly (full range in ~8 s). The music low-pass cutoff moves in step with the gain.

## Wire protocol

Every frame is `[u32 LE payload length][u8 type][payload]`. The definitions are in `atlas_link.h` and mirrored in the client's `SatelliteLink.swift`; keep the two in sync.

| Type | Dir | Payload |
|---|---|---|
| `0x02` TTS | ↓ | voice PCM (see above). Ignored unless a `CTRL_TTS_START` opened the gate. |
| `0x03` CTRL | ↓ | `[cmd, …]` (see below) |
| `0x04` EVENT | ↑ | `[0x01]` flushed · `[0x02, replay_frames]` wake |
| `0x05` MUSIC | ↓ | music PCM |
| `0x06` MIC2 | ↑ | uplink PCM |

| Control | Payload | Effect |
|---|---|---|
| `0x01` FLUSH | `[0x01]` | Close the TTS gate, clear the voice ring (barge-in). Music keeps playing. Replies with `EV flushed`. |
| `0x02` TTS_START | `[0x02]` | Open the TTS gate for a new burst. |
| `0x03` SET_STATE | `[0x03, state]` | LED state (below). |
| `0x04` MUSIC_STOP | `[0x04]` | Clear the music ring. |
| `0x05` MUSIC_DUCK | `[0x05, gain u8, cutoff_hz u16 LE]` | Music gain (`/255`) and low-pass cutoff. The client sends 0.15 gain / 1.5 kHz while engaged and 0.6 / open otherwise. |
| `0x06` LISTEN | `[0x06, hold]` | `1` holds the uplink open, `0` closes it. |

### LED states

| State | Ring |
|---|---|
| mute switch on | solid red |
| disconnected | red breathing |
| `0` idle | off |
| `1` recording | green dot pointing at the speaker (beam direction captured at turn start) |
| `2` processing | green spinner starting from the beam direction |
| `3` speaking | green, brightness follows the voice level |
| `4` conversation open | slow green breathing |

## Testing without the client

`sat_harness.py` listens on `:8765` in place of the client (quit the client first). It records the uplink to `uplink-<ts>.wav` and gives you a REPL to drive the downlink: `listen on|off`, `play <24 kHz mono wav>`, `tone <secs>`, `flush`, `blast`/`musicblast`/`musicpace <secs>` for throughput tests, `stats`, `quit`. The full command list is in the file's docstring.
