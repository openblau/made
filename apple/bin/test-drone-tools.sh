#!/usr/bin/env bash
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/drone-tool-proof.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 6 \
  -module-name DroneToolProof \
  -o "$BUILD_DIR/DroneToolProof" \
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
  "$APPLE_ROOT/Sources/Shared/DroneToolClient.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneAgentDriver.swift" \
  "$APPLE_ROOT/Tests/DroneToolProof/DroneToolFakes.swift" \
  "$APPLE_ROOT/Tests/DroneToolProof/main.swift"

"$BUILD_DIR/DroneToolProof"
