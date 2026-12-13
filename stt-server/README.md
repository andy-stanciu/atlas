# STT server

Streaming speech recognition with Kyutai's [`kyutai/stt-1b-en_fr`](https://huggingface.co/kyutai/stt-1b-en_fr-candle) model, served by `moshi-server` on the Ubuntu desktop as the `atlas-stt` systemd service on port 8080.

| | |
|---|---|
| Endpoint | `ws://192.168.1.232:8080/api/asr-streaming` |
| Auth | header `kyutai-api-key: public_token` (see `authorized_ids` in `stt.toml`) |
| Config | [`stt.toml`](stt.toml) (model files are fetched from Hugging Face on first start) |
| Batch size | 1 (one stream at a time) |

## Install

`moshi-server` is a Rust binary installed with cargo on the desktop (the unit expects `~/.cargo/bin/moshi-server`), built with CUDA support.

```bash
sudo cp atlas-stt.service /etc/systemd/system/atlas-stt.service
sudo systemctl daemon-reload
sudo systemctl enable --now atlas-stt
```

The unit runs `moshi-server worker --config stt.toml --port 8080` from this directory and writes logs to `/tmp/atlas_stt_logs`. It `Requires=vllm.service`, so it starts after the LLM has claimed its share of GPU memory.

## Protocol (as used by the client)

Messages are MessagePack over a WebSocket; see `STTClient.swift`.

```mermaid
sequenceDiagram
    participant C as Atlas client
    participant S as moshi-server
    C->>S: connect (kyutai-api-key)
    S-->>C: {type: "Ready"}
    loop every 20 ms
        C->>S: {type: "Audio", pcm: [480 floats @ 24 kHz]}
        S-->>C: {type: "Step", prs: [..., ..., pause_score]}
        S-->>C: {type: "Word", text}  (when a word is decoded)
    end
    C->>S: ~0.5 s of silence frames (flush model delay)
    Note over C: wait until no new word for 250 ms, then close
```

- The client opens a fresh session per turn and resamples the satellite's 16 kHz audio to 24 kHz.
- The model has about 0.5 s of built-in delay, so the client sends enough silence at the end of a turn to flush the last words.
- The third value of `prs` in each `Step` is the model's end-of-speech ("pause") score. The client smooths it and ends a turn early when it's confident the speaker has finished.

## Operating

```bash
sudo systemctl status atlas-stt
journalctl -u atlas-stt -f
```

The client checks it can reach the server on start-up and exits if it can't. `start-atlas.sh` also warns if port 8080 isn't reachable.
