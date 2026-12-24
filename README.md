# Stat3

[![CI](https://github.com/stn3-lab/stat3/actions/workflows/ci.yml/badge.svg)](https://github.com/stn3-lab/stat3/actions/workflows/ci.yml)
[![macOS 14+ Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-000000?logo=apple)](docs/ARCHITECTURE.md)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](Package.swift)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A native, single-process macOS menu-bar monitor for local compute on Apple Silicon. Stat3 reads CPU,
memory, GPU, disk, network, power, battery, and thermal sensors directly in-process using public
unprivileged APIs, stores tiered history in SQLite, and optionally ingests local OpenTelemetry
(OTLP/HTTP) metrics over loopback (`127.0.0.1`).

## Screenshots

| Overview Popup | CPU Detail | Power Flow |
| :---: | :---: | :---: |
| <img src="docs/images/popup-dark.png" alt="Overview popup with live CPU, GPU, memory, disk, network, power, and temperature cards" width="240"> | <img src="docs/images/panel-cpu-dark.png" alt="CPU detail panel with per-core rings and process table" width="240"> | <img src="docs/images/panel-power-dark.png" alt="Power flow diagram with battery and adapter readings" width="240"> |

<p align="center">
  <img src="docs/images/settings-overview.png" alt="Settings overview showing the menu bar, popup, screen-edge strip, and Dock tile synchronized from one snapshot" width="560">
</p>

## Features

- **Menu bar** — 17 display forms per element (sparkline, waveform, per-core columns, ring, bar,
  bandwidth, status dots, labels, and more), per-element options, and an automatic width ladder that
  collapses cleanly when space is tight.
- **Seamless popup & detail panels** — overview cards for CPU, GPU/ANE, memory, disk, network,
  power, and temperature. Inspect any module in a docked dual column or single-window drill-down,
  with an embedded trend viewport (`1 Min`, `5 Min`, `1 Hour`, `24 Hours`, `7 Days`), per-core
  rings, process tables, power flow diagram, sensor gauges, per-volume activity, and network
  interface details.
- **Four synchronized surfaces** — menu bar, popup, notch-aware screen-edge strip, and Dock tile
  driven from a single immutable snapshot, with High Contrast, Reduce Transparency, and RTL layout
  support. Drag cards out of the popup editor straight to the menu bar or edge strip.
- **Two instrument styles & themes** — switch live between `fineTicks` and `pixelMatrix` dials and
  bars across multiple colour themes without relaunching.
- **Tiered SQLite history** — keeps raw 1-second samples for 1 hour, minute averages for 24 hours,
  and hourly averages for 7 days in WAL mode, seeding live series on launch and quarantining corrupt
  database files cleanly.
- **Loopback OTLP/HTTP & Local AI preset** — opt-in loopback-only (`127.0.0.1`) OTLP/HTTP receiver
  accepting JSON and protobuf with streaming gzip decompression, monotonic sum rate conversion,
  `NO_RECORDED_VALUE` handling, `partialSuccess` responses, and a one-click Local AI preset.
- **Declarative extensibility** — drop validated JSON declaration files into Application Support to
  register custom OTLP metrics and cards without plugins or executable code.
- **Localized from day one** — English (`en`) and Simplified Chinese (`zh-Hans`), with zero
  hard-coded UI strings.

## Architecture

Stat3 enforces a strict one-way SwiftPM module graph with zero third-party package dependencies:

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

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full design contract.

## Requirements

- **macOS 14.0 (Sonoma)** or later
- **Apple Silicon** (`arm64`) — Intel Macs are unsupported; Stat3 detects unsupported hardware,
  enters safe mode, and explains why.

## Quick Start

### Install

Download the latest `Stat3-*.dmg` from [GitHub Releases](https://github.com/stn3-lab/stat3/releases),
verify `SHA256SUMS.txt`, and drag **Stat3.app** into `/Applications`.

For ad-hoc signed builds (without an Apple Developer ID certificate), clear the quarantine
attribute once before launching so macOS Gatekeeper does not report the app as damaged or
unverified:

```sh
xattr -dr com.apple.quarantine /Applications/Stat3.app
```

### Build and run from source

```sh
git clone https://github.com/stn3-lab/stat3.git
cd stat3

# Build and run the test suite
swift build
swift test

# Build and open the arm64 macOS app bundle (ad-hoc signed locally)
bash scripts/build-app.sh
open build/Stat3.app
```

Stat3 runs as an `LSUIElement` menu-bar app: it has no Dock icon unless you enable the Dock tile in
Settings. Right-click the menu-bar item for **Edit Popup…**, **Edit Menu Bar…**, **Settings…**, or
**Quit**.

### Packaging a DMG

```sh
# Local ad-hoc DMG -> build/Stat3-<version>.dmg
bash scripts/package-dmg.sh

# Signed and notarized distribution DMG
VERSION=0.1.0 BUILD_NUMBER=1 \
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="stat3-notary" \
bash scripts/package-dmg.sh
```

See [docs/RELEASE.md](docs/RELEASE.md) for signing, notarization, and release verification details.

### Verification gate

Repository invariants (layer imports, red-line API guards, bundle privacy manifests, and document
integrity) are verified by the standalone `.harness` package:

```sh
swift test --package-path .harness
swift build --package-path .harness
.harness/.build/debug/stat3-harness check --all
```

## Custom Metrics & Loopback OTLP

Any local script, agent, or OpenTelemetry collector can push metrics to Stat3 without plugins or
background daemons:

1. Copy [examples/custom-source-declaration.json](examples/custom-source-declaration.json) into
   `~/Library/Application Support/Stat3/declarations/`.
2. Enable the **OTLP/HTTP receiver** in **Settings -> Sources & Diagnostics** (`127.0.0.1:4318` by
   default).
3. Push OTLP/HTTP JSON or protobuf payloads to `http://127.0.0.1:4318/v1/metrics` — see
   [examples/otlp-http-metrics.json](examples/otlp-http-metrics.json) and
   [examples/README.md](examples/README.md) for a ready-to-run `curl` command.

## Privacy & Design Guarantees

These invariants are enforced automatically by `.harness` on every commit (see
[AGENTS.md](AGENTS.md#red-lines)):

- **One process, zero privileges** — no daemon, launch agent, helper, web view, root access, or
  subprocess execution.
- **No outbound traffic by default** — the OTLP receiver binds strictly to `127.0.0.1` and is off
  by default; the optional public-IP lookup is off by default and allowlisted to two literal
  endpoints with redirects disabled.
- **No fake values** — missing, stale, or unreadable readings always display `—` with a reason;
  non-finite numbers are rejected at construction.
- **Zero unconfigured popups** — no alerts, rules, badges, or notifications appear unless you
  explicitly configure a surface.
- **Minimal permissions** — zero `NS*UsageDescription` keys and zero privileged entitlements; no
  Accessibility, Screen Recording, Location, Contacts, or Notification access.

## License

Released under the [MIT License](LICENSE). Copyright (c) 2026 stn3-lab.
