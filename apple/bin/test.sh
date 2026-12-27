#!/usr/bin/env bash
set -euo pipefail

# shellcheck source-path=SCRIPTDIR source=lib/xcodebuild-ci.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/xcodebuild-ci.sh"
SUITE="${1:-all}"
SERIAL_RUN="${2:-}"
if [[ $# -gt 1 && ( $# != 2 || "$SUITE" != all || "$2" != --serial ) ]]; then
  echo "Only the all suite accepts --serial." >&2
  exit 2
fi

# Each concurrent build owns its Xcode database. CI resolves packages in its
# per-runner checkout. Local concurrent builds also isolate SwiftPM state.
case "$SUITE" in
  unit-pilot|unit-pilot-*) DERIVED_ROOT="${BLAU_PILOT_DERIVED_DATA:-$DERIVED_ROOT/$SUITE}" ;;
  unit-*) DERIVED_ROOT="$DERIVED_ROOT/$SUITE" ;;
esac
if [[ "$SUITE" == unit-* ]]; then
  PACKAGES="${BLAU_SOURCE_PACKAGES:-$DERIVED_ROOT/SourcePackages}"
fi

# Result bundles from earlier runs persist in the shared derived data; only
# summarize the ones this invocation produced.
mkdir -p "$DERIVED_ROOT"
RUN_MARKER="$(mktemp "$DERIVED_ROOT/.test-run.XXXXXX")"
PILOT_RESULTS=""

# xcodebuild -quiet can omit XCTest assertion details. Preserve its exit
# status while printing the result bundle summary needed to diagnose CI failures.
report_failure() {
  local status=$?
  if [[ "$status" -ne 0 ]]; then
    local directory result
    case "$SUITE" in
      unit-*) set -- "$DERIVED_ROOT/Logs/Test" "$PILOT_RESULTS" ;;
      pilot|drone-lifecycle) set -- "$MACOS_DERIVED_DATA/Logs/Test" ;;
      shared|plotter) set -- "$IOS_SIMULATOR_DERIVED_DATA/Logs/Test" ;;
      all) if [[ "$SERIAL_RUN" == --serial ]]; then set -- "$MACOS_DERIVED_DATA/Logs/Test" "$IOS_SIMULATOR_DERIVED_DATA/Logs/Test"; fi ;;
    esac
    for directory in "$@"; do
      [[ -d "$directory" ]] || continue
      while IFS= read -r result; do
        [[ -f "$result/Info.plist" ]] || continue
        xcrun xcresulttool get test-results summary --path "$result" || true
      done < <(find "$directory" -maxdepth 1 -name '*.xcresult' -type d -newer "$RUN_MARKER" 2>/dev/null)
    done
  fi
  rm -f "$RUN_MARKER"
  exit "$status"
}
trap report_failure EXIT

# Builds Pilot as the test host incrementally: after build-ci.sh only the test
# bundle compiles.
pilot() {
  python3 "$APPLE_ROOT/bin/check-cockpit-ui-boundary.py"
  ci_xcodebuild test "$MACOS_DERIVED_DATA" \
    -scheme PilotTests \
    -destination "$MACOS_DESTINATION"
}

hosted_test() {
  local scheme="$1"
  local udid="$2"
  if [[ "$SUITE" == unit-* ]]; then
    unit_test "$scheme" "platform=iOS Simulator,id=$udid"
    return
  fi
  # Build the host and tests for the same generic destination as build-ci.sh so
  # the host is reused, then run exactly the products this invocation built.
  # Removing earlier descriptions and stopping on a failed build (set -e) keeps
  # test-without-building from running stale or foreign products.
  rm -f "$IOS_SIMULATOR_DERIVED_DATA"/Build/Products/"${scheme}"_*.xctestrun
  ci_xcodebuild build-for-testing "$IOS_SIMULATOR_DERIVED_DATA" \
    -scheme "$scheme" \
    -destination "$IOS_SIMULATOR_BUILD_DESTINATION"
  ci_xcodebuild test-without-building "$IOS_SIMULATOR_DERIVED_DATA" \
    -scheme "$scheme" \
    -destination "platform=iOS Simulator,id=$udid"
}

mobile_test() {
  local scheme="$1" family="$2" udid="$3" device runtime device_type device_name state
  if [[ -z "$udid" ]]; then
    command -v jq >/dev/null || { echo "jq is required to select a simulator." >&2; exit 1; }
    device="$(xcrun simctl list devices available --json | jq -r --arg family "$family" \
      --arg name "${BLAU_UNIT_SIMULATOR_NAME:-}" '
      [.devices | to_entries
       | sort_by([(.key | test("SimRuntime\\.iOS-[0-9]+-[0-9]+$")), .key]) | reverse
       | .[] | .key as $runtime | .value[] | select(.isAvailable)
       | . + {runtime: $runtime}] as $all
      | ($all | map(select(.name == $name)) | first) //
        ($all | map(select(.name | startswith($family))) | (map(select(.state == "Booted")) + .) | first) //
        ($all | map(select((.deviceTypeIdentifier // "") | contains($family))) | (map(select(.state == "Booted")) + .) | first)
      | select(. != null) | [.udid, .runtime, .deviceTypeIdentifier, .name, .state] | @tsv
    ')"
    if [[ -z "$device" ]]; then
      device="$(xcrun simctl list runtimes available --json | jq -r --arg family "$family" '
        [.runtimes[]? | select(.isAvailable and (.platform == "iOS" or ((.name // "") | startswith("iOS"))))]
        | sort_by(-((.supportedDeviceTypes // []) | length))
        | [.[] | .identifier as $runtime
           | (.supportedDeviceTypes // [])[]
           | select(.productFamily == $family or ((.name // "") | startswith($family)))
           | ["-", $runtime, .identifier, "-", "Shutdown"]]
        | first // empty | @tsv
      ')"
    fi
    if [[ -z "$device" ]]; then
      echo "No available $family simulator." >&2
      xcrun simctl list runtimes >&2 || true
      exit 1
    fi
    IFS=$'\t' read -r udid runtime device_type device_name state <<< "$device"
    if [[ "$udid" == - || ( -n "${BLAU_UNIT_SIMULATOR_NAME:-}" && "$device_name" != "$BLAU_UNIT_SIMULATOR_NAME" ) ]]; then
      udid="$(xcrun simctl create "${BLAU_UNIT_SIMULATOR_NAME:-made-$family}" "$device_type" "$runtime")"
      state=Shutdown
    fi
    if [[ -n "${BLAU_UNIT_SIMULATOR_NAME:-}" || ( "$SUITE" == unit-* && "$state" == Shutdown ) ]]; then
      # Start a cold device before xcodebuild so boot overlaps compilation.
      # Restore a local device we booted or release the CI-owned simulator.
      (
        if [[ "$state" == Shutdown ]]; then xcrun simctl boot "$udid"; fi
        trap 'xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true' EXIT
        hosted_test "$scheme" "$udid"
      )
      return
    fi
  fi
  hosted_test "$scheme" "$udid"
}

shared() { mobile_test SharedTests iPhone "${IOS_SIMULATOR_UDID:-}"; }
plotter() { mobile_test CopilotTests iPad "${IPAD_SIMULATOR_UDID:-}"; }

# CI executes the binaries and never consumes the IDE's symbol index.
UNIT_BUILD_SETTINGS=(ONLY_ACTIVE_ARCH=YES COMPILATION_CACHE_ENABLE_CACHING=YES COMPILER_INDEX_STORE_ENABLE=NO)

unit_test() {
  local scheme="$1" destination="$2"
  shift 2
  ci_xcodebuild test "$DERIVED_ROOT" -scheme "$scheme" -destination "$destination" "$@" \
    -jobs "${BLAU_UNIT_BUILD_JOBS:-$(sysctl -n hw.logicalcpu)}" \
    "${UNIT_BUILD_SETTINGS[@]}"
}

run_pilot_shard() (
  local shard="$1"
  shift
  # Keep the expensive hosted UI tests on separate runners. The rest shard
  # automatically includes new tests, even when a new suite is added.
  local windows=(DroneSettingsIntegrationTests NativePairingPromptTests
    NativePaneLifecycleTests NativePilotWindowTests NativePresentationBoundaryTests SetupPresentationTests)
  local media=(LandingSnapshotTests NativeCapturePresentationTests MockupModelTests MockupRenderingTests AgentChatMediaTests)
  local workspaces=(TerminalSessionTests AgentModelPickerIntegrationTests NativeEditorAcceptanceTests
    AgentChatSessionTests AgentChatTests MarkdownStylerIncrementalTests)
  local filter class classes
  case "$shard" in
    unit-pilot-presentation) filter=only-testing; classes=("${media[@]}" "${windows[@]}") ;;
    unit-pilot-other) filter=skip-testing; classes=("${media[@]}" "${windows[@]}") ;;
    unit-pilot-media) filter=only-testing; classes=("${media[@]}") ;;
    unit-pilot-windows) filter=only-testing; classes=("${windows[@]}") ;;
    unit-pilot-workspaces) filter=only-testing; classes=("${workspaces[@]}") ;;
    unit-pilot-rest) filter=skip-testing; classes=("${media[@]}" "${windows[@]}" "${workspaces[@]}") ;;
    *) return 2 ;;
  esac
  for class in "${classes[@]}"; do
    set -- "$@" "-$filter:PilotTests/$class"
  done
  # Workspace tests launch real Pilot panes. Give the test host its own
  # tmux server so another runner or the developer's terminal cannot change
  # session options, shell startup behavior, or the lifetime of that server.
  if [[ "$shard" == unit-pilot-workspaces ]] && command -v tmux >/dev/null; then
    local tmux_dir
    tmux_dir="$(mktemp -d /tmp/made-pilot-tmux.XXXXXXXX)"
    export TMUX_TMPDIR="$tmux_dir" TEST_RUNNER_TMUX_TMPDIR="$tmux_dir"
    unset TMUX
    export TEST_RUNNER_TMUX=""
    trap 'tmux -S "$tmux_dir/tmux-$(id -u)/default" kill-server 2>/dev/null || true; rm -rf "$tmux_dir"' EXIT
    tmux -f /dev/null new-session -d -s made-test-host /bin/cat
    # A test pane should reach an interactive prompt without sourcing the
    # runner account's login profile, plugin managers, or network hooks.
    tmux set-option -g default-shell /bin/sh
    tmux set-option -g default-command '/usr/bin/env -u ENV /bin/sh -i'
  fi
  "$@"
)

wait_for_suites() {
  local pid status=0
  for pid in "$@"; do
    wait "$pid" || status=$?
  done
  return "$status"
}

pilot_unit() {
  python3 "$APPLE_ROOT/bin/check-cockpit-ui-boundary.py"
  if [[ "$SUITE" != unit-pilot ]]; then
    run_pilot_shard "$SUITE" unit_test PilotTests "$MACOS_DESTINATION" -parallel-testing-enabled NO
    return
  fi

  # On one Mac, the catalog and window fixtures share a test host so they
  # can use the display in turn. Workspace and remaining suites run alongside.
  local products="$DERIVED_ROOT/Build/Products" shard
  local pids=() descriptions
  rm -f "$products"/PilotTests_*.xctestrun
  ci_xcodebuild build-for-testing "$DERIVED_ROOT" -scheme PilotTests -destination "$MACOS_DESTINATION" \
    -jobs "${BLAU_UNIT_BUILD_JOBS:-$(sysctl -n hw.logicalcpu)}" \
    "${UNIT_BUILD_SETTINGS[@]}"
  descriptions=("$products"/PilotTests_*.xctestrun)
  if [[ "${#descriptions[@]}" != 1 || ! -f "${descriptions[0]}" ]]; then
    echo "Expected one freshly built PilotTests test-run description in $products." >&2
    return 1
  fi
  mkdir -p "$DERIVED_ROOT/Logs/Unit"
  PILOT_RESULTS="$(mktemp -d "$DERIVED_ROOT/Logs/Unit/PilotTests.XXXXXX")"
  for shard in unit-pilot-presentation unit-pilot-other; do
    run_pilot_shard "$shard" xcodebuild test-without-building -quiet -xctestrun "${descriptions[0]}" \
      -destination "$MACOS_DESTINATION" -parallel-testing-enabled NO \
      -resultBundlePath "$PILOT_RESULTS/$shard.xcresult" &
    pids+=("$!")
  done
  echo "Pilot test results: $PILOT_RESULTS"
  wait_for_suites "${pids[@]}"
}

drone_unit() {
  ci_xcodebuild test "$MACOS_DERIVED_DATA" \
    -scheme DroneTests \
    -destination "$MACOS_DESTINATION"
}

proof_transport() {
  "$APPLE_ROOT/bin/test-drone-protocol.sh"
  "$APPLE_ROOT/bin/test-drone-supervisor.sh"
  "$APPLE_ROOT/bin/test-drone-revocation.sh"
  "$APPLE_ROOT/bin/test-drone-connection.sh"
  "$APPLE_ROOT/bin/test-drone-session.sh"
}

proof_execution() {
  "$APPLE_ROOT/bin/test-drone-jobs.sh"
  "$APPLE_ROOT/bin/test-drone-job-tools.sh"
  "$APPLE_ROOT/bin/test-drone-terminal.sh"
  "$APPLE_ROOT/bin/test-drone-tools.sh"
  "$APPLE_ROOT/bin/test-drone-fleet-smoke.sh"
}

# Wait for every lane and preserve failures, including a failure in a lane
# that finishes before the first one we wait for. macOS ships Bash 3.2.
parallel_suites() {
  local lane
  local pids=()
  for lane in "$@"; do
    if [[ "$lane" == unit-* && "$lane" != unit-pilot ]]; then
      BLAU_SOURCE_PACKAGES="$DERIVED_ROOT/$lane/SourcePackages" "$APPLE_ROOT/bin/test.sh" "$lane" &
    else
      "$APPLE_ROOT/bin/test.sh" "$lane" &
    fi
    pids+=("$!")
  done
  wait_for_suites "${pids[@]}"
}

unit_suites() {
  # Pilot has the longest build and must finish it before its test hosts
  # launch. Reserve roughly half the cores for it on a single developer Mac.
  local cores jobs pilot_pid
  cores="$(sysctl -n hw.logicalcpu)"
  jobs=$(( cores / 6 ))
  (( jobs > 0 )) || jobs=1
  BLAU_UNIT_BUILD_JOBS="${BLAU_UNIT_BUILD_JOBS:-$(( (cores + 1) / 2 ))}" "$APPLE_ROOT/bin/test.sh" unit-pilot &
  pilot_pid=$!
  BLAU_UNIT_BUILD_JOBS="${BLAU_UNIT_BUILD_JOBS:-$jobs}" parallel_suites unit-shared unit-plotter unit-drone &
  wait_for_suites "$pilot_pid" "$!"
}

case "$SUITE" in
  unit) unit_suites ;;
  unit-pilot|unit-pilot-media|unit-pilot-windows|unit-pilot-workspaces|unit-pilot-rest) pilot_unit ;;
  unit-drone) unit_test DroneTests "$MACOS_DESTINATION" ;;
  shared|unit-shared) shared ;;
  plotter|unit-plotter) plotter ;;
  pilot) pilot ;;
  drone-protocol) "$APPLE_ROOT/bin/test-drone-protocol.sh" ;;
  drone-lifecycle) drone_unit; "$APPLE_ROOT/bin/test-drone-launchd.sh" ;;
  proof-transport) proof_transport ;;
  proof-execution) proof_execution ;;
  proof-worker) "$APPLE_ROOT/bin/test-drone-worker.sh" --all ;;
  drone) parallel_suites drone-lifecycle proof-transport proof-execution proof-worker ;;
  all)
    if [[ "$SERIAL_RUN" == --serial ]]; then
      # The paired build-reuse benchmark runs the generic simulator builds
      # against build-ci.sh's existing per-platform products.
      pilot
      shared
      plotter
      drone_unit
      proof_transport
      "$APPLE_ROOT/bin/test-drone-launchd.sh"
      proof_execution
      "$APPLE_ROOT/bin/test-drone-worker.sh" --all
    else
      unit_suites
      parallel_suites proof-transport proof-execution proof-worker drone-launchd
    fi
    ;;
  drone-launchd) "$APPLE_ROOT/bin/test-drone-launchd.sh" ;;
  *)
    echo "Unknown suite '$SUITE'. Use unit, all, pilot, shared, plotter, or drone." >&2
    exit 2 ;;
esac
printf '%s completed in %ss\n' "$SUITE" "$SECONDS"
