"""Artifact, bundle, Mach-O binary, framework, and embedded resource size benchmarks."""

from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import tempfile

from .common import ROOT, make_metric, try_output


def dir_stats(path: Path) -> tuple[int, int]:
    """Return (total_bytes, file_count) without double-counting symlinks."""
    if not path.exists():
        return (0, 0)
    if path.is_symlink():
        return (0, 0)
    if path.is_file():
        return (path.stat().st_size, 1)
    total = 0
    files = 0
    for root, _, filenames in os.walk(path, followlinks=False):
        for name in filenames:
            fp = Path(root) / name
            if fp.is_symlink():
                continue
            try:
                total += fp.stat().st_size
                files += 1
            except OSError:
                pass
    return (total, files)


def macho_info(binary: Path) -> dict:
    """Extract Mach-O file size, architectures (lipo), and segment sizes (size -m)."""
    if not binary.is_file():
        return {}
    file_bytes = binary.stat().st_size
    archs_raw = try_output(["lipo", "-archs", str(binary)]) or ""
    archs = archs_raw.split() if archs_raw else []
    segments: dict[str, int] = {}
    sections: dict[str, int] = {}
    size_out = try_output(["size", "-m", str(binary)])
    if size_out:
        current_arch = archs[0] if len(archs) == 1 else None
        # For fat binaries, take the first slice (or arm64 slice when present)
        active_slice = True
        for line in size_out.splitlines():
            arch_match = re.search(r"\(for architecture ([^)]+)\):", line)
            if arch_match:
                current_arch = arch_match.group(1)
                active_slice = (current_arch == "arm64") or ("arm64" not in archs and current_arch == archs[0])
                continue
            if not active_slice:
                continue
            seg_match = re.match(r"^Segment (__[A-Z0-9_]+):\s+(\d+)", line)
            if seg_match:
                segments[seg_match.group(1)] = int(seg_match.group(2))
                continue
            sec_match = re.match(r"^\s+Section (__[a-zA-Z0-9_]+):\s+(\d+)", line)
            if sec_match:
                name = sec_match.group(1)
                sections[name] = sections.get(name, 0) + int(sec_match.group(2))
    return {
        "file_bytes": file_bytes,
        "archs": archs,
        "segments": segments,
        "sections": sections,
    }


def _find_first_existing(candidates: list[Path]) -> Path | None:
    for candidate in candidates:
        if candidate.exists():
            return candidate
    return None


def locate_built_products(derived_root: Path | None = None) -> dict[str, Path | None]:
    ci_root = derived_root or Path(os.environ.get("BLAU_DERIVED_DATA", str(Path(tempfile.gettempdir()) / "blau-apple-ci")))
    mac_products = ci_root / "macos-debug/Build/Products/Debug"
    ios_products = ci_root / "ios-simulator-debug/Build/Products/Debug-iphonesimulator"
    watch_products = ci_root / "ios-simulator-debug/Build/Products/Debug-watchsimulator"
    device_root = Path(os.environ.get("BLAU_DEVICE_DERIVED_DATA", str(Path(tempfile.gettempdir()) / "blau-device-builds")))

    return {
        "pilot_chromium_app": _find_first_existing([
            ROOT / "apple/.build/cockpit/Build/Products/Chromium/Pilot.app",
            Path("/Applications/Pilot.app"),
        ]),
        "pilot_debug_app": _find_first_existing([
            mac_products / "Pilot.app",
            ROOT / "apple/build/Build/Products/Debug/Pilot.app",
        ]),
        "walkie_sim_app": _find_first_existing([
            ios_products / "Walkie.app",
            ROOT / "apple/build/Build/Products/Debug-iphonesimulator/Walkie.app",
        ]),
        "walkie_device_app": _find_first_existing([
            device_root / "Walkie/Build/Products/Release-iphoneos/Walkie.app",
        ]),
        "copilot_sim_app": _find_first_existing([
            ios_products / "Copilot.app",
            ROOT / "apple/build/Build/Products/Debug-iphonesimulator/Copilot.app",
        ]),
        "wingman_watch_app": _find_first_existing([
            watch_products / "Wingman.app",
            ios_products / "Walkie.app/Watch/Wingman.app",
            ROOT / "apple/build/Build/Products/Debug-watchsimulator/Wingman.app",
        ]),
        "droned_bin": _find_first_existing([
            mac_products / "droned",
            ROOT / "apple/build/Build/Products/Debug/droned",
        ]),
        "drone_cli_bin": _find_first_existing([
            mac_products / "drone",
            ROOT / "apple/build/Build/Products/Debug/drone",
        ]),
    }


def ensure_ci_apple_products(derived_root: Path | None = None) -> dict[str, Path | None]:
    """Build missing Apple targets via apple/bin/build-ci.sh if needed."""
    found = locate_built_products(derived_root)
    needed = ["pilot_debug_app", "walkie_sim_app", "copilot_sim_app", "droned_bin", "drone_cli_bin"]
    if all(found.get(k) for k in needed):
        return found
    env = dict(os.environ)
    if derived_root is not None:
        env["BLAU_DERIVED_DATA"] = str(derived_root)
    subprocess.run([str(ROOT / "apple/bin/build-ci.sh")], cwd=ROOT, env=env, check=True)
    return locate_built_products(derived_root)


def run_artifacts_suite(*, derived_root: Path | None = None, build_if_missing: bool = False) -> dict:
    products = ensure_ci_apple_products(derived_root) if build_if_missing else locate_built_products(derived_root)
    metrics: dict[str, dict] = {}
    details: dict[str, dict] = {}

    def record(key: str, value: float, category: str, desc: str, extra: dict | None = None, unit: str = "bytes") -> None:
        metrics[key] = make_metric(value, unit, "artifacts", category, desc, details=extra)

    # 1. Pilot.app (Chromium / full release-like bundle when present, else Debug)
    pilot_app = products.get("pilot_chromium_app") or products.get("pilot_debug_app")
    if pilot_app and pilot_app.exists():
        pilot_total, pilot_files = dir_stats(pilot_app)
        pilot_bin = macho_info(pilot_app / "Contents/MacOS/Pilot")
        airplay_bin = macho_info(pilot_app / "Contents/MacOS/PilotAirPlayReceiver")
        cef_dir = pilot_app / "Contents/Frameworks/Chromium Embedded Framework.framework"
        cef_bytes, cef_files = dir_stats(cef_dir)
        cef_lproj_bytes = 0
        cef_lproj_count = 0
        cef_res = cef_dir / "Resources"
        if cef_res.is_dir():
            for child in cef_res.iterdir():
                if child.name.endswith(".lproj") and child.is_dir():
                    b, _ = dir_stats(child)
                    cef_lproj_bytes += b
                    cef_lproj_count += 1
        cef_credits_bytes = (pilot_app / "Contents/Resources/Chromium/CEF/CREDITS.html").stat().st_size if (
            pilot_app / "Contents/Resources/Chromium/CEF/CREDITS.html"
        ).is_file() else 0
        usdz_files = list((pilot_app / "Contents/Resources").glob("*.usdz")) if (pilot_app / "Contents/Resources").is_dir() else []
        usdz_bytes = sum(p.stat().st_size for p in usdz_files if p.is_file())
        airplay_res_bytes, _ = dir_stats(pilot_app / "Contents/Resources/AirPlay")
        openssl_tar = pilot_app / "Contents/Resources/AirPlay/Sources/openssl.tar.gz"
        openssl_tar_bytes = openssl_tar.stat().st_size if openssl_tar.is_file() else 0
        helpers_bytes = 0
        helpers_count = 0
        fw_dir = pilot_app / "Contents/Frameworks"
        if fw_dir.is_dir():
            for child in fw_dir.iterdir():
                if child.name.startswith("Pilot Helper") and child.name.endswith(".app"):
                    b, _ = dir_stats(child)
                    helpers_bytes += b
                    helpers_count += 1
        sparkle_bytes, _ = dir_stats(fw_dir / "Sparkle.framework")
        vnc_bytes, _ = dir_stats(fw_dir / "RoyalVNCKit.framework")
        widgets_bytes, _ = dir_stats(pilot_app / "Contents/PlugIns/PilotWidgets.appex")
        assets_car = pilot_app / "Contents/Resources/Assets.car"
        assets_car_bytes = assets_car.stat().st_size if assets_car.is_file() else 0

        flavor = "chromium" if cef_bytes > 0 else "debug"
        details["pilot_app"] = {
            "path": str(pilot_app),
            "flavor": flavor,
            "total_bytes": pilot_total,
            "file_count": pilot_files,
            "main_binary": pilot_bin,
            "airplay_binary": airplay_bin,
        }
        record(
            "artifacts.pilot.bundle_total_bytes",
            pilot_total,
            "Pilot macOS Bundle",
            f"Total Pilot.app ({flavor}) uncompressed bundle size on disk",
            {"path": str(pilot_app), "flavor": flavor, "file_count": pilot_files},
        )
        if pilot_bin:
            record(
                "artifacts.pilot.main_macho_bytes",
                pilot_bin["file_bytes"],
                "Pilot macOS Bundle",
                "Contents/MacOS/Pilot Mach-O executable size",
                {"archs": pilot_bin["archs"], "segments": pilot_bin["segments"]},
            )
            if "__const" in pilot_bin.get("sections", {}):
                record(
                    "artifacts.pilot.main_macho_const_section_bytes",
                    pilot_bin["sections"]["__const"],
                    "Pilot macOS Bundle",
                    "Pilot Mach-O __TEXT,__const section (driven by tree-sitter grammars + libghostty)",
                    {"archs": pilot_bin["archs"]},
                )
        if cef_bytes > 0:
            record(
                "artifacts.pilot.cef_framework_bytes",
                cef_bytes,
                "Pilot macOS Bundle",
                "Embedded Chromium Embedded Framework.framework total bytes",
                {"file_count": cef_files, "lproj_count": cef_lproj_count, "lproj_bytes": cef_lproj_bytes},
            )
            record(
                "artifacts.pilot.cef_lproj_locales_bytes",
                cef_lproj_bytes,
                "Pilot macOS Bundle",
                "CEF Resources/*.lproj locale directories inside Pilot.app",
                {"lproj_count": cef_lproj_count},
            )
        if cef_credits_bytes > 0:
            record(
                "artifacts.pilot.cef_credits_html_bytes",
                cef_credits_bytes,
                "Pilot macOS Bundle",
                "Uncompressed CEF CREDITS.html inside Pilot.app/Contents/Resources",
            )
        if usdz_bytes > 0:
            record(
                "artifacts.pilot.usdz_models_bytes",
                usdz_bytes,
                "Pilot macOS Bundle",
                "Bundled 3D USDZ mockup + MacMini models inside Pilot.app/Contents/Resources",
                {"model_count": len(usdz_files)},
            )
        if airplay_res_bytes > 0:
            record(
                "artifacts.pilot.airplay_sources_bytes",
                airplay_res_bytes,
                "Pilot macOS Bundle",
                "Embedded AirPlay GPL corresponding sources (includes openssl.tar.gz)",
                {"openssl_tar_gz_bytes": openssl_tar_bytes},
            )
        if airplay_bin:
            record(
                "artifacts.pilot.airplay_receiver_bin_bytes",
                airplay_bin["file_bytes"],
                "Pilot macOS Bundle",
                "Embedded PilotAirPlayReceiver universal helper executable",
                {"archs": airplay_bin["archs"]},
            )
        if helpers_bytes > 0:
            record(
                "artifacts.pilot.cef_helpers_bytes",
                helpers_bytes,
                "Pilot macOS Bundle",
                "All 5 embedded Pilot Helper*.app Chromium helper bundles",
                {"helper_count": helpers_count},
            )
        if sparkle_bytes > 0:
            record("artifacts.pilot.sparkle_framework_bytes", sparkle_bytes, "Pilot macOS Bundle", "Embedded Sparkle.framework size")
        if vnc_bytes > 0:
            record("artifacts.pilot.royalvnc_framework_bytes", vnc_bytes, "Pilot macOS Bundle", "Embedded RoyalVNCKit.framework size")
        if widgets_bytes > 0:
            record("artifacts.pilot.widgets_appex_bytes", widgets_bytes, "Pilot macOS Bundle", "Embedded PilotWidgets.appex size")
        if assets_car_bytes > 0:
            record("artifacts.pilot.assets_car_bytes", assets_car_bytes, "Pilot macOS Bundle", "Compiled Pilot Assets.car size")

    # 2. Walkie (iOS / iPhone) + WalkieWidgets + Wingman (watchOS)
    walkie_app = products.get("walkie_device_app") or products.get("walkie_sim_app")
    if walkie_app and walkie_app.exists():
        w_total, w_files = dir_stats(walkie_app)
        w_bin = macho_info(walkie_app / "Walkie")
        w_widgets_bytes, _ = dir_stats(walkie_app / "PlugIns/WalkieWidgets.appex")
        w_fw_bytes, _ = dir_stats(walkie_app / "Frameworks")
        w_watch_bytes, _ = dir_stats(walkie_app / "Watch/Wingman.app")
        w_assets = (walkie_app / "Assets.car").stat().st_size if (walkie_app / "Assets.car").is_file() else 0
        w_kind = "release-iphoneos" if walkie_app == products.get("walkie_device_app") else "debug-iphonesimulator"
        details["walkie_app"] = {"path": str(walkie_app), "flavor": w_kind, "total_bytes": w_total, "binary": w_bin}
        record(
            "artifacts.walkie_ios.bundle_total_bytes",
            w_total,
            "iOS Walkie Bundle",
            f"Total Walkie.app ({w_kind}) uncompressed bundle size (incl. Widgets & Watch app)",
            {"path": str(walkie_app), "flavor": w_kind, "file_count": w_files},
        )
        if w_bin:
            record(
                "artifacts.walkie_ios.main_macho_bytes",
                w_bin["file_bytes"],
                "iOS Walkie Bundle",
                f"Walkie iOS Mach-O executable size ({w_kind})",
                {"archs": w_bin["archs"], "segments": w_bin["segments"]},
            )
        w_dylib = macho_info(walkie_app / "Walkie.debug.dylib")
        if w_dylib:
            record(
                "artifacts.walkie_ios.debug_dylib_bytes",
                w_dylib["file_bytes"],
                "iOS Walkie Bundle",
                "Walkie.debug.dylib compiled Swift code size (Xcode Debug dylib)",
                {"archs": w_dylib["archs"], "segments": w_dylib["segments"]},
            )
        if w_widgets_bytes > 0:
            record("artifacts.walkie_ios.widgets_appex_bytes", w_widgets_bytes, "iOS Walkie Bundle", "Embedded WalkieWidgets.appex size")
        if w_fw_bytes > 0:
            record("artifacts.walkie_ios.frameworks_bytes", w_fw_bytes, "iOS Walkie Bundle", "Embedded Frameworks inside Walkie.app")
        if w_watch_bytes > 0:
            record("artifacts.walkie_ios.embedded_watch_app_bytes", w_watch_bytes, "iOS Walkie Bundle", "Embedded Watch/Wingman.app inside Walkie.app")
        if w_assets > 0:
            record("artifacts.walkie_ios.assets_car_bytes", w_assets, "iOS Walkie Bundle", "Compiled Walkie Assets.car size")

    # 3. Wingman (watchOS) standalone
    wingman_app = products.get("wingman_watch_app")
    if wingman_app and wingman_app.exists():
        wm_total, wm_files = dir_stats(wingman_app)
        wm_bin = macho_info(wingman_app / "Wingman")
        details["wingman_app"] = {"path": str(wingman_app), "total_bytes": wm_total, "binary": wm_bin}
        record(
            "artifacts.wingman_watchos.bundle_total_bytes",
            wm_total,
            "watchOS Wingman Bundle",
            "Wingman (Trigger) watchOS app bundle size",
            {"path": str(wingman_app), "file_count": wm_files},
        )
        if wm_bin:
            record(
                "artifacts.wingman_watchos.main_macho_bytes",
                wm_bin["file_bytes"],
                "watchOS Wingman Bundle",
                "Wingman watchOS Mach-O executable size",
                {"archs": wm_bin["archs"], "segments": wm_bin["segments"]},
            )
        wm_dylib = macho_info(wingman_app / "Wingman.debug.dylib")
        if wm_dylib:
            record(
                "artifacts.wingman_watchos.debug_dylib_bytes",
                wm_dylib["file_bytes"],
                "watchOS Wingman Bundle",
                "Wingman.debug.dylib compiled Swift code size (Xcode Debug dylib)",
                {"archs": wm_dylib["archs"], "segments": wm_dylib["segments"]},
            )

    # 4. Copilot (iPadOS) + CopilotWidgets
    copilot_app = products.get("copilot_sim_app")
    if copilot_app and copilot_app.exists():
        c_total, c_files = dir_stats(copilot_app)
        c_bin = macho_info(copilot_app / "Copilot")
        c_widgets_bytes, _ = dir_stats(copilot_app / "PlugIns/CopilotWidgets.appex")
        c_assets = (copilot_app / "Assets.car").stat().st_size if (copilot_app / "Assets.car").is_file() else 0
        details["copilot_app"] = {"path": str(copilot_app), "total_bytes": c_total, "binary": c_bin}
        record(
            "artifacts.copilot_ipados.bundle_total_bytes",
            c_total,
            "iPadOS Copilot Bundle",
            "Total Copilot.app (Debug Simulator) uncompressed bundle size",
            {"path": str(copilot_app), "file_count": c_files},
        )
        if c_bin:
            record(
                "artifacts.copilot_ipados.main_macho_bytes",
                c_bin["file_bytes"],
                "iPadOS Copilot Bundle",
                "Copilot iPadOS Mach-O executable size",
                {"archs": c_bin["archs"], "segments": c_bin["segments"]},
            )
        c_dylib = macho_info(copilot_app / "Copilot.debug.dylib")
        if c_dylib:
            record(
                "artifacts.copilot_ipados.debug_dylib_bytes",
                c_dylib["file_bytes"],
                "iPadOS Copilot Bundle",
                "Copilot.debug.dylib compiled Swift code size (Xcode Debug dylib)",
                {"archs": c_dylib["archs"], "segments": c_dylib["segments"]},
            )
        if c_widgets_bytes > 0:
            record("artifacts.copilot_ipados.widgets_appex_bytes", c_widgets_bytes, "iPadOS Copilot Bundle", "Embedded CopilotWidgets.appex size")
        if c_assets > 0:
            record("artifacts.copilot_ipados.assets_car_bytes", c_assets, "iPadOS Copilot Bundle", "Compiled Copilot Assets.car size")

    # 5. Drone binaries (droned + drone)
    for label, key_name, desc in [
        ("droned_bin", "artifacts.drone.droned_macho_bytes", "droned macOS daemon Mach-O executable size"),
        ("drone_cli_bin", "artifacts.drone.cli_macho_bytes", "drone macOS CLI Mach-O executable size"),
    ]:
        bin_path = products.get(label)
        if bin_path and bin_path.is_file():
            info = macho_info(bin_path)
            details[label] = {"path": str(bin_path), **info}
            record(key_name, info["file_bytes"], "Drone Binaries", desc, {"path": str(bin_path), "archs": info["archs"], "segments": info["segments"]})

    # 6. Source & dependency package artifacts on disk
    source_usdz = list((ROOT / "apple/Sources/Pilot/Mockups/Models").glob("*.usdz"))
    macmini_usdz = ROOT / "apple/Sources/Pilot/Runners/MacMini.usdz"
    if macmini_usdz.is_file():
        source_usdz.append(macmini_usdz)
    if source_usdz:
        usdz_src_bytes = sum(p.stat().st_size for p in source_usdz if p.is_file())
        record(
            "artifacts.sources.usdz_models_bytes",
            usdz_src_bytes,
            "Package & Resource Artifacts",
            "Total checked-in/fetched 3D USDZ model resources (11 mockups + MacMini)",
            {"model_count": len(source_usdz)},
        )

    cef_installed = ROOT / "apple/Packages/ChromiumKit/Artifacts/CEF"
    if cef_installed.is_dir():
        cef_inst_bytes, cef_inst_files = dir_stats(cef_installed)
        record(
            "artifacts.packages.chromiumkit_installed_bytes",
            cef_inst_bytes,
            "Package & Resource Artifacts",
            "Installed ChromiumKit/Artifacts/CEF runtime size (budget: 625,000,000 B)",
            {"file_count": cef_inst_files, "budget_bytes": 625_000_000, "budget_utilization_pct": round(cef_inst_bytes / 625_000_000 * 100, 2)},
        )

    pkg_roots = [
        Path(os.environ.get("BLAU_SOURCE_PACKAGES", str(Path(tempfile.gettempdir()) / "blau-source-packages"))) / "artifacts",
        ROOT / "apple/build/SourcePackages/artifacts",
        ROOT / "apple/.build/cockpit/SourcePackages/artifacts",
    ]
    for name, rel, metric_key, desc in [
        ("GhosttyKit", "ghosttykit/GhosttyKit/GhosttyKit.xcframework", "artifacts.packages.ghosttykit_xcframework_bytes", "Expanded GhosttyKit.xcframework size (budget: 134,217,728 B / 128 MiB)"),
        ("CodeEditLanguages", "codeeditlanguages/CodeLanguagesContainer/CodeLanguagesContainer.xcframework", "artifacts.packages.codeedit_languages_xcframework_bytes", "Expanded CodeLanguagesContainer.xcframework (Tree-sitter grammars)"),
        ("FluidAudio", "fluidaudio/NemoTextProcessing/NemoTextProcessing.xcframework", "artifacts.packages.fluidaudio_nemo_xcframework_bytes", "Expanded FluidAudio NemoTextProcessing.xcframework (Walkie iOS)"),
    ]:
        for base in pkg_roots:
            candidate = base / rel
            if candidate.is_dir():
                sz, fc = dir_stats(candidate)
                record(metric_key, sz, "Package & Resource Artifacts", desc, {"path": str(candidate), "file_count": fc})
                break

    return {"suite": "artifacts", "details": details, "metrics": metrics}
