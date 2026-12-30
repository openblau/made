#!/usr/bin/env bash
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/drone-worker-proof.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

xcrun swiftc \
  -parse-as-library \
  -D DRONE_PROOF \
  -swift-version 6 \
  -module-name DroneWorkerProof \
  -o "$BUILD_DIR/DroneWorkerProof" \
  "$APPLE_ROOT/Sources/Shared/DroneProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneSecureChannel.swift" \
  "$APPLE_ROOT/Sources/Shared/DronePairing.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneLANTransport.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneLANConnectionState.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneTransportRoute.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneTerminal.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneProcessSupport.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneTmux.swift" \
  "$APPLE_ROOT/Sources/Shared/DronePTY.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneVTScreenTracker.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneTerminalBackends.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneTerminalEngine.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneModels.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneTransport.swift" \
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
  "$APPLE_ROOT/Tests/DroneSessionProof/HostFixtures.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneSessionMessages.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneDisplayMessages.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneOSCProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneProgramResume.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneToolProtocol.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneGitBundleSync.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneBundleLZFSE.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneThroughputBenchmark.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneFleetScheduler.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneToolClient.swift" \
  "$APPLE_ROOT/Sources/Shared/DroneAgentDriver.swift" \
  "$APPLE_ROOT/Sources/Shared/PeerSyncAuthentication.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/CryptoCore.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/DeviceIdentity.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/NoiseIKHandshake.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/PacketCodec.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/ReplayWindow.swift" \
  "$APPLE_ROOT/Sources/Shared/SecureChannel/SecurePairingStore.swift" \
  "$APPLE_ROOT/Sources/DroneSupport/"*.swift \
  "$APPLE_ROOT/Sources/Drone/JobEngine/"*.swift \
  "$APPLE_ROOT/Sources/Droned/DroneWorkerEventQueue.swift" \
  "$APPLE_ROOT/Sources/Droned/DroneWorkerPairings.swift" \
  "$APPLE_ROOT/Sources/Droned/DroneWorkerPorts.swift" \
  "$APPLE_ROOT/Sources/Droned/DroneWorkerDisplay.swift" \
  "$APPLE_ROOT/Sources/Droned/DroneResumeRecordStore.swift" \
  "$APPLE_ROOT/Sources/Droned/DroneResumeBootstrap.swift" \
  "$APPLE_ROOT/Sources/Droned/DroneWorkerAgentRecovery.swift" \
  "$APPLE_ROOT/Sources/Droned/DroneWorkerWarmExec.swift" \
  "$APPLE_ROOT/Sources/Droned/DroneWorkerService.swift" \
  "$APPLE_ROOT/Sources/Droned/DroneDaemon.swift" \
  "$APPLE_ROOT/Tests/DroneWorkerProof/PairingCLIProof.swift" \
  "$APPLE_ROOT/Tests/DroneWorkerProof/PipeProof.swift" \
  "$APPLE_ROOT/Tests/DroneWorkerProof/StorageQuarantineProof.swift" \
  "$APPLE_ROOT/Tests/DroneWorkerProof/AgentRecoveryProof.swift" \
  "$APPLE_ROOT/Tests/DroneWorkerProof/NativePTYProof.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneWorkerSupervisor.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneLANTransportFactory.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneDiscovery.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneRegistryPersistence.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneStore+Tailscale.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneTransferCenter.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneHarvestDownload.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneCPUSamples.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneStore.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneStore+Worktrees.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneWorktreeRegistry.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneTailscaleResolver.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DronePortForwards.swift" \
  "$APPLE_ROOT/Sources/Pilot/Browser/LocalServerScanner.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/DroneProjectSetup.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/PilotFleetCoordinator.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/PilotFleetCopy.swift" \
  "$APPLE_ROOT/Sources/Pilot/Drones/PilotFleetControlServer.swift" \
  "$APPLE_ROOT/Tests/DroneWorkerProof/FleetControlProof.swift" \
  "$APPLE_ROOT/Tests/DroneWorkerProof/main.swift"

xcrun swiftc -parse-as-library -swift-version 6 -o "$BUILD_DIR/drone" \
  "$APPLE_ROOT/Sources/DroneSupport/"*.swift \
  "$APPLE_ROOT/Sources/DroneCLI/"*.swift

run_proof() {
  "$BUILD_DIR/DroneWorkerProof" "$@" --proof-cli "$BUILD_DIR/drone"
  if [[ $# -eq 0 || "${1:-}" == "--tool-replay-authorization" ]]; then
    for review_case in expiry disconnect stale-approval pair-cli durable-replay; do
      "$BUILD_DIR/DroneWorkerProof" --review-case "$review_case" --proof-cli "$BUILD_DIR/drone"
    done
  fi
}

if [[ $# == 1 && "$1" == --all ]]; then
  run_proof
  run_proof --tool-replay-authorization
  run_proof --review-case fleet-control
else
  run_proof "$@"
fi
