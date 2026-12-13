# LLM server

Atlas's chat model is served by [vLLM](https://github.com/vllm-project/vllm) on the Ubuntu desktop (RTX 3090) as the `vllm` systemd service, on port 8000 with the OpenAI-compatible API.

| | |
|---|---|
| Model | `abihsoro/Qwen3.8-27B-AWQ-INT4`, served as **`qwen3.8:27b`** |
| Endpoint | `http://192.168.1.232:8000/v1/chat/completions` (streaming) |
| Tool calling | `--enable-auto-tool-choice --tool-call-parser qwen3_coder` |
| Thinking | Off (`enable_thinking: false` by default; the client also sends it per request) |
| Context | 8192 tokens, 1 concurrent sequence, fp8 KV cache, 78% of GPU memory |
| Prefix caching | On; the client keeps prompts prefix-stable to take advantage of it |

## Install

vLLM is installed in a virtualenv at `llm-server/.venv` on the desktop. The unit runs `.venv/bin/vllm serve …` with `CUDA_HOME=/usr`.

```bash
sudo cp vllm.service /etc/systemd/system/vllm.service
sudo systemctl daemon-reload
sudo systemctl enable --now vllm
```

Startup takes a while (model load and CUDA graph capture; `TimeoutStartSec=300`). The unit only reports started once `/health` responds. The STT and TTS services `Require=vllm.service`, so they start after it and stop with it.

## Operating

```bash
sudo systemctl status vllm
journalctl -u vllm -f
curl -s http://192.168.1.232:8000/v1/models
```

`start-atlas.sh` on the Mac warns if `/v1/models` isn't reachable.

To free the GPU (for example to train the wake word), stop vLLM. This also stops `atlas-stt` and `atlas-tts`:

```bash
sudo systemctl stop vllm
```

## Changing the model

The client must agree with the server:
- **Model name:** `Config.llmModel` in `src/client/Sources/atlas/Config.swift` must equal `--served-model-name`.
- **URL:** set by `Config.llmURL` (override with `ATLAS_LLM_URL`).
- **Context length:** the client caps history at 24 messages and replies at 400 tokens (`Config.maxHistoryMessages`, `Config.llmMaxTokens`). Keep `--max-model-len` comfortably above what that plus the system prompt and tool definitions needs.
- **Tool-call parser:** must match the model family's tool-call format.

After switching models, run the client's regression suite (`swift run atlas --test`).
