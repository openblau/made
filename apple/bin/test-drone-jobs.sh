#!/usr/bin/env bash
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/drone-job-proof.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 6 \
  -module-name DroneJobProof \
  -o "$BUILD_DIR/DroneJobProof" \
  "$APPLE_ROOT/Sources/DroneSupport/DroneEnvironmentPolicy.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneSessionMessages.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneDisplayMessages.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneOSCProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneProgramResume.swift" \
  "$APPLE_ROOT/Sources/DroneSupport/DroneHarnessCatalog.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneToolProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneGitBundleSync.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneBundleLZFSE.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneThroughputBenchmark.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneFleetScheduler.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneTerminal.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneProcessSupport.swift" \
  "$APPLE_ROOT/Sources/Shared/DronePTY.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneJobModels.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneWorkspace.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneJobStore.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneJobSidecarIndex.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneProcessRunner.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneJobEngine.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneSecretAutomaton.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneSecretScrubber.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneSyncFileSystem.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneWorkspaceSync.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneResumePolicy.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneAgentHarnessRegistry.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneAgentRawPTYHost.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneHarvestManager.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneHarvestStreamer.swift" \
  "$APPLE_ROOT/Tests/DroneJobProof/main.swift"

"$BUILD_DIR/DroneJobProof"
