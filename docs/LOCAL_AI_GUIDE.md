# Local AI Integration Guide

Stat3 includes a loopback-only OTLP/HTTP receiver (`127.0.0.1:4318`) and a built-in **Local AI**
preset so you can watch model inference metrics next to Apple Silicon GPU/ANE power, unified memory
pressure, and thermals—without installing an external OpenTelemetry collector or opening outbound
ports.

## 1. Enable OTLP and install the Local AI preset in Stat3

1. Open **Settings -> Sources & Diagnostics**.
2. Click **Install Local AI Preset**. Stat3 copies
   [local-ai-agent.json](../Sources/Stat3Model/Resources/local-ai-agent.json) into
   `~/Library/Application Support/Stat3/declarations/local-ai-agent.json` without overwriting any
   edits you make later.
3. Turn on **OTLP/HTTP receiver (`127.0.0.1` only)** (default port `4318`). Wait until the status
   line reads `Listening on 127.0.0.1:4318`.
4. Send a quick smoke check with all three metrics:

```sh
bash examples/local-ai/smoke-local-ai.sh
```

You should see **Token throughput**, **Active requests**, and **Request duration** update in the
overview popup. Pass `--dry-run` to inspect the JSON payload before sending.

## 2. Exact Local AI OTLP metric contract

Stat3's in-process OTLP decoder (`Sources/Stat3Sources/OTLPJSON.swift`) accepts **gauges** and
**sums** (histograms are rejected as unsupported). The Local AI preset declares three scalar gauges:

| Metric name | Unit | Instrument | Display card | Notes |
| --- | --- | --- | --- | --- |
| `ai.tokens.per.second` | `1/s` | Gauge (`asDouble`) | Sparkline (`Token throughput`) | Finite number `>= 0` |
| `ai.requests.active` | `1` | Gauge (`asInt` or `asDouble`) | Value (`Active requests`) | In-flight requests (or active loaded models in Ollama poll mode) |
| `ai.request.duration` | `s` | Gauge (`asDouble`) | Line (`Request duration`) | Request duration in seconds |

### Payload rules to keep in mind

- **Endpoint**: `POST http://127.0.0.1:4318/v1/metrics` with `Content-Type: application/json` (or
  `application/x-protobuf`; optional `Content-Encoding: gzip`).
- **Loopback host guard**: `Host` must be `127.0.0.1`, `localhost`, or `[::1]`. Requests carrying
  browser `Origin` or `Sec-Fetch-Site` headers receive `403 Forbidden`.
- **Fresh timestamps**: `timeUnixNano` must be current Unix nanoseconds (`>= 2000-01-01` and
  `<= now + 24h`).
- **Keep cardinality low**: identify your runtime via `resource.attributes` (`service.name`), and
  leave `dataPoints[].attributes` empty so incoming points bind directly to the preset's scalar
  cards and stay well inside Stat3's external-series budget.
- **No fake values**: omit a metric when no reading is available (for example, do not send `0` for
  `ai.request.duration` during idle polls).

## 3. Ready-to-run zero-dependency bridges

All bridges under `examples/local-ai/` use Python 3's standard library only (no `pip install`),
bind strictly to loopback, and support `--dry-run` and `--help`.

### Ollama

**Option A — Proxy mode (recommended, all 3 metrics):**

Run [ollama_bridge.py](../examples/local-ai/ollama_bridge.py) in front of Ollama
(`127.0.0.1:11434`). It streams NDJSON and SSE responses transparently, computes exact
`eval_count / (eval_duration / 1e9)` token throughput from Ollama's final chunk, and tracks active
requests and duration:

```sh
python3 examples/local-ai/ollama_bridge.py \
  --mode proxy \
  --listen 127.0.0.1:11435 \
  --upstream http://127.0.0.1:11434
```

Point your Ollama CLI or client at the bridge:

```sh
OLLAMA_HOST=http://127.0.0.1:11435 ollama run qwen2.5:7b "Explain Apple Silicon unified memory"
```

**Option B — Poll mode (zero client reconfiguration, active count only):**

Polls `GET http://127.0.0.1:11434/api/ps` every 5 seconds and reports `ai.requests.active` from
loaded models without changing `OLLAMA_HOST`:

```sh
python3 examples/local-ai/ollama_bridge.py --mode poll --interval 5
```

### LM Studio

Enable LM Studio's **Local Server** (default `http://127.0.0.1:1234`), then start
[lmstudio_bridge.py](../examples/local-ai/lmstudio_bridge.py):

```sh
python3 examples/local-ai/lmstudio_bridge.py \
  --listen 127.0.0.1:1235 \
  --upstream http://127.0.0.1:1234
```

Point your OpenAI-compatible client at `http://127.0.0.1:1235/v1`. The bridge extracts LM Studio's
`stats.tokens_per_second` when present, falling back to `usage.completion_tokens` or streamed SSE
chunk rate.

### MLX server (`mlx_lm.server`)

Start `mlx_lm.server` on its default port (`127.0.0.1:8080`), then start
[mlx_bridge.py](../examples/local-ai/mlx_bridge.py):

```sh
mlx_lm.server --model mlx-community/Qwen2.5-7B-Instruct-4bit --port 8080
python3 examples/local-ai/mlx_bridge.py \
  --listen 127.0.0.1:8081 \
  --upstream http://127.0.0.1:8080
```

Point your OpenAI-compatible client at `http://127.0.0.1:8081/v1`.

### vLLM

vLLM exposes a Prometheus `/metrics` endpoint (default `http://127.0.0.1:8000/metrics`). Run
[vllm_bridge.py](../examples/local-ai/vllm_bridge.py) to scrape it and push gauges to Stat3:

```sh
python3 examples/local-ai/vllm_bridge.py \
  --vllm-url http://127.0.0.1:8000/metrics \
  --interval 5
```

Metric mapping:

- `vllm:num_requests_running` -> `ai.requests.active`
- `delta(vllm:generation_tokens_total) / dt` (fallback `vllm:avg_generation_throughput_toks_per_s`) -> `ai.tokens.per.second`
- `delta(vllm:e2e_request_latency_seconds_sum) / delta(vllm:e2e_request_latency_seconds_count)` -> `ai.request.duration` (only emitted when requests completed during the interval)

### Custom scripts & agents

Use [otlp_client.py](../examples/local-ai/otlp_client.py) as a CLI one-shot or import
`build_local_ai_payload` / `post_otlp_payload` directly in your own Python agent:

```sh
python3 examples/local-ai/otlp_client.py \
  --service-name my-agent \
  --tokens 61.4 \
  --active 1 \
  --duration 1.92
```

To add extra metrics beyond the three Local AI gauges, follow
[examples/custom-source-declaration.json](../examples/custom-source-declaration.json) and
[docs/ARCHITECTURE.md](ARCHITECTURE.md).

## 4. Verifying payloads offline (`--dry-run`) and running tests

Every bridge supports `--dry-run` so you can verify exact OTLP JSON output without starting a model
server or Stat3:

```sh
python3 examples/local-ai/otlp_client.py --dry-run
python3 examples/local-ai/ollama_bridge.py --dry-run
python3 examples/local-ai/lmstudio_bridge.py --dry-run
python3 examples/local-ai/mlx_bridge.py --dry-run
python3 examples/local-ai/vllm_bridge.py --dry-run
bash examples/local-ai/smoke-local-ai.sh --dry-run
```

Run the zero-dependency end-to-end test suite in
[examples/local-ai/test_bridges.py](../examples/local-ai/test_bridges.py) against ephemeral loopback
mock servers to verify all bridges and the OTLP scalar schema contract:

```sh
python3 -m unittest discover -s examples/local-ai -p "test_*.py" -v
```

## 5. Troubleshooting

- **`Connection refused` on `127.0.0.1:4318`**: confirm the OTLP receiver toggle is enabled in
  **Settings -> Sources & Diagnostics** and check if you changed the port.
- **`403 Forbidden`**: the HTTP client sent an `Origin` / `Sec-Fetch-Site` header or a non-loopback
  `Host` header (often caused by a system HTTP proxy). Use `curl --noproxy '*'` or bypass proxies
  for `127.0.0.1` (the Python bridges disable proxies automatically).
- **`429 Too Many Requests`**: default rate limit is 10 requests/second sustained (120 burst). Poll
  every 2–5 seconds instead of per-token.
- **HTTP `200` with `partialSuccess` in response body**: inspect `errorMessage`—common causes are
  stale timestamps, non-finite numbers (`NaN`/`Infinity`), or histogram instruments.
