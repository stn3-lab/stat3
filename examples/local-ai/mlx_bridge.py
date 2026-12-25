#!/usr/bin/env python3
"""Zero-dependency loopback bridge for MLX server (mlx_lm.server) -> Stat3 OTLP/HTTP.

Proxies mlx_lm.server (default 127.0.0.1:8080) on 127.0.0.1:8081 and pushes
ai.tokens.per.second, ai.requests.active, and ai.request.duration to Stat3
(127.0.0.1:4318/v1/metrics).
"""

from __future__ import annotations

import os
import sys

from typing import List, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from openai_compat_bridge import run_bridge  # noqa: E402


def main(argv: Optional[List[str]] = None) -> int:
    return run_bridge(
        default_service_name="mlx-lm",
        default_listen="127.0.0.1:8081",
        default_upstream="http://127.0.0.1:8080",
        description="Loopback bridge for mlx_lm.server pushing Local AI metrics to Stat3.",
        argv=argv,
    )


if __name__ == "__main__":
    raise SystemExit(main())
