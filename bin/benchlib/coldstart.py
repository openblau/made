"""Cold-start benchmarks across Pilot (macOS), Walkie (iOS), Copilot (iPadOS), Wingman (watchOS), and Drone."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import tempfile
import time
import uuid

from .artifacts import ensure_ci_apple_products, locate_built_products
from .common import ROOT, make_metric, round_metric, summarize_samples


def _wait_for_json(path: Path, timeout_s: float = 25.0) -> dict | None:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if path.is_file() and path.stat().st_size > 10:
            try:
                return json.loads(path.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError):
                pass
        time.sleep(0.05)
    return None


def _select_simulator(prefix: str, env_var: str | None = None) -> tuple[str, str] | None:
    explicit = os.environ.get(env_var) if env_var else None
    result = subprocess.run(
        ["xcrun", "simctl", "list", "devices", "available", "--json"],
        text=True,
        capture_output=True,
    )
    if result.returncode != 0:
        return None
    data = json.loads(result.stdout)
    candidates: list[dict] = []
    for runtime_devices in data.get("devices", {}).values():
        for dev in runtime_devices:
            if not dev.get("isAvailable"):
                continue
            if explicit and dev.get("udid") == explicit:
                return (dev["udid"], dev["name"])
            if dev.get("name", "").startswith(prefix):
                candidates.append(dev)
    if not candidates:
        return None
    booted = [d for d in candidates if d.get("state") == "Booted"]
    chosen = booted[0] if booted else candidates[0]
    return (chosen["udid"], chosen["name"])


def _ensure_simulator_booted(udid: str) -> bool:
    boot = subprocess.run(["xcrun", "simctl", "boot", udid], capture_output=True, text=True)
    if boot.returncode != 0 and "Unable to boot device in current state: Booted" not in (boot.stderr or ""):
        return False
    status = subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], capture_output=True, text=True, timeout=120)
    return status.returncode == 0


def _record_probe_metrics(
    metrics: dict[str, dict],
    prefix: str,
    category: str,
    label: str,
    runs: list[dict],
    extra_meta: dict | None = None,
) -> None:
    if not runs:
        return
    meta = extra_meta or {}
    totals = [r["totalColdStartMilliseconds"] for r in runs]
    pre_mains = [r["preMainMilliseconds"] for r in runs]
    since_entry_totals = [
        float(r["sinceEntryMilliseconds"]["first_frame"])
        for r in runs
        if isinstance(r.get("sinceEntryMilliseconds"), dict)
        and "first_frame" in r["sinceEntryMilliseconds"]
    ]
    dyld_counts = [float(r["dyldImageCount"]) for r in runs]
    residents = [float(r["residentBytes"]) for r in runs if r.get("residentBytes", 0) > 0]
    footprints = [float(r["physicalFootprintBytes"]) for r in runs if r.get("physicalFootprintBytes", 0) > 0]

    total_stats = summarize_samples(totals)
    pre_stats = summarize_samples(pre_mains)

    metrics[f"{prefix}.total_ms"] = make_metric(
        total_stats["p50"],
        "ms",
        "coldstart",
        category,
        f"{label} cold start (kernel process exec -> first frame)",
        details={**total_stats, **meta},
    )
    metrics[f"{prefix}.pre_main_ms"] = make_metric(
        pre_stats["p50"],
        "ms",
        "coldstart",
        category,
        f"{label} pre-main time (kernel exec -> Swift entry / dyld load)",
        details={**pre_stats, **meta},
    )
    if since_entry_totals:
        se_stats = summarize_samples(since_entry_totals)
        metrics[f"{prefix}.since_entry_total_ms"] = make_metric(
            se_stats["p50"],
            "ms",
            "coldstart",
            category,
            f"{label} post-dyld startup time (Swift entry -> first frame)",
            details={**se_stats, **meta},
        )

    milestone_keys = sorted({k for r in runs for k in r.get("milestonesMilliseconds", {})})
    for mkey in milestone_keys:
        if mkey in {"entry", "first_frame"}:
            continue
        vals = [r["milestonesMilliseconds"][mkey] for r in runs if mkey in r.get("milestonesMilliseconds", {})]
        if vals:
            mstats = summarize_samples(vals)
            metrics[f"{prefix}.{mkey}_ms"] = make_metric(
                mstats["p50"],
                "ms",
                "coldstart",
                category,
                f"{label} time from kernel exec to '{mkey}'",
                details=mstats,
            )

    if dyld_counts:
        metrics[f"{prefix}.dyld_images"] = make_metric(
            summarize_samples(dyld_counts)["p50"],
            "images",
            "coldstart",
            category,
            f"{label} dynamic library image count loaded at first frame",
        )
    if residents:
        rstats = summarize_samples(residents)
        metrics[f"{prefix}.resident_bytes"] = make_metric(
            rstats["p50"],
            "bytes",
            "coldstart",
            category,
            f"{label} resident memory (RSS) at first frame",
            details=rstats,
        )
    if footprints:
        fstats = summarize_samples(footprints)
        metrics[f"{prefix}.phys_footprint_bytes"] = make_metric(
            fstats["p50"],
            "bytes",
            "coldstart",
            category,
            f"{label} physical memory footprint (Jetsam metric) at first frame",
            details=fstats,
        )


def benchmark_pilot_coldstart(app_path: Path, iterations: int) -> tuple[list[dict], dict]:
    binary = app_path / "Contents/MacOS/Pilot"
    if not binary.is_file():
        return ([], {"skipped": f"Pilot executable not found at {binary}"})

    runs: list[dict] = []
    with tempfile.TemporaryDirectory(prefix="made-pilot-cs-") as tmp:
        tmp_path = Path(tmp)
        for idx in range(iterations + 1):  # 1 warmup + N measured
            out_file = tmp_path / f"run-{idx}.json"
            env = dict(os.environ)
            env["MADE_STARTUP_METRICS_OUTPUT"] = str(out_file)
            env["MADE_STARTUP_EXIT_AFTER_FIRST_FRAME"] = "1"
            env["MADE_STARTUP_LAUNCH_EPOCH"] = f"{time.time():.6f}"
            proc = subprocess.Popen(
                [str(binary), "--cockpit-fixture", "-allowMultipleInstances", "YES"],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                report = _wait_for_json(out_file, timeout_s=25.0)
                try:
                    proc.wait(timeout=5.0)
                except subprocess.TimeoutExpired:
                    proc.terminate()
                    try:
                        proc.wait(timeout=3.0)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                if report and idx > 0:
                    runs.append(report)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
            time.sleep(0.15)
    return (runs, {"app_path": str(app_path), "mode": "cockpit-fixture"})


def benchmark_simulator_coldstart(
    *,
    app_path: Path,
    bundle_id: str,
    device_prefix: str,
    env_var: str | None,
    iterations: int,
    extra_args: list[str] | None = None,
) -> tuple[list[dict], dict]:
    if not app_path.exists():
        return ([], {"skipped": f"App bundle not found at {app_path}"})
    selected = _select_simulator(device_prefix, env_var=env_var)
    if not selected:
        return ([], {"skipped": f"No available simulator matching '{device_prefix}'"})
    udid, device_name = selected
    if not _ensure_simulator_booted(udid):
        return ([], {"skipped": f"Failed to boot simulator {device_name} ({udid})"})

    subprocess.run(["xcrun", "simctl", "uninstall", udid, bundle_id], capture_output=True, text=True, timeout=60)
    install = subprocess.run(["xcrun", "simctl", "install", udid, str(app_path)], capture_output=True, text=True, timeout=120)
    if install.returncode != 0:
        return ([], {"skipped": f"simctl install failed: {install.stderr.strip()}"})

    runs: list[dict] = []
    with tempfile.TemporaryDirectory(prefix="made-sim-cs-") as tmp:
        tmp_path = Path(tmp)
        for idx in range(iterations + 1):
            subprocess.run(["xcrun", "simctl", "terminate", udid, bundle_id], capture_output=True)
            time.sleep(0.25)
            out_file = tmp_path / f"run-{idx}.json"
            out_file.unlink(missing_ok=True)
            env = dict(os.environ)
            env["SIMCTL_CHILD_MADE_STARTUP_METRICS_OUTPUT"] = str(out_file)
            env["SIMCTL_CHILD_MADE_STARTUP_EXIT_AFTER_FIRST_FRAME"] = "1"
            env["SIMCTL_CHILD_MADE_STARTUP_LAUNCH_EPOCH"] = f"{time.time():.6f}"
            cmd = ["xcrun", "simctl", "launch", "--terminate-running-process", udid, bundle_id]
            if extra_args:
                cmd.extend(extra_args)
            launch = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=30)
            if launch.returncode == 0:
                report = _wait_for_json(out_file, timeout_s=30.0)
                if report and idx > 0:
                    runs.append(report)
            subprocess.run(["xcrun", "simctl", "terminate", udid, bundle_id], capture_output=True)
            time.sleep(0.2)

    return (runs, {"simulator": device_name, "udid": udid, "app_path": str(app_path)})


def benchmark_physical_ios_coldstart(
    *,
    bundle_id: str,
    device_type: str,
    device_selector: str | None,
    iterations: int,
) -> tuple[list[dict], dict]:
    with tempfile.TemporaryDirectory(prefix="made-dev-cs-") as tmp:
        tmp_path = Path(tmp)
        dev_json = tmp_path / "devices.json"
        flt = f"Platform = 'iOS' AND Reality = 'physical' AND State BEGINSWITH 'available' AND Model BEGINSWITH '{device_type}'"
        res = subprocess.run(
            ["xcrun", "devicectl", "list", "devices", "--filter", flt, "--quiet", "--timeout", "10", "--json-output", str(dev_json)],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0 or not dev_json.is_file():
            return ([], {"skipped": f"No reachable physical {device_type} available"})
        devices = json.loads(dev_json.read_text()).get("result", {}).get("devices", [])
        if not devices:
            return ([], {"skipped": f"No reachable physical {device_type} connected"})
        chosen = devices[0]
        if device_selector:
            matches = [
                d for d in devices
                if device_selector in {
                    d.get("identifier"),
                    d.get("hardwareProperties", {}).get("udid"),
                    d.get("deviceProperties", {}).get("name"),
                }
            ]
            if not matches:
                return ([], {"skipped": f"Requested physical device not found: {device_selector}"})
            chosen = matches[0]
        dev_id = chosen.get("hardwareProperties", {}).get("udid") or chosen.get("identifier")
        dev_name = chosen.get("deviceProperties", {}).get("name", device_type)

        runs: list[dict] = []
        for idx in range(iterations + 1):
            rel_name = f"startup-bench-{idx}-{uuid.uuid4().hex[:6]}.json"
            env_vars = json.dumps({
                "MADE_STARTUP_METRICS_OUTPUT": rel_name,
                "MADE_STARTUP_LAUNCH_EPOCH": f"{time.time():.6f}",
            })
            launch = subprocess.run(
                [
                    "xcrun", "devicectl", "device", "process", "launch",
                    "--device", dev_id,
                    "--terminate-existing",
                    "--environment-variables", env_vars,
                    "--timeout", "30",
                    bundle_id, "-demoMode", "YES",
                ],
                capture_output=True,
                text=True,
            )
            if launch.returncode != 0:
                continue
            time.sleep(2.5)
            local_file = tmp_path / rel_name
            copy_res = subprocess.run(
                [
                    "xcrun", "devicectl", "device", "copy", "from",
                    "--device", dev_id,
                    "--domain-type", "appDataContainer",
                    "--domain-identifier", bundle_id,
                    "--source", f"Documents/{rel_name}",
                    "--destination", str(local_file),
                ],
                capture_output=True,
                text=True,
            )
            if copy_res.returncode == 0 and local_file.is_file():
                try:
                    data = json.loads(local_file.read_text(encoding="utf-8"))
                    if idx > 0:
                        runs.append(data)
                except (OSError, json.JSONDecodeError):
                    pass
        return (runs, {"physical_device": dev_name, "udid": dev_id})


def _seed_drone_jobs(root: Path, count: int) -> None:
    controller = str(uuid.uuid4()).upper()
    rel_parts = ["state", "execution", "jobs", "controllers", controller, "jobs"]
    cur = root
    for part in rel_parts:
        cur = cur / part
        cur.mkdir(exist_ok=True)
        os.chmod(cur, 0o700)
    jobs_dir = cur
    # Non-expired timestamps well within DroneLimits.idempotencyLifetime (24h).
    now = time.time()
    workspace_id = "00000000-0000-0000-0000-000000000001"
    for idx in range(count):
        job_id = str(uuid.uuid4()).upper()
        idempotency_key = f"bench-seed-job-{idx:05d}"
        record = {
            "id": {"rawValue": job_id},
            "controllerID": controller,
            "idempotencyKey": idempotency_key,
            "request": {
                "workspaceID": workspace_id,
                "operation": {
                    "process": {
                        "_0": {
                            "executablePath": "/usr/bin/true",
                            "arguments": [],
                            "relativeDirectory": ".",
                            "timeoutMilliseconds": 30000,
                            "standardOutputLimit": 2097152,
                            "standardErrorLimit": 262144,
                        }
                    }
                },
                "environment": {},
            },
            "state": "completed",
            "createdAt": now - 600.0,
            "updatedAt": now - 590.0,
            "result": {
                "process": {
                    "_0": {
                        "exitCode": 0,
                        "standardOutputTruncated": False,
                        "standardErrorTruncated": False,
                    }
                }
            },
            "latestSequence": 3,
            "droppedEventCount": 0,
            "cancellationRequested": False,
            "events": [
                {"sequence": 1, "timestamp": now - 600.0, "payload": {"state": {"_0": "accepted"}}},
                {"sequence": 2, "timestamp": now - 595.0, "payload": {"state": {"_0": "running"}}},
                {"sequence": 3, "timestamp": now - 590.0, "payload": {"state": {"_0": "completed"}}},
            ],
            "schemaVersion": 1,
        }
        job_file = jobs_dir / f"{idempotency_key}.json"
        job_file.write_text(json.dumps(record, sort_keys=True), encoding="utf-8")
        os.chmod(job_file, 0o600)


def _wait_unix_socket_ready(
    sock_path: Path,
    timeout_s: float = 10.0,
    *,
    proc: subprocess.Popen | None = None,
) -> tuple[bool, float | None, dict | None]:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if proc is not None and proc.poll() is not None:
            return (False, None, None)
        if sock_path.exists():
            sock: socket.socket | None = None
            try:
                sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                sock.settimeout(2.0)
                sock.connect(str(sock_path))
                rpc_start = time.perf_counter()
                sock.sendall(b'{"command":"status","version":1}\n')
                buf = bytearray()
                while b"\n" not in buf:
                    chunk = sock.recv(4096)
                    if not chunk:
                        break
                    buf.extend(chunk)
                rpc_ms = (time.perf_counter() - rpc_start) * 1000.0
                if b"\n" in buf:
                    line = bytes(buf.split(b"\n", 1)[0]).decode("utf-8")
                    response = json.loads(line)
                    if isinstance(response, dict):
                        worker_health = response.get("workerHealth")
                        is_healthy = (
                            isinstance(worker_health, dict)
                            and worker_health.get("storageHealthy", True) is True
                        )
                        return (is_healthy, rpc_ms, response)
            except (OSError, UnicodeDecodeError, json.JSONDecodeError):
                pass
            finally:
                if sock is not None:
                    sock.close()
        time.sleep(0.0005)
    return (False, None, None)


def benchmark_drone_coldstart(droned_bin: Path | None, drone_cli_bin: Path | None, iterations: int) -> tuple[dict, dict]:
    metrics: dict[str, dict] = {}
    info: dict = {}

    if drone_cli_bin and drone_cli_bin.is_file():
        samples: list[float] = []
        for idx in range(max(iterations, 5) + 2):
            start = time.perf_counter()
            res = subprocess.run([str(drone_cli_bin), "version"], capture_output=True)
            elapsed_ms = (time.perf_counter() - start) * 1000.0
            if res.returncode == 0 and idx >= 2:
                samples.append(elapsed_ms)
        if samples:
            stats = summarize_samples(samples)
            metrics["coldstart.drone_cli.version_ms"] = make_metric(
                stats["p50"],
                "ms",
                "coldstart",
                "Drone Cold Start",
                "drone CLI cold process exec ('drone version')",
                details=stats,
            )
            info["drone_cli"] = {"path": str(drone_cli_bin), **stats}

    if droned_bin and droned_bin.is_file():
        status_rpc_samples: list[float] = []
        for label, seed_jobs in [("empty", 0), ("200_jobs", 200)]:
            latencies: list[float] = []
            rss_samples: list[float] = []
            label_rpc_samples: list[float] = []
            last_health: dict | None = None
            for idx in range(iterations + 1):
                short_root = Path(tempfile.mkdtemp(prefix="mdr-", dir="/tmp"))
                try:
                    os.chmod(short_root, 0o700)
                    ws = short_root / "workspace"
                    ws.mkdir(exist_ok=True)
                    os.chmod(ws, 0o700)
                    if seed_jobs > 0:
                        _seed_drone_jobs(short_root, seed_jobs)
                    sock_path = short_root / "run/control.sock"
                    env = dict(os.environ)
                    env["BLAU_DRONE_ROOT"] = str(short_root)
                    env["BLAU_DRONE_WORKSPACE"] = str(ws)
                    env["BLAU_DRONE_PERMISSIONS"] = "jobs,files"
                    start = time.perf_counter()
                    proc = subprocess.Popen(
                        [str(droned_bin)],
                        env=env,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                    try:
                        ready, rpc_ms, response = _wait_unix_socket_ready(
                            sock_path, timeout_s=10.0, proc=proc
                        )
                        elapsed_ms = (time.perf_counter() - start) * 1000.0
                        if isinstance(response, dict):
                            last_health = response.get("workerHealth")
                        if ready and idx > 0:
                            latencies.append(elapsed_ms)
                            if rpc_ms is not None:
                                label_rpc_samples.append(rpc_ms)
                                status_rpc_samples.append(rpc_ms)
                            rss_out = subprocess.run(
                                ["ps", "-o", "rss=", "-p", str(proc.pid)],
                                text=True,
                                capture_output=True,
                            )
                            if rss_out.returncode == 0 and rss_out.stdout.strip().isdigit():
                                rss_samples.append(float(int(rss_out.stdout.strip()) * 1024))
                    finally:
                        if proc.poll() is None:
                            proc.send_signal(signal.SIGTERM)
                            try:
                                proc.wait(timeout=3.0)
                            except subprocess.TimeoutExpired:
                                proc.kill()
                                proc.wait()
                finally:
                    shutil.rmtree(short_root, ignore_errors=True)
            if latencies:
                lstats = summarize_samples(latencies)
                metrics[f"coldstart.droned.{label}_ready_ms"] = make_metric(
                    lstats["p50"],
                    "ms",
                    "coldstart",
                    "Drone Cold Start",
                    f"droned cold start to live status RPC ({seed_jobs} persisted jobs)",
                    details=lstats,
                )
            if rss_samples and seed_jobs == 0:
                rstats = summarize_samples(rss_samples)
                metrics["coldstart.droned.resident_bytes"] = make_metric(
                    rstats["p50"],
                    "bytes",
                    "coldstart",
                    "Drone Cold Start",
                    "droned idle resident memory (RSS) right after startup",
                    details=rstats,
                )
            info[f"droned_{label}"] = {
                "seed_jobs": seed_jobs,
                "samples": len(latencies),
                "worker_health": last_health,
                "status_rpc_p50_ms": summarize_samples(label_rpc_samples)["p50"] if label_rpc_samples else None,
            }
        if status_rpc_samples:
            rpc_stats = summarize_samples(status_rpc_samples)
            metrics["coldstart.droned.status_rpc_ms"] = make_metric(
                rpc_stats["p50"],
                "ms",
                "coldstart",
                "Drone Cold Start",
                "droned control.sock live status RPC round-trip latency",
                details=rpc_stats,
            )

    return (metrics, info)


def run_coldstart_suite(
    *,
    derived_root: Path | None = None,
    build_if_missing: bool = True,
    iterations: int = 3,
    include_physical_ios: bool = False,
    ios_device: str | None = None,
    skip_simulators: bool = False,
) -> dict:
    products = ensure_ci_apple_products(derived_root) if build_if_missing else locate_built_products(derived_root)
    metrics: dict[str, dict] = {}
    details: dict = {}

    # 1. Pilot macOS cold start (use freshly built Debug app that includes StartupBenchmarkProbe)
    pilot_app = products.get("pilot_debug_app") or products.get("pilot_chromium_app")
    if pilot_app:
        pilot_runs, pilot_meta = benchmark_pilot_coldstart(pilot_app, iterations=max(iterations, 3))
        details["pilot_macos"] = {**pilot_meta, "runs": pilot_runs}
        _record_probe_metrics(metrics, "coldstart.pilot_macos", "macOS Cold Start", "Pilot (macOS)", pilot_runs, pilot_meta)

    # 2. Drone CLI + droned daemon cold start
    drone_metrics, drone_info = benchmark_drone_coldstart(
        products.get("droned_bin"),
        products.get("drone_cli_bin"),
        iterations=iterations,
    )
    metrics.update(drone_metrics)
    details["drone"] = drone_info

    # 3. iOS Walkie, iPadOS Copilot, watchOS Wingman Simulator cold starts
    if not skip_simulators:
        walkie_app = products.get("walkie_sim_app")
        if walkie_app:
            w_runs, w_meta = benchmark_simulator_coldstart(
                app_path=walkie_app,
                bundle_id="app.blau.copilot",
                device_prefix="iPhone",
                env_var="IOS_SIMULATOR_UDID",
                iterations=iterations,
                extra_args=["-demoMode", "YES"],
            )
            details["walkie_ios_sim"] = {**w_meta, "runs": w_runs}
            _record_probe_metrics(metrics, "coldstart.walkie_ios_sim", "iOS Cold Start", "Walkie (iPhone Simulator)", w_runs, w_meta)

        copilot_app = products.get("copilot_sim_app")
        if copilot_app:
            c_runs, c_meta = benchmark_simulator_coldstart(
                app_path=copilot_app,
                bundle_id="app.blau.plotter",
                device_prefix="iPad",
                env_var="IPAD_SIMULATOR_UDID",
                iterations=iterations,
                extra_args=["-demoMode", "YES"],
            )
            details["copilot_ipados_sim"] = {**c_meta, "runs": c_runs}
            _record_probe_metrics(metrics, "coldstart.copilot_ipados_sim", "iPadOS Cold Start", "Copilot (iPad Simulator)", c_runs, c_meta)

        wingman_app = products.get("wingman_watch_app")
        if wingman_app:
            wm_runs, wm_meta = benchmark_simulator_coldstart(
                app_path=wingman_app,
                bundle_id="app.blau.copilot.watchkitapp",
                device_prefix="Apple Watch",
                env_var="WATCH_SIMULATOR_UDID",
                iterations=iterations,
                extra_args=["-demoMode", "YES"],
            )
            details["wingman_watchos_sim"] = {**wm_meta, "runs": wm_runs}
            _record_probe_metrics(metrics, "coldstart.wingman_watchos_sim", "watchOS Cold Start", "Wingman (Apple Watch Simulator)", wm_runs, wm_meta)

    # 4. Optional Physical iPhone / iPad cold start
    if include_physical_ios:
        p_runs, p_meta = benchmark_physical_ios_coldstart(
            bundle_id="app.blau.copilot",
            device_type="iPhone",
            device_selector=ios_device,
            iterations=iterations,
        )
        details["walkie_iphone_physical"] = {**p_meta, "runs": p_runs}
        _record_probe_metrics(metrics, "coldstart.walkie_iphone_physical", "iOS Cold Start (Physical)", "Walkie (Physical iPhone)", p_runs, p_meta)

    return {"suite": "coldstart", "details": details, "metrics": metrics}
