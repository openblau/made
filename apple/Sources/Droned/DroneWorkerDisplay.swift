import Foundation

extension DroneWorkerService {
    func handleDisplayResize(
        _ envelope: DroneEnvelope,
        connectionID: DroneConnectionID,
        pairingID: UUID
    ) async throws {
        guard negotiatedCapabilities[connectionID]?.contains(DroneProtocol.displayV1Capability) == true else {
            throw DroneProtocolError.negotiationFailed
        }
        try require(.terminal, controllerID: pairingID)
        guard case .displayResize(let request) = envelope.body else {
            throw DroneProtocolError.malformedMessage
        }
        let result = await displayController.handle(request, controllerID: pairingID)
        onAudit?("display.\(request.action.rawValue)")
        try await send(
            DroneEnvelope(
                kind: .displayResizeResult,
                requestID: envelope.requestID,
                body: .displayResizeResult(result)
            ),
            on: connectionID
        )
    }
}
