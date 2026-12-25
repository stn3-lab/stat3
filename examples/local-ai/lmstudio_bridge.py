#!/usr/bin/env python3
"""Zero-dependency loopback bridge for LM Studio -> Stat3 OTLP/HTTP.

Proxies LM Studio's OpenAI-compatible server (default 127.0.0.1:1234) on
127.0.0.1:1235 and pushes ai.tokens.per.second, ai.requests.active, and
ai.request.duration to Stat3 (127.0.0.1:4318/v1/metrics).
"""

from __future__ import annotations

import os
import sys

from typing import List, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from openai_compat_bridge import run_bridge  # noqa: E402


def main(argv: Optional[List[str]] = None) -> int:
    return run_bridge(
        default_service_name="lm-studio",
        default_listen="127.0.0.1:1235",
        default_upstream="http://127.0.0.1:1234",
        description="Loopback bridge for LM Studio pushing Local AI metrics to Stat3.",
        argv=argv,
    )


if __name__ == "__main__":
    raise SystemExit(main())
