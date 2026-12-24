# Stat3 — agent guide

Stat3 is a macOS 14+ menu-bar monitor for local compute on Apple Silicon. Read
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) before a structural change; it is the design contract.

## Commands

```sh
swift build
swift test                                   # run one SwiftPM command at a time (shared .build/)
swift build --package-path .harness
swift test --package-path .harness
.harness/.build/debug/stat3-harness check --all        # explicit gate
.harness/.build/debug/stat3-harness check --fast <path>
swift run stat3-probe                        # live local batches
bash scripts/build-app.sh && open build/Stat3.app
```

## Principles

- **Less is more.** Reuse existing helpers, the standard library and platform frameworks first;
  justify any new package dependency in `Package.swift`.
- **Authority and scope.** Requirements and product judgements belong to the user; ask when
  ambiguous. Read callers, tests, fixtures, config and exports before editing.
- **Honesty and verification.** SKIP is not a pass. Report verified facts backed by code or command
  output. A bug fix adds a failing test first at the shared root cause. A UI claim needs a screenshot
  or visual observation.
- **Architecture and UI craft.** Colours and fonts only from `DesignSystem`. User-facing text only
  through `L10n`/`DisplayText`, with `en` and `zh-Hans` kept in step. No SQL in `Stat3UI`.
- **Language.** English for code, comments, commits, test names, diagnostics and authored documents.

## Red lines

Breaking one is a bug, not a trade-off.

- **One process.** No daemon, helper, web view or root; no subprocess API.
- **No outbound traffic by default.** No client connection, URL request or DNS lookup.
- **OTLP is loopback-only.** The receiver binds `127.0.0.1`, never `0.0.0.0` or a remote host.
- **Public-IP lookup is opt-in.** Off by default, and only the two declared endpoints.
- **No fake values.** Missing, stale or unreadable data shows `—` with a reason; non-finite numbers
  are rejected at construction.
- **Zero unconfigured popups.** No alert, rule, badge or notification appears unless the user asked.
- **Minimal permissions.** No Accessibility, Screen Recording, location, contacts or notifications.
- **No root.** A reading that needs privilege does not ship.
- **Intel Macs are unsupported.** Detect, enter safe mode and explain why.

Mechanical and low-frequency checks — layer imports, red-line APIs, packaging permissions, document
integrity and length budgets — live in `.harness` as an explicit verification gate. Run
`check --all`; every finding names its location, why it failed, and a copy-pasteable fix.
