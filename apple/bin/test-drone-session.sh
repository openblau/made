#!/usr/bin/env bash
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/drone-session-proof.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 6 \
  -module-name DroneSessionProof \
  -o "$BUILD_DIR/DroneSessionProof" \
  "$APPLE_ROOT/Sources/DroneSupport/DroneEnvironmentPolicy.swift" \
  "$APPLE_ROOT/Sources/DroneSupport/DevicePolicyCore.swift" \
  "$APPLE_ROOT/Sources/DroneSupport/DroneVersion.swift" \
  "$APPLE_ROOT/Sources/DroneSupport/DroneControlV2.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneSecureChannel.swift" \
  "$APPLE_ROOT/Sources/Shared/DronePairing.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneLANTransport.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneLANConnectionState.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneTransportRoute.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneTerminal.swift" \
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
  "$APPLE_ROOT/Sources/Shared/PeerSyncAuthentication.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/CryptoCore.swift" \
  "$APPLE_ROOT/Sources/DroneSupport/PinnedPeerPublicKey.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/DeviceIdentity.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/NoiseIKHandshake.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/PacketCodec.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/ReplayWindow.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/SecurePairingStore.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneModels.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneTransport.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneWorkerSupervisor.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneLANTransportFactory.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneDiscovery.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneRegistryPersistence.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneStore+Tailscale.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DronePortForwards.swift" \
  "$APPLE_ROOT/Sources/Pilot/Browser/LocalServerScanner.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneCPUSamples.swift" \
  "$APPLE_ROOT/Sources/DroneSupport/DroneHostTelemetry.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneStore.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneTransferCenter.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneHarvestDownload.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneStore+Worktrees.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneWorktreeRegistry.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneTailscaleResolver.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DronePipeFlow.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneRemoteTerminalClient.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DronePipe.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneSocketBridge.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneTerminalOutputSanitizer.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneShellCommand.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/TerminalRunTargetStore.swift" \
  "$APPLE_ROOT/Sources/Pilot/TerminalSession.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneTerminalPresentation.swift" \
  "$APPLE_ROOT/Sources/Pilot/TerminalRuntimeCache.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneToolClient.swift" \
  "$APPLE_ROOT/Tests/DroneSessionProof/HostFixtures.swift" \
  "$APPLE_ROOT/Tests/DroneSessionProof/HarvestProof.swift" \
  "$APPLE_ROOT/Tests/DroneSessionProof/main.swift"

"$BUILD_DIR/DroneSessionProof"
