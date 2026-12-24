# Stat3 — Architecture

This document is the design contract for Stat3; code follows it chapter by chapter.

## 1. Product and constraints

Stat3 is a macOS menu bar monitor for local compute. It shows readings from the machine it runs on
and — when the loopback OTLP receiver is enabled — from local tools and collectors that publish
OpenTelemetry metrics to it.

Hard constraints treated as product law:

- **One process.** No daemon, no helper, no web view, no root.
- **No outbound traffic by default.** The only network code in the app is an optional
  **loopback-only** OTLP receiver, plus one opt-in public-IP lookup that stays off until the user
  turns it on. Nothing else connects anywhere.
- **No fake values.** Missing, stale or unreadable data renders `—` with a reason. Never `0`, never
  a stale value presented as current.
- **Zero popups.** Nothing appears unless the user configured it. No alerts, rules or notifications.
- **Minimal permissions.** No Accessibility, Screen Recording, location, contacts or notifications.
- **Intel Macs unsupported.** Detection enters safe mode and says why.
- **Localization from day one.** Every user-facing string is a key resolved at render time; layout
  never assumes English width. English and Simplified Chinese ship first.
- **English in the repository.** Code, comments, commit messages and documents are English. Only
  localized resources contain other languages.

## 2. Layers and module graph

The dependency direction is one-way. A layer may depend on the layers to its left, never to the
right. This table is the machine-readable allowlist: the `layers` sensor reads it from this file, so
a new import is a table change, not a check change.

| Target | Internal dependencies | Platform imports |
| --- | --- | --- |
| `Stat3Model` | — | `Foundation` |
| `Stat3Store` | `Stat3Model` | `Foundation`, `SQLite3` |
| `Stat3Sources` | `Stat3Model` | `Foundation`, `Darwin`, `CoreFoundation`, `IOKit`, `SystemConfiguration`, `CoreWLAN`, `Network`, `Security`, `DiskArbitration`, `CoreGraphics`, `Metal`, `MetalKit`, `zlib`, `os` |
| `Stat3Charts` | `Stat3Model` | `Foundation`, `AppKit`, `os` |
| `Stat3UI` | `Stat3Model`, `Stat3Store`, `Stat3Sources`, `Stat3Charts` | `Foundation`, `AppKit`, `QuartzCore` |
| `Stat3App` | `Stat3UI`, `Stat3Model` | `Foundation`, `AppKit`, `ServiceManagement` |
| `Stat3Probe` | `Stat3Sources`, `Stat3Model` | `Foundation`, `Darwin` |

The repository checks are a separate Swift package rooted at `.harness/`, outside the product
build: `Stat3Harness` is the library, `Stat3HarnessCLI` builds `stat3-harness`, and
`Stat3HarnessTests` proves each check fails on a broken tree. They never enter the app bundle and
read no product type. The harness is an explicit gate: `check --all` and `check --fast <path>`; its
scope and fixes are stated by the findings themselves.

Rules:

- `Stat3Model` imports **no** `Darwin`, no AppKit, no IOKit, no network frameworks. Everything in
  it is constructible in a unit test without a running app, including shared pure-Swift primitives
  such as `StableHash` (deterministic FNV-1a 64-bit hashing).
- `Stat3Sources` does not depend on `Stat3Store`. A source produces samples; the coordinator decides
  where they go. This keeps collectors testable in isolation and lets the probe print them.
- `Stat3Charts` draws into a supplied rectangle; it does not create windows.
- `Stat3UI` is the only layer that resolves localization and owns user interaction. It also hosts
  `AppCoordinator`, which orchestrates live data through focused collaborators (`SeriesStateStore`
  for in-memory rings, cadence caching and eviction; `WriteFlushCoordinator` for batched SQLite
  flushes and raw-history stitching; `PublicIPRefreshScheduler` for opt-in public-IP fetches) and
  publishes immutable `AppSnapshot`s carrying an O(1) derived lookup index and cached `Cadence`
  entries. `AppController` is the lifecycle and wiring root; `ConfigurationSession` owns the JSON
  files via `ConfigurationStore`; `SurfacePresenter` drives the menu bar, popup, edge strip, Dock
  tile and settings window from one snapshot; and `PopupController` / `SettingsWindowController`
  emit typed `PopupAction` / `SettingsAction` enums back to `AppController`.
- The app target is thin: it composes the other layers and owns `NSApplication`.

A package target is added when its first real code exists, not before. Empty modules are not
scaffolding, they are debt.

## 3. Data model (OpenTelemetry-aligned)

The model is a small, opinionated subset of the OpenTelemetry metrics data model. The app is not an
OTel SDK; it never exports. But using the same vocabulary means external collectors can feed it
without a translation layer, and the semantics of gauges, sums and temporality are already decided.

### 3.1 Identity

```
SourceID        the producer of the data ("local", "studio", "otlp")
ResourceID      one machine/process identity inside a source (stable UUID or host id)
MetricIdentity  SourceID + ResourceID + metric name
SeriesKey       MetricIdentity + point attributes
```

`MetricIdentity` is the identity of a metric. `SeriesKey` is the identity of one time series: a CPU
metric with `cpu=0..9` is one `MetricIdentity` and ten `SeriesKey`s. Attributes are canonicalised
(sorted keys, compact JSON) so the same set always hashes and persists identically.

Names follow OTel conventions (`system.cpu.utilization`, `system.memory.usage`) and are validated at
the boundary: non-empty, dot-separated segments, no whitespace.

### 3.2 Descriptor

A `MetricDescriptor` carries the OTel core, with no display policy:

| Field | Meaning |
| --- | --- |
| `instrument` | `gauge`, `sum`, `histogram` |
| `temporality` | `cumulative`, `delta`, `unspecified` |
| `isMonotonic` | sums only; gauges are never monotonic |
| `unit` | UCUM string (`1`, `%`, `By`, `By/s`, `Cel`, `W`, `Hz`, `s`) |
| `shape` | `scalar`, `multiSeries`, `distribution` |
| `semantics` | `utilization`, `memory`, `rate`, `temperature`, `power`, `frequency`, `count`, `duration`, `ratio`, `pressure`, `state`, `load`, `other` |

Validation is part of construction:

- a histogram is a distribution and a distribution is a histogram;
- a gauge cannot be monotonic;
- a sum must declare cumulative or delta temporality;
- a monotonic sum must carry a per-second unit, because it is stored as a rate;
- units must be non-empty UCUM strings.

A stored point is always in its descriptor's unit. A **monotonic sum** is a running total, so what is
stored is its per-second change: a delta sum is divided by the point's own start-to-end interval in
the OTLP decoder, and a cumulative sum is differenced by the coordinator against the previous reading
of the same series (`MetricDescriptor.storesRate`). A total that went down restarted, so the increase
is the whole new reading; the first reading of a cumulative series produces no point. A
**non-monotonic sum** is a level that goes both ways and is stored as reported.

Invalid descriptors are rejected at the source boundary and surfaced as an unavailable metric with a
reason — they never reach a chart as a plausible-looking zero.

### 3.3 Display metadata

Display policy is deliberately **not** in the descriptor. It is a separate `MetricDisplay`:

- `title`, `shortTitle`, `groupTitle` — `DisplayText`, either a localization key (built-in metrics)
  or a literal supplied by the source (external metrics);
- `format` — number/percent/bytes/rate/duration/temperature/power/frequency;
- `role` — `primary`, `secondary`, `tertiary`, `accent` (resolved by the active theme);
- `components` — for multi-series metrics, the per-series labels and roles that make up the legend.

This split lets an external OTLP metric appear with its own name and a sensible default format
without editing the descriptor, and lets built-in metrics change wording without touching data code.

### 3.4 Samples

```
SampleValue  scalar(Double) | distribution(count, sum)
Sample       SeriesKey + timestamp + SampleValue
```

Non-finite scalars (NaN, ±infinity) are rejected at construction. A sample that cannot be read is not
a sample of zero.

### 3.5 Freshness

Every series carries a freshness state derived from the last sample and the series' `Cadence`:

- `fresh` — within `max(3 × interval, 5 s)`;
- `aged` — the cadence is unknown, so the age cannot be judged; the reading draws with its age
  (`12m ago`) and is neither current nor stale;
- `stale` — older than the window, with the last-seen time and a reason;
- `unavailable` — no data, unsupported, permission denied, or source error.

The cadence is the interval the source declares, else the spacing its own samples show (the lower
quartile, so one sleep-sized gap does not become the cadence), else nothing. Assuming one second
where nothing was declared is what turned a source that reports every minute into a permanently
stale leaf. `SeriesState` caches inferred `Cadence` values across appends and `AppSnapshot` carries
both those cached cadences and an O(1) lookup index (`seriesByMetric`, `seriesByIdentity`,
`unavailableByMetric`) so 1 Hz snapshots and freshness deadline checks do not rescan all series.

Charts receive freshness with the data. A `stale` or `unavailable` series renders `—` and a
localized reason rather than a last-known value; an `aged` one renders the value and its age. This is
the "no fake values" rule expressed as a type.

## 4. Store

History lives in SQLite. Configuration lives in JSON. They have different lifetimes and different
failure modes; mixing them in one format makes both harder to inspect.

### 4.1 Choice of SQLite

SQLite is in the macOS SDK (`import SQLite3`). No package is added. The store wraps the C API in a
small typed layer: prepared statements, bindings, one serial writer connection on a dedicated write
queue, and — for on-disk stores — a dedicated read-only WAL concurrent reader connection
(`query_only=ON`) on its own read queue sharing a lock-protected snapshot of committed series
metadata (synchronized with the writer only during `clearHistory()` and `close()`).

Why not flat sample files: tiered flat files work for one writer and a handful of
metrics, but Stat3 supports many sources and many series, needs range queries for arbitrary
windows, and needs atomic retention. Why not a third-party wrapper: the SDK already covers it,
and the wrapper we need is small enough to test.

### 4.2 Schema (v1)

```
meta(key, value)
source(id, kind, display_name, created_at)
resource(source_id, id, attributes_json, first_seen, last_seen)
metric(id, source_id, resource_id, name, instrument, temporality,
       is_monotonic, unit, shape, semantics)
series(id, metric_id, attributes_json, first_seen, last_seen, expected_interval)
point_raw(series_id, ts, value, PRIMARY KEY(series_id, ts))
point_minute(series_id, ts, value, PRIMARY KEY(series_id, ts))
point_hour(series_id, ts, value, PRIMARY KEY(series_id, ts))
```

- `metric` is unique on `(source_id, resource_id, name)` and indexed on `(source_id, resource_id)`
  (`idx_metric_source_resource`) for foreign-key joins and cascade deletes; point attributes belong
  to `series`.
- `series` is unique on `(metric_id, attributes_json)`, indexed on `(last_seen)`
  (`idx_series_last_seen`) for cold-boot and expiry lookups, and indexed on `(metric_id)`
  (`idx_series_metric`) for foreign-key joins and cascade deletes.
- Each `point_*` table is `WITHOUT ROWID` on `(series_id, ts)` with a secondary index on `(ts)` so compaction rollups and retention deletes use index seeks instead of table scans.
- Times are Unix seconds as `REAL`; values are `REAL`.
- Distribution samples are not stored in v1. The model can describe them; the store rejects them
  with an explicit unsupported reason until a histogram surface exists.

### 4.3 Retention and compaction

- raw: 1 s samples kept for **1 hour**;
- minute: averages kept for **24 hours**;
- hour: averages kept for **7 days**.

Compaction is a write-path job, not a launch-only migration: when a raw bucket ages out, its average
is inserted into minute (idempotent `INSERT OR REPLACE`), and the same for minute → hour. Deletion is
range-based and runs in the same transaction as the insert. The database therefore stays inside its
window even if the app runs for weeks.

WAL mode, `synchronous=NORMAL`, `temp_store=MEMORY`, `cache_size=-4096` (4 MiB),
`wal_autocheckpoint=2000`, and `journal_size_limit=8388608` (8 MiB), one writer plus a concurrent
read-only WAL reader connection for on-disk queries. `AppCoordinator` delegates write buffering to
`WriteFlushCoordinator` (`PendingWriteBuffer`), which buffers incoming samples in memory and commits
them in batched transactions (every 120 s or 10,000 samples, before maintenance, on pause/sleep, and
on clean shutdown) while merging buffered points into live `history()` queries so charts stay fresh
without per-tick disk commits. Maintenance runs
periodically (every 10 minutes after at least 60 batches), reuses steady-state freelist pages in
place unless freelist overhead reaches 25% or 1,024 pages, and updates `series` metadata at most
every 5 minutes. `SQLiteDatabase` inspects `(pnLog, pnCkpt)` from `sqlite3_wal_checkpoint_v2` and
runs a truncating checkpoint on `clearHistory()`, clean `close()`, and maintenance passes that prune
rows (falling back to a passive checkpoint otherwise), keeping the `-wal` sidecar bounded across
continuous uptime. A failed write is logged and leaves the previous data intact; it never fabricates
points to fill a gap. Gaps remain gaps, and charts break the line. On launch, if SQLite reports a
corrupt database (`SQLITE_CORRUPT` / `SQLITE_NOTADB`), the store uses `FileQuarantine` (`Stat3Store`)
to move the unreadable file and its `-wal`/`-shm` sidecars to a timestamped `.corrupt-*` path and
recreates a clean store rather than crashing or looping.

### 4.4 Queries

The UI asks for a series over a time window and a resolution:

```swift
func series(for key: SeriesKey, from start: Date, to end: Date, resolution: Resolution = .raw) throws -> [StoredPoint]
func latest(for key: SeriesKey) throws -> LatestReading?
func metadata(for key: SeriesKey) throws -> SeriesMetadata?
func recentSeries(since: Date, maximumPointsPerSeries: Int = 1_800) throws -> [StoredSeries]
```

`Resolution` selects raw/minute/hour. `series(for:from:to:resolution:)` returns points in ascending
time order, `latest(for:)` and `metadata(for:)` carry `expectedInterval` and `lastSeen` so the UI
can compute freshness, and `recentSeries(since:maximumPointsPerSeries:)` uses a joined
`series JOIN metric` query filtered by `series.last_seen` on the WAL reader connection before
fetching bounded raw points per series so launch warm-up avoids per-series metric lookups.
Aggregation across resources is explicit in the query, never silent.

## 5. Sources

### 5.1 Protocol

```swift
protocol MetricSource: AnyObject, Sendable {
    var id: SourceID { get }
    var kind: SourceKind { get }
    func start() async throws
    func stop() async
    var batches: AsyncStream<SourceBatch> { get }
}
```

A `SourceBatch` contains samples, descriptors for newly seen metrics, health, and the structured
details observed with them (network interfaces, volume classes and activity, disk byte totals and
the battery). The coordinator pulls batches, writes them to the store, and publishes a snapshot to
the UI. Sources never touch AppKit and never write the store directly.

Lifecycle is explicit: `start` may fail (permission, bind, missing hardware); the failure becomes a
visible `unavailable` state for the affected metrics. `stop` is idempotent.

### 5.2 Local source

`LocalSystemSource` is a set of collectors behind one source id (`local`). Each collector has:

- a declared cadence (fast lane, slow lane);
- a demand rule — whether anything visible currently needs it;
- a descriptor set;
- a read function that returns samples or a typed `UnavailableReason`.

The lanes are implemented. The fast lane (CPU, memory, load, disk throughput, network throughput,
uptime) runs every tick. The slow lane — the SMC sweep behind temperatures/fans/power, the IOReport
reads behind frequency and the GPU, and the per-volume capacity queries — runs every **four seconds
while a surface shows one of those metrics** and every **eight seconds while none does** (never
faster than the fast lane). `SlowMetrics` is the classification, beside the collectors because cost
is not derivable from the data model.

The UI computes the demand (`ViewingDemand`) from what is on screen — menu-bar cells, an open popup,
an enabled edge strip, an enabled Dock tile, and an open settings window, which previews live
cells — and the coordinator forwards it. Opening a surface takes a fresh slow reading on the next
tick instead of waiting out the idle interval, so a panel never opens on `—`. Network details
(interfaces, addresses, location) are read while the popup, the settings window, or a menu-bar
network/Wi-Fi/VPN status icon needs them (`watchesNetworkDetails`); CoreWLAN radio parameters
(`watchesWiFiRadio`) are queried only while the popup or settings window is open, so menu-bar
status icons never trigger per-tick CoreWLAN XPC. Slow series declare the slow interval as their
expected interval, so a skipped tick reads as fresh-within-cadence rather than stale.

The tick itself is a fixed grid (`CollectionGrid`): an origin taken at launch plus the base
interval, so every sample lands on a whole multiple. The loop sleeps to the next grid point rather
than for a duration after the work, so a long tick does not push the cadence and a machine that
slept resumes on the next slot instead of catching up in a burst. The slow lane is a whole number
of base ticks — four seconds watched, eight idle at a 2 s base — rounded up when the base does not
divide the wanted interval (a 3 s base idles at 9 s). A slow sample therefore lands on the same
slot as a fast one, which is what lets a chart place a bar by wall-clock time. The grid belongs to
the local source: an external source publishes on its own schedule and never joins it.

Pausing cancels the armed sleep and parks the loop on a continuation with zero periodic timer wakes
until resumed (resetting the grid origin on resume). Sampling sleeps and the UI freshness timer
carry explicit coalescing tolerance (`10%` clamped to `50–500 ms` normally; `20%` clamped to
`100 ms–1 s` in Low Power Mode, capped at half the interval), and Low Power Mode doubles the
unwatched slow-lane multiple so background energy stays minimal. System sleep, dark-screen display
sleep (`screensDidSleepNotification`), and Fast User Switch (`sessionDidResignActiveNotification`)
suspend collection, cancel the freshness timer, and defer surface UI repaints until wake or session
reactivation.

Collectors cover CPU (`system.cpu.utilization`), memory, load, uptime, disks, network, thermal and
fan sensors, power and battery, and GPU/ANE, each backed by probe and unit tests.

Collectors use public, unprivileged APIs only. SMC and IOReport are read-only and unprivileged. No
collector spawns a process, loads a kext, or asks for root.

### 5.3 OTLP receiver

The first external source is a **loopback-only OTLP/HTTP receiver**:

- binds `127.0.0.1` on a user-configurable loopback port (`1024...65535`, default `4318`, persisted
  in `settings.json`);
- disabled by default; enabling it is an explicit setting;
- parses HTTP/1.1 framing in `OTLPHTTPParser.swift` and accepts `POST /v1/metrics` with OTLP JSON
  (`application/json`) and OTLP protobuf (`application/x-protobuf`), supporting streaming `zlib`
  gzip decompression (`OTLPGzipDecoder.swift`) and chunked transfer decoding up to a 1 MiB
  decompressed body cap;
- returns OTLP/HTTP 1.x `ExportMetricsServiceResponse` payloads with `partialSuccess`
  (`rejectedDataPoints` and `errorMessage`) in JSON or protobuf matching the request format
  whenever data points are rejected, applies 250 ms leeway to idle connection timers, and recovers
  listener sockets after system wake via `recoverAfterWake()`;
- maps resource attributes, scope, names, units, gauge/sum temporality into the model and skips
  `NO_RECORDED_VALUE` data points without fabricating zero;
- ignores unsupported shapes with a recorded reason rather than guessing;
- never initiates a connection, never resolves a remote host, never sends telemetry anywhere.

The loopback restriction is a **type**, not a runtime check: the listener is constructed from a
`LoopbackEndpoint` that cannot represent a non-loopback address. A guard test whitelists exactly one
file for the listener API and one for the opt-in public-IP client, and forbids outbound networking
everywhere else.

External collectors (a Python script, an `otelcol` process, a remote exporter) are separate processes
the user runs. Stat3 never spawns them, never bundles them, and never installs a launch agent. The
diagnostics page offers a quick-connect guide: the loopback endpoint, the standard OTel
environment variables and a smoke command are text the user can copy, never commands the app runs.

## 6. Bindings and charts

### 6.1 Metric references

A `MetricRef` names what a chart shows:

```
source, resource, metric name, optional attribute filter, aggregation
```

Aggregation is explicit: `single` requires exactly one series, `sum`/`average`/`maximum`/`minimum`
combine series (for example, all CPU cores). If the requested series do not exist, the binding is
valid but its data is `unavailable`; the chart does not silently fall back to a different metric.

### 6.2 Chart capabilities

Each chart kind declares what it can accept:

| Chart | Arity | Shape | History | Placements |
| --- | --- | --- | --- | --- |
| `value` | 1 (1...2 on dock) | scalar | no | menu bar, popup, panel, edge, dock |
| `ring` | 1 | scalar | no | menu bar, popup, panel, edge, dock |
| `ringGroup` | 1...8 | scalar | no | popup, panel, edge, dock |
| `sparkline` | 1 | scalar | yes | menu bar, popup, panel |
| `line` | 1...8 | scalar, multiSeries | yes | popup, panel |
| `bars` | 1 | scalar | yes | menu bar, popup, panel |
| `stackedBars` | 2...8 | scalar | yes | popup, panel |
| `mirroredBars` | 2 | scalar | yes | menu bar, popup, panel |
| `detailCard` | 1...8 | scalar, multiSeries | no | popup, panel |

`ChartBinding` = chart kind + ordered `MetricRef`s + localization key for the title + chart options.
Card and declaration validators (`Card.issues(on:)` returning typed `CardIssue`s, plus
`SourceDeclaration.issues()`) check arity, shape, placement and metric validity before installation;
at runtime, an unavailable or unresolvable binding renders as `—` plus a reason.

The capability table is also the matcher: `ChartRegistry.matching(descriptor:on:history:)`
lists the chart kinds a metric can be drawn with on a surface, so pickers ask the table instead of
hard-coding one kind per surface. A metric may narrow that list — a provider writes
`"charts": ["value", "sparkline"]` on its declaration (the built-in descriptors carry the same
field) — and a narrowing list is accepted only as a subset of the capability's kinds and shapes;
anything else rejects the whole declaration. Omitting the field means every mechanically compatible
kind is allowed. Mechanical compatibility has one authority; the provider only states intent.

### 6.3 The N-ring chart

`ringGroup` is a concentric gauge of one to eight rings, one metric per
ring, each with its own scale and label. The factory four-metric edge strip is a default
configuration, not hard-coded layout. Ring order is explicit (outer to inner), and each ring carries its own
`MetricRef` and display role.

Every circular gauge — the overview cards, the second-level rings and core rings, the edge strip and
its mini rings, the Dock dial and the settings schematics — is one dial: a 270° clockwise sweep from
7:30 through 12:00 to 4:30, leaving a 90° mouth centred on 6:00. `RingGeometry` converts that into
AppKit angles for both a flipped (y-down) and an unflipped (y-up) host, so the same reading produces
the same picture everywhere. A multi-segment ring passes each segment's sweep so the sum can never
leave the groove; a zero-value segment draws nothing. The 270° dial is a visual choice, not a data
one: a missing or stale reading draws the unlit track and prints `—`.

### 6.3a The two instrument styles

`ChartStyle` (`Stat3Charts`, persisted in `settings.json` and applied through `DS.chartStyle`) picks
how every mark is drawn, and a switch repaints every live surface without a relaunch:

- `fineTicks` — ~36 thin radial ticks on a primary dial, ~22 on a medium ring, 16–18 on a small one;
  continuous rounded columns.
- `pixelMatrix` — ~24 bolder block-ticks on a primary dial, fewer everywhere, with wide blocks; bars
  become stacks of LED bricks separated by a crisp horizontal micro-gap.

Both styles share `DialTicks` and `SegmentedBar` (the 270° offsets, the tick ranges, the clamped
multi-segment ranges) and `BarFill` (the column grammar). `DialDraw.draw` paints an arc instead of
ticks below a 16pt diameter, so a menu-bar ring or a readout gauge stays crisp. A 27pt core dial, a
44pt edge ring and a 174pt volume ring all tick; the volume ring caps its tick length so its centre
legend keeps its clearance.

### 6.4 Rendering contract

Charts are geometry plus a draw pass:

```
ChartReading            = [ChartSeries] + freshness
ChartView               = chartAppearance: ChartAppearance
DialDraw.draw(…, appearance:) · BarFill.draw(…, appearance:)
```

`ChartAppearance` is the one appearance a chart draws with: its `ChartStyle` (fine ticks or pixel
matrix), its `ColorTheme`, and the resolved label, rule and track inks. `.default` resolves the live
`DS` values at draw time, so a theme or instrument-style switch repaints every surface without
rebinding its views; a host may pin an explicit appearance instead. `DialDraw.draw` and
`BarFill.draw` read that injected appearance rather than the global design system.

- No window, timer or app state inside a chart.
- Chart-level colours and style are resolved into `ChartAppearance`; fonts come from
  `DesignSystem` directly. No chart hard-codes a role. Explicit caller-supplied marks — a
  `RingChartView`'s `segments`, for example — keep the colours the caller passed, because those are
  data, not chart chrome.
- Missing/stale series produce the not-available glyph and a localized reason, never a zero.
- Golden-render tests compare pixels for geometry and theme roles; model tests cover the arithmetic.
- A card draws no plate of its own: the popup is one continuous sheet. `CardView.drawsSurface` gates
  the hover / selection wash a content-only pixel probe can turn off.

**Bars are placed by time, never by sample index.** `BarColumns` (Stat3Charts) buckets points into
whole-number columns of wall-clock time: the bucket width is the chart's coarsest declared cadence
(else its observed spacing, else two seconds), the newest sample's bucket is the rightmost column, and
a bucket no sample fell into stays empty and draws nothing. Several samples in one bucket are averaged,
which is the same aggregation a history bucket applies. With an arbitrary source cadence, index
placement would draw a night's sleep as contiguous data and is a correctness bug, not a style
choice. The bucket is rounded to the
nearest boundary because our ticks wake late rather than early — flooring would open a phantom hole at
every boundary. Every bar surface uses it — the menu bar waveform (stacked and mirrored), the Dock tile, the
popup cards (CPU histogram, network mirror) and the second-level panels — and so do the line, area
and sparkline renderers, which draw one path per filled run so a gap breaks the stroke instead of
being bridged.

## 7. Surfaces and layout

A **surface** is a place that can show cards. A **card** is the unit of composition and placement: it
owns a layout tree of charts and reading / legend leaves, plus an optional sub-card. A **layout** is
an ordered list of cards for one surface.

The popup is one **seamless translucent sheet**, Apple-Weather style (`DS.Metrics.popupInset`,
`sectionRuleGap`). Sections sit flush (`cardSpacing` 0) and are separated only by a whisper-thin
hairline (`DS.Color.separator`, `DS.Metrics.popupInset` in from each edge in the overview and the
detail panel alike). There are no nested plates, no 1pt rims and no box gaps. Hover and the locked
selection light a soft, rounded highlight (`DS.Color.cardHoverFill`, `DS.Metrics.cardCornerRadius`)
with no outline. Titles are neutral ink (`DS.Color.label`); theme colour is reserved for live data —
arcs, ticks, sparklines, curves, flow ribbons and legend dots — and a header may print its live
primary reading (`CPU  34%`) beside the title.

```
Card     { id, title, layout, subCard?, origin? }
CardNode = row | column | grid(columns) | chart(binding, subCard?) | ring(RingLeaf)
         | reading | composition | battery | header | legendRow | volumeList | bandwidth
```

A `ring` leaf is one measured ring with its own label and value style (a metric's own format, whole
degrees, gigahertz without a unit, a 0–1 fraction), plus an optional third line read from another
metric — ring rows draw a value, a label and optionally a secondary metric such as core frequency, and that
grammar belongs to the card rather than to the metric. Its size names a design-system diameter
(`small` 72, `large` 96), never pixels.

Containers are `row`, `column` and `grid`; a leaf's size comes from the design system plus declared
weights, never from pixel values in a file. The leaf set is closed: a new kind of drawing is a schema
change and a decision, not something a declaration can introduce. The built-in cards use the same
nodes — a GPU card is `column[row[chart × 3], reading]`, a CPU card is
`column[reading, chart, legend]` — so "declarative" describes the built-ins too, not only
third-party cards.

A **sub-card** is the popup's second level. Its content is a row list, and each row carries the
refs the embedded trend viewport plots; a declared history sub-card feeds the same viewport. The
popup is strictly two levels — the overview and one detail — and never opens a third floating
window. A card that names a sub-card is popup-only because no other surface has a hover layer. A
card without a sub-card is an ordinary card — the distinction is derived, never stored.

The popup reaches its detail in one of two navigation modes, chosen in Settings and applied
without a relaunch:

- **Dual-column** (the factory mode) keeps the overview and docks at most one detail panel beside
  it, flipping left or right at a screen edge. Hovering an overview card previews its detail in
  place; clicking locks one module, and a second click, `Esc` or a left arrow releases it.
- **Single-window** drills into the detail inside the same compact window. A back bar (`‹ Back`
  plus the module title) replaces the overview, and `‹ Back`, `Esc` or a left arrow returns.

Both modes embed the same **trend viewport** at the top of the detail: a compact history card with
the store's five windows (`1 Min` / `5 Min` / `1 Hour` / `24 Hours` / `7 Days`), 25 / 50 / 75%
gridlines, a 14pt top scale band, time anchors and a pointer readout. It opens on the module's primary metric and switches in
place as the pointer or a click selects a row; a click locks the selection. Rows without history
(volume, interface, uptime) show their card inside the same detail region. A missing, stale or
unavailable reading draws `—` with its reason, never a zero or a last-known curve.

| Surface | Cards | Notes |
| --- | --- | --- |
| menu bar | cells | one status item; the factory layout has two cells (network, CPU) and every ordered cell is drawn |
| popup | cards | the two-level stack; a card may compose several charts |
| popup control bar | — | left: the source state dot and word plus one Tools menu (Activity Monitor, Terminal, Disk Utility, System Settings); right: Pause/Resume, Edit, Settings, Quit. Safe mode hides the whole bar |
| edge strip | one card | capsule flush to one screen edge; top-edge placement avoids display camera notches via `auxiliaryTopLeftArea`/`auxiliaryTopRightArea`; the card is a ring group |
| dock | one card | single metric (`.value` arity `1`: reading above ten bars / dial / area) or dual metric (`.value` arity `1...2`: stacked two-row readout), opt-in |

A card's placeable surfaces are the intersection of its leaves' placements, and a composed card is
popup-only until the other surfaces draw trees instead of single-chart positions — so a composition
cannot silently lose the part that does not fit. Surfaces own interaction and placement; charts own
drawing. A layout references cards by id, so moving a card from the popup to the edge strip is a
change of ownership, not a copy of code.

`CardView` is the chrome, hover/selection wash and accessibility shell, and renders every card
uniformly through `CardCanvasView` (which owns chart-host instantiation for single-chart cards and
tree layout for composed cards). A single-chart card displays `CardView`'s title label (except
`ringGroup`), while a composed card keeps each measured leaf at its design-system size, stacks a
column from the top, and carries its own header as a node. All seven built-ins draw through
`CardCanvasView` using the header, legend row, composition, battery detail (`.battery`),
volume list, bandwidth and ring leaves. A version-1 slot decodes directly as a single-chart card under its own id.

Defaults are a configuration, not a branch in the renderer. The factory layout matches the
factory defaults: a network waveform and a CPU histogram in the menu bar; GPU·ANE / CPU /
power / temperature cards in the popup; four rings (CPU, memory pressure, GPU, temperature) on the
edge strip; and a CPU gauge in the Dock (`off` until enabled).

Every surface is composed where it is simulated. The popup keeps its own canvas — reorder cards by
dragging, remove a card with its badge, add a card from the control library — because the popup is
the surface itself. The menu bar, screen edge and Dock are composed in the settings window: each page
draws a simulation of the surface from the current layout and snapshot (the real `MenuBarStrip`
image, the real edge-strip rings, the real `DockTileView`), so what the page shows is what the
surface draws, and the page's content rows add, remove and reorder cards. The control library is the
same on every surface: a card preset is offered where all of its charts can live, so a user picks a
finished card rather than a metric plus a default chart kind. The Dock page's metric dropdown is a
shortcut that writes the `dock` layout's card. Every path writes the same `configuration.json`.

A third-party source can also declare its own metrics and cards in a file (section 8.1);
the declared cards are installed into the named surface once, with the composition the file
describes.

## 8. Settings and localization

### 8.1 Configuration

The settings window uses grouped rows: a section label, one rounded plate, 44 pt rows separated by a
hairline, and switches for surfaces. `ConfigurationSession` owns the live files and once-installed
declarations across launches, backed by `ConfigurationStore` reading and writing bounded JSON files
into `~/Library/Application Support/Stat3/` (quarantining corrupt or unsupported-schema files via
`FileQuarantine`):

```
configuration.json   schemaVersion 2 + ordered cards for each surface + installed declaration ids
settings.json        schemaVersion 1 + language, theme, appearance, chart style, popup navigation
                     mode, edge strip, Dock tile, OTLP receiver
declarations/        third-party declaration files, one per source
```

Both root files are versioned, human-readable JSON. `UserSettings` persists `schemaVersion: 1`
(`UserSettings.currentSchemaVersion`) over a `@dynamicMemberLookup` `UserSettings.Storage` backing
with lenient decoding defaults, while older unversioned `settings.json` files still decode cleanly.
A missing or invalid file falls back to the factory value; the app still launches. The current
implementation does not preserve unknown fields. History and samples live in SQLite, not here. A
version 1 `configuration.json` still opens: each slot decodes as a card holding one chart, so the
model change does not lose a user's layout. Destructive settings actions (Reset Configuration and
Clear History) require explicit confirmation via a custom `NSPanel` sheet rather than `NSAlert`,
and both `PopupController` and `SettingsWindowController` communicate mutations back to
`AppController` through typed `PopupAction` and `SettingsAction` enums.

The chart style decodes from a file that predates it as `fineTicks` (the key is absent), so an
existing settings file keeps opening; the Appearance page's segmented control writes it and every
live surface redraws through `DS.chartStyle`.

The popup's control bar reads `settings.json`'s `toolRowOrder` / `hiddenToolRowItems` through
`ToolRow`, unchanged from the earlier layout: a file that names the four Stat3 controls and the four
external launchers still decodes, and a slot the file does not know about stays visible. The bar
itself only draws Pause/Resume, Edit, Settings and Quit — the four launchers live in one Tools menu
— and `editMenu` is the only slot a user can hide. Pause, Settings and Quit always show, so the
popup can never trap the user.

`declarations/*.json` is the file a third-party source ships to describe its own metrics and cards.
The app also ships one built-in opt-in preset (`local-ai-agent.json`) for local AI and agent tools;
the diagnostics page writes it only when the user asks, reloads the directory, and leaves an
existing file (including a user edit) untouched. An optional `titleKey` on a declaration, metric or
chart resolves a localized title through `DisplayText`; a custom file without that field keeps its
literal `title`. The built-in preset uses `stat3.preset.local_ai.*` so its declaration, metric and
card titles render in both languages.

```json
{
  "schemaVersion": 2,
  "source": "otlp",
  "title": "Build bot",
  "metrics": [
    {
      "name": "build.queue",
      "title": "Build queue",
      "unit": "%",
      "shape": "scalar",
      "instrument": "gauge",
      "semantics": "utilization",
      "format": { "kind": "percent", "fractionDigits": 0 }
    }
  ],
  "cards": [
    {
      "id": "build.queue.card",
      "title": "Queue",
      "surface": "popup",
      "layout": {
        "chart": "value",
        "metrics": [{ "name": "build.queue" }]
      }
    }
  ]
}
```

Each card's `layout` is a single-chart envelope (`chart` kind plus `metrics` references) installed
as a `Card.singleChart` on its target surface. A file is validated against the same capability table
the UI uses (`SourceDeclaration.issues()`): each card's chart kind must support its metric count,
target surface placement and effective metric shape, every referenced metric must be declared in the
same file, and an inconsistent descriptor (`instrument`, `temporality`, `unit` and `shape`) or
invalid `fractionDigits` (`0...6`) rejects the whole file. The diagnostics page names the first
problem. A declared metric appears in the picker before anything reports it; a declared card is
installed once, and `configuration.json` remembers its origin so deleting the card in the app is not
undone by the next launch. A metric reference may name a `resource`, `attributes` and an
`aggregation`; without a resource it binds `.all`, because an external source's resource ids are not
known in advance. A version 1 file still opens: top-level `charts` entries with inline `chart` and
`metrics` decode into the same single-chart cards. The file never runs code and carries no network
behaviour.

### 8.2 Localization

- All UI strings are `DisplayText.localized(LocalizationKey("..."))`. Literal text is reserved for
  data from external sources (a host name, an OTLP metric's own name).
- Resources live in `Sources/Stat3UI/Resources/en.json` and `zh-Hans.json`. The app bundle copies
  them to `Contents/Resources`; tests and `swift run` use the SwiftPM resource bundle. A `.strings`
  migration is only worth doing when plurals or format strings arrive.
- No sentence is assembled from fragments. Format strings use positional arguments
  (`%1$@`, `%2$d`) so word order is translatable.
- Numbers, units, dates and durations use Foundation format styles with the current locale; unit
  symbols are never concatenated by hand.
- Popup cards use explicit content sizes; settings controls use Auto Layout. A view must not assume
  the English width of a label. Simplified Chinese is part of the render and key-coverage tests;
  pseudo-localization is not built yet.
- RTL: UI chrome mirrors (`leading`/`trailing`, not `left`/`right`, including custom canvas rows,
  panel headers and legends); chart axes and time direction do not mirror unless a chart explicitly
  says so.
- Accessibility appearance: High Contrast boosts borders, dial tracks and secondary ink; Reduce
  Transparency switches translucent sheets and the settings sidebar to opaque backing.
- Localization keys are reviewed like code. Tests require every key used by the model/UI to exist in
  every shipped locale, and forbid CJK text in Swift sources.

## 9. Security and red lines

Executable guards run in the `.harness` gate and mirror the red lines:

- **Subprocess:** no `Process`, `NSTask`, `posix_spawn`, `popen`, `system`, `fork`, `exec*`, AppleScript
  or shell command.
- **Outbound:** no `URLSession`, `NWConnection`, `CFHTTP`, `getaddrinfo`, `connect`, socket clients.
- **Loopback exception:** `Sources/Stat3Sources/OTLPReceiver.swift` is the one file allowed to use
  `NWListener`/`NWConnection`. It binds `requiredLocalEndpoint` to `127.0.0.1`; the guard names the
  file and a test forbids `0.0.0.0` and remote-host construction (see §5.3).
- **Public-IP exception:** `Sources/Stat3Sources/PublicIPService.swift` is the one file allowed
  `URLSession`, and only for its two declared endpoints; a test pins that it is the only outbound
  client and the switch defaults off.
- **Permissions:** no Accessibility, Screen Recording, location, notification or event-tap APIs,
  and no privacy usage description or privileged entitlement in the bundle.
- **Privilege:** no `AuthorizationExecuteWithPrivileges`, no `SMJobBless`, no root helper.
- **Alerts:** no alert/rule/notification types.
- **Values:** sample construction rejects non-finite numbers; rendering never substitutes zero for
  missing data.
- **Layering:** each target imports only its row in §2; UI colours and fonts only from
  `DesignSystem`.
- **Crash guards:** `.harness`'s `SourceGuardsCheck` forbids `try!`, `as!`, and `fatalError(`
  outside AppKit `init?(coder:)` boilerplate.
- **Concurrency guards:** `.harness`'s `SourceGuardsCheck` restricts `@unchecked Sendable` in
  `Sources/` to an explicit file allowlist (`uncheckedSendableAllowlist`) and rejects any unlisted
  usage.
- **Reduce Transparency guards:** `.harness`'s `SourceGuardsCheck` restricts raw
  `NSVisualEffectView` references in `Sources/` to `visualEffectViewAllowlist`
  (`Sources/Stat3UI/PopupPanels.swift` only) so every vibrant surface — including the settings
  sidebar — routes through `AccessibleMaterialView`.

A new exception requires an architecture update plus a guard change, never an inline comment that says "trust me".

## 10. Testing

- **Model:** pure value types, Codable round-trips, validation errors, canonical attribute ordering,
  Unicode and localization-key rules.
- **Store:** temporary database per test; schema migration; insert/query; retention boundaries;
  compaction idempotence; WAL behaviour; corrupt-row handling.
- **Sources:** fakes with a controllable clock; a real-hardware probe test per collector, marked so
  it can be skipped with a reason; OTLP receiver tests with a loopback client in the test target
  (the test target is allowed to be a client; the app is not).
- **Charts:** drawing smoke tests across every chart kind, theme-role checks, formatter tests; no
  text rasterization snapshots.
- **UI:** settings render + relocalization, key coverage, configuration round-trips, coordinator
  snapshots and SQLite writes, safe mode.
- **Docs:** relative links resolve; line budgets; no CJK in Swift.

Run the matching test first, then `swift test` (never concurrently; they share `.build/`).

## 11. Build order

| Phase | Deliverable | Verification |
| --- | --- | --- |
| 0 | repository, this document, rules, package skeleton | docs guard, `swift test` |
| 1 | `Stat3Model`: identities, attributes, units, descriptors, samples, display text | model tests |
| 2 | `Stat3Store`: SQLite wrapper, schema, retention, queries | store tests |
| 3 | `Stat3Sources`: local CPU/memory/disk/network/load/uptime collectors; `stat3-probe` | probe + model test |
| 4 | `Stat3Charts`: value, ring, sparkline, line, ringGroup; design system | render + formatter tests |
| 5 | `Stat3UI`: menu bar, popup, edge strip, Dock tile | UI tests + live check |
| 6 | configuration, settings window, localization resources | settings + key coverage |
| 7 | popup layout editor: drag to reorder, add from the preset library, remove; persisted on every change | model edit tests + editor content tests |
| 8 | OTLP/HTTP JSON & protobuf receiver (loopback, configurable port, streaming gzip, gauges and sums) | receiver tests + guard review |
| 9 | packaging, release | full gate + release verification — ad-hoc, signed, and notarized DMG paths implemented (`scripts/build-app.sh`, `scripts/package-dmg.sh`) |

`swift test` and `.harness/.build/debug/stat3-harness check --all` verify the package and
repository invariants. `bash scripts/build-app.sh` builds `build/Stat3.app` and
`bash scripts/package-dmg.sh` produces a DMG. Dragging a chart from the popup editor to the menu
bar or edge strip is implemented (`SurfaceTransfer`); dragging out of the menu bar or Dock remains
open.

## 12. Open decisions

- Minimum macOS version (currently 14.0).
- Distribution credentials: the signed and notarized DMG path is implemented and documented in
  [RELEASE.md](RELEASE.md); a Developer ID certificate and notary profile are chosen per release.
- Import of settings from an earlier installation (opt-in at first launch, or a separate migration tool).
- Multi-host aggregation semantics (per-host series vs. a combined series).
- Plugin API: v1 accepts OTLP only; an in-process plugin ABI is out of scope until the data model
  has survived external use.
- Layout editor: popup editing and dragging a chart from the popup editor to the menu bar or edge
  strip (`SurfaceTransfer`) are built; dragging from the menu bar or Dock (the Dock tile supports
  1–2 metrics via `.value` arity `1...2` in Settings) is not, and the control library combines
  built-in card/tool/row presets with dynamic external OTLP metric cards rather than a full arbitrary
  metric picker.
- Editor entry point: the status item's right-click menu and the popup's own Edit control. Edits
  have an undo stack and a Reset; there is no keyboard shortcut for entering the editor.
- Signed distribution: `scripts/build-app.sh` ad-hoc signs by default and signs with a supplied
  `SIGN_IDENTITY`; `scripts/package-dmg.sh` adds DMG packaging, notarization and stapling. No
  certificate or notary profile is stored in the repository. The app icon is `Resources/Stat3.icon`,
  compiled by `actool` in the build script into `Assets.car` and `Stat3.icns`.

## Verification

Automated checks run via `swift test`, `swift test --package-path .harness`, and
`.harness/.build/debug/stat3-harness check --all`. Manual release verification steps live in
[docs/RELEASE.md](RELEASE.md).
