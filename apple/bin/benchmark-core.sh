#!/usr/bin/env bash
# Optimized native Swift 6 benchmark for wire packet sizes, ActivityKit 4KB
# limits, protocol/crypto/codec throughput, and file loading/indexing/search.
#
# Usage:
#   apple/bin/benchmark-core.sh [--typecheck] [--suite packets,protocols,files,transport|all] [--output path.json]
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$APPLE_ROOT/.." && pwd)"

export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/made-clang-module-cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

TYPECHECK=0
PASS_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --typecheck)
      TYPECHECK=1
      shift
      ;;
    *)
      PASS_ARGS+=("$1")
      shift
      ;;
  esac
done

SOURCES=(
  "$APPLE_ROOT/Sources/Shared/SecureChannel/CryptoCore.swift"
  "$APPLE_ROOT/Sources/Shared/SecureChannel/SecurePairingStore.swift"
  "$APPLE_ROOT/Sources/DroneSupport/PinnedPeerPublicKey.swift"
  "$APPLE_ROOT/Sources/Shared/SecureChannel/DeviceIdentity.swift"
  "$APPLE_ROOT/Sources/Shared/SecureChannel/NoiseIKHandshake.swift"
  "$APPLE_ROOT/Sources/Shared/SecureChannel/PacketCodec.swift"
  "$APPLE_ROOT/Sources/Shared/SecureChannel/ReplayWindow.swift"
  "$APPLE_ROOT/Sources/Shared/SecureChannel/ReliableMessenger.swift"
  "$APPLE_ROOT/Sources/Shared/BuildWorkflowRun.swift"
  "$APPLE_ROOT/Sources/DashboardShared/DashboardFamily.swift"
  "$APPLE_ROOT/Sources/DashboardShared/ActionsDashboardSnapshot.swift"
  "$APPLE_ROOT/Sources/DashboardShared/UsageDashboardSnapshot.swift"
  "$APPLE_ROOT/Sources/DashboardShared/RunnersDashboardSnapshot.swift"
  "$APPLE_ROOT/Sources/DashboardShared/DronesDashboardSnapshot.swift"
  "$APPLE_ROOT/Sources/DashboardShared/DashboardSnapshotEnvelope.swift"
  "$APPLE_ROOT/Sources/DashboardShared/DashboardSnapshotStore.swift"
  "$APPLE_ROOT/Sources/Shared/CompanionInteractivePrompt.swift"
  "$APPLE_ROOT/Sources/Shared/CopilotSync.swift"
  "$APPLE_ROOT/Sources/Shared/SyncMessages.swift"
  "$APPLE_ROOT/Sources/Shared/PeerSyncAuthentication.swift"
  "$APPLE_ROOT/Sources/Shared/FrameProtocol.swift"
  "$APPLE_ROOT/Sources/Shared/FrameLinkSecurity.swift"
  "$APPLE_ROOT/Sources/Shared/FrameLink.swift"
  "$APPLE_ROOT/Sources/DroneSupport/DroneEnvironmentPolicy.swift"
  "$APPLE_ROOT/Sources/Shared/DroneProtocol.swift"
  "$APPLE_ROOT/Sources/Shared/DroneSessionMessages.swift"
  "$APPLE_ROOT/Sources/Shared/DroneDisplayMessages.swift"
  "$APPLE_ROOT/Sources/Shared/DroneOSCProtocol.swift"
  "$APPLE_ROOT/Sources/Shared/DroneProgramResume.swift"
  "$APPLE_ROOT/Sources/DroneSupport/DroneHarnessCatalog.swift"
  "$APPLE_ROOT/Sources/Shared/DroneToolProtocol.swift"
  "$APPLE_ROOT/Sources/Shared/DronePairing.swift"
  "$APPLE_ROOT/Sources/Shared/DroneSecureChannel.swift"
  "$APPLE_ROOT/Sources/Shared/DroneTransportRoute.swift"
  "$APPLE_ROOT/Sources/Shared/DroneLANConnectionState.swift"
  "$APPLE_ROOT/Sources/Shared/DroneLANTransport.swift"
  "$APPLE_ROOT/Sources/Shared/DroneTerminal.swift"
  "$APPLE_ROOT/Sources/Shared/DroneProcessSupport.swift"
  "$APPLE_ROOT/Sources/Shared/WingmanDeliveryState.swift"
  "$APPLE_ROOT/Sources/CopilotShared/CopilotGeometry.swift"
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneJobModels.swift"
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneSecretAutomaton.swift"
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneSecretScrubber.swift"
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneProcessRunner.swift"
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneJobStore.swift"
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneJobSidecarIndex.swift"
  "$APPLE_ROOT/Sources/Pilot/ProcessRunner.swift"
  "$APPLE_ROOT/Sources/Pilot/FuzzyMatcher.swift"
  "$APPLE_ROOT/Sources/Pilot/FileFinder.swift"
  "$APPLE_ROOT/Sources/Pilot/DirectoryFinder.swift"
  "$APPLE_ROOT/Sources/Pilot/GitStatus.swift"
  "$APPLE_ROOT/Sources/Pilot/Docker/DockerHTTP.swift"
  "$APPLE_ROOT/Sources/Pilot/Docker/DockerContainer.swift"
  "$APPLE_ROOT/Sources/Pilot/Browser/LocalServerScanner.swift"
  "$APPLE_ROOT/Sources/Pilot/TerminalRuntimeCache.swift"
  "$APPLE_ROOT/Sources/Pilot/Device/AirPlayProtocol.swift"
  "$APPLE_ROOT/Sources/Pilot/Android/H264AnnexBAssembler.swift"
  "$APPLE_ROOT/Sources/Pilot/UIZoom.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/JSONValue.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/ACPMessages.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/ACPSessionConfig.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/AgentChatAttachments.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/AgentOutputRedaction.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/AgentStepDetail.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/AgentToolVerb.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/AgentTranscript.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/AgentActivity.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/AgentQuestions.swift"
  "$APPLE_ROOT/Sources/Pilot/AgentChat/ACPConnection.swift"
  "$APPLE_ROOT/Sources/Pilot/ColorChip.swift"
  "$APPLE_ROOT/Sources/Pilot/MarkdownImage.swift"
  "$APPLE_ROOT/Sources/Pilot/AgenticUse/AgenticUsageRecord.swift"
  "$APPLE_ROOT/Sources/Pilot/AgenticUse/AgenticUsagePricing.swift"
  "$APPLE_ROOT/Sources/Pilot/AgenticUse/GeminiUsageLog.swift"
  "$APPLE_ROOT/Sources/Pilot/AgenticUse/AgenticUsageLoader.swift"
  "$APPLE_ROOT/Tools/CoreBenchmark/Harness.swift"
  "$APPLE_ROOT/Tools/CoreBenchmark/PacketBenchmarks.swift"
  "$APPLE_ROOT/Tools/CoreBenchmark/ProtocolBenchmarks.swift"
  "$APPLE_ROOT/Tools/CoreBenchmark/FileBenchmarks.swift"
  "$APPLE_ROOT/Tools/CoreBenchmark/TransportBenchmarks.swift"
  "$APPLE_ROOT/Tools/CoreBenchmark/main.swift"
)

if [[ "$TYPECHECK" == 1 ]]; then
  exec xcrun swiftc -typecheck -swift-version 6 -parse-as-library "${SOURCES[@]}"
fi

CACHE_DIR="${BLAU_CORE_BENCHMARK_CACHE:-$APPLE_ROOT/.build/core-benchmark}"
mkdir -p "$CACHE_DIR"

# Hash toolchain, SDK, and every input source so upgrades or edits invalidate the cached -O binary.
HASH="$({
  xcrun swiftc --version 2>&1
  xcrun --show-sdk-path
  shasum -a 256 "${SOURCES[@]}"
} | shasum -a 256 | awk '{print $1}')"
BIN="$CACHE_DIR/core-benchmark-${HASH:0:16}"

if [[ ! -x "$BIN" ]]; then
  rm -f "$CACHE_DIR"/core-benchmark-*
  xcrun swiftc -O -whole-module-optimization -swift-version 6 -parse-as-library \
    "${SOURCES[@]}" \
    -o "$BIN"
fi

exec "$BIN" --repo-root "$REPO_ROOT" "${PASS_ARGS[@]}"
