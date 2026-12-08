"""Shared utilities, environment metadata, and uniform metric helpers."""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
BASELINE_DIR = ROOT / "docs/benchmarks/full-benchmark"
BASELINE_JSON = BASELINE_DIR / "baseline.json"
BASELINE_MD = ROOT / "docs/benchmarks/full-benchmark.md"
LOCAL_RUNS_DIR = ROOT / ".build/benchmarks"


def run_output(args: list[str], cwd: Path | None = None, check: bool = True) -> str:
    result = subprocess.run(
        args,
        cwd=cwd or ROOT,
        text=True,
        capture_output=True,
    )
    if check and result.returncode != 0:
        raise RuntimeError(
            f"Command {' '.join(args)} failed ({result.returncode}): {result.stderr.strip()}"
        )
    return result.stdout.strip()


def try_output(args: list[str], cwd: Path | None = None) -> str | None:
    try:
        result = subprocess.run(args, cwd=cwd or ROOT, text=True, capture_output=True, timeout=15)
        return result.stdout.strip() if result.returncode == 0 else None
    except (OSError, subprocess.SubprocessError):
        return None


def round_metric(value: float) -> float:
    if not math.isfinite(value):
        return 0.0
    return round(float(value), 4)


def percentile(values: list[float], fraction: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    pos = (len(ordered) - 1) * fraction
    lower = int(pos)
    upper = min(lower + 1, len(ordered) - 1)
    return ordered[lower] + (ordered[upper] - ordered[lower]) * (pos - lower)


def summarize_samples(values: list[float]) -> dict:
    if not values:
        return {"count": 0, "p50": 0.0, "p95": 0.0, "mean": 0.0, "min": 0.0, "max": 0.0, "samples": []}
    ordered = sorted(values)
    return {
        "count": len(ordered),
        "p50": round_metric(statistics.median(ordered)),
        "p95": round_metric(percentile(ordered, 0.95)),
        "mean": round_metric(statistics.fmean(ordered)),
        "min": round_metric(ordered[0]),
        "max": round_metric(ordered[-1]),
        "samples": [round_metric(v) for v in values],
    }


def make_metric(
    value: float,
    unit: str,
    suite: str,
    category: str,
    description: str,
    *,
    direction: str = "lower_is_better",
    details: dict | None = None,
) -> dict:
    entry: dict = {
        "value": round_metric(value),
        "unit": unit,
        "direction": direction,
        "suite": suite,
        "category": category,
        "description": description,
    }
    if details is not None:
        entry["details"] = details
    return entry


def source_fingerprint(root: Path = ROOT) -> dict:
    raw = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
        cwd=root,
        check=True,
        capture_output=True,
    ).stdout.split(b"\0")
    digest = hashlib.sha256()
    count = 0
    prefixes = (
        "apple/Sources/",
        "apple/Tests/",
        "apple/Tools/",
        "apple/Packages/",
        "apple/project.yml",
        "workers/web/src/",
        "workers/rendezvous/src/",
    )
    suffixes = {
        ".swift", ".h", ".m", ".mm", ".c", ".cpp", ".metal",
        ".plist", ".yml", ".ts", ".js", ".mjs", ".astro", ".css", ".json",
    }
    for encoded in sorted(set(raw)):
        rel = os.fsdecode(encoded)
        if not rel.startswith(prefixes):
            continue
        path = root / rel
        if not path.is_file() or path.suffix not in suffixes:
            continue
        digest.update(encoded + b"\0" + hashlib.sha256(path.read_bytes()).digest())
        count += 1
    return {"sha256": digest.hexdigest(), "file_count": count}


def collect_environment(root: Path = ROOT) -> dict:
    load1, load5, load15 = os.getloadavg()
    mem_raw = try_output(["sysctl", "-n", "hw.memsize"])
    return {
        "timestamp_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "hardware_model": try_output(["sysctl", "-n", "hw.model"]) or "unknown",
        "cpu": try_output(["sysctl", "-n", "machdep.cpu.brand_string"]) or "unknown",
        "cpu_cores": os.cpu_count() or 0,
        "memory_bytes": int(mem_raw) if mem_raw and mem_raw.isdigit() else 0,
        "architecture": os.uname().machine,
        "macos_version": try_output(["sw_vers", "-productVersion"]) or "unknown",
        "macos_build": try_output(["sw_vers", "-buildVersion"]) or "unknown",
        "xcode": (try_output(["xcodebuild", "-version"]) or "unknown").replace("\n", " / "),
        "swift": (try_output(["swift", "--version"]) or "unknown").splitlines()[0],
        "bun": try_output(["bun", "--version"]) or "unknown",
        "node": try_output(["node", "--version"]) or "unknown",
        "python": f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}",
        "git_revision": try_output(["git", "rev-parse", "HEAD"], cwd=root) or "unknown",
        "git_short_revision": try_output(["git", "rev-parse", "--short=10", "HEAD"], cwd=root) or "unknown",
        "git_branch": try_output(["git", "rev-parse", "--abbrev-ref", "HEAD"], cwd=root) or "unknown",
        "git_dirty": bool(try_output(["git", "status", "--porcelain"], cwd=root)),
        "source_fingerprint": source_fingerprint(root),
        "load_avg_before": [round_metric(load1), round_metric(load5), round_metric(load15)],
    }


def load_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def format_bytes(num_bytes: float) -> str:
    n = float(num_bytes)
    sign = "-" if n < 0 else ""
    n = abs(n)
    if n < 1024:
        return f"{sign}{int(round(n)):,} B"
    if n < 1024 * 1024:
        return f"{sign}{n / 1024:.1f} KiB"
    if n < 1024 * 1024 * 1024:
        return f"{sign}{n / (1024 * 1024):.2f} MiB"
    return f"{sign}{n / (1024 * 1024 * 1024):.2f} GiB"


def format_metric_value(value: float, unit: str) -> str:
    if unit == "bytes":
        return f"{int(round(value)):,} B ({format_bytes(value)})"
    if unit in {"ms", "us", "s", "KB/s", "MB/s", "Mbps", "%"}:
        return f"{value:,.2f} {unit}"
    if unit in {"count", "writes", "images"}:
        return f"{int(round(value)):,} {unit}"
    return f"{value:,.4f} {unit}".strip()
