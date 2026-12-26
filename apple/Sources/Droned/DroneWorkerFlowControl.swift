import Foundation

// MARK: - Credit-Based Flow Control (`flow.v1`) on Worker Service

extension DroneWorkerService {
    func configureFlowControl(for connectionID: DroneConnectionID, negotiated: Set<String>) {
        flowControlBooks[connectionID]?.close()
        let enabled = negotiated.contains(DroneProtocol.flowCapability)
        flowControlBooks[connectionID] = DroneFlowControlBook(enabled: enabled)
    }

    func closeFlowControl(for connectionID: DroneConnectionID) {
        flowControlBooks.removeValue(forKey: connectionID)?.close()
    }

    func closeAllFlowControl() {
        for book in flowControlBooks.values {
            book.close()
        }
        flowControlBooks.removeAll()
    }

    func hasFlowControl(on connectionID: DroneConnectionID) -> Bool {
        flowControlBooks[connectionID]?.enabled == true
    }

    func handleWindowUpdate(_ envelope: DroneEnvelope, connectionID: DroneConnectionID) throws {
        try envelope.validate()
        guard case .windowUpdate(let update) = envelope.body else {
            throw DroneProtocolError.malformedMessage
        }
        flowControlBooks[connectionID]?.applyWindowUpdate(
            update,
            sessionID: envelope.sessionID,
            requestID: envelope.requestID
        )
    }

    func acquireFlowCredit(
        on connectionID: DroneConnectionID,
        target: DroneFlowControlBook.StreamTarget,
        bytes: Int
    ) async throws {
        guard let book = flowControlBooks[connectionID], book.enabled else { return }
        try await book.acquire(for: target, bytes: bytes)
    }

    func releaseFlowStream(
        on connectionID: DroneConnectionID,
        target: DroneFlowControlBook.StreamTarget
    ) {
        flowControlBooks[connectionID]?.removeStream(target)
    }

    /// Delivers a pipe envelope on `connectionID`, classifying pipe `.output` as
    /// Tier 3 bulk data and gating it by `flow.v1` `.sessionOutput` credits while
    /// keeping `.windowUpdate`, `.ack`, and control replies credit-exempt.
    func sendPipeEnvelope(
        _ envelope: DroneEnvelope,
        on connectionID: DroneConnectionID
    ) async throws {
        if envelope.kind == .output,
           let sessionID = envelope.sessionID,
           case .output(let output) = envelope.body {
            if !output.data.isEmpty {
                try await acquireFlowCredit(
                    on: connectionID,
                    target: .sessionOutput(sessionID, isPipe: true),
                    bytes: output.data.count
                )
            }
            try await send(envelope, on: connectionID, priority: .bulkData)
            if output.isFinal {
                releaseFlowStream(on: connectionID, target: .sessionOutput(sessionID, isPipe: true))
            }
            return
        }
        try await send(envelope, on: connectionID)
    }
}
