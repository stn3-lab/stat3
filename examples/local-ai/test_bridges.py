#!/usr/bin/env python3
"""End-to-end stdlib test suite for Stat3's Local AI OTLP bridges.

Verifies otlp_client.py, openai_compat_bridge.py, ollama_bridge.py,
lmstudio_bridge.py, mlx_bridge.py, vllm_bridge.py, and smoke-local-ai.sh
against ephemeral loopback (127.0.0.1:0) mock servers and Stat3's real
OTLPJSON.swift scalar metric contract.
"""

from __future__ import annotations

import contextlib
import gzip
import http.client
import http.server
import io
import json
import math
import os
import socket
import subprocess
import sys
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Callable, Dict, List, Optional, Tuple
from unittest import mock

BRIDGES_DIR = os.path.dirname(os.path.abspath(__file__))
if BRIDGES_DIR not in sys.path:
    sys.path.insert(0, BRIDGES_DIR)

import lmstudio_bridge  # noqa: E402
import mlx_bridge  # noqa: E402
import ollama_bridge  # noqa: E402
import openai_compat_bridge  # noqa: E402
import otlp_client  # noqa: E402
import vllm_bridge  # noqa: E402

# Mirrors OTLPMetricsDecoder in Sources/Stat3Sources/OTLPJSON.swift and
# Sources/Stat3Model/Resources/local-ai-agent.json.
MIN_TIMESTAMP_NANOS = 946_684_800_000_000_000  # 2000-01-01T00:00:00Z
MAX_FUTURE_SKEW_NANOS = 86_400 * 1_000_000_000  # +24h
EXPECTED_METRIC_SPECS: Dict[str, Tuple[str, str]] = {
    "ai.tokens.per.second": ("1/s", "asDouble"),
    "ai.requests.active": ("1", "asInt"),
    "ai.request.duration": ("s", "asDouble"),
}
FORBIDDEN_INSTRUMENTS = {"sum", "histogram", "exponentialHistogram", "summary"}


def validate_stat3_otlp_payload(
    payload: Dict[str, Any],
    *,
    expected_service_name: Optional[str] = None,
) -> Dict[str, float]:
    """Validate an OTLP JSON payload against Stat3's OTLPJSON.swift scalar contract.

    Returns a mapping of metric name -> numeric value extracted from the payload.
    Raises AssertionError on any schema, timestamp, unit, or cardinality violation.
    """
    if not isinstance(payload, dict):
        raise AssertionError(f"OTLP payload must be a JSON object, got {type(payload).__name__}")

    resource_metrics = payload.get("resourceMetrics")
    if not isinstance(resource_metrics, list) or not resource_metrics:
        raise AssertionError("resourceMetrics must be a non-empty list")

    now_ns = time.time_ns()
    extracted: Dict[str, float] = {}

    for rm in resource_metrics:
        if not isinstance(rm, dict):
            raise AssertionError("resourceMetrics entry must be a dict")
        resource = rm.get("resource")
        if not isinstance(resource, dict):
            raise AssertionError("resourceMetrics[].resource must be a dict")
        res_attrs = resource.get("attributes")
        if not isinstance(res_attrs, list) or not res_attrs:
            raise AssertionError("resource.attributes must be a non-empty list")

        service_names: List[str] = []
        for attr in res_attrs:
            if not isinstance(attr, dict):
                raise AssertionError("resource attribute must be a dict")
            if attr.get("key") == "service.name":
                val = attr.get("value")
                if not isinstance(val, dict) or not isinstance(val.get("stringValue"), str):
                    raise AssertionError("service.name must use value.stringValue")
                if not val["stringValue"]:
                    raise AssertionError("service.name must be non-empty")
                service_names.append(val["stringValue"])
        if len(service_names) != 1:
            raise AssertionError(f"expected exactly one service.name attribute, got {service_names}")
        if expected_service_name is not None and service_names[0] != expected_service_name:
            raise AssertionError(
                f"service.name mismatch: expected {expected_service_name!r}, got {service_names[0]!r}"
            )

        scope_metrics = rm.get("scopeMetrics")
        if not isinstance(scope_metrics, list) or not scope_metrics:
            raise AssertionError("scopeMetrics must be a non-empty list")

        for sm in scope_metrics:
            if not isinstance(sm, dict):
                raise AssertionError("scopeMetrics entry must be a dict")
            metrics = sm.get("metrics")
            if not isinstance(metrics, list) or not metrics:
                raise AssertionError("scopeMetrics[].metrics must be a non-empty list")

            for metric in metrics:
                if not isinstance(metric, dict):
                    raise AssertionError("metric entry must be a dict")
                name = metric.get("name")
                if name not in EXPECTED_METRIC_SPECS:
                    raise AssertionError(f"unexpected metric name: {name!r}")
                expected_unit, expected_field = EXPECTED_METRIC_SPECS[name]
                if metric.get("unit") != expected_unit:
                    raise AssertionError(
                        f"unit mismatch for {name}: expected {expected_unit!r}, got {metric.get('unit')!r}"
                    )
                for forbidden in FORBIDDEN_INSTRUMENTS:
                    if forbidden in metric:
                        raise AssertionError(f"forbidden instrument {forbidden!r} on {name}")
                gauge = metric.get("gauge")
                if not isinstance(gauge, dict):
                    raise AssertionError(f"metric {name} must contain a gauge object")
                points = gauge.get("dataPoints")
                if not isinstance(points, list) or not points:
                    raise AssertionError(f"metric {name} gauge.dataPoints must be non-empty")

                for pt in points:
                    if not isinstance(pt, dict):
                        raise AssertionError("dataPoint must be a dict")
                    if "attributes" in pt:
                        raise AssertionError(
                            f"metric {name} dataPoint must omit attributes to avoid .multiSeries promotion"
                        )
                    raw_ts = pt.get("timeUnixNano")
                    if isinstance(raw_ts, bool) or not isinstance(raw_ts, (str, int)):
                        raise AssertionError(f"invalid timeUnixNano type: {raw_ts!r}")
                    try:
                        ts_int = int(raw_ts)
                    except ValueError as exc:
                        raise AssertionError(f"non-numeric timeUnixNano: {raw_ts!r}") from exc
                    if ts_int < MIN_TIMESTAMP_NANOS or ts_int > now_ns + MAX_FUTURE_SKEW_NANOS:
                        raise AssertionError(f"timeUnixNano out of OTLPJSON.swift bounds: {ts_int}")

                    if expected_field == "asInt":
                        if "asInt" not in pt and "asDouble" not in pt:
                            raise AssertionError(f"metric {name} missing numeric value")
                        if "asInt" in pt:
                            raw_val = pt["asInt"]
                            if isinstance(raw_val, bool) or not isinstance(raw_val, (str, int)):
                                raise AssertionError(f"invalid asInt value: {raw_val!r}")
                            num = float(int(raw_val))
                        else:
                            raw_val = pt["asDouble"]
                            if isinstance(raw_val, bool) or not isinstance(raw_val, (int, float)):
                                raise AssertionError(f"invalid asDouble value: {raw_val!r}")
                            num = float(raw_val)
                    else:
                        if "asDouble" not in pt:
                            raise AssertionError(f"metric {name} must provide asDouble")
                        raw_val = pt["asDouble"]
                        if isinstance(raw_val, bool) or not isinstance(raw_val, (int, float)):
                            raise AssertionError(f"invalid asDouble value: {raw_val!r}")
                        num = float(raw_val)

                    if not math.isfinite(num) or num < 0:
                        raise AssertionError(f"metric {name} value must be finite and >= 0, got {num}")
                    extracted[name] = num

    if not extracted:
        raise AssertionError("OTLP payload contained no valid metrics")
    return extracted


class ManagedHTTPServer:
    """Thread-backed loopback HTTP server bound strictly to 127.0.0.1:0."""

    def __init__(self, handler_cls: type[http.server.BaseHTTPRequestHandler]) -> None:
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
        self.server.daemon_threads = True
        self.host, self.port = self.server.server_address
        self._thread = threading.Thread(
            target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True
        )
        self._thread.start()

    @property
    def base_url(self) -> str:
        return f"http://{self.host}:{self.port}"

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self._thread.join(timeout=2.0)


class MockOTLPReceiver:
    """Loopback mock of Stat3's POST /v1/metrics OTLP/HTTP receiver."""

    def __init__(self) -> None:
        self._cond = threading.Condition()
        self.requests: List[Dict[str, Any]] = []
        self.payloads: List[Dict[str, Any]] = []
        self.extracted_metrics: List[Dict[str, float]] = []
        self.validation_errors: List[str] = []
        receiver = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:
                return

            def do_POST(self) -> None:
                if self.path != "/v1/metrics":
                    self._reply(404, b"not found")
                    return
                if self.headers.get("Origin") or self.headers.get("Sec-Fetch-Site"):
                    self._reply(403, b"forbidden browser header")
                    return
                host_header = (self.headers.get("Host") or "").split(":", 1)[0].lower()
                if host_header not in {"127.0.0.1", "localhost", "[::1]"}:
                    self._reply(403, b"non-loopback host")
                    return

                length = int(self.headers.get("Content-Length", "0") or "0")
                raw = self.rfile.read(length) if length > 0 else b""
                encoding = (self.headers.get("Content-Encoding") or "").lower()
                try:
                    body = gzip.decompress(raw) if encoding == "gzip" else raw
                    payload = json.loads(body.decode("utf-8"))
                except Exception as exc:
                    self._reply(400, f"bad payload: {exc}".encode("utf-8"))
                    return

                with receiver._cond:
                    receiver.requests.append(
                        {
                            "path": self.path,
                            "content_type": self.headers.get("Content-Type", ""),
                            "content_encoding": encoding,
                            "host": self.headers.get("Host", ""),
                        }
                    )
                    receiver.payloads.append(payload)
                    try:
                        metrics = validate_stat3_otlp_payload(payload)
                        receiver.extracted_metrics.append(metrics)
                    except AssertionError as exc:
                        receiver.validation_errors.append(str(exc))
                    receiver._cond.notify_all()

                self._reply(200, b"{}", content_type="application/json")

            def _reply(self, status: int, body: bytes, content_type: str = "text/plain") -> None:
                self.send_response(status)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                if body:
                    self.wfile.write(body)

        self._http = ManagedHTTPServer(Handler)

    @property
    def url(self) -> str:
        return f"{self._http.base_url}/v1/metrics"

    def wait_for_count(self, expected: int, timeout: float = 3.0) -> List[Dict[str, Any]]:
        deadline = time.monotonic() + timeout
        with self._cond:
            while len(self.payloads) < expected:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                self._cond.wait(timeout=remaining)
            return list(self.payloads)

    def clear(self) -> None:
        with self._cond:
            self.requests.clear()
            self.payloads.clear()
            self.extracted_metrics.clear()
            self.validation_errors.clear()

    def close(self) -> None:
        self._http.close()


def reserve_unused_loopback_port() -> int:
    """Allocate and immediately close an ephemeral loopback socket to get a closed port."""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def http_request(
    host: str,
    port: int,
    method: str,
    path: str,
    *,
    body: Optional[bytes] = None,
    headers: Optional[Dict[str, str]] = None,
    timeout: float = 3.0,
) -> Tuple[int, Dict[str, str], bytes]:
    conn = http.client.HTTPConnection(host, port, timeout=timeout)
    try:
        conn.request(method, path, body=body, headers=headers or {})
        resp = conn.getresponse()
        resp_body = resp.read()
        resp_headers = {k.lower(): v for k, v in resp.getheaders()}
        return resp.status, resp_headers, resp_body
    finally:
        conn.close()


def make_mock_upstream(
    responder: Callable[[str, str, bytes], Tuple[int, str, List[bytes]]],
) -> ManagedHTTPServer:
    """Create a loopback HTTP server backed by a simple responder callback.

    responder(method, path, body) -> (status, content_type, list_of_chunks).
    Multiple chunks or SSE/NDJSON content types are flushed sequentially.
    """

    class UpstreamHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            return

        def do_GET(self) -> None:
            self._handle("GET")

        def do_POST(self) -> None:
            self._handle("POST")

        def _handle(self, method: str) -> None:
            length = int(self.headers.get("Content-Length", "0") or "0")
            body = self.rfile.read(length) if length > 0 else b""
            status, content_type, chunks = responder(method, self.path, body)
            is_stream = (
                "text/event-stream" in content_type.lower()
                or "application/x-ndjson" in content_type.lower()
            )
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            if not is_stream:
                joined = b"".join(chunks)
                self.send_header("Content-Length", str(len(joined)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                if joined:
                    self.wfile.write(joined)
                return

            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            for chunk in chunks:
                self.wfile.write(chunk)
                self.wfile.flush()

    return ManagedHTTPServer(UpstreamHandler)


class OTLPClientTests(unittest.TestCase):
    def setUp(self) -> None:
        self.otlp = MockOTLPReceiver()

    def tearDown(self) -> None:
        self.otlp.close()

    def test_validate_loopback_url_enforces_http_loopback_and_path(self) -> None:
        self.assertEqual(
            otlp_client.validate_loopback_url("http://127.0.0.1:4318/v1/metrics"),
            "http://127.0.0.1:4318/v1/metrics",
        )
        self.assertEqual(
            otlp_client.validate_loopback_url("http://localhost:4318/v1/metrics"),
            "http://localhost:4318/v1/metrics",
        )
        self.assertEqual(
            otlp_client.validate_loopback_url("http://[::1]:4318/v1/metrics"),
            "http://[::1]:4318/v1/metrics",
        )

        bad_urls = [
            "https://127.0.0.1:4318/v1/metrics",
            "http://0.0.0.0:4318/v1/metrics",
            "http://example.com:4318/v1/metrics",
            "http://127.0.0.1:4318/v2/metrics",
            "http://127.0.0.1:4318/",
        ]
        for url in bad_urls:
            with self.subTest(url=url):
                with self.assertRaises(ValueError):
                    otlp_client.validate_loopback_url(url)

    def test_build_and_post_plain_and_gzip_payloads(self) -> None:
        payload = otlp_client.build_local_ai_payload(
            service_name="unit-test-agent",
            tokens_per_second=63.25,
            active_requests=2,
            request_duration_seconds=1.42,
        )
        metrics = validate_stat3_otlp_payload(payload, expected_service_name="unit-test-agent")
        self.assertAlmostEqual(metrics["ai.tokens.per.second"], 63.25, places=4)
        self.assertEqual(metrics["ai.requests.active"], 2.0)
        self.assertAlmostEqual(metrics["ai.request.duration"], 1.42, places=4)

        resp_plain = otlp_client.post_otlp_payload(payload, otlp_url=self.otlp.url, use_gzip=False)
        resp_gzip = otlp_client.post_otlp_payload(payload, otlp_url=self.otlp.url, use_gzip=True)
        self.assertEqual(resp_plain, "{}")
        self.assertEqual(resp_gzip, "{}")

        captured = self.otlp.wait_for_count(2)
        self.assertEqual(len(captured), 2)
        self.assertEqual(self.otlp.validation_errors, [])
        self.assertEqual(self.otlp.requests[0]["content_encoding"], "")
        self.assertEqual(self.otlp.requests[1]["content_encoding"], "gzip")

    def test_rejects_non_finite_negative_and_bool_values_and_skips_empty_post(self) -> None:
        payload = otlp_client.build_local_ai_payload(
            service_name="filter-test",
            tokens_per_second=float("nan"),
            active_requests=-1,
            request_duration_seconds=float("inf"),
        )
        metrics_list = payload["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]
        self.assertEqual(metrics_list, [])
        self.assertIsNone(otlp_client.post_otlp_payload(payload, otlp_url=self.otlp.url))
        self.assertEqual(len(self.otlp.payloads), 0)

        bool_payload = otlp_client.build_local_ai_payload(
            service_name="bool-test",
            tokens_per_second=True,  # type: ignore[arg-type]
            active_requests=True,  # type: ignore[arg-type]
            request_duration_seconds=False,  # type: ignore[arg-type]
        )
        self.assertEqual(bool_payload["resourceMetrics"][0]["scopeMetrics"][0]["metrics"], [])
        self.assertIsNone(otlp_client.post_otlp_payload({"resourceMetrics": []}, otlp_url=self.otlp.url))

    def test_cli_dry_run_and_live_send(self) -> None:
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            code = otlp_client.main(["--dry-run", "--service-name", "cli-dry"])
        self.assertEqual(code, 0)
        parsed = json.loads(buf.getvalue())
        metrics = validate_stat3_otlp_payload(parsed, expected_service_name="cli-dry")
        self.assertEqual(set(metrics.keys()), set(EXPECTED_METRIC_SPECS.keys()))

        buf_live = io.StringIO()
        with contextlib.redirect_stdout(buf_live):
            code_live = otlp_client.main(
                [
                    "--otlp-url",
                    self.otlp.url,
                    "--service-name",
                    "cli-live",
                    "--tokens",
                    "77.5",
                    "--active",
                    "1",
                    "--duration",
                    "0.95",
                ]
            )
        self.assertEqual(code_live, 0)
        self.assertEqual(len(self.otlp.wait_for_count(1)), 1)
        self.assertEqual(self.otlp.validation_errors, [])


class OllamaBridgeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.otlp = MockOTLPReceiver()
        self.servers: List[ManagedHTTPServer] = []

    def tearDown(self) -> None:
        for srv in reversed(self.servers):
            srv.close()
        self.otlp.close()

    def _start_ollama_proxy(self, upstream_url: str, service_name: str = "ollama") -> Tuple[ManagedHTTPServer, openai_compat_bridge.MetricsTracker]:
        tracker = openai_compat_bridge.MetricsTracker(
            service_name=service_name, otlp_url=self.otlp.url, verbose=False
        )
        handler_cls = ollama_bridge.make_ollama_proxy_handler(
            upstream=urllib.parse.urlparse(upstream_url),
            tracker=tracker,
            upstream_timeout=5.0,
        )
        proxy = ManagedHTTPServer(handler_cls)
        self.servers.append(proxy)
        return proxy, tracker

    def test_proxy_ndjson_streaming_and_missing_trailing_newline(self) -> None:
        def responder(method: str, path: str, body: bytes) -> Tuple[int, str, List[bytes]]:
            if path == "/api/generate":
                return (
                    200,
                    "application/x-ndjson",
                    [
                        b'{"model":"qwen2.5:7b","response":"Hello","done":false}\n',
                        b'{"model":"qwen2.5:7b","response":" world","done":false}\n',
                        # Final line intentionally omits trailing newline to verify buffer flush.
                        b'{"model":"qwen2.5:7b","response":"","done":true,"eval_count":200,"eval_duration":4000000000,"total_duration":4500000000}',
                    ],
                )
            return 404, "application/json", [b'{"error":"not found"}']

        upstream = make_mock_upstream(responder)
        self.servers.append(upstream)
        proxy, tracker = self._start_ollama_proxy(upstream.base_url)

        status, _, resp_body = http_request(
            proxy.host,
            proxy.port,
            "POST",
            "/api/generate",
            body=b'{"model":"qwen2.5:7b","prompt":"hi"}',
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(status, 200)
        self.assertIn(b'"eval_count":200', resp_body)
        self.assertEqual(tracker.active, 0)

        captured = self.otlp.wait_for_count(2)
        self.assertEqual(len(captured), 2)
        self.assertEqual(self.otlp.validation_errors, [])
        all_metrics = [
            validate_stat3_otlp_payload(p, expected_service_name="ollama") for p in captured
        ]
        end_metrics = next(m for m in all_metrics if "ai.tokens.per.second" in m)
        start_metrics = next(m for m in all_metrics if "ai.tokens.per.second" not in m)
        self.assertEqual(start_metrics["ai.requests.active"], 1.0)
        self.assertEqual(end_metrics["ai.requests.active"], 0.0)
        self.assertAlmostEqual(end_metrics["ai.tokens.per.second"], 50.0, places=3)
        self.assertAlmostEqual(end_metrics["ai.request.duration"], 4.5, places=3)

    def test_proxy_non_streaming_chat_and_zero_token_idle_response(self) -> None:
        def responder(method: str, path: str, body: bytes) -> Tuple[int, str, List[bytes]]:
            if path == "/api/chat":
                payload = json.loads(body.decode("utf-8"))
                if payload.get("empty"):
                    return (
                        200,
                        "application/json",
                        [json.dumps({"message": {"content": ""}, "eval_count": 0, "eval_duration": 0}).encode("utf-8")],
                    )
                return (
                    200,
                    "application/json",
                    [
                        json.dumps(
                            {
                                "message": {"content": "ok"},
                                "eval_count": 120,
                                "eval_duration": 2_000_000_000,
                                "total_duration": 2_250_000_000,
                            }
                        ).encode("utf-8")
                    ],
                )
            return 404, "application/json", [b"{}"]

        upstream = make_mock_upstream(responder)
        self.servers.append(upstream)
        proxy, _ = self._start_ollama_proxy(upstream.base_url)

        status, _, _ = http_request(
            proxy.host, proxy.port, "POST", "/api/chat",
            body=b'{"model":"qwen2.5:7b"}', headers={"Content-Type": "application/json"},
        )
        self.assertEqual(status, 200)
        captured = self.otlp.wait_for_count(2)
        self.assertEqual(len(captured), 2)
        end_m = next(
            validate_stat3_otlp_payload(p, expected_service_name="ollama")
            for p in captured
            if "ai.tokens.per.second" in validate_stat3_otlp_payload(p)
        )
        self.assertAlmostEqual(end_m["ai.tokens.per.second"], 60.0, places=3)
        self.assertAlmostEqual(end_m["ai.request.duration"], 2.25, places=3)

        # Zero-token response must omit ai.tokens.per.second rather than fabricating 0.
        self.otlp.clear()
        status2, _, _ = http_request(
            proxy.host, proxy.port, "POST", "/api/chat",
            body=b'{"model":"qwen2.5:7b","empty":true}', headers={"Content-Type": "application/json"},
        )
        self.assertEqual(status2, 200)
        captured2 = self.otlp.wait_for_count(2)
        self.assertEqual(len(captured2), 2)
        self.assertEqual(self.otlp.validation_errors, [])
        for payload in captured2:
            metrics = validate_stat3_otlp_payload(payload, expected_service_name="ollama")
            self.assertNotIn("ai.tokens.per.second", metrics)

    def test_proxy_unreachable_upstream_returns_502_and_omits_fake_metrics(self) -> None:
        dead_port = reserve_unused_loopback_port()
        proxy, tracker = self._start_ollama_proxy(f"http://127.0.0.1:{dead_port}")

        status, _, body = http_request(
            proxy.host, proxy.port, "POST", "/api/generate",
            body=b'{"model":"qwen2.5:7b"}', headers={"Content-Type": "application/json"},
        )
        self.assertEqual(status, 502)
        self.assertIn(b"ollama proxy error", body)
        self.assertEqual(tracker.active, 0)

        captured = self.otlp.wait_for_count(2)
        self.assertEqual(len(captured), 2)
        self.assertEqual(self.otlp.validation_errors, [])
        actives = sorted(
            validate_stat3_otlp_payload(p, expected_service_name="ollama")["ai.requests.active"]
            for p in captured
        )
        self.assertEqual(actives, [0.0, 1.0])
        for payload in captured:
            metrics = validate_stat3_otlp_payload(payload, expected_service_name="ollama")
            self.assertNotIn("ai.tokens.per.second", metrics)
            self.assertNotIn("ai.request.duration", metrics)

    def test_poll_mode_active_idle_malformed_and_unreachable_backoff(self) -> None:
        state = {"mode": "loaded"}

        def responder(method: str, path: str, body: bytes) -> Tuple[int, str, List[bytes]]:
            if path != "/api/ps":
                return 404, "application/json", [b"{}"]
            if state["mode"] == "loaded":
                return 200, "application/json", [b'{"models":[{"name":"a"},{"name":"b"}]}']
            if state["mode"] == "idle_empty":
                return 200, "application/json", [b'{"models":[]}']
            if state["mode"] == "idle_null":
                return 200, "application/json", [b'{"models":null}']
            if state["mode"] == "malformed_list":
                return 200, "application/json", [b'["not","an","object"]']
            return 200, "application/json", [b"not-valid-json"]

        upstream = make_mock_upstream(responder)
        self.servers.append(upstream)

        # Loaded models -> active = 2, no tokens/duration fabricated.
        with contextlib.redirect_stdout(io.StringIO()):
            code = ollama_bridge.main(
                ["--mode", "poll", "--upstream", upstream.base_url, "--otlp-url", self.otlp.url, "--once"]
            )
        self.assertEqual(code, 0)
        self.assertEqual(len(self.otlp.wait_for_count(1)), 1)
        m_loaded = validate_stat3_otlp_payload(self.otlp.payloads[0], expected_service_name="ollama")
        self.assertEqual(m_loaded, {"ai.requests.active": 2.0})

        # Idle states ([] and null) -> active = 0.
        for idle_mode in ("idle_empty", "idle_null"):
            self.otlp.clear()
            state["mode"] = idle_mode
            with contextlib.redirect_stdout(io.StringIO()):
                code = ollama_bridge.main(
                    ["--mode", "poll", "--upstream", upstream.base_url, "--otlp-url", self.otlp.url, "--once"]
                )
            self.assertEqual(code, 0)
            self.assertEqual(len(self.otlp.wait_for_count(1)), 1)
            m_idle = validate_stat3_otlp_payload(self.otlp.payloads[0], expected_service_name="ollama")
            self.assertEqual(m_idle, {"ai.requests.active": 0.0})

        # Malformed payloads -> graceful error handling, no crash, no fake OTLP push.
        for bad_mode in ("malformed_list", "malformed_json"):
            self.otlp.clear()
            state["mode"] = bad_mode
            with contextlib.redirect_stdout(io.StringIO()):
                code = ollama_bridge.main(
                    ["--mode", "poll", "--upstream", upstream.base_url, "--otlp-url", self.otlp.url, "--once"]
                )
            self.assertEqual(code, 0)
            self.assertEqual(len(self.otlp.payloads), 0)

        # Unreachable upstream -> exponential backoff sleeps without crashing.
        dead_port = reserve_unused_loopback_port()
        sleep_calls: List[float] = []

        def fake_sleep(seconds: float) -> None:
            sleep_calls.append(seconds)
            if len(sleep_calls) >= 3:
                raise KeyboardInterrupt

        with (
            mock.patch.object(ollama_bridge.time, "sleep", side_effect=fake_sleep),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            code = ollama_bridge.main(
                [
                    "--mode",
                    "poll",
                    "--upstream",
                    f"http://127.0.0.1:{dead_port}",
                    "--otlp-url",
                    self.otlp.url,
                    "--interval",
                    "2.0",
                ]
            )
        self.assertEqual(code, 0)
        self.assertEqual(sleep_calls, [4.0, 8.0, 16.0])

    def test_dry_run_both_modes(self) -> None:
        for mode, expected_keys in (
            ("proxy", set(EXPECTED_METRIC_SPECS.keys())),
            ("poll", {"ai.requests.active"}),
        ):
            with self.subTest(mode=mode):
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    code = ollama_bridge.main(["--mode", mode, "--dry-run"])
                self.assertEqual(code, 0)
                metrics = validate_stat3_otlp_payload(
                    json.loads(buf.getvalue()), expected_service_name="ollama"
                )
                self.assertEqual(set(metrics.keys()), expected_keys)


class OpenAICompatLMStudioMLXBridgeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.otlp = MockOTLPReceiver()
        self.servers: List[ManagedHTTPServer] = []

    def tearDown(self) -> None:
        for srv in reversed(self.servers):
            srv.close()
        self.otlp.close()

    def _start_openai_proxy(
        self, upstream_url: str, *, service_name: str
    ) -> Tuple[ManagedHTTPServer, openai_compat_bridge.MetricsTracker]:
        tracker = openai_compat_bridge.MetricsTracker(
            service_name=service_name, otlp_url=self.otlp.url, verbose=False
        )
        handler_cls = openai_compat_bridge.make_proxy_handler(
            upstream=urllib.parse.urlparse(upstream_url),
            tracker=tracker,
            upstream_timeout=5.0,
        )
        proxy = ManagedHTTPServer(handler_cls)
        self.servers.append(proxy)
        return proxy, tracker

    def test_lmstudio_stats_and_sse_streaming_e2e(self) -> None:
        def responder(method: str, path: str, body: bytes) -> Tuple[int, str, List[bytes]]:
            if method == "GET" and path == "/v1/models":
                return 200, "application/json", [b'{"data":[{"id":"qwen2.5-7b"}]}']
            if method == "POST" and path == "/v1/chat/completions":
                req = json.loads(body.decode("utf-8"))
                if req.get("stream"):
                    return (
                        200,
                        "text/event-stream",
                        [
                            b'data: {"choices":[{"delta":{"content":"Hi"}}]}\n\n',
                            b'data: {"choices":[{"delta":{"content":" there"}}],"stats":{"tokens_per_second":84.2}}\n\n',
                            # Trailing chunk without stats and without trailing newline.
                            b'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}',
                        ],
                    )
                return (
                    200,
                    "application/json",
                    [
                        json.dumps(
                            {
                                "choices": [{"message": {"content": "hello"}}],
                                "stats": {"tokens_per_second": 71.5},
                            }
                        ).encode("utf-8")
                    ],
                )
            return 404, "application/json", [b"{}"]

        upstream = make_mock_upstream(responder)
        self.servers.append(upstream)
        proxy, tracker = self._start_openai_proxy(upstream.base_url, service_name="lm-studio")

        # Non-inference GET /v1/models passes through without emitting OTLP metrics.
        status_get, _, body_get = http_request(proxy.host, proxy.port, "GET", "/v1/models")
        self.assertEqual(status_get, 200)
        self.assertIn(b"qwen2.5-7b", body_get)
        self.assertEqual(len(self.otlp.payloads), 0)

        # Non-streaming LM Studio response with stats.tokens_per_second.
        status_post, _, _ = http_request(
            proxy.host, proxy.port, "POST", "/v1/chat/completions",
            body=b'{"model":"qwen2.5-7b","stream":false}', headers={"Content-Type": "application/json"},
        )
        self.assertEqual(status_post, 200)
        captured = self.otlp.wait_for_count(2)
        self.assertEqual(len(captured), 2)
        self.assertEqual(self.otlp.validation_errors, [])
        end_m = next(
            validate_stat3_otlp_payload(p, expected_service_name="lm-studio")
            for p in captured
            if "ai.tokens.per.second" in validate_stat3_otlp_payload(p)
        )
        self.assertAlmostEqual(end_m["ai.tokens.per.second"], 71.5, places=3)
        self.assertEqual(end_m["ai.requests.active"], 0.0)
        self.assertGreaterEqual(end_m["ai.request.duration"], 0.0)

        # Streaming SSE preserves stats across trailing finish chunk without trailing newline.
        self.otlp.clear()
        status_sse, _, body_sse = http_request(
            proxy.host, proxy.port, "POST", "/v1/chat/completions",
            body=b'{"model":"qwen2.5-7b","stream":true}', headers={"Content-Type": "application/json"},
        )
        self.assertEqual(status_sse, 200)
        self.assertIn(b"there", body_sse)
        self.assertEqual(tracker.active, 0)
        captured_sse = self.otlp.wait_for_count(2)
        self.assertEqual(len(captured_sse), 2)
        end_sse = next(
            validate_stat3_otlp_payload(p, expected_service_name="lm-studio")
            for p in captured_sse
            if "ai.tokens.per.second" in validate_stat3_otlp_payload(p)
        )
        self.assertAlmostEqual(end_sse["ai.tokens.per.second"], 84.2, places=3)

    def test_mlx_usage_zero_tokens_and_malformed_upstream_payload(self) -> None:
        def responder(method: str, path: str, body: bytes) -> Tuple[int, str, List[bytes]]:
            req = json.loads(body.decode("utf-8"))
            mode = req.get("mode", "usage")
            if mode == "usage":
                return (
                    200,
                    "application/json",
                    [json.dumps({"usage": {"completion_tokens": 64}}).encode("utf-8")],
                )
            if mode == "zero":
                return (
                    200,
                    "application/json",
                    [json.dumps({"usage": {"completion_tokens": 0}}).encode("utf-8")],
                )
            return 200, "application/json", [b"{corrupted-json"]

        upstream = make_mock_upstream(responder)
        self.servers.append(upstream)
        proxy, tracker = self._start_openai_proxy(upstream.base_url, service_name="mlx-lm")

        # Valid usage.completion_tokens -> emits all 3 metrics.
        status, _, _ = http_request(
            proxy.host, proxy.port, "POST", "/v1/chat/completions",
            body=b'{"mode":"usage"}', headers={"Content-Type": "application/json"},
        )
        self.assertEqual(status, 200)
        captured = self.otlp.wait_for_count(2)
        self.assertEqual(len(captured), 2)
        end_m = next(
            validate_stat3_otlp_payload(p, expected_service_name="mlx-lm")
            for p in captured
            if "ai.tokens.per.second" in validate_stat3_otlp_payload(p)
        )
        self.assertGreater(end_m["ai.tokens.per.second"], 0.0)
        self.assertEqual(end_m["ai.requests.active"], 0.0)

        # Zero completion tokens and malformed JSON must not crash or fabricate tokens/sec.
        for mode in ("zero", "malformed"):
            with self.subTest(mode=mode):
                self.otlp.clear()
                st, _, _ = http_request(
                    proxy.host, proxy.port, "POST", "/v1/chat/completions",
                    body=json.dumps({"mode": mode}).encode("utf-8"),
                    headers={"Content-Type": "application/json"},
                )
                self.assertEqual(st, 200)
                self.assertEqual(tracker.active, 0)
                cap = self.otlp.wait_for_count(2)
                self.assertEqual(len(cap), 2)
                self.assertEqual(self.otlp.validation_errors, [])
                for payload in cap:
                    metrics = validate_stat3_otlp_payload(payload, expected_service_name="mlx-lm")
                    self.assertNotIn("ai.tokens.per.second", metrics)

    def test_unreachable_upstream_and_invalid_content_length(self) -> None:
        dead_port = reserve_unused_loopback_port()
        proxy, tracker = self._start_openai_proxy(
            f"http://127.0.0.1:{dead_port}", service_name="lm-studio"
        )

        status, _, body = http_request(
            proxy.host, proxy.port, "POST", "/v1/chat/completions",
            body=b'{"model":"x"}', headers={"Content-Type": "application/json"},
        )
        self.assertEqual(status, 502)
        self.assertIn(b"upstream proxy error", body)
        self.assertEqual(tracker.active, 0)

        captured = self.otlp.wait_for_count(2)
        self.assertEqual(len(captured), 2)
        self.assertEqual(self.otlp.validation_errors, [])
        for payload in captured:
            metrics = validate_stat3_otlp_payload(payload, expected_service_name="lm-studio")
            self.assertNotIn("ai.tokens.per.second", metrics)
            self.assertNotIn("ai.request.duration", metrics)

        # Invalid Content-Length returns 400 Bad Request cleanly.
        self.otlp.clear()
        status_bad, _, _ = http_request(
            proxy.host, proxy.port, "POST", "/v1/chat/completions",
            headers={"Content-Length": "not-a-number"},
        )
        self.assertEqual(status_bad, 400)
        self.assertEqual(len(self.otlp.payloads), 0)

    def test_parse_host_port_and_dry_run_wrappers(self) -> None:
        self.assertEqual(openai_compat_bridge._parse_host_port("127.0.0.1:1235"), ("127.0.0.1", 1235))
        for bad in ("0.0.0.0:1235", "127.0.0.1:0", "127.0.0.1:70000", "no-port"):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    openai_compat_bridge._parse_host_port(bad)

        # Verify finite/bool guard in extract_openai_metrics.
        self.assertIsNone(
            openai_compat_bridge.extract_openai_metrics(
                {"stats": {"tokens_per_second": float("inf")}, "usage": {"completion_tokens": True}},
                elapsed_seconds=1.0,
            )
        )

        for entry_fn, expected_service in (
            (lmstudio_bridge.main, "lm-studio"),
            (mlx_bridge.main, "mlx-lm"),
            (lambda argv: openai_compat_bridge.run_bridge(argv=argv), "openai-local"),
        ):
            with self.subTest(service=expected_service):
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    code = entry_fn(["--dry-run"])
                self.assertEqual(code, 0)
                metrics = validate_stat3_otlp_payload(
                    json.loads(buf.getvalue()), expected_service_name=expected_service
                )
                self.assertEqual(set(metrics.keys()), set(EXPECTED_METRIC_SPECS.keys()))


class VLLMBridgeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.otlp = MockOTLPReceiver()
        self.servers: List[ManagedHTTPServer] = []

    def tearDown(self) -> None:
        for srv in reversed(self.servers):
            srv.close()
        self.otlp.close()

    def test_vllm_multi_scrape_deltas_malformed_recovery_and_idle(self) -> None:
        scrapes = [
            # Scrape 1 (T0): establishes baseline counters, active = 2.
            (
                200,
                "text/plain",
                [vllm_bridge.SAMPLE_VLLM_T0.encode("utf-8")],
            ),
            # Scrape 2: malformed non-Prometheus body -> ignored without wiping T0 baseline!
            (
                200,
                "text/html",
                [b"<html>502 Bad Gateway</html>"],
            ),
            # Scrape 3 (T1, dt=5s from T0): delta tokens = 310 -> 62 tok/s, delta lat = 4.4/2 = 2.2s.
            (
                200,
                "text/plain",
                [vllm_bridge.SAMPLE_VLLM_T1.encode("utf-8")],
            ),
            # Scrape 4 (T2, idle): running = 0, no new tokens, no new completed requests.
            (
                200,
                "text/plain",
                [
                    (
                        'vllm:num_requests_running{model_name="qwen"} 0.0\n'
                        'vllm:generation_tokens_total{model_name="qwen"} 1310.0\n'
                        'vllm:e2e_request_latency_seconds_sum{model_name="qwen"} 16.4\n'
                        'vllm:e2e_request_latency_seconds_count{model_name="qwen"} 8.0\n'
                    ).encode("utf-8")
                ],
            ),
        ]
        index = {"i": 0}

        def responder(method: str, path: str, body: bytes) -> Tuple[int, str, List[bytes]]:
            i = index["i"]
            index["i"] += 1
            return scrapes[min(i, len(scrapes) - 1)]

        upstream = make_mock_upstream(responder)
        self.servers.append(upstream)

        # Deterministic monotonic clock: T0=100.0, bad=102.0, T1=105.0 (dt=5.0 from T0), T2=110.0.
        clock_values = iter([100.0, 102.0, 105.0, 110.0])
        sleep_calls: List[float] = []

        def fake_sleep(seconds: float) -> None:
            sleep_calls.append(seconds)
            if len(sleep_calls) >= 4:
                raise KeyboardInterrupt

        with (
            mock.patch.object(vllm_bridge.time, "monotonic", side_effect=lambda: next(clock_values)),
            mock.patch.object(vllm_bridge.time, "sleep", side_effect=fake_sleep),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            code = vllm_bridge.main(
                [
                    "--vllm-url",
                    f"{upstream.base_url}/metrics",
                    "--otlp-url",
                    self.otlp.url,
                    "--interval",
                    "5.0",
                ]
            )
        self.assertEqual(code, 0)
        # Backoff happened after the malformed scrape 2 (10.0s), then reset to 5.0s on scrape 3.
        self.assertEqual(sleep_calls, [5.0, 10.0, 5.0, 5.0])

        captured = self.otlp.wait_for_count(3)
        self.assertEqual(len(captured), 3)
        self.assertEqual(self.otlp.validation_errors, [])

        m0 = validate_stat3_otlp_payload(captured[0], expected_service_name="vllm")
        self.assertEqual(m0, {"ai.requests.active": 2.0})

        m1 = validate_stat3_otlp_payload(captured[1], expected_service_name="vllm")
        self.assertAlmostEqual(m1["ai.tokens.per.second"], 62.0, places=3)
        self.assertEqual(m1["ai.requests.active"], 2.0)
        self.assertAlmostEqual(m1["ai.request.duration"], 2.2, places=3)

        m2 = validate_stat3_otlp_payload(captured[2], expected_service_name="vllm")
        self.assertEqual(m2["ai.requests.active"], 0.0)
        self.assertEqual(m2["ai.tokens.per.second"], 0.0)
        self.assertNotIn("ai.request.duration", m2)

    def test_vllm_counter_reset_fallback_and_unreachable_backoff(self) -> None:
        # Counter reset (cur < prev) must omit negative throughput/duration rather than sending junk.
        prev = {
            "vllm:num_requests_running": 2.0,
            "vllm:generation_tokens_total": 5000.0,
            "vllm:e2e_request_latency_seconds_sum": 40.0,
            "vllm:e2e_request_latency_seconds_count": 10.0,
        }
        cur = {
            "vllm:num_requests_running": 1.0,
            "vllm:generation_tokens_total": 100.0,
            "vllm:e2e_request_latency_seconds_sum": 1.0,
            "vllm:e2e_request_latency_seconds_count": 1.0,
            "vllm:avg_generation_throughput_toks_per_s": 33.5,
        }
        tps, active, duration = vllm_bridge.compute_local_ai_metrics(cur, prev, dt_seconds=5.0)
        self.assertEqual(tps, 33.5)
        self.assertEqual(active, 1)
        self.assertIsNone(duration)

        # Unreachable vLLM endpoint -> exponential backoff, no crash, no OTLP sent.
        dead_port = reserve_unused_loopback_port()
        sleep_calls: List[float] = []

        def fake_sleep(seconds: float) -> None:
            sleep_calls.append(seconds)
            if len(sleep_calls) >= 3:
                raise KeyboardInterrupt

        with (
            mock.patch.object(vllm_bridge.time, "sleep", side_effect=fake_sleep),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            code = vllm_bridge.main(
                [
                    "--vllm-url",
                    f"http://127.0.0.1:{dead_port}/metrics",
                    "--otlp-url",
                    self.otlp.url,
                    "--interval",
                    "3.0",
                ]
            )
        self.assertEqual(code, 0)
        self.assertEqual(sleep_calls, [6.0, 12.0, 24.0])
        self.assertEqual(len(self.otlp.payloads), 0)

    def test_vllm_dry_run(self) -> None:
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            code = vllm_bridge.main(["--dry-run"])
        self.assertEqual(code, 0)
        metrics = validate_stat3_otlp_payload(
            json.loads(buf.getvalue()), expected_service_name="vllm"
        )
        self.assertAlmostEqual(metrics["ai.tokens.per.second"], 62.0, places=3)
        self.assertEqual(metrics["ai.requests.active"], 2.0)
        self.assertAlmostEqual(metrics["ai.request.duration"], 2.2, places=3)


class SmokeScriptTests(unittest.TestCase):
    def setUp(self) -> None:
        self.script = os.path.join(BRIDGES_DIR, "smoke-local-ai.sh")

    def test_smoke_script_dry_run_matches_stat3_contract(self) -> None:
        proc = subprocess.run(
            ["bash", self.script, "--dry-run"],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        lines = proc.stdout.splitlines()
        self.assertGreaterEqual(len(lines), 2)
        self.assertEqual(lines[0], "Target: POST http://127.0.0.1:4318/v1/metrics")
        payload = json.loads("\n".join(lines[1:]))
        metrics = validate_stat3_otlp_payload(
            payload, expected_service_name="stat3-local-ai-smoke"
        )
        self.assertAlmostEqual(metrics["ai.tokens.per.second"], 48.5, places=3)
        self.assertEqual(metrics["ai.requests.active"], 2.0)
        self.assertAlmostEqual(metrics["ai.request.duration"], 1.62, places=3)

    def test_smoke_script_rejects_invalid_port(self) -> None:
        proc = subprocess.run(
            ["bash", self.script, "--port", "0", "--dry-run"],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("invalid port", proc.stderr)


if __name__ == "__main__":
    unittest.main()
