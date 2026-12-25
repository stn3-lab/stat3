# Stat3

[![CI](https://github.com/stn3-lab/stat3/actions/workflows/ci.yml/badge.svg)](https://github.com/stn3-lab/stat3/actions/workflows/ci.yml)
[![macOS 14+ Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-000000?logo=apple)](docs/ARCHITECTURE.md)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](Package.swift)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[English](README.md) | 简体中文

原生、单进程的 macOS Apple Silicon 菜单栏系统监控工具。Stat3 在单个普通权限进程内直接通过系统接口读取 CPU、内存、GPU、磁盘、网络、功耗、电池和温度传感器，用 SQLite 分层保存历史数据，并支持按需开启仅限本机回环（`127.0.0.1`）的 OpenTelemetry（OTLP/HTTP）指标接收器。

## 界面预览

<p align="center">
  <img src="docs/images/desktop-hero.webp" alt="Apple Silicon macOS 桌面上的 Stat3 全景示意：菜单栏、下拉弹窗与 CPU 详情面板、屏幕边缘吸附条、Dock 实时磁贴" width="100%">
</p>
<p align="center">
  <em>同一块 Apple Silicon 桌面上的四处同步界面：菜单栏、下拉弹窗与详情面板、屏幕边缘吸附条、Dock 实时磁贴。</em>
</p>

## 功能特性

- **菜单栏显示** — 每个指标提供 17 种样式（折线图、波形、逐核柱状、环形、条形、带宽、状态点、数值标签等），支持逐项微调与宽度自适应折叠，空间紧张时自动收拢而不撑爆菜单栏。
- **弹窗与详情面板** — 覆盖 CPU、GPU/ANE、内存、磁盘、网络、功耗与温度卡片。支持**双栏展开**与**单窗下钻**两种查看方式，内嵌历史趋势视图（`1 分钟`、`5 分钟`、`1 小时`、`24 小时`、`7 天`），以及逐核圆环、进程表、功耗构成、温度传感器、分卷磁盘活动与网络接口详情。
- **四处界面同步刷新** — 菜单栏、弹窗、适配刘海屏的屏幕边缘条、以及 Dock 图标均由同一份不可变快照驱动，兼容高对比度、降低透明度与 RTL 布局。编辑弹窗时可直接把卡片拖到菜单栏或屏幕边缘条。
- **双仪表风格与多套配色** — 无需重启即可在 `fineTicks`（细刻度）与 `pixelMatrix`（像素点阵）之间切换，并提供多套深浅色主题。
- **分层 SQLite 历史库** — WAL 模式存储：保留 1 小时逐秒原始采样、24 小时分钟均值与 7 天小时均值；采样先在内存聚合再批量落盘，启动时自动回填曲线，数据库损坏时自动隔离重建。
- **本机回环 OTLP/HTTP 与本地 AI 预设** — 默认关闭；开启后仅监听 `127.0.0.1`，支持 JSON 与 protobuf（含流式 gzip 解压）、单调累加计数器转速率、`NO_RECORDED_VALUE` 标记与 `partialSuccess` 响应，并提供一键安装**本地 AI** 预设（令牌吞吐量、活跃请求、请求耗时）。
- **声明式扩展** — 往 Application Support 目录放入经过校验的 JSON 声明文件，即可注册自定义 OTLP 指标和卡片，无需插件，不执行外部代码。
- **原生双语** — 内置英文（`en`）与简体中文（`zh-Hans`），无硬编码界面文本。

## 架构概览

Stat3 采用严格的单向 SwiftPM 模块依赖图，零第三方包依赖：

```mermaid
flowchart LR
    Local["LocalSystemSource<br/>(SMC, IOReport, Mach, IOKit)"] --> Sources["Stat3Sources"]
    OTLP["Loopback OTLP/HTTP<br/>(127.0.0.1, opt-in)"] --> Sources
    PublicIP["Public IP Lookup<br/>(opt-in, 2 endpoints)"] --> Sources

    Model["Stat3Model<br/>(OTel model, cards, declarations)"]
    Sources --> Coord["AppCoordinator<br/>(Stat3UI)"]
    Coord --> Store["Stat3Store<br/>(SQLite WAL)"]
    Coord --> Surfaces["Surfaces<br/>(Menu Bar, Popup, Edge Strip, Dock)"]
    Charts["Stat3Charts<br/>(DesignSystem, Dials, Bars)"] --> Surfaces
    Surfaces --> App["Stat3App<br/>(NSApplication, LoginItem)"]

    Model -.-> Sources
    Model -.-> Store
    Model -.-> Charts
    Model -.-> Coord
    Model -.-> App
```

完整设计契约见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

## 系统要求

- **macOS 14.0（Sonoma）** 或更高版本
- **Apple Silicon（`arm64`）** — 不支持 Intel Mac；在 Intel 机型上会自动进入安全模式并给出说明，避免解析出错误硬件读数。

## 快速开始

### 安装

从 [GitHub Releases](https://github.com/stn3-lab/stat3/releases) 下载最新的 `Stat3-*.dmg`，核对 `SHA256SUMS.txt` 后，将 **Stat3.app** 拖入 `/Applications`。

若当前版本为本地/CI 临时签名（ad-hoc，尚未使用 Apple Developer ID 证书公证），首次打开前需先清除隔离属性，否则 macOS Gatekeeper 会提示应用已损坏或无法验证：

```sh
xattr -dr com.apple.quarantine /Applications/Stat3.app
```

也可以参考 [packaging/homebrew/stat3.rb](packaging/homebrew/stat3.rb) 通过 Homebrew Cask 安装。

### 从源码编译运行

```sh
git clone https://github.com/stn3-lab/stat3.git
cd stat3

# 编译并运行测试
swift build
swift test

# 构建并打开 arm64 macOS 应用包（本地 ad-hoc 签名）
bash scripts/build-app.sh
open build/Stat3.app
```

Stat3 以 `LSUIElement` 菜单栏应用方式运行，除非在设置中手动启用 Dock 图标，否则不会占用程序坞。右键菜单栏图标可进入**编辑弹窗…**、**编辑菜单栏…**、**设置…**或**退出 Stat3**。

### 打包 DMG

```sh
# 本地 ad-hoc 签名 DMG -> build/Stat3-<version>.dmg
bash scripts/package-dmg.sh

# Developer ID 签名并公证的发布版 DMG
VERSION=0.1.0 BUILD_NUMBER=1 \
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="stat3-notary" \
bash scripts/package-dmg.sh
```

签名、公证与发布核验步骤见 [docs/RELEASE.md](docs/RELEASE.md)。

### 仓库一致性校验

模块层级、红线 API 守卫、隐私清单与文档完整性由独立的 `.harness` 包检查：

```sh
swift test --package-path .harness
swift build --package-path .harness
.harness/.build/debug/stat3-harness check --all
```

## 自定义指标与本地 AI 接入

本地脚本、Agent 或 OpenTelemetry Collector 可直接向 Stat3 推送指标，无需额外守护进程：

1. 将 [examples/custom-source-declaration.json](examples/custom-source-declaration.json) 复制到 `~/Library/Application Support/Stat3/declarations/`（或在设置里一键安装内置的**本地 AI** 预设）。
2. 在 **设置 -> 数据来源与诊断** 中开启 **接收 OTLP 指标（仅 127.0.0.1）**（默认端口 `4318`）。
3. 向 `http://127.0.0.1:4318/v1/metrics` 发送 OTLP/HTTP JSON 或 protobuf 请求 —— 示例见 [examples/otlp-http-metrics.json](examples/otlp-http-metrics.json) 与 [examples/README.md](examples/README.md)。
4. 接入 **Ollama、LM Studio、MLX server、vLLM** 的完整步骤与零依赖桥接脚本见 [docs/LOCAL_AI_GUIDE.md](docs/LOCAL_AI_GUIDE.md)。

## 隐私与设计红线

以下约束由 `.harness` 在每次提交时自动校验（详见 [AGENTS.md](AGENTS.md#red-lines)）：

- **单进程、零特权** — 无后台 daemon、LaunchAgent、helper、WebView、root 提权或子进程调用。
- **默认零出站流量** — OTLP 接收器默认关闭且仅绑定 `127.0.0.1`；可选的公网 IP 查询默认关闭，仅白名单允许两个固定端点且禁用重定向。
- **不造假数** — 缺失、过期或无权读取的指标一律显示 `—` 并说明原因；构造阶段直接拒绝非有限浮点数。
- **零未配置弹窗** — 除非用户主动打开，否则不弹告警、角标或系统通知。
- **最小权限** — 不声明任何 `NS*UsageDescription`，无特权 entitlement，不请求辅助功能、录屏、定位、通讯录或通知权限。

## 许可证

采用 [MIT 许可证](LICENSE) 开源。Copyright (c) 2026 stn3-lab.
