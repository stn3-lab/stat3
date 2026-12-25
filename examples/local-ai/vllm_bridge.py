#!/usr/bin/env python3
"""Zero-dependency Prometheus-to-OTLP bridge for vLLM -> Stat3.

Scrapes vLLM's local Prometheus endpoint (default http://127.0.0.1:8000/metrics)
and maps real vLLM metrics onto Stat3's Local AI preset:
  - vllm:num_requests_running                -> ai.requests.active
  - delta(vllm:generation_tokens_total) / dt -> ai.tokens.per.second
  - delta(vllm:e2e_request_latency_seconds_sum) /
    delta(vllm:e2e_request_latency_seconds_count) -> ai.request.duration
"""

from __future__ import annotations

import argparse
import http.client
import math
import os
import re
import sys
import time
import urllib.error
import urllib.request
from typing import Dict, List, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from otlp_client import (  # noqa: E402
    DEFAULT_OTLP_URL,
    build_local_ai_payload,
    post_otlp_payload,
    validate_loopback_url,
)

PROM_LINE_RE = re.compile(
    r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{[^}]*\})?\s+([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?|NaN|[+-]?Inf)(?:\s+\d+)?$"
)

SAMPLE_VLLM_T0 = """\
# HELP vllm:num_requests_running Number of requests currently running on GPU.
# TYPE vllm:num_requests_running gauge
vllm:num_requests_running{model_name="Qwen/Qwen2.5-7B-Instruct"} 2.0
# TYPE vllm:generation_tokens_total counter
vllm:generation_tokens_total{model_name="Qwen/Qwen2.5-7B-Instruct"} 1000.0
# TYPE vllm:e2e_request_latency_seconds histogram
vllm:e2e_request_latency_seconds_sum{model_name="Qwen/Qwen2.5-7B-Instruct"} 12.0
vllm:e2e_request_latency_seconds_count{model_name="Qwen/Qwen2.5-7B-Instruct"} 6.0
"""

SAMPLE_VLLM_T1 = """\
vllm:num_requests_running{model_name="Qwen/Qwen2.5-7B-Instruct"} 2.0
vllm:generation_tokens_total{model_name="Qwen/Qwen2.5-7B-Instruct"} 1310.0
vllm:e2e_request_latency_seconds_sum{model_name="Qwen/Qwen2.5-7B-Instruct"} 16.4
vllm:e2e_request_latency_seconds_count{model_name="Qwen/Qwen2.5-7B-Instruct"} 8.0
"""


def parse_prometheus_totals(text: str) -> Dict[str, float]:
    """Sum finite Prometheus samples by metric name across all label sets."""
    totals: Dict[str, float] = {}
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        match = PROM_LINE_RE.match(line)
        if not match:
            continue
        name, raw_val = match.group(1), match.group(2)
        try:
            value = float(raw_val)
        except ValueError:
            continue
        if not math.isfinite(value):
            continue
        totals[name] = totals.get(name, 0.0) + value
    return totals


def _first_present(totals: Dict[str, float], names: Tuple[str, ...]) -> Optional[float]:
    for name in names:
        if name in totals:
            return totals[name]
    return None


def compute_local_ai_metrics(
    current: Dict[str, float],
    previous: Optional[Dict[str, float]],
    dt_seconds: float,
) -> Tuple[Optional[float], Optional[int], Optional[float]]:
    """Compute (tokens_per_second, active_requests, request_duration_seconds)."""
    running = _first_present(
        current, ("vllm:num_requests_running", "vllm_num_requests_running")
    )
    active = max(0, int(round(running))) if running is not None else None

    tokens_per_sec: Optional[float] = None
    gen_keys = ("vllm:generation_tokens_total", "vllm_generation_tokens_total")
    cur_tokens = _first_present(current, gen_keys)
    prev_tokens = _first_present(previous, gen_keys) if previous else None
    if cur_tokens is not None and prev_tokens is not None and dt_seconds > 0:
        delta_tokens = cur_tokens - prev_tokens
        if delta_tokens >= 0:
            tokens_per_sec = delta_tokens / dt_seconds
    if tokens_per_sec is None:
        direct_tps = _first_present(
            current,
            (
                "vllm:avg_generation_throughput_toks_per_s",
                "vllm_avg_generation_throughput_toks_per_s",
            ),
        )
        if direct_tps is not None and direct_tps >= 0:
            tokens_per_sec = direct_tps

    duration: Optional[float] = None
    sum_keys = ("vllm:e2e_request_latency_seconds_sum", "vllm_e2e_request_latency_seconds_sum")
    cnt_keys = ("vllm:e2e_request_latency_seconds_count", "vllm_e2e_request_latency_seconds_count")
    cur_sum = _first_present(current, sum_keys)
    cur_cnt = _first_present(current, cnt_keys)
    if previous is not None and cur_sum is not None and cur_cnt is not None:
        prev_sum = _first_present(previous, sum_keys)
        prev_cnt = _first_present(previous, cnt_keys)
        if prev_sum is not None and prev_cnt is not None:
            d_sum = cur_sum - prev_sum
            d_cnt = cur_cnt - prev_cnt
            if d_sum >= 0 and d_cnt > 0:
                duration = d_sum / d_cnt

    return tokens_per_sec, active, duration


def compute_backoff_delay(base_interval: float, consecutive_failures: int) -> float:
    """Return bounded exponential backoff delay in seconds."""
    base = max(base_interval, 0.1)
    if consecutive_failures <= 0:
        return base
    cap = max(base * 8.0, 60.0)
    return min(base * (2 ** min(consecutive_failures, 4)), cap)


def scrape_metrics(url: str, timeout: float = 2.0) -> Dict[str, float]:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(url, timeout=timeout) as resp:
        body = resp.read().decode("utf-8", errors="replace")
    return parse_prometheus_totals(body)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Scrape vLLM /metrics and push Local AI metrics to Stat3's loopback OTLP receiver."
    )
    parser.add_argument("--vllm-url", default="http://127.0.0.1:8000/metrics", help="vLLM Prometheus /metrics URL")
    parser.add_argument("--otlp-url", default=DEFAULT_OTLP_URL, help=f"Stat3 OTLP endpoint (default: {DEFAULT_OTLP_URL})")
    parser.add_argument("--service-name", default="vllm", help="OTel resource service.name (default: vllm)")
    parser.add_argument("--interval", type=float, default=5.0, help="Scrape interval in seconds (default: 5)")
    parser.add_argument("--once", action="store_true", help="Scrape once and exit")
    parser.add_argument("--verbose", action="store_true", help="Log scrape and OTLP errors")
    parser.add_argument("--dry-run", action="store_true", help="Parse sample vLLM metrics and print OTLP JSON without network calls")
    args = parser.parse_args(argv)

    try:
        validate_loopback_url(args.otlp_url)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    if args.dry_run:
        t0 = parse_prometheus_totals(SAMPLE_VLLM_T0)
        t1 = parse_prometheus_totals(SAMPLE_VLLM_T1)
        tps, active, duration = compute_local_ai_metrics(t1, t0, dt_seconds=5.0)
        payload = build_local_ai_payload(
            service_name=args.service_name,
            tokens_per_second=tps,
            active_requests=active,
            request_duration_seconds=duration,
        )
        post_otlp_payload(payload, otlp_url=args.otlp_url, dry_run=True)
        return 0

    print(
        f"[{args.service_name}] scraping {args.vllm_url} every {args.interval:g}s "
        f"-> Stat3 OTLP {args.otlp_url}",
        flush=True,
    )
    previous: Optional[Dict[str, float]] = None
    previous_at: Optional[float] = None
    consecutive_failures = 0
    try:
        while True:
            now = time.monotonic()
            try:
                current = scrape_metrics(args.vllm_url)
                if not current:
                    raise ValueError("no parseable Prometheus metrics in response")
                dt = (now - previous_at) if previous_at is not None else 0.0
                tps, active, duration = compute_local_ai_metrics(current, previous, dt)
                previous, previous_at = current, now
                payload = build_local_ai_payload(
                    service_name=args.service_name,
                    tokens_per_second=tps,
                    active_requests=active,
                    request_duration_seconds=duration,
                )
                post_otlp_payload(payload, otlp_url=args.otlp_url)
                consecutive_failures = 0
            except (
                urllib.error.URLError,
                http.client.HTTPException,
                OSError,
                ValueError,
            ) as exc:
                consecutive_failures += 1
                if args.verbose:
                    print(f"[{args.service_name}] scrape/push error: {exc}", file=sys.stderr)
            if args.once:
                return 0
            time.sleep(compute_backoff_delay(args.interval, consecutive_failures))
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
