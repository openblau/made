"""Baseline comparison/diff engine and Markdown scorecard generator."""

from __future__ import annotations

from collections import defaultdict

from .common import format_bytes, format_metric_value, round_metric

# Calibrated CI performance regression gates (hard ceilings / floors).
# Each tuple is (metric_key, comparator, threshold, unit, suite, description).
PERFORMANCE_GATES: tuple[tuple[str, str, float, str, str, str], ...] = (
    (
        "transport.drone.window_update_amplification_pct",
        "<=",
        10.0,
        "%",
        "transport",
        "Coalesced .windowUpdate return frames as % of 100 small .output chunks (baseline 100%)",
    ),
    (
        "transport.drone.rtt_input_under_bulk_flood_p95_ms",
        "<=",
        5.0,
        "ms",
        "transport",
        "Interactive .input p95 RTT under concurrent bulk .transferChunk flood (target <= 2.0 ms, CI headroom 5.0 ms)",
    ),
    (
        "transport.drone.rtt_exec_input_under_bulk_flood_p95_ms",
        "<=",
        5.0,
        "ms",
        "transport",
        "Warm .execInput p95 RTT under concurrent bulk .transferChunk flood (target <= 2.0 ms, CI headroom 5.0 ms)",
    ),
    (
        "transport.drone.bulk_32mib_mbps",
        ">=",
        150.0,
        "MB/s",
        "transport",
        "Live loopback 32 MiB pipelined bulk throughput floor (baseline 116.8 MB/s)",
    ),
    (
        "transport.drone.scrubber_utf8_to_ascii_ratio",
        "<=",
        1.8,
        "x",
        "transport",
        "DroneSecretScrubber clean 64 KiB UTF-8 / ASCII latency ratio (baseline 4.3x-4.9x)",
    ),
    (
        "transport.drone.reconnect_failover_loopback_ms",
        "<=",
        1500.0,
        "ms",
        "transport",
        "Live loopback drop -> reconnect & authenticated .heartbeat echo recovery ceiling",
    ),
    (
        "packets.drone.negotiated.transfer_read_256kb_text",
        "<=",
        2048.0,
        "bytes",
        "packets",
        "Negotiated transfer.v2 binary+LZFSE 256 KiB text .readData ceiling (baseline 349,698 B)",
    ),
    (
        "packets.drone.negotiated.exec_output_64kb_text",
        "<=",
        2048.0,
        "bytes",
        "packets",
        "Negotiated binary.v1+LZ4 64 KiB text .execOutput ceiling (baseline 65,594 B)",
    ),
    (
        "packets.framelink.annotation_5000pts",
        "<=",
        15000.0,
        "bytes",
        "packets",
        "FrameLink LZFSE 5,000-point PencilKit annotation ceiling (baseline 105,873 B)",
    ),
    (
        "packets.framelink.dashboard_actions_20",
        "<=",
        1200.0,
        "bytes",
        "packets",
        "FrameLink LZFSE 20-run Actions dashboard envelope ceiling (baseline 6,352 B)",
    ),
    (
        "packets.session_30m.drone_coding_kb",
        "<=",
        4096.0,
        "KB",
        "packets",
        "Weighted 30-min bidirectional Drone coding session wire budget ceiling",
    ),
)


def check_gates(report: dict, *, require_all: bool = False) -> dict:
    """Evaluate calibrated CI performance regression gates against a benchmark report."""
    metrics: dict[str, dict] = report.get("metrics") or {}
    suites_present = set(report.get("suites_run") or [])
    for entry in metrics.values():
        suite_name = entry.get("suite")
        if suite_name:
            suites_present.add(suite_name)

    results: list[dict] = []
    passed_count = 0
    failed_count = 0
    missing_count = 0
    skipped_count = 0

    for key, op, threshold, unit, suite, description in PERFORMANCE_GATES:
        entry = metrics.get(key)
        if entry is None:
            if require_all or not suites_present or suite in suites_present:
                status = "MISSING"
                missing_count += 1
            else:
                status = "SKIP"
                skipped_count += 1
            results.append({
                "key": key,
                "suite": suite,
                "op": op,
                "threshold": threshold,
                "unit": unit,
                "observed": None,
                "status": status,
                "description": description,
            })
            continue

        observed = float(entry["value"])
        ok = (observed <= threshold) if op == "<=" else (observed >= threshold)
        status = "PASS" if ok else "FAIL"
        if ok:
            passed_count += 1
        else:
            failed_count += 1
        results.append({
            "key": key,
            "suite": suite,
            "op": op,
            "threshold": threshold,
            "unit": unit,
            "observed": round_metric(observed),
            "status": status,
            "description": description,
        })

    return {
        "passed": failed_count == 0 and missing_count == 0,
        "summary": {
            "total": len(results),
            "passed": passed_count,
            "failed": failed_count,
            "missing": missing_count,
            "skipped": skipped_count,
        },
        "results": results,
    }


def format_gates_markdown(gate_report: dict) -> str:
    s = gate_report["summary"]
    status_label = "PASS" if gate_report["passed"] else "FAIL"
    lines = [
        "## Performance Regression Gates",
        "",
        f"- Overall: **{status_label}** ({s['passed']} passed, {s['failed']} failed, "
        f"{s['missing']} missing, {s['skipped']} skipped)",
        "",
        "| Metric | Observed | Gate | Status |",
        "| --- | ---: | ---: | --- |",
    ]
    for row in gate_report["results"]:
        obs = "missing" if row["observed"] is None else format_metric_value(row["observed"], row["unit"])
        lim = f"{row['op']} {format_metric_value(row['threshold'], row['unit'])}"
        lines.append(f"| `{row['key']}` | {obs} | {lim} | **{row['status']}** |")
    lines.append("")
    return "\n".join(lines)


def _detail_delta(b_details: dict, c_details: dict, field: str) -> dict | None:
    b_raw = b_details.get(field)
    c_raw = c_details.get(field)
    if isinstance(b_raw, bool) or isinstance(c_raw, bool):
        return None
    if not isinstance(b_raw, (int, float)) or not isinstance(c_raw, (int, float)):
        return None
    b_val = float(b_raw)
    c_val = float(c_raw)
    delta = c_val - b_val
    if abs(b_val) > 1e-12:
        delta_pct = (delta / abs(b_val)) * 100.0
    else:
        delta_pct = 0.0 if abs(c_val) <= 1e-12 else 100.0
    return {
        "baseline": round_metric(b_val),
        "candidate": round_metric(c_val),
        "delta": round_metric(delta),
        "delta_pct": round_metric(delta_pct),
    }


def _max_load_avg(env: dict) -> float | None:
    values: list[float] = []
    for key in ("load_avg_before", "load_avg_after"):
        raw = env.get(key)
        if isinstance(raw, (list, tuple)):
            for item in raw:
                if not isinstance(item, bool) and isinstance(item, (int, float)):
                    values.append(float(item))
        elif not isinstance(raw, bool) and isinstance(raw, (int, float)):
            values.append(float(raw))
    return max(values) if values else None


def _environment_warnings(
    baseline_env: dict,
    candidate_env: dict,
    *,
    high_load_threshold: float = 8.0,
) -> list[str]:
    warnings: list[str] = []
    for label, env in (("baseline", baseline_env), ("candidate", candidate_env)):
        peak = _max_load_avg(env)
        if peak is not None and peak > high_load_threshold:
            before = env.get("load_avg_before")
            after = env.get("load_avg_after")
            warnings.append(
                f"High host load during {label} run (peak load average {peak:.2f} > "
                f"{high_load_threshold:.1f}; before={before}, after={after}) — "
                "wall-clock timings may include scheduler contention."
            )

    hw_fields = [
        ("hardware_model", "model"),
        ("cpu", "CPU"),
        ("cpu_cores", "cores"),
        ("architecture", "arch"),
        ("memory_bytes", "RAM"),
    ]
    hw_diffs: list[str] = []
    for key, display in hw_fields:
        b_val = baseline_env.get(key)
        c_val = candidate_env.get(key)
        if b_val in (None, "", "unknown", 0) or c_val in (None, "", "unknown", 0):
            continue
        if b_val != c_val:
            if key == "memory_bytes":
                hw_diffs.append(f"{display}: {format_bytes(b_val)} vs {format_bytes(c_val)}")
            else:
                hw_diffs.append(f"{display}: `{b_val}` vs `{c_val}`")
    if hw_diffs:
        warnings.append(f"Hardware differs between baseline and candidate ({'; '.join(hw_diffs)}).")

    os_diffs: list[str] = []
    for key, display in (("macos_version", "macOS"), ("macos_build", "build")):
        b_val = baseline_env.get(key)
        c_val = candidate_env.get(key)
        if b_val in (None, "", "unknown") or c_val in (None, "", "unknown"):
            continue
        if b_val != c_val:
            os_diffs.append(f"{display}: `{b_val}` vs `{c_val}`")
    if os_diffs:
        warnings.append(f"OS differs between baseline and candidate ({'; '.join(os_diffs)}).")

    return warnings


def _format_row_metadata(row: dict) -> str:
    meta = row.get("metadata") or {}
    parts: list[str] = []
    alloc = meta.get("allocations_per_op")
    if isinstance(alloc, dict) and (alloc.get("baseline", 0) > 0 or alloc.get("candidate", 0) > 0):
        sign = "+" if alloc["delta_pct"] > 0 else ""
        parts.append(
            f"allocs {alloc['baseline']:,.0f} -> {alloc['candidate']:,.0f} ({sign}{alloc['delta_pct']:.1f}%)"
        )
    cpu = meta.get("cpu_mean")
    if isinstance(cpu, dict) and (cpu.get("baseline", 0) > 0 or cpu.get("candidate", 0) > 0):
        sign = "+" if cpu["delta_pct"] > 0 else ""
        unit = row.get("unit", "")
        unit_suffix = f" {unit}" if unit in {"ms", "us", "s"} else ""
        parts.append(
            f"cpu {cpu['baseline']:,.2f} -> {cpu['candidate']:,.2f}{unit_suffix} ({sign}{cpu['delta_pct']:.1f}%)"
        )
    return "; ".join(parts)


def compare_reports(baseline: dict, candidate: dict, *, threshold_pct: float = 5.0) -> dict:
    base_metrics = baseline.get("metrics", {})
    cand_metrics = candidate.get("metrics", {})
    all_keys = sorted(set(base_metrics) | set(cand_metrics))

    rows: list[dict] = []
    improved: list[dict] = []
    regressed: list[dict] = []
    unchanged = 0
    added: list[str] = []
    removed: list[str] = []

    for key in all_keys:
        if key not in base_metrics:
            added.append(key)
            continue
        if key not in cand_metrics:
            removed.append(key)
            continue
        b = base_metrics[key]
        c = cand_metrics[key]
        b_val = float(b["value"])
        c_val = float(c["value"])
        delta = c_val - b_val
        if abs(b_val) > 1e-12:
            delta_pct = (delta / abs(b_val)) * 100.0
        else:
            delta_pct = 0.0 if abs(c_val) <= 1e-12 else 100.0

        direction = c.get("direction", b.get("direction", "lower_is_better"))
        if abs(delta_pct) < threshold_pct:
            status = "unchanged"
            unchanged += 1
        else:
            is_better = (delta < 0) if direction == "lower_is_better" else (delta > 0)
            status = "improved" if is_better else "regressed"

        row: dict = {
            "key": key,
            "suite": c.get("suite", b.get("suite", "")),
            "category": c.get("category", b.get("category", "")),
            "unit": c.get("unit", b.get("unit", "")),
            "direction": direction,
            "baseline": round_metric(b_val),
            "candidate": round_metric(c_val),
            "delta": round_metric(delta),
            "delta_pct": round_metric(delta_pct),
            "status": status,
        }
        b_details = b.get("details") or {}
        c_details = c.get("details") or {}
        row_meta: dict[str, dict] = {}
        for field in ("allocations_per_op", "cpu_mean"):
            sub_delta = _detail_delta(b_details, c_details, field)
            if sub_delta is not None:
                row_meta[field] = sub_delta
        if row_meta:
            row["metadata"] = row_meta

        rows.append(row)
        if status == "improved":
            improved.append(row)
        elif status == "regressed":
            regressed.append(row)

    improved.sort(key=lambda r: abs(r["delta_pct"]), reverse=True)
    regressed.sort(key=lambda r: abs(r["delta_pct"]), reverse=True)

    baseline_env = baseline.get("environment") or {}
    candidate_env = candidate.get("environment") or {}
    env_warnings = _environment_warnings(baseline_env, candidate_env)

    return {
        "threshold_pct": threshold_pct,
        "baseline_rev": baseline_env.get("git_short_revision", "unknown"),
        "candidate_rev": candidate_env.get("git_short_revision", "unknown"),
        "environment_warnings": env_warnings,
        "summary": {
            "compared": len(rows),
            "improved": len(improved),
            "regressed": len(regressed),
            "unchanged": unchanged,
            "added": len(added),
            "removed": len(removed),
        },
        "top_improvements": improved[:15],
        "top_regressions": regressed[:15],
        "added": added,
        "removed": removed,
        "rows": rows,
    }


def render_comparison_markdown(diff: dict) -> str:
    s = diff["summary"]
    lines = [
        "# Benchmark Comparison",
        "",
        f"- Baseline: `{diff['baseline_rev']}`",
        f"- Candidate: `{diff['candidate_rev']}`",
        f"- Significance threshold: `±{diff['threshold_pct']:.1f}%`",
        f"- Summary: **{s['improved']} improved**, **{s['regressed']} regressed**, "
        f"{s['unchanged']} unchanged ({s['compared']} compared; {s['added']} added, {s['removed']} removed)",
        "",
    ]

    warnings = diff.get("environment_warnings") or []
    if warnings:
        lines.append("> [!WARNING]")
        lines.append("> **Environment / Host Load Warnings**")
        for warning in warnings:
            lines.append(f"> - {warning}")
        lines.append("")

    def append_table(title: str, items: list[dict]) -> None:
        if not items:
            return
        has_meta = any(_format_row_metadata(row) for row in items)
        if has_meta:
            lines.extend([
                f"## {title}",
                "",
                "| Metric | Baseline | Candidate | Delta | Change | Alloc / CPU |",
                "| --- | ---: | ---: | ---: | ---: | --- |",
            ])
        else:
            lines.extend([
                f"## {title}",
                "",
                "| Metric | Baseline | Candidate | Delta | Change |",
                "| --- | ---: | ---: | ---: | ---: |",
            ])
        for row in items:
            sign = "+" if row["delta"] > 0 else ""
            pct_sign = "+" if row["delta_pct"] > 0 else ""
            base_line = (
                f"| `{row['key']}` | {format_metric_value(row['baseline'], row['unit'])} "
                f"| {format_metric_value(row['candidate'], row['unit'])} "
                f"| {sign}{row['delta']:,.2f} {row['unit']} | **{pct_sign}{row['delta_pct']:.1f}%** |"
            )
            if has_meta:
                lines.append(f"{base_line} {_format_row_metadata(row)} |")
            else:
                lines.append(base_line)
        lines.append("")

    append_table("Top Improvements", diff["top_improvements"])
    append_table("Top Regressions", diff["top_regressions"])

    by_suite: dict[str, list[dict]] = defaultdict(list)
    for row in diff["rows"]:
        by_suite[row["suite"]].append(row)

    lines.append("## All Compared Metrics")
    lines.append("")
    for suite in sorted(by_suite):
        suite_rows = by_suite[suite]
        has_meta = any(_format_row_metadata(row) for row in suite_rows)
        if has_meta:
            lines.extend([
                f"### `{suite}`",
                "",
                "| Metric | Baseline | Candidate | Change | Status | Alloc / CPU |",
                "| --- | ---: | ---: | ---: | --- | --- |",
            ])
        else:
            lines.extend([
                f"### `{suite}`",
                "",
                "| Metric | Baseline | Candidate | Change | Status |",
                "| --- | ---: | ---: | ---: | --- |",
            ])
        for row in suite_rows:
            pct_sign = "+" if row["delta_pct"] > 0 else ""
            base_line = (
                f"| `{row['key']}` | {format_metric_value(row['baseline'], row['unit'])} "
                f"| {format_metric_value(row['candidate'], row['unit'])} "
                f"| {pct_sign}{row['delta_pct']:.1f}% | {row['status']} |"
            )
            if has_meta:
                lines.append(f"{base_line} {_format_row_metadata(row)} |")
            else:
                lines.append(base_line)
        lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def _highlight_hotspots(metrics: dict[str, dict]) -> list[tuple[str, str, str]]:
    """Surface high-leverage optimization targets directly from measured numbers."""
    findings: list[tuple[str, str, str]] = []

    def get(key: str) -> dict | None:
        return metrics.get(key)

    if (m := get("artifacts.pilot.bundle_total_bytes")) is not None:
        parts = []
        if (cef := get("artifacts.pilot.cef_lproj_locales_bytes")):
            parts.append(f"CEF `.lproj` locales: {format_bytes(cef['value'])}")
        if (ap := get("artifacts.pilot.airplay_sources_bytes")):
            parts.append(f"embedded AirPlay sources (`openssl.tar.gz`): {format_bytes(ap['value'])}")
        if (usdz := get("artifacts.pilot.usdz_models_bytes")):
            parts.append(f"12 uncompressed `.usdz` models: {format_bytes(usdz['value'])}")
        if (const := get("artifacts.pilot.main_macho_const_section_bytes")):
            parts.append(f"Pilot `__TEXT,__const`: {format_bytes(const['value'])}")
        if (cred := get("artifacts.pilot.cef_credits_html_bytes")):
            parts.append(f"uncompressed `CREDITS.html`: {format_bytes(cred['value'])}")
        findings.append((
            "Pilot.app Bundle Size",
            format_bytes(m["value"]),
            "; ".join(parts) if parts else "Full macOS app bundle footprint.",
        ))

    if (m := get("packets.activitykit.actions_worst_utf8")) is not None and m["value"] > 4096:
        findings.append((
            "ActivityKit 4 KB Hard Limit Overflow (UTF-8)",
            f"{int(m['value']):,} B (> 4,096 B)",
            "`DashboardBound.string` clamps by grapheme count rather than UTF-8 bytes; emoji/CJK runs exceed Apple's 4,096 B ActivityKit limit.",
        ))

    if (m := get("packets.peersync.mouse_move")) is not None:
        bw = get("packets.bandwidth.trackpad_125hz_kbps")
        bw_note = f" ({bw['value']:.1f} KB/s @ 125 Hz)" if bw else ""
        findings.append((
            "PeerSync Trackpad Wire Bloat",
            f"{int(m['value'])} B / event{bw_note}",
            "Double-JSON + base64 wrapping expands 8 B of `(dx, dy)` floats by >3,000% on the 125 Hz Walkie trackpad channel.",
        ))

    if (m := get("packets.drone.pty_output_64kb")) is not None:
        overhead = m.get("details", {}).get("overhead_pct", 33.6)
        findings.append((
            "Drone Binary-in-JSON Base64 Overhead",
            f"{int(m['value']):,} B (+{overhead:.1f}%)",
            "64 KiB PTY chunks and 512 KiB tool file reads pay +33.6% wire expansion from base64 inside JSON envelopes.",
        ))

    if (m := get("protocols.replay_window.w4096_advancing_us")) is not None:
        findings.append((
            "ReplayWindow O(W) Set.filter Hot Path",
            f"{m['value']:.2f} us / packet",
            "`ReplayWindow(size: 4096)` copies and filters a `Set<UInt64>` on every advancing packet across FrameLink, PeerSync, SecureChannel, and Drone; an RFC 6479 bitmask cuts this to O(1).",
        ))

    if (m := get("protocols.drone_job_store.persist_50_chunks_ms")) is not None:
        per_chunk = m.get("details", {}).get("ms_per_chunk", 0)
        findings.append((
            "DroneJobStore O(N^2) JSON + fsync",
            f"{m['value']:.2f} ms / 50 chunks ({per_chunk:.2f} ms/chunk)",
            "`appendOutput` re-encodes the full job JSON and calls `fsync()` on every single output chunk.",
        ))

    if (m := get("files.fuzzy_search.200k_single_char_ms")) is not None:
        findings.append((
            "FileFinder 200k Single-Char & Multi-Term Latency",
            f"{m['value']:.1f} ms (1-char)",
            "Broad single-character queries at the 200k-file ceiling exceed 1 s; multi-term queries take ~600 ms.",
        ))

    if (m := get("files.redaction.output_clean_64kb_ms")) is not None:
        findings.append((
            "Agent Output Redaction Cost on Clean Text",
            f"{m['value']:.1f} ms / 64 KiB clean",
            "`redactOutput` spends tens of milliseconds scanning 64 KiB logs containing zero secrets; a fast byte/substring pre-check can skip regex passes.",
        ))

    if (m := get("web.transfer.full_scroll_dark_brotli_bytes")) is not None:
        png = get("web.media.cockpit_screenshots_raw_bytes")
        dead = get("web.js.unreferenced_raw_bytes")
        html = get("web.html.page_raw_bytes")
        notes = []
        if png:
            notes.append(f"20 PNG screenshots = {format_bytes(png['value'])} (WebP/AVIF candidate)")
        if html:
            svg_pct = html.get("details", {}).get("inline_svg_share_pct", 0)
            notes.append(f"inline QR SVGs are {svg_pct:.0f}% of HTML")
        if dead:
            notes.append(f"dead unreferenced React JS = {format_bytes(dead['value'])}")
        findings.append((
            "Web Full-Scroll Transfer & Media Footprint",
            f"{format_bytes(m['value'])} Brotli",
            "; ".join(notes),
        ))

    return findings


def render_report_markdown(report: dict) -> str:
    env = report.get("environment", {})
    metrics: dict[str, dict] = report.get("metrics", {})
    suites_run = report.get("suites_run", [])

    mem_gib = env.get("memory_bytes", 0) / (1024 ** 3)
    lines = [
        "# Full Project Performance Benchmark Baseline",
        "",
        "Generated by `python3 bin/benchmark.py` and backed by raw structured data in",
        "[baseline.json](full-benchmark/baseline.json). Rerun at any time and diff against",
        "this baseline while optimizing:",
        "",
        "```bash",
        "# Fast loop (~15-30s): artifacts, packets, protocols, files, notes, web, rendezvous",
        "bun run benchmark:fast",
        "",
        "# Standard full suite (adds macOS / iOS / iPadOS / watchOS / Drone cold starts + Pilot UI)",
        "bun run benchmark",
        "",
        "# Compare any new run against the stored baseline",
        "python3 bin/benchmark.py compare docs/benchmarks/full-benchmark/baseline.json .build/benchmarks/latest.json",
        "",
        "# Refresh the checked-in baseline after landing optimizations",
        "bun run benchmark:baseline",
        "```",
        "",
        "## Environment & Scope",
        "",
        f"- **Recorded (UTC)**: `{env.get('timestamp_utc', 'unknown')}`",
        f"- **Revision**: `{env.get('git_revision', 'unknown')}` (`{env.get('git_branch', 'unknown')}`"
        + (", dirty worktree" if env.get("git_dirty") else ", clean") + ")",
        f"- **Hardware**: `{env.get('hardware_model', 'unknown')}` — {env.get('cpu', 'unknown')} "
        f"({env.get('cpu_cores', 0)} cores, {mem_gib:.0f} GiB RAM, `{env.get('architecture', 'unknown')}`)",
        f"- **OS / Xcode / Swift**: macOS `{env.get('macos_version', 'unknown')}` (`{env.get('macos_build', 'unknown')}`), "
        f"`{env.get('xcode', 'unknown')}`, `{env.get('swift', 'unknown')}`",
        f"- **Web / Workers**: Bun `{env.get('bun', 'unknown')}`, Node `{env.get('node', 'unknown')}`, Python `{env.get('python', 'unknown')}`",
        f"- **Suites executed**: {', '.join(f'`{s}`' for s in suites_run)}",
        f"- **Total metrics captured**: **{len(metrics)}**",
        f"- **Host load average (before -> after)**: `{env.get('load_avg_before')}` -> `{env.get('load_avg_after')}`",
        "",
    ]

    hotspots = _highlight_hotspots(metrics)
    if hotspots:
        lines.extend([
            "## Priority Optimization Opportunities (From Measured Baseline)",
            "",
            "| Area | Measured Baseline | Why It Matters |",
            "| --- | ---: | --- |",
        ])
        for area, measured, note in hotspots:
            lines.append(f"| **{area}** | `{measured}` | {note} |")
        lines.append("")

    suite_order = [
        "coldstart", "artifacts", "packets", "protocols", "transport",
        "files", "notes", "ui", "web", "rendezvous", "build",
    ]
    suite_titles = {
        "coldstart": "1. Cold Start (macOS, iOS, iPadOS, watchOS, Drone)",
        "artifacts": "2. Bundle, Binary, Framework & Resource Sizes",
        "packets": "3. Wire Packet Sizes, Protocol Overhead, Bandwidth & ActivityKit 4 KB Audit",
        "protocols": "4. Protocol, Crypto, Serialization & Storage Throughput",
        "transport": "5. Live Loopback DroneLANTransport Throughput, Loaded RTT, Scrubber & Failover",
        "files": "6. File Loading, Indexing, Fuzzy Search, Parsing, Redaction & Git",
        "notes": "7. Notes Editor Keystroke & Layout Latency",
        "ui": "8. Pilot AppKit UI Presentation, Interaction & Main-Actor Stalls",
        "web": "9. Web Landing Page (`workers/web`) Assets, Compression & Transfer Budgets",
        "rendezvous": "10. Rendezvous Worker & Durable Objects (`workers/rendezvous`)",
        "build": "11. Apple CI Clean Build & Test Reuse",
    }

    grouped: dict[str, dict[str, list[tuple[str, dict]]]] = defaultdict(lambda: defaultdict(list))
    for key in sorted(metrics):
        entry = metrics[key]
        grouped[entry.get("suite", "other")][entry.get("category", "General")].append((key, entry))

    ordered_suites = [s for s in suite_order if s in grouped] + [s for s in sorted(grouped) if s not in suite_order]

    for suite in ordered_suites:
        lines.append(f"## {suite_titles.get(suite, suite.title())}")
        lines.append("")
        for category in sorted(grouped[suite]):
            lines.append(f"### {category}")
            lines.append("")
            lines.append("| Metric Key | Value | Key Details |")
            lines.append("| --- | ---: | --- |")
            for key, entry in grouped[suite][category]:
                val_str = format_metric_value(entry["value"], entry["unit"])
                detail_str = _compact_details(entry)
                lines.append(f"| `{key}` | {val_str} | {detail_str} |")
            lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def _compact_details(entry: dict) -> str:
    d = entry.get("details") or {}
    bits: list[str] = []
    if "p95" in d and entry["unit"] in {"ms", "us"}:
        bits.append(f"p95 {d['p95']:.2f} {entry['unit']}")
    if "cpu_mean" in d and d["cpu_mean"] > 0 and entry["unit"] in {"ms", "us"}:
        bits.append(f"cpu {d['cpu_mean']:.2f} {entry['unit']}")
    if "throughput_mb_s" in d and d["throughput_mb_s"]:
        bits.append(f"{d['throughput_mb_s']:.1f} MB/s")
    if "allocations_per_op" in d and d["allocations_per_op"] > 0:
        bits.append(f"{d['allocations_per_op']:,.0f} allocs/op")
    if "overhead_pct" in d and "payload_bytes" in d:
        bits.append(f"payload {d['payload_bytes']:,} B, overhead +{d['overhead_pct']:.1f}%")
    if "zlib_savings_pct" in d:
        bits.append(f"zlib -{d['zlib_savings_pct']:.0f}%")
    if "exceeds_4096_limit" in d:
        flag = "EXCEEDS 4 KB LIMIT" if d["exceeds_4096_limit"] else f"{d.get('utilization_pct', 0):.1f}% of 4 KB"
        bits.append(flag)
    if "budget_utilization_pct" in d:
        bits.append(f"{d['budget_utilization_pct']:.1f}% of budget")
    if "gzip" in d and "brotli" in d and entry["unit"] == "bytes":
        bits.append(f"gzip {format_bytes(d['gzip'])}, br {format_bytes(d['brotli'])}")
    if "inline_svg_share_pct" in d:
        bits.append(f"{d['inline_svg_count']} inline SVGs ({d['inline_svg_share_pct']:.1f}% of HTML)")
    if "simulator" in d:
        bits.append(d["simulator"])
    if "physical_device" in d:
        bits.append(d["physical_device"])
    if "openssl_tar_gz_bytes" in d and d["openssl_tar_gz_bytes"]:
        bits.append(f"openssl.tar.gz {format_bytes(d['openssl_tar_gz_bytes'])}")
    if "lproj_count" in d and d["lproj_count"]:
        bits.append(f"{d['lproj_count']} `.lproj` dirs")
    if not bits:
        return entry.get("description", "")
    return "; ".join(bits)
