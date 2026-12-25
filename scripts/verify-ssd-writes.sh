#!/bin/bash
set -euo pipefail

duration=60
interval=5
pid=""
data_dir="${HOME}/Library/Application Support/Stat3"
baseline_gb="43.78"
baseline_days="6"
dry_run=0

usage() {
  cat <<'EOF'
Usage: verify-ssd-writes.sh [options]

Measure Stat3's live disk write bytes (via macOS proc_pid_rusage, no root required)
and SQLite WAL/DB growth over a configurable sampling window, then compare against
the legacy 43.78 GB / 6-day baseline.

Options:
  -d, --duration <sec>     Sampling window in seconds (default: 60; use >= 300 to span multiple 120s flushes)
  --interval <sec>         Poll interval for peak WAL tracking in seconds (default: 5)
  --pid <pid>              Target Stat3 PID (default: auto-detect current user's Stat3 process)
  --data-dir <path>        Stat3 Application Support dir (default: ~/Library/Application Support/Stat3)
  --baseline-gb <num>      Legacy baseline total written in decimal GB (default: 43.78)
  --baseline-days <num>    Legacy baseline period in days (default: 6)
  --dry-run                Print configuration, baseline math, and a sample report without sleeping or requiring Stat3
  -h, --help               Show this help

Notes:
  Stat3 buffers raw samples in memory and flushes to history.sqlite every 120s
  (or 10,000 samples). A 60s window may observe 0 or 1 flush; run --duration 300
  or longer for steady-state multi-flush projections.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -d|--duration)
      [[ $# -ge 2 ]] || { echo "error: $1 requires a number" >&2; exit 2; }
      duration="$2"
      shift 2
      ;;
    --interval)
      [[ $# -ge 2 ]] || { echo "error: --interval requires a number" >&2; exit 2; }
      interval="$2"
      shift 2
      ;;
    --pid)
      [[ $# -ge 2 ]] || { echo "error: --pid requires a PID" >&2; exit 2; }
      pid="$2"
      shift 2
      ;;
    --data-dir)
      [[ $# -ge 2 ]] || { echo "error: --data-dir requires a path" >&2; exit 2; }
      data_dir="$2"
      shift 2
      ;;
    --baseline-gb)
      [[ $# -ge 2 ]] || { echo "error: --baseline-gb requires a number" >&2; exit 2; }
      baseline_gb="$2"
      shift 2
      ;;
    --baseline-days)
      [[ $# -ge 2 ]] || { echo "error: --baseline-days requires a number" >&2; exit 2; }
      baseline_days="$2"
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ ! "$duration" =~ ^[0-9]+$ ]] || (( duration < 1 )); then
  echo "error: --duration must be a positive integer (got: $duration)" >&2
  exit 2
fi
if [[ ! "$interval" =~ ^[0-9]+$ ]] || (( interval < 1 )); then
  echo "error: --interval must be a positive integer (got: $interval)" >&2
  exit 2
fi
if [[ -n "$pid" ]] && { [[ ! "$pid" =~ ^[0-9]+$ ]] || (( pid < 1 )); }; then
  echo "error: --pid must be a positive integer (got: $pid)" >&2
  exit 2
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 is required to call macOS proc_pid_rusage" >&2
  exit 1
fi

if [[ "$dry_run" -eq 0 && -z "$pid" ]]; then
  matched_pids="$(pgrep -u "${USER:-$(id -un)}" -x Stat3 || true)"
  if [[ -z "$matched_pids" ]]; then
    echo "error: no running Stat3 process found for current user (pass --pid <pid> or --dry-run)" >&2
    exit 1
  fi
  pid="$(printf '%s\n' "$matched_pids" | head -n 1)"
fi

python3 - "$duration" "$interval" "${pid:-0}" "$data_dir" "$baseline_gb" "$baseline_days" "$dry_run" <<'PY'
import ctypes
import os
import sys
import time


class RUsageInfoV4(ctypes.Structure):
    _fields_ = [
        ("ri_uuid", ctypes.c_uint8 * 16),
        ("ri_user_time", ctypes.c_uint64),
        ("ri_system_time", ctypes.c_uint64),
        ("ri_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_interrupt_wkups", ctypes.c_uint64),
        ("ri_pageins", ctypes.c_uint64),
        ("ri_wired_size", ctypes.c_uint64),
        ("ri_resident_size", ctypes.c_uint64),
        ("ri_phys_footprint", ctypes.c_uint64),
        ("ri_proc_start_abstime", ctypes.c_uint64),
        ("ri_proc_exit_abstime", ctypes.c_uint64),
        ("ri_child_user_time", ctypes.c_uint64),
        ("ri_child_system_time", ctypes.c_uint64),
        ("ri_child_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_child_interrupt_wkups", ctypes.c_uint64),
        ("ri_child_pageins", ctypes.c_uint64),
        ("ri_child_elapsed_abstime", ctypes.c_uint64),
        ("ri_diskio_bytesread", ctypes.c_uint64),
        ("ri_diskio_byteswritten", ctypes.c_uint64),
        ("ri_cpu_time_qos_default", ctypes.c_uint64),
        ("ri_cpu_time_qos_maintenance", ctypes.c_uint64),
        ("ri_cpu_time_qos_background", ctypes.c_uint64),
        ("ri_cpu_time_qos_utility", ctypes.c_uint64),
        ("ri_cpu_time_qos_legacy", ctypes.c_uint64),
        ("ri_cpu_time_qos_user_initiated", ctypes.c_uint64),
        ("ri_cpu_time_qos_user_interactive", ctypes.c_uint64),
        ("ri_billed_system_time", ctypes.c_uint64),
        ("ri_serviced_system_time", ctypes.c_uint64),
        ("ri_logical_writes", ctypes.c_uint64),
        ("ri_lifetime_max_phys_footprint", ctypes.c_uint64),
        ("ri_instructions", ctypes.c_uint64),
        ("ri_cycles", ctypes.c_uint64),
        ("ri_billed_energy", ctypes.c_uint64),
        ("ri_serviced_energy", ctypes.c_uint64),
        ("ri_interval_max_phys_footprint", ctypes.c_uint64),
        ("ri_runnable_time", ctypes.c_uint64),
    ]


RUSAGE_INFO_V4 = 4
TRACKED_FILES = (
    "history.sqlite",
    "history.sqlite-wal",
    "history.sqlite-shm",
    "settings.json",
    "configuration.json",
)


def read_rusage(pid: int) -> tuple[int, int, int]:
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    lib.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    lib.proc_pid_rusage.restype = ctypes.c_int
    info = RUsageInfoV4()
    rc = lib.proc_pid_rusage(pid, RUSAGE_INFO_V4, ctypes.byref(info))
    if rc != 0:
        err = ctypes.get_errno()
        raise OSError(err, f"proc_pid_rusage(pid={pid}) failed: {os.strerror(err)}")
    return (
        int(info.ri_diskio_byteswritten),
        int(info.ri_logical_writes),
        int(info.ri_diskio_bytesread),
    )


def file_sizes(data_dir: str) -> dict[str, int]:
    sizes: dict[str, int] = {}
    for name in TRACKED_FILES:
        path = os.path.join(data_dir, name)
        try:
            sizes[name] = os.path.getsize(path)
        except OSError:
            sizes[name] = 0
    return sizes


def fmt_bytes(num: float) -> str:
    sign = "-" if num < 0 else ""
    value = abs(num)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if value < 1000.0 or unit == "TB":
            return f"{sign}{value:.2f} {unit}" if unit != "B" else f"{sign}{int(round(value))} B"
        value /= 1000.0
    return f"{sign}{value:.2f} TB"


def print_report(
    *,
    mode: str,
    pid: int,
    data_dir: str,
    elapsed: float,
    phys_delta: int,
    logical_delta: int,
    read_delta: int,
    start_sizes: dict[str, int],
    end_sizes: dict[str, int],
    peak_wal: int,
    baseline_gb: float,
    baseline_days: float,
) -> None:
    baseline_bytes = baseline_gb * 1e9
    baseline_seconds = baseline_days * 86400.0
    baseline_bps = baseline_bytes / baseline_seconds

    phys_bps = phys_delta / elapsed
    logical_bps = logical_delta / elapsed
    proj_phys_day = phys_bps * 86400.0
    proj_phys_baseline_period = phys_bps * baseline_seconds
    proj_logical_baseline_period = logical_bps * baseline_seconds

    print(f"Stat3 SSD Write Verification ({mode})")
    print("=" * 60)
    print(f"Target PID        : {pid if pid > 0 else 'N/A (dry-run)'}")
    print(f"Data directory    : {data_dir}")
    print(f"Sampling window   : {elapsed:.2f} s")
    print(
        f"Legacy baseline   : {baseline_gb:.2f} GB / {baseline_days:g} days "
        f"({fmt_bytes(baseline_bps)}/s, {fmt_bytes(baseline_bps * 86400.0)}/day)"
    )
    print()
    print("Process Disk I/O Delta (proc_pid_rusage RUSAGE_INFO_V4):")
    print(f"  Physical writes : {fmt_bytes(phys_delta)} ({fmt_bytes(phys_bps)}/s)")
    print(f"  Logical writes  : {fmt_bytes(logical_delta)} ({fmt_bytes(logical_bps)}/s)")
    print(f"  Disk reads      : {fmt_bytes(read_delta)}")
    print()
    print("SQLite & Config File Sizes:")
    for name in TRACKED_FILES:
        s0, s1 = start_sizes[name], end_sizes[name]
        delta = s1 - s0
        extra = f" (peak {fmt_bytes(peak_wal)})" if name == "history.sqlite-wal" else ""
        print(f"  {name:<20} start={fmt_bytes(s0):>10}  end={fmt_bytes(s1):>10}  delta={delta:+d} B{extra}")
    total_start = sum(start_sizes.values())
    total_end = sum(end_sizes.values())
    print(f"  {'TOTAL':<20} start={fmt_bytes(total_start):>10}  end={fmt_bytes(total_end):>10}  delta={total_end - total_start:+d} B")
    print()
    print(f"Extrapolated Comparison vs. {baseline_gb:.2f} GB / {baseline_days:g} days:")
    print(f"  Projected physical writes / day             : {fmt_bytes(proj_phys_day)}")
    print(f"  Projected physical writes / {baseline_days:g} days         : {fmt_bytes(proj_phys_baseline_period)}")
    print(f"  Projected logical writes  / {baseline_days:g} days         : {fmt_bytes(proj_logical_baseline_period)}")
    if proj_phys_baseline_period <= 0:
        print(
            "  Reduction vs. legacy baseline               : >99.99% (0 physical bytes written during window; "
            "re-run with --duration 300+ to span 120s SQLite flushes)"
        )
    else:
        ratio = baseline_bytes / proj_phys_baseline_period
        pct = (1.0 - (proj_phys_baseline_period / baseline_bytes)) * 100.0
        print(f"  Reduction vs. legacy baseline (physical)    : {pct:.2f}% ({ratio:.1f}x lower)")


def main() -> int:
    duration = int(sys.argv[1])
    interval = int(sys.argv[2])
    pid = int(sys.argv[3])
    data_dir = sys.argv[4]
    baseline_gb = float(sys.argv[5])
    baseline_days = float(sys.argv[6])
    dry_run = int(sys.argv[7]) == 1

    if baseline_gb <= 0 or baseline_days <= 0:
        print("error: baseline values must be positive", file=sys.stderr)
        return 2

    if dry_run:
        sample_start = {
            "history.sqlite": 409600,
            "history.sqlite-wal": 0,
            "history.sqlite-shm": 32768,
            "settings.json": 1840,
            "configuration.json": 4210,
        }
        sample_end = dict(sample_start)
        sample_end["history.sqlite-wal"] = 49152
        print_report(
            mode="DRY-RUN SAMPLE",
            pid=0,
            data_dir=data_dir,
            elapsed=float(duration),
            phys_delta=65536,
            logical_delta=98304,
            read_delta=0,
            start_sizes=sample_start,
            end_sizes=sample_end,
            peak_wal=49152,
            baseline_gb=baseline_gb,
            baseline_days=baseline_days,
        )
        return 0

    try:
        phys0, log0, read0 = read_rusage(pid)
    except OSError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    start_sizes = file_sizes(data_dir)
    peak_wal = start_sizes["history.sqlite-wal"]
    t0 = time.monotonic()
    deadline = t0 + duration

    print(f"Sampling Stat3 (PID {pid}) for {duration}s (WAL poll every {interval}s)...", flush=True)
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(interval, remaining))
        cur_wal = file_sizes(data_dir)["history.sqlite-wal"]
        if cur_wal > peak_wal:
            peak_wal = cur_wal

    elapsed = max(time.monotonic() - t0, 1e-6)
    try:
        phys1, log1, read1 = read_rusage(pid)
    except OSError as exc:
        print(f"error: process {pid} exited or became unreadable during sampling: {exc}", file=sys.stderr)
        return 1

    end_sizes = file_sizes(data_dir)
    peak_wal = max(peak_wal, end_sizes["history.sqlite-wal"])

    print_report(
        mode="LIVE MEASUREMENT",
        pid=pid,
        data_dir=data_dir,
        elapsed=elapsed,
        phys_delta=max(0, phys1 - phys0),
        logical_delta=max(0, log1 - log0),
        read_delta=max(0, read1 - read0),
        start_sizes=start_sizes,
        end_sizes=end_sizes,
        peak_wal=peak_wal,
        baseline_gb=baseline_gb,
        baseline_days=baseline_days,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PY
