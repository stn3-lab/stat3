# Stat3 v0.1.0 Launch Kit (Human-Review Drafts)

> **Drafts for human review only.** Do not auto-publish. Before posting, confirm the live GitHub
> Release URL, attach fresh screenshots from `docs/images/`, and replace any `<measured ...>`
> placeholders with real output from `bash scripts/verify-ssd-writes.sh`.

## Pre-publish checklist

- [ ] GitHub Release `v0.1.0` contains `Stat3-0.1.0.dmg`, `Stat3-0.1.0-arm64.app.zip`, and `SHA256SUMS.txt`.
- [ ] `bash scripts/update-homebrew-cask.sh --sums build/SHA256SUMS.txt` has updated `packaging/homebrew/stat3.rb` with the real SHA-256.
- [ ] Ran `bash scripts/verify-ssd-writes.sh --duration 300` against a live `Stat3.app` session if citing live SSD write numbers.
- [ ] Screenshot attached from [desktop-hero.webp](images/desktop-hero.webp).

---

## 1. Show HN

**Title:** `Show HN: Stat3 – Native, single-process Apple Silicon menu-bar monitor (Swift 6)`

**URL:** `https://github.com/stn3-lab/stat3`

**First comment:**

Hi HN, I built Stat3, an open-source (MIT) macOS 14+ menu-bar monitor for Apple Silicon written in Swift 6 and AppKit with zero third-party package dependencies.

I wanted a system monitor I could leave running all day on a MacBook without installing a privileged daemon, granting Accessibility/Screen Recording permissions, worrying about Electron memory overhead, or burning through SSD writes with unbatched per-second SQLite commits.

A few design choices behind Stat3:

- **One unprivileged process:** Reads CPU, GPU/ANE power, memory pressure, disk I/O, network interfaces, battery, and SMC/IOReport sensors directly in-process. No LaunchAgent, helper binary, WebView, root access, or subprocess spawning.
- **Zero outbound traffic by default:** No telemetry, update pings, or background fetches. Public-IP lookup is opt-in and allowlisted to two literal endpoints (`icanhazip.com`) with redirects disabled.
- **Honest readings:** Missing, stale, or privileged-only sensors show `—` with a reason instead of placeholder zeros. Intel Macs are detected and kept in safe mode rather than misreading Apple Silicon power/frequency layouts.
- **Low-write tiered SQLite history:** Keeps 1h raw (1s), 24h minute averages, and 7d hourly averages in WAL mode, buffering samples in memory and batch-flushing to disk (default 120s / 10k samples) to avoid steady SSD write amplification.
- **Loopback OTLP/HTTP for local AI:** An opt-in receiver bound strictly to `127.0.0.1:4318` accepts OTLP/HTTP JSON or protobuf (gauges and sums) plus a one-click Local AI preset (`ai.tokens.per.second`, `ai.requests.active`, `ai.request.duration`). The repo includes zero-dependency Python bridges for Ollama, LM Studio, `mlx_lm.server`, and vLLM.
- **Mechanically enforced red lines:** A standalone Swift package in `.harness/` checks module layer imports, forbidden APIs (subprocess/network/permission APIs), bundle privacy manifests, and localization parity on every CI run.

Honest caveats for v0.1.0:
- Apple Silicon + macOS 14+ only.
- Prebuilt DMGs are currently ad-hoc signed (not Apple notarized yet), so installing the binary requires `xattr -dr com.apple.quarantine /Applications/Stat3.app`—or you can build directly from source with `bash scripts/build-app.sh`.

Happy to answer questions about IOReport/SMC reading without root, AppKit menu-bar layout budgeting, or SQLite write batching.

---

## 2. Reddit — r/macapps

**Title:** `[Open Source / Free] Stat3 v0.1.0 – Native, single-process Apple Silicon menu-bar monitor (zero dependencies, zero permissions, loopback OTLP for local AI)`

**Body:**

I built **Stat3**, a free, MIT-licensed macOS 14+ menu-bar system monitor for Apple Silicon, written in pure Swift 6 + AppKit with zero third-party dependencies.

Repo & releases: https://github.com/stn3-lab/stat3

**What it does:**
- **Menu bar:** 17 display styles per module (sparklines, waveforms, per-core bars, rings, bandwidth, status dots, labels) with automatic width collapse when menu-bar space gets tight.
- **Four synced surfaces:** Menu bar, overview popup (dual-column or single-window drill-down), notch-aware screen-edge strip, and optional Dock tile—all updated from a single snapshot.
- **Two instrument styles & themes:** Live switch between `fineTicks` and `pixelMatrix`, English and Simplified Chinese built in.
- **Tiered SQLite history:** `1 Min`, `5 Min`, `1 Hour`, `24 Hours`, and `7 Days` trend views with batched WAL writes to keep SSD wear low.
- **Optional local AI cards:** Built-in loopback-only (`127.0.0.1:4318`) OTLP/HTTP receiver with zero-dependency bridges for Ollama, LM Studio, MLX server, and vLLM.

**What it deliberately does NOT do:**
- No helper daemons, LaunchAgents, root privileges, or subprocess calls.
- No Accessibility, Screen Recording, Location, Contacts, or Notification permission prompts.
- No outbound network traffic unless you explicitly turn on public-IP lookup.
- No fabricated numbers when a sensor is unavailable (shows `—` and why).

**Install note for v0.1.0:**
DMGs on GitHub Releases are currently ad-hoc signed (no paid Developer ID notarization yet), so run `xattr -dr com.apple.quarantine /Applications/Stat3.app` once after dragging to `/Applications`, or build from source with `bash scripts/build-app.sh`.

Feedback, bug reports, and sensor edge cases across M1/M2/M3/M4 Macs are very welcome!

---

## 3. Reddit — r/LocalLLaMA

**Title:** `Stat3 (MIT, macOS Apple Silicon): Watch GPU/ANE power, unified memory pressure, thermals, and live tok/s from Ollama / LM Studio / MLX / vLLM in one native menu-bar app`

**Body:**

When running local models on Apple Silicon, I kept bouncing between Activity Monitor, `powermetrics` (needing `sudo`), and terminal logs just to correlate tokens/sec with GPU/ANE wattage, unified memory pressure, and thermal throttling.

I open-sourced **Stat3** (MIT, native Swift 6 / AppKit, macOS 14+ Apple Silicon): https://github.com/stn3-lab/stat3

**Relevant bits for local inference:**
- Reads **CPU, GPU/ANE power breakdown, unified memory composition/pressure, swap, and SMC temperatures** in one unprivileged process (no `sudo powermetrics`).
- Includes an opt-in **loopback-only OTLP/HTTP receiver (`127.0.0.1:4318/v1/metrics`)** and a one-click **Local AI preset** that adds popup cards for:
  - `ai.tokens.per.second` (sparkline)
  - `ai.requests.active` (live count)
  - `ai.request.duration` (line chart)
- Ships zero-dependency Python 3 bridges under `examples/local-ai/` (see [docs/LOCAL_AI_GUIDE.md](LOCAL_AI_GUIDE.md)):
  - **Ollama:** proxy mode (exact `eval_count / eval_duration` tok/s + duration + active count) or zero-config `/api/ps` poll mode.
  - **LM Studio & `mlx_lm.server`:** lightweight streaming loopback proxy (reads LM Studio's `stats.tokens_per_second`, OpenAI `usage.completion_tokens`, or SSE stream rate).
  - **vLLM:** scrapes `/metrics` (`vllm:num_requests_running`, `vllm:generation_tokens_total`, `vllm:e2e_request_latency_seconds_*`).

Everything stays on `127.0.0.1`—no external OpenTelemetry collector, no cloud backend, no outbound network traffic.

Note: v0.1.0 DMGs are ad-hoc signed, so run `xattr -dr com.apple.quarantine /Applications/Stat3.app` once before launching (or build from source with `bash scripts/build-app.sh`). Would love feedback from people running MLX, Ollama, or LM Studio daily on M-series Macs.

---

## 4. V2EX (`/go/macos` 或 `/go/share`)

**标题：** `开源了一个原生 Apple Silicon 菜单栏监控工具 Stat3：Swift 6 单进程、零权限、不烧 SSD，支持本机 OTLP 接入 Ollama / LM Studio / MLX`

**正文：**

做了一个给 Apple Silicon Mac 用的原生菜单栏系统监控工具 **Stat3**（MIT 开源，macOS 14+，纯 Swift 6 + AppKit，零第三方 Swift 包依赖）：

仓库地址：https://github.com/stn3-lab/stat3

之前用过几款监控工具，总有些不顺手的地方：有的要装 root 权限 helper / daemon，有的要一堆系统权限，还有的每秒高频写盘、跑几天下来 SSD 写入量非常夸张。所以干脆按自己的底线重写了一个：

1. **单进程、零特权、零多余权限**
   所有 CPU、GPU/ANE 功耗、统一内存压力、磁盘读写、网络接口、电池和温度传感器都在单个普通进程内直接调用系统接口读取，不装 LaunchAgent、不拉起子进程、不需要 `sudo`，也不请求辅助功能、录屏、通知或定位权限。
2. **默认零出站网络请求**
   没有任何统计上报或静默检查更新。公网 IP 查询默认关闭；OTLP 指标接收器默认关闭，开启后也强制只绑定 `127.0.0.1:4318`。
3. **批量落盘，尽量不折腾 SSD**
   历史数据用 SQLite WAL 分层保存（1 小时逐秒、24 小时分钟均值、7 天小时均值），采样先在内存缓冲，默认每 120 秒或攒够批次才刷盘；仓库里也附了 `scripts/verify-ssd-writes.sh` 可以直接用 `proc_pid_rusage` 实测真实磁盘写入量。
4. **菜单栏 + 弹窗 + 屏幕边缘条 + Dock 图标同步刷新**
   菜单栏每个模块有 17 种展示样式，宽度不够会自动折叠；支持细刻度（`fineTicks`）和像素点阵（`pixelMatrix`）两套仪表风格，原生中英文切换。
5. **顺手看本地 AI 推理指标**
   在「设置 -> 数据来源与诊断」里可以一键安装**本地 AI**预设，把本机跑 Ollama / LM Studio / `mlx_lm.server` / vLLM 的 `tok/s`、活跃请求数、请求耗时直接推到 `127.0.0.1:4318/v1/metrics`，跟 GPU/ANE 功耗和内存压力放一起看。仓库 `examples/local-ai/` 里带了零依赖 Python 桥接脚本。

**先说明两个现状：**
- 仅支持 Apple Silicon（M1–M4）+ macOS 14+；Intel Mac 上会自动进安全模式，不会瞎猜传感器数值。
- 目前 v0.1.0 Release 里的 DMG 还是 ad-hoc 签名（还没买个人 Developer ID 证书公证），拖进 `/Applications` 后需要执行一次 `xattr -dr com.apple.quarantine /Applications/Stat3.app`，或者直接 `git clone` 后 `bash scripts/build-app.sh` 本地编译。

欢迎大家在不同 M 系列机型上试用、拍砖或提 Issue，尤其是传感器读数异常和本地模型接入方面的建议。

---

## 5. 小红书 (Xiaohongshu)

**标题候选（二选一）：**
- `写了个免费开源的 Mac 菜单栏监控，不占内存不伤 SSD`
- `Apple Silicon 开源菜单栏监控 Stat3：能顺手看本地大模型 tok/s`

**配图建议：**
1. 封面 / 主图：`docs/images/desktop-hero.webp`（macOS 真实桌面全景海报，一张图展示菜单栏 / 下拉弹窗 / 侧边吸附 / Dock 实时磁贴）

**正文：**

给 Apple Silicon Mac 写了个原生菜单栏监控工具 **Stat3**，MIT 免费开源，用纯 Swift 6 + AppKit 做的，没有套壳也没有第三方依赖。

主要解决了几个我自己在 Mac 上用监控软件很在意的点：

- **界面干净克制**：支持菜单栏、弹窗、贴边状态条和 Dock 图标四处同步显示；菜单栏有 17 种样式，空间紧会自动收拢；内置细刻度和像素点阵两套仪表风格，自带原生中文。
- **不装后台、不要多余权限**：单进程运行，不装 LaunchAgent，不弹录屏/辅助功能/通知权限申请，默认零联网。
- **对 SSD 友好**：7 天分层历史存在本地 SQLite 里，内存聚合后批量写入，不会每秒疯狂写盘。
- **跑本地大模型时很好用**：内置了仅限本机 `127.0.0.1` 的 OTLP 接收口和零依赖脚本，可以把 Ollama / LM Studio / MLX / vLLM 的实时生成速度（tok/s）、并发请求、耗时跟 GPU/ANE 功耗和内存压力放在一起看。

**获取方式：**
GitHub 搜索 `stn3-lab/stat3`（仅支持 M 系列芯片 + macOS 14 及以上）。
目前 v0.1.0 还没做苹果公证，下载 DMG 拖进应用程序后终端执行一行 `xattr -dr com.apple.quarantine /Applications/Stat3.app` 就能打开，介意的话也可以直接下源码本地编译。

用 M1/M2/M3/M4 的朋友有遇到读数问题或者想要什么小功能，评论区直接告诉我～

**标签：**
`#Mac软件推荐 #AppleSilicon #开源软件 #独立开发 #本地大模型 #Ollama #LMStudio #效率工具`
