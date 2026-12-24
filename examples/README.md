# Stat3 Examples

This directory contains ready-to-use examples for extending Stat3 with custom metrics over the
loopback-only OTLP/HTTP receiver (`127.0.0.1`).

## Files

- [custom-source-declaration.json](custom-source-declaration.json) — a schema v2
  `SourceDeclaration` describing three custom metrics (`worker.queue.depth`, `worker.jobs.rate`,
  `worker.utilization`) and cards for the popup and menu bar.
- [otlp-http-metrics.json](otlp-http-metrics.json) — a sample OTLP/HTTP JSON
  `ExportMetricsServiceRequest` emitting gauges and a monotonic delta sum matching the declaration.

## Quick try

1. Copy the declaration into Stat3's declarations directory:

```sh
mkdir -p "$HOME/Library/Application Support/Stat3/declarations"
cp examples/custom-source-declaration.json "$HOME/Library/Application Support/Stat3/declarations/"
```

2. Open **Settings -> Sources & Diagnostics** in Stat3 and enable the **OTLP/HTTP receiver**
   (listens on `127.0.0.1:4318` by default).

3. Send a sample payload with a fresh timestamp (the receiver rejects points outside the valid
   timestamp window):

```sh
NOW_NS="$(date +%s)000000000"
START_NS="$(( $(date +%s) - 5 ))000000000"
sed -e "s/1767225600000000000/${NOW_NS}/g" -e "s/1767225595000000000/${START_NS}/g" \
  examples/otlp-http-metrics.json \
  | curl --fail-with-body -sS -X POST http://127.0.0.1:4318/v1/metrics \
      -H 'Content-Type: application/json' \
      --data-binary @-
```

Stat3 never spawns external collectors or opens outbound connections for OTLP; all telemetry stays
on loopback (`127.0.0.1`).
