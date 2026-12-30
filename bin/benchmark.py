#!/usr/bin/env python3
"""Unified full-project performance benchmark CLI for made.

Measures, stores, compares, and reports performance across the entire project:
  - Cold start (macOS Pilot, iOS Walkie, iPadOS Copilot, watchOS Wingman, Drone)
  - Bundle, Mach-O binary, framework, and embedded resource sizes
  - Wire packet sizes, protocol overhead, bandwidth, and ActivityKit 4 KB limits
  - Crypto, ReplayWindow, framing, serialization, and persistence throughput
  - File loading, indexing, fuzzy search, parsing, redaction, usage logs, and Git
  - Notes editor keystroke & layout latency
  - Pilot AppKit UI presentation, interaction, and main-actor stalls
  - Web landing page (workers/web) build, asset compression, and visitor transfer
  - Rendezvous Cloudflare Worker & Durable Object latency and bundle size
  - Clean Apple CI build & test reuse (opt-in 'full' profile)
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
from pathlib import Path
import subprocess
import sys
import time

sys.dont_write_bytecode = True

from benchlib.artifacts import run_artifacts_suite
from benchlib.coldstart import run_coldstart_suite
from benchlib.common import (
    BASELINE_JSON,
    BASELINE_MD,
    LOCAL_RUNS_DIR,
    ROOT,
    collect_environment,
    format_metric_value,
    load_json,
    round_metric,
    write_json,
)
from benchlib.compare import (
    check_gates,
    compare_reports,
    format_gates_markdown,
    render_comparison_markdown,
    render_report_markdown,
)
from benchlib.suites import (
    CORE_SUB_SUITES,
    run_build_suite,
    run_core_suite,
    run_notes_suite,
    run_rendezvous_suite,
    run_ui_suite,
    run_web_suite,
)

ALL_SUITES = [
    ("artifacts", "Bundle, Mach-O binary, framework, and embedded resource sizes"),
    ("packets", "Wire packet sizes, protocol overhead %, bandwidth, and ActivityKit 4 KB audit"),
    ("protocols", "Crypto, ReplayWindow, framing, serialization, and store latency/allocations"),
    ("transport", "Live loopback DroneLANTransport throughput, loaded tail RTT, windowUpdate ratio, scrubber, and failover"),
    ("files", "File loading, indexing, fuzzy search, parsing, redaction, usage logs, and Git"),
    ("notes", "Notes editor keystroke edit & layout latency (small & 120-section long fixtures)"),
    ("coldstart", "Cold start across Pilot (macOS), Walkie (iOS), Copilot (iPadOS), Wingman (watchOS), Drone"),
    ("ui", "Pilot AppKit presentation (8 scenes) + visible window interaction & main-actor stalls"),
    ("web", "workers/web Astro build, raw/gzip/brotli asset breakdown, and visitor transfer payloads"),
    ("rendezvous", "workers/rendezvous Worker bundle size, wire payloads, and Miniflare/workerd DO latency"),
    ("build", "Clean Apple CI build & test compile-unit reuse benchmark (long, ~15 min)"),
]

PROFILES = {
    "fast": ["artifacts", "packets", "protocols", "transport", "files", "notes", "web", "rendezvous"],
    "standard": ["artifacts", "packets", "protocols", "transport", "files", "notes", "coldstart", "ui", "web", "rendezvous"],
    "full": ["artifacts", "packets", "protocols", "transport", "files", "notes", "coldstart", "ui", "web", "rendezvous", "build"],
}


def cmd_list(_args: argparse.Namespace) -> int:
    print("Available benchmark profiles:")
    for name, suites in PROFILES.items():
        print(f"  {name:10s} -> {', '.join(suites)}")
    print("\nAvailable benchmark suites:")
    for name, desc in ALL_SUITES:
        print(f"  {name:12s} {desc}")
    return 0


def cmd_run(args: argparse.Namespace) -> int:
    if args.suites:
        selected = [s.strip() for s in args.suites.split(",") if s.strip()]
        valid = {name for name, _ in ALL_SUITES}
        unknown = [s for s in selected if s not in valid]
        if unknown:
            raise RuntimeError(f"Unknown suite(s): {', '.join(unknown)}")
    else:
        selected = list(PROFILES[args.profile])

    env = collect_environment(ROOT)
    started = time.perf_counter()
    suite_results: dict[str, dict] = {}
    metrics: dict[str, dict] = {}
    suite_durations: dict[str, float] = {}
    errors: dict[str, str] = {}

    def record_suite(name: str, payload: dict, elapsed: float) -> None:
        suite_results[name] = {k: v for k, v in payload.items() if k != "metrics"}
        metrics.update(payload.get("metrics", {}))
        suite_durations[name] = round_metric(elapsed)
        count = len(payload.get("metrics", {}))
        print(f"  [done] {name:12s} ({count:3d} metrics in {elapsed:.1f}s)", flush=True)

    # Batch core Swift suites (packets, protocols, files, transport) into one invocation to avoid re-hashing
    core_suite_set = set(CORE_SUB_SUITES)
    core_requested = [s for s in selected if s in core_suite_set]
    core_ran = False

    print(f"Running made benchmark suites: {', '.join(selected)}", flush=True)
    for suite in selected:
        t0 = time.perf_counter()
        try:
            if suite in core_suite_set:
                if core_ran:
                    continue
                core_ran = True
                print(f"  [run ] core ({','.join(core_requested)})...", flush=True)
                payload = run_core_suite(core_requested)
                record_suite("core", payload, time.perf_counter() - t0)
            elif suite == "artifacts":
                print("  [run ] artifacts...", flush=True)
                payload = run_artifacts_suite(build_if_missing=args.build_apps)
                record_suite("artifacts", payload, time.perf_counter() - t0)
            elif suite == "coldstart":
                print("  [run ] coldstart...", flush=True)
                payload = run_coldstart_suite(
                    build_if_missing=not args.skip_build,
                    iterations=args.iterations,
                    include_physical_ios=args.physical_ios,
                    ios_device=args.ios_device,
                    skip_simulators=args.skip_simulators,
                )
                record_suite("coldstart", payload, time.perf_counter() - t0)
            elif suite == "notes":
                print("  [run ] notes...", flush=True)
                payload = run_notes_suite()
                record_suite("notes", payload, time.perf_counter() - t0)
            elif suite == "ui":
                print("  [run ] ui...", flush=True)
                payload = run_ui_suite(skip_build=args.skip_build)
                record_suite("ui", payload, time.perf_counter() - t0)
            elif suite == "web":
                print("  [run ] web...", flush=True)
                payload = run_web_suite(skip_build=False)
                record_suite("web", payload, time.perf_counter() - t0)
            elif suite == "rendezvous":
                print("  [run ] rendezvous...", flush=True)
                payload = run_rendezvous_suite()
                record_suite("rendezvous", payload, time.perf_counter() - t0)
            elif suite == "build":
                print("  [run ] build...", flush=True)
                payload = run_build_suite()
                record_suite("build", payload, time.perf_counter() - t0)
        except Exception as exc:  # noqa: BLE001
            errors[suite] = str(exc)
            print(f"  [FAIL] {suite:12s} ({exc})", file=sys.stderr, flush=True)
            if not args.continue_on_error:
                raise

    load1, load5, load15 = os.getloadavg()
    env["load_avg_after"] = [round_metric(load1), round_metric(load5), round_metric(load15)]

    report = {
        "schema_version": 1,
        "profile": args.profile if not args.suites else "custom",
        "suites_run": selected,
        "suite_durations_seconds": suite_durations,
        "total_duration_seconds": round_metric(time.perf_counter() - started),
        "errors": errors,
        "environment": env,
        "suites": suite_results,
        "metrics": dict(sorted(metrics.items())),
    }

    gate_report = check_gates(report) if args.check_gates else None
    if gate_report is not None:
        report["gates"] = gate_report

    if args.output:
        out_path = Path(args.output).resolve()
    else:
        stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d-%H%M%S")
        short_sha = env.get("git_short_revision", "unknown")
        out_path = LOCAL_RUNS_DIR / f"run-{stamp}-{short_sha}.json"

    write_json(out_path, report)
    # Also refresh .build/benchmarks/latest.json for convenient comparison
    if out_path != BASELINE_JSON:
        write_json(LOCAL_RUNS_DIR / "latest.json", report)
    print(f"\nWrote benchmark report ({len(metrics)} metrics, {report['total_duration_seconds']:.1f}s) -> {out_path}")

    if args.save_baseline:
        write_json(BASELINE_JSON, report)
        md = render_report_markdown(report)
        BASELINE_MD.parent.mkdir(parents=True, exist_ok=True)
        BASELINE_MD.write_text(md, encoding="utf-8")
        print(f"Saved baseline JSON -> {BASELINE_JSON}")
        print(f"Saved baseline Markdown scorecard -> {BASELINE_MD}")

    compare_target = Path(args.compare).resolve() if args.compare else (BASELINE_JSON if BASELINE_JSON.is_file() and not args.save_baseline else None)
    if compare_target and compare_target.is_file():
        baseline_data = load_json(compare_target)
        diff = compare_reports(baseline_data, report, threshold_pct=args.threshold_pct)
        _print_diff_summary(diff)

    if gate_report is not None:
        _print_gate_results(gate_report)

    gates_failed = gate_report is not None and not gate_report["passed"]
    return 1 if (errors or gates_failed) else 0


def _print_gate_results(gate_report: dict) -> None:
    s = gate_report["summary"]
    overall = "PASS" if gate_report["passed"] else "FAIL"
    print(
        f"\nPerformance regression gates: {overall} "
        f"({s['passed']} passed, {s['failed']} failed, {s['missing']} missing, {s['skipped']} skipped)"
    )
    for row in gate_report["results"]:
        obs = "missing" if row["observed"] is None else format_metric_value(row["observed"], row["unit"])
        lim = f"{row['op']} {format_metric_value(row['threshold'], row['unit'])}"
        print(f"  [{row['status']:7s}] {row['key']:54s} {obs:>22s}  (gate {lim})")


def _print_diff_summary(diff: dict) -> None:
    s = diff["summary"]
    print(
        f"\nComparison vs {diff['baseline_rev']} (±{diff['threshold_pct']:.1f}%): "
        f"{s['improved']} improved, {s['regressed']} regressed, {s['unchanged']} unchanged"
    )
    if diff["top_improvements"]:
        print("  Top improvements:")
        for row in diff["top_improvements"][:8]:
            print(
                f"    - {row['key']}: {format_metric_value(row['baseline'], row['unit'])} -> "
                f"{format_metric_value(row['candidate'], row['unit'])} ({row['delta_pct']:+.1f}%)"
            )
    if diff["top_regressions"]:
        print("  Top regressions:")
        for row in diff["top_regressions"][:8]:
            print(
                f"    - {row['key']}: {format_metric_value(row['baseline'], row['unit'])} -> "
                f"{format_metric_value(row['candidate'], row['unit'])} ({row['delta_pct']:+.1f}%)"
            )


def cmd_compare(args: argparse.Namespace) -> int:
    baseline = load_json(Path(args.baseline))
    candidate = load_json(Path(args.candidate))
    diff = compare_reports(baseline, candidate, threshold_pct=args.threshold_pct)
    gate_report = check_gates(candidate) if args.check_gates else None
    if gate_report is not None:
        diff["gates"] = gate_report
    if args.json:
        print(json.dumps(diff, indent=2, sort_keys=True))
    else:
        _print_diff_summary(diff)
        if gate_report is not None:
            _print_gate_results(gate_report)
    if args.markdown:
        md = render_comparison_markdown(diff)
        if gate_report is not None:
            md = f"{md}\n{format_gates_markdown(gate_report)}"
        md_path = Path(args.markdown)
        md_path.parent.mkdir(parents=True, exist_ok=True)
        md_path.write_text(md, encoding="utf-8")
        print(f"Wrote Markdown comparison -> {md_path}")
    if args.fail_on_regression and diff["summary"]["regressed"] > 0:
        return 1
    if gate_report is not None and not gate_report["passed"]:
        return 1
    return 0


def cmd_report(args: argparse.Namespace) -> int:
    data = load_json(Path(args.input))
    md = render_report_markdown(data)
    if args.output:
        out = Path(args.output)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(md, encoding="utf-8")
        print(f"Wrote Markdown scorecard -> {out}")
    else:
        print(md)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("list", help="List available profiles and benchmark suites")

    run_p = sub.add_parser("run", help="Execute benchmark suites and store structured JSON results")
    run_p.add_argument("--profile", choices=list(PROFILES), default="standard")
    run_p.add_argument("--suites", help="Comma-separated list of suites (overrides --profile)")
    run_p.add_argument("--output", help="Path to write JSON report (default: .build/benchmarks/run-<ts>-<sha>.json)")
    run_p.add_argument("--save-baseline", action="store_true", help="Write docs/benchmarks/full-benchmark/baseline.json and regenerate full-benchmark.md")
    run_p.add_argument("--compare", help="Compare results against a specific baseline JSON")
    run_p.add_argument("--threshold-pct", type=float, default=5.0, help="Significance threshold %% for comparison")
    run_p.add_argument("--iterations", type=int, default=3, help="Measured cold-start iterations per app (excluding 1 warmup)")
    run_p.add_argument("--skip-build", action="store_true", help="Reuse already-built apps/web artifacts instead of rebuilding")
    run_p.add_argument("--build-apps", action="store_true", help="Force building Apple apps before artifacts suite if missing")
    run_p.add_argument("--skip-simulators", action="store_true", help="Skip iOS/iPadOS/watchOS simulator cold-start runs")
    run_p.add_argument("--physical-ios", action="store_true", help="Also measure cold start on a connected physical iPhone via devicectl")
    run_p.add_argument("--ios-device", help="Physical iPhone name or UDID for --physical-ios")
    run_p.add_argument("--continue-on-error", action="store_true", help="Keep running remaining suites if one fails")
    run_p.add_argument("--check-gates", action="store_true", help="Enforce calibrated CI performance regression gates and exit 1 on any failure")

    cmp_p = sub.add_parser("compare", help="Compare two stored benchmark JSON reports")
    cmp_p.add_argument("baseline", nargs="?", default=str(BASELINE_JSON), help="Baseline JSON path")
    cmp_p.add_argument("candidate", nargs="?", default=str(LOCAL_RUNS_DIR / "latest.json"), help="Candidate JSON path")
    cmp_p.add_argument("--threshold-pct", type=float, default=5.0)
    cmp_p.add_argument("--markdown", help="Write full Markdown comparison table to this path")
    cmp_p.add_argument("--json", action="store_true", help="Print full diff JSON to stdout")
    cmp_p.add_argument("--fail-on-regression", action="store_true", help="Exit 1 if any metric regresses past threshold")
    cmp_p.add_argument("--check-gates", action="store_true", help="Enforce calibrated CI performance regression gates on candidate and exit 1 on any failure")

    rep_p = sub.add_parser("report", help="Render a Markdown scorecard from a benchmark JSON file")
    rep_p.add_argument("input", nargs="?", default=str(BASELINE_JSON))
    rep_p.add_argument("--output", help="Write Markdown output to file instead of stdout")

    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    if args.command == "list":
        return cmd_list(args)
    if args.command == "run":
        return cmd_run(args)
    if args.command == "compare":
        return cmd_compare(args)
    if args.command == "report":
        return cmd_report(args)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(f"Benchmark error: {error}")
