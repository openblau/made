#!/usr/bin/env bash
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/drone-fleet-smoke.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 6 \
  -o "$BUILD_DIR/drone" \
  "$APPLE_ROOT/Sources/DroneSupport/"*.swift \
  "$APPLE_ROOT/Sources/DroneCLI/DroneCLI.swift"

xcrun swiftc \
  -parse-as-library \
  -swift-version 6 \
  -module-name DroneFleetSmokeProof \
  -o "$BUILD_DIR/DroneFleetSmokeProof" \
  "$APPLE_ROOT/Sources/Shared/DroneProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneSessionResume.swift" \
  "$APPLE_ROOT/Sources/Shared/DronePriorityMux.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneBinaryV2Codec.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneTransportRoute.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneSessionMessages.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneTerminal.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneProcessSupport.swift" \
  "$APPLE_ROOT/Sources/Shared/DronePTY.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneToolProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DronePairing.swift" \
  "$APPLE_ROOT/Sources/Shared/PeerSyncAuthentication.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneGitBundleSync.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneThroughputBenchmark.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneBenchmarkCache.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneFleetScheduler.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/CryptoCore.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/DeviceIdentity.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/NoiseIKHandshake.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/PacketCodec.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/PostQuantumSuite.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/ReplayWindow.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/SecurePairingStore.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/TransportRekey.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneModels.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneTransport.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneNetworkLifecycle.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneWorktreeRegistry.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneTailscaleResolver.swift" \
  "$APPLE_ROOT/Sources/DroneSupport/"*.swift \
  "$APPLE_ROOT/Sources/Drone/JobEngine/"*.swift \
  "$APPLE_ROOT/Tests/DroneFleetSmokeProof/main.swift"

"$BUILD_DIR/DroneFleetSmokeProof" --drone-cli "$BUILD_DIR/drone" "$@"
