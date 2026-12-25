#!/usr/bin/env python3
"""Zero-dependency OTLP/HTTP JSON client for Stat3's loopback receiver.

Matches Stat3's built-in Local AI preset schema
(Sources/Stat3Model/Resources/local-ai-agent.json):
  - ai.tokens.per.second (gauge, unit "1/s")
  - ai.requests.active   (gauge, unit "1")
  - ai.request.duration  (gauge, unit "s")
"""

from __future__ import annotations

import argparse
import gzip
import json
import math
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Dict, List, Optional

DEFAULT_OTLP_URL = "http://127.0.0.1:4318/v1/metrics"
LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}


def validate_loopback_url(url: str) -> str:
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "http":
        raise ValueError(f"Stat3 OTLP endpoint must use http:// (got: {url})")
    host = (parsed.hostname or "").lower()
    if host not in LOOPBACK_HOSTS:
        raise ValueError(
            f"Refusing non-loopback OTLP host '{host}'; Stat3 listens strictly on 127.0.0.1"
        )
    if parsed.path != "/v1/metrics":
        raise ValueError(
            f"Stat3 OTLP endpoint path must be /v1/metrics (got: {parsed.path or '/'})"
        )
    return url


def _is_valid_number(value: Optional[float]) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(value)
    )


def build_local_ai_payload(
    *,
    service_name: str,
    tokens_per_second: Optional[float] = None,
    active_requests: Optional[int] = None,
    request_duration_seconds: Optional[float] = None,
    scope_name: str = "stat3.local-ai",
    time_unix_nano: Optional[int] = None,
) -> Dict[str, Any]:
    """Build an OTLP ExportMetricsServiceRequest JSON dict for Stat3's Local AI preset."""
    ts_str = str(time.time_ns() if time_unix_nano is None else int(time_unix_nano))
    metrics: List[Dict[str, Any]] = []

    if _is_valid_number(tokens_per_second) and tokens_per_second >= 0:  # type: ignore[operator]
        metrics.append(
            {
                "name": "ai.tokens.per.second",
                "unit": "1/s",
                "gauge": {
                    "dataPoints": [
                        {
                            "timeUnixNano": ts_str,
                            "asDouble": round(float(tokens_per_second), 4),
                        }
                    ]
                },
            }
        )

    if (
        isinstance(active_requests, int)
        and not isinstance(active_requests, bool)
        and active_requests >= 0
    ):
        metrics.append(
            {
                "name": "ai.requests.active",
                "unit": "1",
                "gauge": {
                    "dataPoints": [
                        {
                            "timeUnixNano": ts_str,
                            "asInt": str(int(active_requests)),
                        }
                    ]
                },
            }
        )

    if _is_valid_number(request_duration_seconds) and request_duration_seconds >= 0:  # type: ignore[operator]
        metrics.append(
            {
                "name": "ai.request.duration",
                "unit": "s",
                "gauge": {
                    "dataPoints": [
                        {
                            "timeUnixNano": ts_str,
                            "asDouble": round(float(request_duration_seconds), 4),
                        }
                    ]
                },
            }
        )

    return {
        "resourceMetrics": [
            {
                "resource": {
                    "attributes": [
                        {
                            "key": "service.name",
                            "value": {"stringValue": service_name},
                        }
                    ]
                },
                "scopeMetrics": [
                    {
                        "scope": {"name": scope_name},
                        "metrics": metrics,
                    }
                ],
            }
        ]
    }


def post_otlp_payload(
    payload: Dict[str, Any],
    *,
    otlp_url: str = DEFAULT_OTLP_URL,
    timeout: float = 2.0,
    use_gzip: bool = False,
    dry_run: bool = False,
) -> Optional[str]:
    """Serialize and POST an OTLP JSON payload to Stat3's loopback receiver."""
    validate_loopback_url(otlp_url)
    resource_metrics = payload.get("resourceMetrics") or []
    scope_metrics = (
        resource_metrics[0].get("scopeMetrics") or []
        if resource_metrics and isinstance(resource_metrics[0], dict)
        else []
    )
    metrics = (
        scope_metrics[0].get("metrics") or []
        if scope_metrics and isinstance(scope_metrics[0], dict)
        else []
    )
    if not metrics:
        return None

    raw = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    if dry_run:
        print(json.dumps(payload, indent=2))
        return "dry-run"

    body = gzip.compress(raw) if use_gzip else raw
    headers = {"Content-Type": "application/json"}
    if use_gzip:
        headers["Content-Encoding"] = "gzip"

    req = urllib.request.Request(otlp_url, data=body, headers=headers, method="POST")
    # Never route loopback traffic through system HTTP proxies.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(req, timeout=timeout) as resp:
        return resp.read().decode("utf-8", errors="replace")


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Send one Local AI OTLP/HTTP JSON sample to Stat3 (127.0.0.1:4318)."
    )
    parser.add_argument("--otlp-url", default=DEFAULT_OTLP_URL, help="Stat3 OTLP/HTTP metrics endpoint")
    parser.add_argument("--service-name", default="local-ai-cli", help="OTel resource service.name")
    parser.add_argument("--tokens", type=float, default=None, help="ai.tokens.per.second value")
    parser.add_argument("--active", type=int, default=None, help="ai.requests.active value")
    parser.add_argument("--duration", type=float, default=None, help="ai.request.duration in seconds")
    parser.add_argument("--gzip", action="store_true", help="Compress payload with gzip")
    parser.add_argument("--dry-run", action="store_true", help="Print OTLP JSON payload without sending")
    args = parser.parse_args(argv)

    tokens = args.tokens
    active = args.active
    duration = args.duration
    if tokens is None and active is None and duration is None:
        tokens, active, duration = 42.5, 1, 1.85

    payload = build_local_ai_payload(
        service_name=args.service_name,
        tokens_per_second=tokens,
        active_requests=active,
        request_duration_seconds=duration,
    )
    try:
        response = post_otlp_payload(
            payload, otlp_url=args.otlp_url, use_gzip=args.gzip, dry_run=args.dry_run
        )
    except (ValueError, urllib.error.URLError, OSError) as exc:
        print(f"error: failed to push OTLP metrics to {args.otlp_url}: {exc}", file=sys.stderr)
        return 1

    if not args.dry_run and response is not None:
        print(response or "{}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
