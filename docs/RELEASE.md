# Release

Stat3 ships as one `Stat3.app` inside a DMG. The app bundle carries no entitlements and no
`NS*UsageDescription` keys: it runs as one unprivileged process and asks for no protected resource.

This document separates two paths:

- **Local ad-hoc build** — what a checkout produces by default; it runs on the machine that built it.
- **Signed and notarized DMG** — the distribution path, which needs a Developer ID certificate and
  notary credentials that are not part of this repository.

## Local ad-hoc build

```sh
bash scripts/build-app.sh
open build/Stat3.app
```

The script builds the Swift package with `--arch arm64`, copies the localization files and the
built-in Local AI preset, compiles the icon with `actool`, writes `Info.plist`, and signs the bundle
with `-` (ad-hoc). The default bundle version is `0.1.0` build `1`; override it without editing the
script:

```sh
VERSION=0.2.0 BUILD_NUMBER=42 bash scripts/build-app.sh
```

`SIGN_IDENTITY` defaults to `-`. Any other value must name a code-signing identity in the keychain.

## Local DMG

```sh
bash scripts/package-dmg.sh
```

The packager calls `scripts/build-app.sh release`, stages `Stat3.app` with an `/Applications`
symlink, and runs the standard `hdiutil create -volname "Stat3" -srcfolder ... -format UDZO`. It
fails rather than printing a status if the image cannot be created. On success it prints whether the
result is ad-hoc or signed and whether notarization ran. `build/` is gitignored.

| Variable | Default | Meaning |
| --- | --- | --- |
| `CONFIGURATION` | `release` | SwiftPM configuration passed to `build-app.sh` |
| `VERSION` | from the built `Info.plist` / `0.1.0` | Dotted numeric `CFBundleShortVersionString` |
| `RELEASE_VERSION` | `VERSION` | Optional full semver label (e.g. `0.1.0-beta.1`) used in the DMG filename |
| `BUILD_NUMBER` | `1` | `CFBundleVersion` |
| `SIGN_IDENTITY` | `-` | `-` for ad-hoc, else a Developer ID identity |
| `NOTARY_PROFILE` | unset | `notarytool` keychain profile; requires a real identity |

## Local AI OTLP preset and smoke payload

`local-ai-agent.json` uses Stat3's lightweight gauge schema. The loopback OTLP receiver
(`OTLPReceiver.swift`, backed by `OTLPHTTPParser.swift` and `OTLPGzipDecoder.swift`) decodes
gauges and sums; histogram points are reported as unsupported, so the preset declares only gauges.
The three declared metrics are `ai.tokens.per.second`, `ai.requests.active` and
`ai.request.duration`.

The quick-connect command copied by the app emits `ai.requests.active`, one of those exact metrics,
with a current `timeUnixNano`:

```json
{"resourceMetrics":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"stat3-local-ai-smoke"}}]},"scopeMetrics":[{"scope":{"name":"stat3.local-ai"},"metrics":[{"name":"ai.requests.active","unit":"1","gauge":{"dataPoints":[{"timeUnixNano":"<current nanos>","asDouble":3}]}}]}]}]}
```

The payload maps 1-to-1 to the preset metric, and the command uses `curl --fail-with-body -sS` so a
4xx or 5xx response exits non-zero. Stat3 only copies the text; it never runs the command.

## Signed and notarized DMG

Prerequisites, once per machine:

1. A **Developer ID Application** certificate in the login keychain.
2. A notary profile created with `xcrun notarytool store-credentials` for the Apple ID or API key.

Check the identity:

```sh
security find-identity -v -p codesigning
```

Build, sign, submit and staple:

```sh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="stat3-notary" \
bash scripts/package-dmg.sh
```

With a real identity the app is signed with the hardened runtime and a secure timestamp, and the DMG
is signed with a secure timestamp. With a notary profile the script first zips and submits
`Stat3.app` via `xcrun notarytool submit --wait`, staples and validates `Stat3.app` (both staged and
in `build/`), builds and signs the DMG, then submits, staples, and validates the DMG as well.
Without a profile the script stops after signing and says the DMG is not notarized.

## Verification

```sh
codesign --verify --deep --strict --verbose=2 build/Stat3.app
codesign -dvv build/Stat3.app
spctl --assess --type execute --verbose=4 build/Stat3.app
hdiutil verify build/Stat3-0.1.0.dmg
xcrun stapler validate build/Stat3-0.1.0.dmg
spctl --assess --type open --context context:primary-signature -v build/Stat3-0.1.0.dmg
```

An ad-hoc bundle is expected to fail `spctl`. A signed but unnotarized bundle also fails Gatekeeper
on another Mac; only a signed, notarized and stapled DMG is a distribution artifact.

## Manual verification checklist

Before publishing a signed release, run `scripts/package-dmg.sh` on an Apple Silicon Mac with your
signing identity and notary profile configured, then verify each row below:

| Check | How | Expected |
| --- | --- | --- |
| First launch | Open the DMG, drag `Stat3.app` to Applications, launch from Finder | Menu-bar item appears; no Dock icon unless the Dock tile is enabled; no permission prompt |
| Gatekeeper | Run `spctl --assess` on the DMG and the copied app | Accepted only for a signed, notarized, stapled build |
| macOS 14 and 15 | Repeat launch, popup, settings and OTLP smoke test on both versions | Same layout and readings; no crash or missing symbol |
| MacBook battery | Run on a MacBook on battery and on power | Battery row shows charging / discharging / plugged-in state honestly, never a fabricated percentage |
| Sleep and wake | Close the lid, wake, wait one collection tick | Charts resume on the grid; gaps stay gaps; no burst of catch-up samples |
| Loopback OTLP | Enable the receiver; use **Connect local tools** to copy the environment and smoke command | Listener says `Listening on 127.0.0.1:4318`; the smoke request returns success; no outbound traffic |
| Local AI preset | Press **Install Local AI Preset**, relaunch, then edit the file and press install again | Three cards appear once; the edited file is not overwritten |
| No popups | Launch with a fresh configuration | Nothing appears unless the user opened a surface |
| Uninstall | Quit, move the app to Trash, remove `~/Library/Application Support/Stat3` only if a clean state is wanted | No launch agent, helper or privileged residue |
