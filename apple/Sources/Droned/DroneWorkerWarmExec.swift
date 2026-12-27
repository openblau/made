import Foundation

extension DroneWorkerService {
    func handleWarmExec(
        _ envelope: DroneEnvelope,
        connectionID: DroneConnectionID,
        pairingID: UUID
    ) async throws {
        try require(.terminal, controllerID: pairingID)
        guard negotiatedCapabilities[connectionID]?.contains(DroneProtocol.execV1Capability) == true else {
            throw DroneProtocolError.negotiationFailed
        }
        if envelope.kind == .execStart {
            if machineGate.isDrainRequested || machineGate.status == .draining {
                throw DroneMachineGateError.draining
            }
        }
        try await warmExec.handle(envelope, controllerID: pairingID, connectionID: connectionID.rawValue) { [weak self] reply in
            try await self?.send(reply, on: connectionID)
        }
    }

    func resizeInOrder(
        _ body: DroneResizeBody, requestID: UUID?, sessionID: DroneSessionID,
        connectionID: DroneConnectionID, pairingID: UUID
    ) async throws {
        let key = DroneWorkerTerminalPumps.Key(connectionID: connectionID, sessionID: sessionID)
        let id = UUID()
        let previous = resizeOperations[key]?.task
        let task = Task { [self] in
            try? await previous?.value
            try Task.checkCancellation()
            try await terminals.resize(
                columns: body.columns, rows: body.rows, pixelWidth: body.pixelWidth, pixelHeight: body.pixelHeight,
                sessionID: sessionID, pairingID: pairingID, connectionID: connectionID.rawValue
            )
            try Task.checkCancellation()
            try await send(DroneEnvelope(kind: .ack, requestID: requestID, sessionID: sessionID), on: connectionID)
        }
        resizeOperations[key] = ResizeOperation(id: id, task: task)
        defer { if resizeOperations[key]?.id == id { resizeOperations.removeValue(forKey: key) } }
        try await task.value
    }
}
