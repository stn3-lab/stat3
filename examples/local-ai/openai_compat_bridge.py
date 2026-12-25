#!/usr/bin/env python3
"""Zero-dependency loopback proxy that forwards OpenAI-compatible requests and
pushes Local AI metrics to Stat3's loopback OTLP/HTTP receiver.

Works with LM Studio (127.0.0.1:1234), MLX server / mlx_lm.server (127.0.0.1:8080),
llama.cpp server, or any local OpenAI-compatible inference server.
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
import urllib.parse
from typing import Any, Dict, List, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from otlp_client import (  # noqa: E402
    DEFAULT_OTLP_URL,
    build_local_ai_payload,
    post_otlp_payload,
    validate_loopback_url,
)

INFERENCE_PATHS = (
    "/v1/chat/completions",
    "/v1/completions",
    "/api/v0/chat/completions",
    "/api/v0/completions",
)

HOP_BY_HOP_HEADERS = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
}


class MetricsTracker:
    def __init__(self, *, service_name: str, otlp_url: str, verbose: bool = False) -> None:
        self.service_name = service_name
        self.otlp_url = otlp_url
        self.verbose = verbose
        self._lock = threading.Lock()
        self._active = 0

    @property
    def active(self) -> int:
        with self._lock:
            return self._active

    def on_request_start(self) -> None:
        with self._lock:
            self._active += 1
            active = self._active
        self._push_async(active_requests=active)

    def on_request_end(
        self,
        *,
        tokens_per_second: Optional[float],
        duration_seconds: Optional[float],
    ) -> None:
        with self._lock:
            self._active = max(0, self._active - 1)
            active = self._active
        self._push_async(
            tokens_per_second=tokens_per_second,
            active_requests=active,
            request_duration_seconds=duration_seconds,
        )

    def push_heartbeat(self) -> None:
        self._push_async(active_requests=self.active)

    def _push_async(
        self,
        *,
        tokens_per_second: Optional[float] = None,
        active_requests: Optional[int] = None,
        request_duration_seconds: Optional[float] = None,
    ) -> None:
        payload = build_local_ai_payload(
            service_name=self.service_name,
            tokens_per_second=tokens_per_second,
            active_requests=active_requests,
            request_duration_seconds=request_duration_seconds,
        )

        def _send() -> None:
            try:
                post_otlp_payload(payload, otlp_url=self.otlp_url)
            except Exception as exc:
                if self.verbose:
                    print(f"[stat3-bridge] OTLP push skipped: {exc}", file=sys.stderr)

        threading.Thread(target=_send, daemon=True).start()


def _is_finite_number(value: Any) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(value)
    )


def extract_openai_metrics(
    obj: Dict[str, Any],
    *,
    elapsed_seconds: float,
    streamed_chunks: int = 0,
) -> Optional[float]:
    """Return tokens/sec from LM Studio stats, OpenAI usage, or streamed chunk count."""
    stats = obj.get("stats")
    if isinstance(stats, dict):
        tps = stats.get("tokens_per_second")
        if _is_finite_number(tps) and tps >= 0:
            return float(tps)

    usage = obj.get("usage")
    if isinstance(usage, dict):
        completion_tokens = usage.get("completion_tokens")
        if _is_finite_number(completion_tokens) and completion_tokens > 0 and elapsed_seconds > 0:
            return float(completion_tokens) / elapsed_seconds

    if streamed_chunks > 0 and elapsed_seconds > 0:
        return float(streamed_chunks) / elapsed_seconds
    return None


def _is_inference_path(path: str) -> bool:
    clean = path.split("?", 1)[0]
    return clean in INFERENCE_PATHS


def _parse_host_port(spec: str) -> Tuple[str, int]:
    if ":" not in spec:
        raise ValueError(f"Expected host:port (got: {spec})")
    host, raw_port = spec.rsplit(":", 1)
    port = int(raw_port)
    if host not in {"127.0.0.1", "localhost"}:
        raise ValueError(f"Bridge listener must bind loopback only (got: {host})")
    if not (1 <= port <= 65535):
        raise ValueError(f"Invalid port: {port}")
    return host, port


def make_proxy_handler(
    *,
    upstream: urllib.parse.ParseResult,
    tracker: MetricsTracker,
    upstream_timeout: float,
) -> type[http.server.BaseHTTPRequestHandler]:
    upstream_host = upstream.hostname or "127.0.0.1"
    upstream_port = upstream.port or (443 if upstream.scheme == "https" else 80)

    class ProxyHandler(http.server.BaseHTTPRequestHandler):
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

        def do_OPTIONS(self) -> None:
            self._forward("OPTIONS")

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

            forward_headers = {
                k: v
                for k, v in self.headers.items()
                if k.lower() not in HOP_BY_HOP_HEADERS and k.lower() != "host"
            }
            forward_headers["Host"] = f"{upstream_host}:{upstream_port}"

            track = method == "POST" and _is_inference_path(self.path)
            started_at = time.monotonic()
            if track:
                tracker.on_request_start()

            conn: Optional[http.client.HTTPConnection] = None
            tps: Optional[float] = None
            succeeded = False
            headers_sent = False
            try:
                conn_cls = (
                    http.client.HTTPSConnection
                    if upstream.scheme == "https"
                    else http.client.HTTPConnection
                )
                conn = conn_cls(upstream_host, upstream_port, timeout=upstream_timeout)
                conn.request(method, self.path, body=body if body else None, headers=forward_headers)
                resp = conn.getresponse()

                content_type = resp.getheader("Content-Type", "")
                is_sse = "text/event-stream" in content_type.lower()

                if is_sse:
                    self.send_response(resp.status, resp.reason)
                    for k, v in resp.getheaders():
                        if k.lower() in HOP_BY_HOP_HEADERS or k.lower() == "content-length":
                            continue
                        self.send_header(k, v)
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.close_connection = True
                    headers_sent = True

                    streamed_chunks = 0
                    metrics_payload: Dict[str, Any] = {}
                    first_token_at: Optional[float] = None
                    line_buf = b""

                    def _process_sse_line(raw_line: bytes) -> None:
                        nonlocal streamed_chunks, first_token_at
                        text = raw_line.decode("utf-8", errors="ignore").strip()
                        if not text.startswith("data:"):
                            return
                        data_str = text[5:].strip()
                        if not data_str or data_str == "[DONE]":
                            return
                        try:
                            parsed = json.loads(data_str)
                        except json.JSONDecodeError:
                            return
                        if isinstance(parsed, dict):
                            if isinstance(parsed.get("stats"), dict):
                                metrics_payload["stats"] = parsed["stats"]
                            if isinstance(parsed.get("usage"), dict):
                                metrics_payload["usage"] = parsed["usage"]
                            choices = parsed.get("choices")
                            if isinstance(choices, list) and choices:
                                first = choices[0] if isinstance(choices[0], dict) else {}
                                delta = first.get("delta") if isinstance(first.get("delta"), dict) else {}
                                piece = delta.get("content") or delta.get("reasoning_content") or first.get("text")
                                if piece:
                                    if first_token_at is None:
                                        first_token_at = time.monotonic()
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
                                _process_sse_line(raw_line)
                    if track and line_buf:
                        _process_sse_line(line_buf)

                    if track and resp.status < 400:
                        succeeded = True
                        gen_elapsed = max(
                            time.monotonic() - (first_token_at or started_at), 1e-6
                        )
                        tps = extract_openai_metrics(
                            metrics_payload,
                            elapsed_seconds=gen_elapsed,
                            streamed_chunks=streamed_chunks,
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
                        if resp_body:
                            elapsed = max(time.monotonic() - started_at, 1e-6)
                            try:
                                parsed = json.loads(resp_body.decode("utf-8", errors="ignore"))
                            except json.JSONDecodeError:
                                parsed = {}
                            if isinstance(parsed, dict):
                                tps = extract_openai_metrics(parsed, elapsed_seconds=elapsed)
            except Exception as exc:
                if not headers_sent:
                    err_body = json.dumps({"error": f"upstream proxy error: {exc}"}).encode("utf-8")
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
                    duration = max(time.monotonic() - started_at, 0.0) if succeeded else None
                    tracker.on_request_end(tokens_per_second=tps, duration_seconds=duration)

    return ProxyHandler


def run_bridge(
    *,
    default_service_name: str = "openai-local",
    default_listen: str = "127.0.0.1:1235",
    default_upstream: str = "http://127.0.0.1:1234",
    description: str = "Loopback OpenAI-compatible proxy pushing Local AI metrics to Stat3.",
    argv: Optional[List[str]] = None,
) -> int:
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--listen", default=default_listen, help=f"Loopback address to bind (default: {default_listen})")
    parser.add_argument("--upstream", default=default_upstream, help=f"Local model server URL (default: {default_upstream})")
    parser.add_argument("--otlp-url", default=DEFAULT_OTLP_URL, help=f"Stat3 OTLP endpoint (default: {DEFAULT_OTLP_URL})")
    parser.add_argument("--service-name", default=default_service_name, help=f"OTel resource service.name (default: {default_service_name})")
    parser.add_argument("--heartbeat", type=float, default=15.0, help="Idle active-request heartbeat interval in seconds (0 disables)")
    parser.add_argument("--timeout", type=float, default=600.0, help="Upstream request timeout in seconds")
    parser.add_argument("--verbose", action="store_true", help="Log proxied requests and OTLP errors")
    parser.add_argument("--dry-run", action="store_true", help="Print a sample OTLP JSON payload and exit without binding ports")
    args = parser.parse_args(argv)

    try:
        listen_host, listen_port = _parse_host_port(args.listen)
        validate_loopback_url(args.otlp_url)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    if args.dry_run:
        sample = build_local_ai_payload(
            service_name=args.service_name,
            tokens_per_second=54.3,
            active_requests=1,
            request_duration_seconds=2.41,
        )
        post_otlp_payload(sample, otlp_url=args.otlp_url, dry_run=True)
        return 0

    upstream = urllib.parse.urlparse(args.upstream)
    if upstream.scheme not in {"http", "https"} or not upstream.hostname:
        print(f"error: invalid --upstream URL: {args.upstream}", file=sys.stderr)
        return 2

    tracker = MetricsTracker(
        service_name=args.service_name, otlp_url=args.otlp_url, verbose=args.verbose
    )
    handler_cls = make_proxy_handler(
        upstream=upstream, tracker=tracker, upstream_timeout=args.timeout
    )

    server = http.server.ThreadingHTTPServer((listen_host, listen_port), handler_cls)
    stop_event = threading.Event()

    if args.heartbeat > 0:
        def _heartbeat_loop() -> None:
            while not stop_event.wait(args.heartbeat):
                tracker.push_heartbeat()

        threading.Thread(target=_heartbeat_loop, daemon=True).start()

    print(
        f"[{args.service_name}] listening on http://{listen_host}:{listen_port} "
        f"-> upstream {args.upstream} -> Stat3 OTLP {args.otlp_url}",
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
    raise SystemExit(run_bridge())
