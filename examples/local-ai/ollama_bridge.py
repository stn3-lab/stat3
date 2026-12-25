#!/usr/bin/env python3
"""Zero-dependency loopback bridge for Ollama -> Stat3 OTLP/HTTP.

Supports two modes:
  - proxy (default): listens on 127.0.0.1:11435, forwards to Ollama (127.0.0.1:11434),
    and reports exact ai.tokens.per.second (from eval_count / eval_duration),
    ai.requests.active, and ai.request.duration.
  - poll: queries Ollama's /api/ps every --interval seconds without reconfiguring clients,
    reporting ai.requests.active from currently loaded models (omitting throughput/duration
    rather than fabricating values).
"""

from __future__ import annotations

import argparse
import http.client
import http.server
import json
import math
import os
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Dict, List, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from openai_compat_bridge import (  # noqa: E402
    HOP_BY_HOP_HEADERS,
    MetricsTracker,
    _parse_host_port,
    extract_openai_metrics,
)
from otlp_client import (  # noqa: E402
    DEFAULT_OTLP_URL,
    build_local_ai_payload,
    post_otlp_payload,
    validate_loopback_url,
)

OLLAMA_INFERENCE_PATHS = (
    "/api/generate",
    "/api/chat",
    "/v1/chat/completions",
    "/v1/completions",
)


def _is_finite_number(value: Any) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(value)
    )


def compute_backoff_delay(base_interval: float, consecutive_failures: int) -> float:
    """Return bounded exponential backoff delay in seconds."""
    base = max(base_interval, 0.1)
    if consecutive_failures <= 0:
        return base
    cap = max(base * 8.0, 60.0)
    return min(base * (2 ** min(consecutive_failures, 4)), cap)


def extract_ollama_metrics(
    obj: Dict[str, Any], *, elapsed_seconds: float, streamed_chunks: int = 0
) -> Tuple[Optional[float], Optional[float]]:
    """Extract (tokens_per_second, duration_seconds) from Ollama or OpenAI JSON."""
    eval_count = obj.get("eval_count")
    eval_duration_ns = obj.get("eval_duration")
    total_duration_ns = obj.get("total_duration")

    tps: Optional[float] = None
    if (
        _is_finite_number(eval_count)
        and _is_finite_number(eval_duration_ns)
        and eval_count > 0
        and eval_duration_ns > 0
    ):
        tps = float(eval_count) / (float(eval_duration_ns) / 1e9)
    else:
        tps = extract_openai_metrics(
            obj, elapsed_seconds=elapsed_seconds, streamed_chunks=streamed_chunks
        )

    duration: Optional[float] = None
    if _is_finite_number(total_duration_ns) and total_duration_ns > 0:
        duration = float(total_duration_ns) / 1e9
    elif _is_finite_number(elapsed_seconds) and elapsed_seconds > 0:
        duration = float(elapsed_seconds)

    return tps, duration


def poll_ollama_ps(upstream: str, timeout: float = 2.0) -> int:
    url = upstream.rstrip("/") + "/api/ps"
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(url, timeout=timeout) as resp:
        data = json.loads(resp.read().decode("utf-8", errors="replace"))
    if not isinstance(data, dict) or "models" not in data:
        raise ValueError("malformed /api/ps payload: expected JSON object with 'models'")
    models = data["models"]
    if models is None:
        return 0
    if not isinstance(models, list):
        raise ValueError("malformed /api/ps payload: 'models' must be a list or null")
    return len(models)


def make_ollama_proxy_handler(
    *,
    upstream: urllib.parse.ParseResult,
    tracker: MetricsTracker,
    upstream_timeout: float,
) -> type[http.server.BaseHTTPRequestHandler]:
    upstream_host = upstream.hostname or "127.0.0.1"
    upstream_port = upstream.port or 11434

    class OllamaProxyHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            if tracker.verbose:
                super().log_message(format, *args)

        def do_GET(self) -> None:
            self._forward("GET")

        def do_POST(self) -> None:
            self._forward("POST")

        def do_DELETE(self) -> None:
            self._forward("DELETE")

        def do_HEAD(self) -> None:
            self._forward("HEAD")

        def _forward(self, method: str) -> None:
            raw_length = self.headers.get("Content-Length", "0") or "0"
            try:
                content_length = int(raw_length)
                if content_length < 0:
                    raise ValueError("negative Content-Length")
            except ValueError:
                err_body = json.dumps({"error": "invalid Content-Length header"}).encode("utf-8")
                self.send_response(400, "Bad Request")
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(err_body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                self.wfile.write(err_body)
                return
            body = self.rfile.read(content_length) if content_length > 0 else b""
            clean_path = self.path.split("?", 1)[0]
            track = method == "POST" and clean_path in OLLAMA_INFERENCE_PATHS

            forward_headers = {
                k: v
                for k, v in self.headers.items()
                if k.lower() not in HOP_BY_HOP_HEADERS and k.lower() != "host"
            }
            forward_headers["Host"] = f"{upstream_host}:{upstream_port}"

            started_at = time.monotonic()
            if track:
                tracker.on_request_start()

            conn: Optional[http.client.HTTPConnection] = None
            tps: Optional[float] = None
            duration: Optional[float] = None
            succeeded = False
            headers_sent = False
            try:
                conn = http.client.HTTPConnection(
                    upstream_host, upstream_port, timeout=upstream_timeout
                )
                conn.request(method, self.path, body=body if body else None, headers=forward_headers)
                resp = conn.getresponse()
                content_type = (resp.getheader("Content-Type") or "").lower()
                is_streaming = (
                    "application/x-ndjson" in content_type
                    or "text/event-stream" in content_type
                    or (resp.getheader("Transfer-Encoding") or "").lower() == "chunked"
                )

                if is_streaming:
                    self.send_response(resp.status, resp.reason)
                    for k, v in resp.getheaders():
                        if k.lower() in HOP_BY_HOP_HEADERS or k.lower() == "content-length":
                            continue
                        self.send_header(k, v)
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.close_connection = True
                    headers_sent = True

                    line_buf = b""
                    last_obj: Dict[str, Any] = {}
                    streamed_chunks = 0

                    def _process_stream_line(raw_line: bytes) -> None:
                        nonlocal last_obj, streamed_chunks
                        text = raw_line.decode("utf-8", errors="ignore").strip()
                        if not text:
                            return
                        if text.startswith("data:"):
                            text = text[5:].strip()
                        if not text or text == "[DONE]":
                            return
                        try:
                            parsed = json.loads(text)
                        except json.JSONDecodeError:
                            return
                        if isinstance(parsed, dict):
                            last_obj = parsed
                            choices = parsed.get("choices")
                            openai_piece = False
                            if isinstance(choices, list) and choices and isinstance(choices[0], dict):
                                delta = choices[0].get("delta")
                                if isinstance(delta, dict) and (delta.get("content") or delta.get("reasoning_content")):
                                    openai_piece = True
                                elif choices[0].get("text"):
                                    openai_piece = True
                            if (
                                parsed.get("response")
                                or (
                                    isinstance(parsed.get("message"), dict)
                                    and parsed["message"].get("content")
                                )
                                or openai_piece
                            ):
                                streamed_chunks += 1

                    while True:
                        chunk = resp.read(4096)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        self.wfile.flush()
                        if track:
                            line_buf += chunk
                            while b"\n" in line_buf:
                                raw_line, line_buf = line_buf.split(b"\n", 1)
                                _process_stream_line(raw_line)
                    if track and line_buf:
                        _process_stream_line(line_buf)

                    if track and resp.status < 400:
                        succeeded = True
                        elapsed = max(time.monotonic() - started_at, 1e-6)
                        tps, duration = extract_ollama_metrics(
                            last_obj, elapsed_seconds=elapsed, streamed_chunks=streamed_chunks
                        )
                else:
                    resp_body = resp.read()
                    self.send_response(resp.status, resp.reason)
                    for k, v in resp.getheaders():
                        if k.lower() in HOP_BY_HOP_HEADERS or k.lower() == "content-length":
                            continue
                        self.send_header(k, v)
                    self.send_header("Content-Length", str(len(resp_body)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.close_connection = True
                    headers_sent = True
                    if resp_body:
                        self.wfile.write(resp_body)
                        self.wfile.flush()
                    if track and resp.status < 400:
                        succeeded = True
                        elapsed = max(time.monotonic() - started_at, 1e-6)
                        if resp_body:
                            try:
                                parsed = json.loads(resp_body.decode("utf-8", errors="ignore"))
                            except json.JSONDecodeError:
                                parsed = {}
                            if isinstance(parsed, dict):
                                tps, duration = extract_ollama_metrics(parsed, elapsed_seconds=elapsed)
                        if duration is None:
                            duration = elapsed
            except Exception as exc:
                if not headers_sent:
                    err_body = json.dumps({"error": f"ollama proxy error: {exc}"}).encode("utf-8")
                    self.send_response(502, "Bad Gateway")
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(err_body)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.close_connection = True
                    self.wfile.write(err_body)
            finally:
                if conn is not None:
                    conn.close()
                if track:
                    elapsed = max(time.monotonic() - started_at, 0.0)
                    final_duration = (duration if duration is not None else elapsed) if succeeded else None
                    tracker.on_request_end(
                        tokens_per_second=tps,
                        duration_seconds=final_duration,
                    )

    return OllamaProxyHandler


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Push Ollama inference metrics to Stat3's loopback OTLP/HTTP endpoint."
    )
    parser.add_argument("--mode", choices=("proxy", "poll"), default="proxy", help="proxy (all 3 metrics) or poll (/api/ps active models)")
    parser.add_argument("--listen", default="127.0.0.1:11435", help="Loopback proxy address in proxy mode (default: 127.0.0.1:11435)")
    parser.add_argument("--upstream", default="http://127.0.0.1:11434", help="Ollama server URL (default: http://127.0.0.1:11434)")
    parser.add_argument("--otlp-url", default=DEFAULT_OTLP_URL, help=f"Stat3 OTLP endpoint (default: {DEFAULT_OTLP_URL})")
    parser.add_argument("--service-name", default="ollama", help="OTel resource service.name (default: ollama)")
    parser.add_argument("--interval", type=float, default=5.0, help="Polling interval in seconds (poll mode)")
    parser.add_argument("--heartbeat", type=float, default=15.0, help="Idle heartbeat interval in seconds (proxy mode)")
    parser.add_argument("--once", action="store_true", help="Poll once and exit (poll mode)")
    parser.add_argument("--verbose", action="store_true", help="Log requests and OTLP errors")
    parser.add_argument("--dry-run", action="store_true", help="Print sample OTLP JSON payload and exit without network calls")
    args = parser.parse_args(argv)

    try:
        validate_loopback_url(args.otlp_url)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    if args.dry_run:
        if args.mode == "poll":
            payload = build_local_ai_payload(service_name=args.service_name, active_requests=1)
        else:
            sample_ollama = {
                "eval_count": 256,
                "eval_duration": 4_800_000_000,
                "total_duration": 5_120_000_000,
            }
            tps, dur = extract_ollama_metrics(sample_ollama, elapsed_seconds=5.12)
            payload = build_local_ai_payload(
                service_name=args.service_name,
                tokens_per_second=tps,
                active_requests=1,
                request_duration_seconds=dur,
            )
        post_otlp_payload(payload, otlp_url=args.otlp_url, dry_run=True)
        return 0

    if args.mode == "poll":
        print(
            f"[{args.service_name}] polling {args.upstream}/api/ps every {args.interval:g}s "
            f"-> Stat3 OTLP {args.otlp_url}",
            flush=True,
        )
        consecutive_failures = 0
        try:
            while True:
                try:
                    active = poll_ollama_ps(args.upstream)
                    payload = build_local_ai_payload(
                        service_name=args.service_name, active_requests=active
                    )
                    post_otlp_payload(payload, otlp_url=args.otlp_url)
                    consecutive_failures = 0
                except (
                    urllib.error.URLError,
                    http.client.HTTPException,
                    OSError,
                    json.JSONDecodeError,
                    ValueError,
                ) as exc:
                    consecutive_failures += 1
                    if args.verbose:
                        print(f"[{args.service_name}] poll/push error: {exc}", file=sys.stderr)
                if args.once:
                    return 0
                time.sleep(compute_backoff_delay(args.interval, consecutive_failures))
        except KeyboardInterrupt:
            return 0

    try:
        listen_host, listen_port = _parse_host_port(args.listen)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    upstream = urllib.parse.urlparse(args.upstream)
    if upstream.scheme != "http" or not upstream.hostname:
        print(f"error: invalid Ollama --upstream URL: {args.upstream}", file=sys.stderr)
        return 2

    tracker = MetricsTracker(
        service_name=args.service_name, otlp_url=args.otlp_url, verbose=args.verbose
    )
    handler_cls = make_ollama_proxy_handler(
        upstream=upstream, tracker=tracker, upstream_timeout=600.0
    )
    server = http.server.ThreadingHTTPServer((listen_host, listen_port), handler_cls)
    stop_event = threading.Event()
    if args.heartbeat > 0:
        def _hb() -> None:
            while not stop_event.wait(args.heartbeat):
                tracker.push_heartbeat()

        threading.Thread(target=_hb, daemon=True).start()

    print(
        f"[{args.service_name}] listening on http://{listen_host}:{listen_port} "
        f"-> Ollama {args.upstream} -> Stat3 OTLP {args.otlp_url}",
        flush=True,
    )
    tracker.push_heartbeat()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        stop_event.set()
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
