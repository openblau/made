"""Adapters for core Swift, Notes editing, Pilot UI presentation/interaction, Web, Rendezvous, and CI build suites."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

from .common import ROOT, make_metric, round_metric, summarize_samples

CORE_SUB_SUITES = ("packets", "protocols", "files", "transport")


def run_core_suite(sub_suites: list[str]) -> dict:
    unknown = [s for s in sub_suites if s not in CORE_SUB_SUITES]
    if unknown:
        raise ValueError(f"Unknown core sub-suite(s): {', '.join(unknown)}")
    with tempfile.TemporaryDirectory(prefix="made-core-bench-") as tmp:
        out_path = Path(tmp) / "core.json"
        cmd = [
            str(ROOT / "apple/bin/benchmark-core.sh"),
            "--suite",
            ",".join(sub_suites),
            "--output",
            str(out_path),
        ]
        subprocess.run(cmd, cwd=ROOT, check=True)
        raw = json.loads(out_path.read_text(encoding="utf-8"))
        return {
            "suite": "core",
            "sub_suites": sub_suites,
            "allocation_tracking_available": raw.get("allocationTrackingAvailable", False),
            "metrics": raw.get("metrics", {}),
        }


def run_notes_suite() -> dict:
    """Run apple/bin/benchmark-notes-editing.sh and parse all latency tables into uniform metrics."""
    res = subprocess.run(
        [str(ROOT / "apple/bin/benchmark-notes-editing.sh"), "current", "all", "all"],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=True,
    )
    metrics: dict[str, dict] = {}
    current_doc = "unknown"
    parsed_rows: list[dict] = []

    doc_pattern = re.compile(r"^(small|long)\b.*:\s+(\d+)\s+UTF-16\s+units$")
    row_pattern = re.compile(
        r"^(?P<label>.+?)\s+median\s+(?P<median>[0-9.]+)\s+ms\s+"
        r"mean\s+(?P<mean>[0-9.]+)\s+ms\s+p95\s+(?P<p95>[0-9.]+)\s+ms\s+\(n=(?P<n>\d+)\)$"
    )
    for raw_line in res.stdout.splitlines():
        line = raw_line.strip()
        dm = doc_pattern.match(line)
        if dm:
            current_doc = dm.group(1)
            continue
        rm = row_pattern.match(line)
        if rm:
            raw_label = rm.group("label").strip()
            slug = re.sub(r"[^a-z0-9]+", "_", raw_label.lower()).strip("_")
            median = float(rm.group("median"))
            mean = float(rm.group("mean"))
            p95 = float(rm.group("p95"))
            count = int(rm.group("n"))
            parsed_rows.append({
                "doc": current_doc,
                "label": raw_label,
                "median_ms": median,
                "mean_ms": mean,
                "p95_ms": p95,
                "n": count,
            })
            metrics[f"notes.{current_doc}.{slug}.p50_ms"] = make_metric(
                median,
                "ms",
                "notes",
                "Notes Editing Latency",
                f"Notes {current_doc} fixture '{raw_label}' keystroke latency (median)",
                details={"p50": median, "mean": mean, "p95": p95, "samples": count},
            )
            metrics[f"notes.{current_doc}.{slug}.p95_ms"] = make_metric(
                p95,
                "ms",
                "notes",
                "Notes Editing Latency",
                f"Notes {current_doc} fixture '{raw_label}' keystroke latency (p95)",
                details={"p50": median, "mean": mean, "p95": p95, "samples": count},
            )

    return {"suite": "notes", "rows": parsed_rows, "metrics": metrics}


def run_ui_suite(*, derived_dir: Path | None = None, skip_build: bool = False) -> dict:
    """Run Pilot AppKit presentation (8 scenes) + live interaction workloads."""
    ui_derived = derived_dir or (ROOT / "apple/.build/benchmark-ui")
    ui_derived.mkdir(parents=True, exist_ok=True)
    metrics: dict[str, dict] = {}
    details: dict = {}

    with tempfile.TemporaryDirectory(prefix="made-ui-bench-") as tmp:
        tmp_path = Path(tmp)
        pres_out = tmp_path / "presentation.json"
        cmd = [
            "python3",
            str(ROOT / "apple/bin/benchmark-cockpit-presentation.py"),
            "--derived-data",
            str(ui_derived),
            "--output",
            str(pres_out),
            "--implementation",
            "appkit",
        ]
        if skip_build:
            cmd.append("--skip-build")
        subprocess.run(cmd, cwd=ROOT, check=True)
        pres = json.loads(pres_out.read_text(encoding="utf-8"))
        details["presentation"] = pres.get("summary", {})
        for scene, values in pres.get("summary", {}).items():
            slug = re.sub(r"[^a-z0-9]+", "_", scene.lower()).strip("_")
            metrics[f"ui.presentation.{slug}.mount_p50_ms"] = make_metric(
                values["mount_median_ms"],
                "ms",
                "ui",
                "Pilot UI Presentation",
                f"Pilot AppKit '{scene}' panel mount+first-layout latency (median)",
                details=values,
            )
            metrics[f"ui.presentation.{slug}.resize_p50_ms"] = make_metric(
                values["resize_median_ms"],
                "ms",
                "ui",
                "Pilot UI Presentation",
                f"Pilot AppKit '{scene}' panel width-resize layout latency (median)",
                details=values,
            )

        # Reuse the exact built PilotTests product to run interaction workloads.
        # Try full stream first; if the scripted ACP stream assertion fails in a
        # non-interactive display session, fall back to MADE_INTERACTION_SKIP_STREAM=1
        # so global mode, inspector tab, and main-actor stall metrics are still captured.
        inter_out = tmp_path / "interaction.json"
        candidates = list((ui_derived / "Build/Products").glob("PilotTests_*.xctestrun"))
        if candidates:
            xctestrun = max(candidates, key=lambda p: p.stat().st_mtime)
            import importlib.util
            import plistlib

            spec = importlib.util.spec_from_file_location("capture_pilot_scenes", ROOT / "apple/bin/capture-pilot-scenes.py")
            capture = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(capture)
            dest = f"platform=macOS,arch={os.uname().machine}"
            for skip_stream in (False, True):
                inter_out.unlink(missing_ok=True)
                cfg = plistlib.loads(xctestrun.read_bytes())
                env_map = {
                    "MADE_INTERACTION_OUTPUT": str(inter_out),
                    "TZ": "UTC",
                    "AppleLanguages": "(en)",
                    "AppleLocale": "en_US_POSIX",
                }
                if skip_stream:
                    env_map["MADE_INTERACTION_SKIP_STREAM"] = "1"
                capture.configure_targets(cfg, env_map)
                configured = xctestrun.parent / f"interaction-bench-{os.getpid()}.xctestrun"
                try:
                    configured.write_bytes(plistlib.dumps(cfg))
                    result_bundle = tmp_path / f"Interaction-{'nostream' if skip_stream else 'full'}.xcresult"
                    proc = subprocess.run(
                        [
                            "xcodebuild", "test-without-building", "-quiet",
                            "-xctestrun", str(configured),
                            "-destination", dest,
                            "-parallel-testing-enabled", "NO",
                            "-only-testing:PilotTests/PilotPresentationPerformanceTests/testInteractionWorkloads",
                            "-resultBundlePath", str(result_bundle),
                        ],
                        cwd=ROOT,
                        env={**os.environ, "DISABLE_SWIFTLINT": "1"},
                        capture_output=True,
                        text=True,
                    )
                    if proc.returncode == 0 and inter_out.is_file():
                        details["interaction_skip_stream"] = skip_stream
                        break
                finally:
                    configured.unlink(missing_ok=True)

        if inter_out.is_file():
            inter = json.loads(inter_out.read_text(encoding="utf-8"))
            details["interaction"] = inter
            for action, samples in inter.get("actionMilliseconds", {}).items():
                if not samples:
                    continue
                slug = re.sub(r"[^a-z0-9]+", "_", action.lower()).strip("_")
                stats = summarize_samples(samples)
                metrics[f"ui.interaction.{slug}_ms"] = make_metric(
                    stats["p50"],
                    "ms",
                    "ui",
                    "Pilot UI Interaction",
                    f"Pilot visible window interaction '{action}' latency",
                    details=stats,
                )
            for phase, delays in inter.get("mainActorDelayBeyond8ms", {}).items():
                if not delays:
                    continue
                slug = re.sub(r"[^a-z0-9]+", "_", phase.lower()).strip("_")
                stats = summarize_samples(delays)
                metrics[f"ui.main_actor_stall.{slug}_p95_ms"] = make_metric(
                    stats["p95"],
                    "ms",
                    "ui",
                    "Pilot Main-Actor Stalls",
                    f"Pilot main-actor heartbeat stall beyond 8 ms during '{phase}' (p95)",
                    details=stats,
                )

    return {"suite": "ui", "details": details, "metrics": metrics}


def run_web_suite(*, skip_build: bool = False) -> dict:
    with tempfile.TemporaryDirectory(prefix="made-web-bench-") as tmp:
        out_path = Path(tmp) / "web.json"
        cmd = ["node", str(ROOT / "workers/web/scripts/benchmark.mjs"), "--output", str(out_path)]
        if skip_build:
            cmd.append("--skip-build")
        subprocess.run(cmd, cwd=ROOT, check=True)
        raw = json.loads(out_path.read_text(encoding="utf-8"))
        return {
            "suite": "web",
            "details": {
                "astroBuildMs": raw.get("astroBuildMs"),
                "distTotal": raw.get("distTotal"),
                "categoryTotals": raw.get("categoryTotals"),
                "transfers": raw.get("transfers"),
                "largestFiles": raw.get("largestFiles"),
            },
            "metrics": raw.get("metrics", {}),
        }


def run_rendezvous_suite() -> dict:
    with tempfile.TemporaryDirectory(prefix="made-rendezvous-bench-") as tmp:
        out_path = Path(tmp) / "rendezvous.json"
        cmd = ["node", str(ROOT / "workers/rendezvous/scripts/benchmark.mjs"), "--output", str(out_path)]
        subprocess.run(cmd, cwd=ROOT, check=True)
        raw = json.loads(out_path.read_text(encoding="utf-8"))
        return {
            "suite": "rendezvous",
            "details": {"bundle": raw.get("bundle")},
            "metrics": raw.get("metrics", {}),
        }


def run_build_suite() -> dict:
    """Wrap apple/bin/benchmark-ci.sh into the uniform metric schema (opt-in full profile)."""
    with tempfile.TemporaryDirectory(prefix="made-ci-bench-") as tmp:
        evidence = Path(tmp) / "evidence"
        subprocess.run([str(ROOT / "apple/bin/benchmark-ci.sh"), str(evidence)], cwd=ROOT, check=True)
        metrics: dict[str, dict] = {}
        totals_file = evidence / "totals.tsv"
        rows = []
        if totals_file.is_file():
            lines = totals_file.read_text(encoding="utf-8").splitlines()
            for line in lines[1:]:
                parts = line.split("\t")
                if len(parts) >= 7:
                    phase, invocations, swift_c, c_c, units, wall_s, failures = parts[:7]
                    rows.append({
                        "phase": phase,
                        "invocations": int(invocations),
                        "swift_compile": int(swift_c),
                        "compile_c": int(c_c),
                        "compile_units": int(units),
                        "wall_seconds": float(wall_s),
                        "failures": int(failures),
                    })
                    metrics[f"build.apple_ci.{phase}_wall_s"] = make_metric(
                        float(wall_s),
                        "s",
                        "build",
                        "Apple CI Build & Test",
                        f"Clean Apple CI '{phase}' phase xcodebuild wall time",
                        details={"compile_units": int(units), "swift_compile": int(swift_c), "compile_c": int(c_c)},
                    )
                    metrics[f"build.apple_ci.{phase}_compile_units"] = make_metric(
                        float(units),
                        "count",
                        "build",
                        "Apple CI Build & Test",
                        f"Clean Apple CI '{phase}' phase total compile units",
                    )
        return {"suite": "build", "details": {"totals": rows}, "metrics": metrics}
