#!/usr/bin/env bash
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/drone-fleet-proof.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

xcrun swiftc -parse-as-library -swift-version 6 -module-name DroneFleetProof \
  -o "$BUILD_DIR/DroneFleetProof" \
  "$APPLE_ROOT/Sources/Shared/DroneProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneToolProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneGitBundleSync.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneThroughputBenchmark.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneFleetScheduler.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneWorkspaceSync.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneSecretScrubber.swift" \
  "$APPLE_ROOT/Sources/Drone/JobEngine/DroneHarvestManager.swift" \
  "$APPLE_ROOT/Tests/DroneFleetProof/main.swift"

cd "$BUILD_DIR"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
git init --quiet -b main pilot
git -C pilot config user.name "Drone Fleet Proof"
git -C pilot config user.email "fleet@example.invalid"
for name in one two three; do printf '%s\n' "$name" > "pilot/$name.txt"; done
git -C pilot add .
git -C pilot commit -qm initial
./DroneFleetProof
