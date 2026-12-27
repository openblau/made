import CryptoKit
import Foundation
import Network

extension DroneLANTransport {
    /// Returns the latest negotiated KEX, PQC, and symmetric rekey diagnostics
    /// for an active Drone connection.
    func securitySnapshot(for id: DroneConnectionID) -> DroneTransportSecuritySnapshot? {
        diagnosticsLock.withLock { securitySnapshotsByID[id] }
    }

    /// Returns security snapshots for all currently connected Drone peers.
    func activeSecuritySnapshots() -> [DroneConnectionID: DroneTransportSecuritySnapshot] {
        diagnosticsLock.withLock { securitySnapshotsByID }
    }

    func updateSecuritySnapshot(_ snapshot: DroneTransportSecuritySnapshot, for id: DroneConnectionID) {
        diagnosticsLock.withLock { securitySnapshotsByID[id] = snapshot }
    }

    /// Dispatches the pre-handshake outer suite prefix (`BLAUDRONEPQ1`) before
    /// `DroneHandshake.accept`, validating `requirePostQuantum` fail-closed.
    func validatePreHandshakeSuite(for record: Data) throws -> NoiseSuiteWire.UnwrappedRecord {
        let unwrapped: NoiseSuiteWire.UnwrappedRecord
        do {
            unwrapped = try NoiseSuiteWire.unwrap(record)
        } catch NoiseIK.HandshakeError.unsupportedSuite {
            throw postQuantumPolicy.requirePostQuantum
                ? DroneTransportFailure.postQuantumRequired
                : DroneTransportFailure.authentication
        } catch {
            throw DroneTransportFailure.authentication
        }
        do {
            try postQuantumPolicy.validateInboundSuite(
                unwrapped.suite,
                hasPSK: unwrapped.hasPSK
            )
        } catch NoiseIK.HandshakeError.postQuantumRequired {
            throw DroneTransportFailure.postQuantumRequired
        } catch {
            throw DroneTransportFailure.authentication
        }
        return unwrapped
    }

    /// Loads the persisted 32-byte per-pair PSK for `peerID` (if enrolled).
    func loadPairPreSharedKeyLocked(for peerID: DronePeerID) -> SymmetricKey? {
        try? pairingStore.preSharedKey(for: peerID)
    }

    /// Derives and persists the 32-byte per-pair PSK during `autoEnroll` on both
    /// controller and worker so subsequent `Noise_IKpsk2` and hybrid handshakes
    /// inherit 128-bit Grover-resistant HNDL protection immediately.
    func persistAutoEnrollPreSharedKeyLocked(
        enrollmentKey: Data,
        controllerPublicKey: Data,
        workerPublicKey: Data,
        controllerID: DronePeerID,
        workerID: DronePeerID,
        controllerNonce: Data,
        workerNonce: Data,
        storagePeerID: DronePeerID
    ) throws {
        let psk = try DroneFleetEnrollment.derivePairPreSharedKey(
            enrollmentSecret: enrollmentKey,
            controllerPublicKey: controllerPublicKey,
            workerPublicKey: workerPublicKey,
            controllerID: controllerID,
            workerID: workerID,
            controllerNonce: controllerNonce,
            workerNonce: workerNonce
        )
        try pairingStore.storePreSharedKey(psk, for: storagePeerID)
    }

    /// Resolves outbound suite + optional per-pair PSK on the controller side,
    /// enforcing `postQuantumPolicy.requirePostQuantum` with zero silent downgrade.
    func resolveOutboundHandshakeParametersLocked(
        for peerID: DronePeerID?
    ) throws -> (suite: NoiseSuite, psk: SymmetricKey?) {
        let storedPSK = peerID.flatMap { loadPairPreSharedKeyLocked(for: $0) }
        do {
            let suite = try postQuantumPolicy.resolveOutboundSuite(hasPSK: storedPSK != nil)
            let effectivePSK: SymmetricKey? = suite == .ik25519 ? nil : storedPSK
            return (suite, effectivePSK)
        } catch NoiseIK.HandshakeError.postQuantumRequired {
            throw DroneTransportFailure.postQuantumRequired
        } catch {
            throw DroneTransportFailure.authentication
        }
    }

    /// Emits a zero-stall in-band `.keyUpdate` frame on `state.ioQueue` when a
    /// soft rekey threshold (age / packet count / byte count / reciprocal peer
    /// rotation) has been reached.
    func sendKeyUpdateIfNeededOnIOQueue(
        _ state: ConnectionState,
        connection: NWConnection,
        now: Double = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard !state.ioClosed,
              !state.isClosing(),
              state.isReadyIO,
              state.ioConnection === connection,
              state.channel?.shouldSoftRekey(now: now) == true
        else { return true }

        do {
            guard let keyUpdateFrame = try state.channel?.sealKeyUpdateFramed(now: now) else {
                return true
            }
            if let snapshot = state.channel?.securitySnapshot {
                updateSecuritySnapshot(snapshot, for: state.id)
            }
            state.keepaliveTracker.markOutboundEnqueued(at: .now)
            connection.send(content: keyUpdateFrame, completion: .contentProcessed {
                [weak self, weak state, weak connection] error in
                guard let self, let state, let connection,
                      !state.ioClosed, !state.isClosing(),
                      state.ioConnection === connection
                else { return }
                if error != nil {
                    self.abortFromIOQueue(state, failure: .disconnected)
                    return
                }
                state.keepaliveTracker.markOutboundProcessed(at: .now)
            })
            return true
        } catch {
            abortFromIOQueue(state, failure: .protocolViolation)
            return false
        }
    }

    /// Opens an inbound transport record on `state.ioQueue`, handling v2
    /// `.keyUpdate` frames transparently without stalling PTYs or RPCs.
    func openInboundRecordOnIOQueue(
        _ record: Data,
        state: ConnectionState,
        connection: NWConnection
    ) -> Result<DroneEnvelope?, DroneTransportFailure> {
        let now = ProcessInfo.processInfo.systemUptime
        let previousEpoch = state.channel?.receiveEpoch
        do {
            guard let inbound = try state.channel?.openInbound(record, now: now) else {
                return .failure(.authentication)
            }
            switch inbound {
            case .keyUpdate(_, let reciprocalNeeded):
                if let snapshot = state.channel?.securitySnapshot {
                    updateSecuritySnapshot(snapshot, for: state.id)
                }
                state.keepaliveTracker.markInboundFrame(at: .now)
                if reciprocalNeeded {
                    guard sendKeyUpdateIfNeededOnIOQueue(state, connection: connection, now: now) else {
                        return .failure(.protocolViolation)
                    }
                }
                return .success(nil)

            case .envelope(let envelope):
                if let currentEpoch = state.channel?.receiveEpoch, currentEpoch != previousEpoch {
                    if let snapshot = state.channel?.securitySnapshot {
                        updateSecuritySnapshot(snapshot, for: state.id)
                    }
                    if state.channel?.shouldSoftRekey(now: now) == true {
                        guard sendKeyUpdateIfNeededOnIOQueue(state, connection: connection, now: now) else {
                            return .failure(.protocolViolation)
                        }
                    }
                }
                return .success(envelope)
            }
        } catch let failure as DroneTransportFailure {
            return .failure(failure)
        } catch {
            return .failure(.protocolViolation)
        }
    }
}
