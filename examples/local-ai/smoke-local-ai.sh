#!/bin/bash
set -euo pipefail

port=4318
service_name="stat3-local-ai-smoke"
tokens="48.5"
active="2"
duration="1.62"
dry_run=0

usage() {
  cat <<'EOF'
Usage: smoke-local-ai.sh [options]

Send one OTLP/HTTP JSON sample containing all three Stat3 Local AI preset metrics
(ai.tokens.per.second, ai.requests.active, ai.request.duration) to 127.0.0.1.

Options:
  --port <port>         Loopback OTLP port (default: 4318)
  --service <name>      OTel resource service.name (default: stat3-local-ai-smoke)
  --tokens <num>        ai.tokens.per.second gauge value (default: 48.5)
  --active <int>        ai.requests.active gauge value (default: 2)
  --duration <num>      ai.request.duration gauge value in seconds (default: 1.62)
  --dry-run             Print the OTLP JSON payload and curl target without sending
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port) port="$2"; shift 2 ;;
    --service) service_name="$2"; shift 2 ;;
    --tokens) tokens="$2"; shift 2 ;;
    --active) active="$2"; shift 2 ;;
    --duration) duration="$2"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
  echo "error: invalid port: $port" >&2
  exit 2
fi

now_ns="$(date +%s)000000000"
endpoint="http://127.0.0.1:${port}/v1/metrics"

payload="$(cat <<JSON
{
  "resourceMetrics": [
    {
      "resource": {
        "attributes": [
          {
            "key": "service.name",
            "value": { "stringValue": "${service_name}" }
          }
        ]
      },
      "scopeMetrics": [
        {
          "scope": { "name": "stat3.local-ai" },
          "metrics": [
            {
              "name": "ai.tokens.per.second",
              "unit": "1/s",
              "gauge": {
                "dataPoints": [
                  { "timeUnixNano": "${now_ns}", "asDouble": ${tokens} }
                ]
              }
            },
            {
              "name": "ai.requests.active",
              "unit": "1",
              "gauge": {
                "dataPoints": [
                  { "timeUnixNano": "${now_ns}", "asInt": "${active}" }
                ]
              }
            },
            {
              "name": "ai.request.duration",
              "unit": "s",
              "gauge": {
                "dataPoints": [
                  { "timeUnixNano": "${now_ns}", "asDouble": ${duration} }
                ]
              }
            }
          ]
        }
      ]
    }
  ]
}
JSON
)"

if [[ "$dry_run" -eq 1 ]]; then
  echo "Target: POST ${endpoint}"
  printf '%s\n' "$payload"
  exit 0
fi

curl --noproxy '*' --fail-with-body -sS -X POST "$endpoint" \
  -H 'Content-Type: application/json' \
  --data-binary "$payload"
echo
