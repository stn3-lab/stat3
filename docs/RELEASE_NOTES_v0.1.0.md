# Stat3 v0.1.0

First public release of **Stat3**, a native, single-process macOS menu-bar monitor for local compute on Apple Silicon. Written in Swift 6 and AppKit with zero third-party package dependencies, zero background daemons, and zero special macOS permissions.

**Requirements:** macOS 14.0 (Sonoma) or later on Apple Silicon (`arm64`). Intel Macs are unsupported; Stat3 detects unsupported hardware, enters safe mode, and explains why.

## Install (Ad-Hoc Signed Build)

1. Download `Stat3-0.1.0.dmg` and `SHA256SUMS.txt`, then verify the checksum:

```sh
shasum -a 256 -c SHA256SUMS.txt
```

2. Open `Stat3-0.1.0.dmg` and drag **Stat3.app** into `/Applications`.
3. Because this v0.1.0 DMG is ad-hoc signed (not notarized with an Apple Developer ID), clear the macOS quarantine attribute once before first launch:

```sh
xattr -dr com.apple.quarantine /Applications/Stat3.app
```

4. Launch **Stat3** from `/Applications`. Right-click the menu-bar item for **Edit Popup...**, **Edit Menu Bar...**, **Settings...**, or **Quit**.

## Highlights

### Native Apple Silicon Monitoring
- **Single unprivileged process:** Reads CPU, GPU/ANE power, unified memory pressure, swap, disk I/O, network interfaces, battery/adapter power flow, and SMC/IOReport thermals directly in-process using public unprivileged APIs. No LaunchAgent, helper binary, WebView, root privilege, or subprocess spawning.
- **Four synchronized surfaces:** Menu bar (17 display forms per element with an automatic width ladder), overview popup (docked dual-column or single-window drill-down), notch-aware screen-edge strip, and optional Dock tile -- all rendered from one immutable snapshot.
- **Instrument styles & localization:** Live switching between `fineTicks` and `pixelMatrix` dials and bars across multiple themes, with built-in English (`en`) and Simplified Chinese (`zh-Hans`).
- **Privacy & honesty guarantees:** Zero outbound network traffic by default, zero `NS*UsageDescription` permission prompts, zero unconfigured popups, and no fabricated numbers (unavailable or stale readings display `--` with a reason).

### SSD Write Optimization (77.9% / 4.5x Live Reduction)
- Tiered SQLite WAL history stores raw 1-second samples for 1 hour, minute averages for 24 hours, and hourly averages for 7 days (`1 Min`, `5 Min`, `1 Hour`, `24 Hours`, `7 Days` trend views).
- Raw samples are buffered in memory and batch-flushed to `history.sqlite` (every 120 seconds or 10,000 samples) instead of committing per second, achieving a **77.9% (4.5x) live SSD write reduction** versus unbatched writes.
- Verify live disk writes on your own Mac without root using `scripts/verify-ssd-writes.sh` (backed by macOS `proc_pid_rusage`).

### Local AI OTLP Quickstart
Monitor local model inference right beside Apple Silicon GPU/ANE wattage, unified memory pressure, and temperatures over a strictly loopback-only (`127.0.0.1`) OTLP/HTTP receiver:

1. Open **Settings -> Sources & Diagnostics**.
2. Click **Install Local AI Preset** to register three scalar gauge cards (`ai.tokens.per.second`, `ai.requests.active`, and `ai.request.duration`) without overwriting future edits.
3. Enable **OTLP/HTTP receiver (`127.0.0.1` only)** on port `4318`.
4. Send a smoke payload or connect a zero-dependency Python 3 bridge from `examples/local-ai/`:

```sh
# Smoke check all three Local AI cards
bash examples/local-ai/smoke-local-ai.sh

# Example: Ollama proxy bridge (exact tok/s, active requests, request duration)
python3 examples/local-ai/ollama_bridge.py --mode proxy --listen 127.0.0.1:11435 --upstream http://127.0.0.1:11434
```

Zero-dependency bridges for **Ollama**, **LM Studio**, **`mlx_lm.server`**, and **vLLM** are included in the repository; see the [Local AI Integration Guide](https://github.com/stn3-lab/stat3/blob/main/docs/LOCAL_AI_GUIDE.md).

## Source & Verification
- Full source and build instructions: [README](https://github.com/stn3-lab/stat3/blob/main/README.md)
- Release signing and manual verification checklist: [Release Guide](https://github.com/stn3-lab/stat3/blob/main/docs/RELEASE.md)
- License: MIT
