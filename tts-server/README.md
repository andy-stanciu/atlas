# TTS server

[`tts_server.py`](tts_server.py) runs [Kokoro](https://github.com/hexgrad/kokoro) speech synthesis (voice `af_heart`, American English, speed 1.0) on the Ubuntu desktop's GPU. It runs as the `atlas-tts` systemd service on TCP port 8767.

## Install

The service uses a virtualenv at `tts-server/.venv` with `kokoro`, `torch` (CUDA), `numpy` and `soundfile`.

```bash
sudo cp atlas-tts.service /etc/systemd/system/atlas-tts.service
sudo systemctl daemon-reload
sudo systemctl enable --now atlas-tts
```

On start the server loads the Kokoro pipeline (on CUDA if available), runs two warm-up syntheses so the first real sentence is fast, then accepts connections. It `Requires=vllm.service`.

## Protocol

A plain TCP socket with length-prefixed frames, all integers little-endian:

```
request : [u32 len][u8 0x01][json {"id": u32, "text": str}]
response: [u32 len][u8 0x02][u32 id][u32 sample_rate][s16le pcm]   one or more
          [u32 len][u8 0x03][u32 id]                                end
          [u32 len][u8 0x04][u32 id][utf8 error message]            error
```

- Audio is 24 kHz mono s16le. The client forwards it to the satellite unchanged.
- The server handles one connection at a time, and requests on it in order.
- The Atlas client (`TTSClient.swift`) keeps one connection open and sends one sentence per request. Each sentence is synthesized while the previous one is playing.

## Operating

```bash
sudo systemctl status atlas-tts
journalctl -u atlas-tts -f
```

`start-atlas.sh` on the Mac warns if port 8767 isn't reachable. Changing `VOICE` here changes Atlas's voice. Also update `VOICE` in `src/client/render_tool_cues.py` and regenerate the tool cues so they match.
