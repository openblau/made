import Foundation

// MARK: - Pilot-Side `events.v1` Push Subscription & Zero-Polling Event Streams

extension DroneWorkerSupervisor {
    /// Subscribes to controller-scoped push events (`events.v1`) immediately upon
    /// authenticating with a worker that advertises `events.v1`, eliminating polling.
    func subscribeToPushEventsIfSupported(
        on connection: any DroneConnection,
        generation candidate: UInt64
    ) {
        guard connection.peer.hello.capabilities.contains(DroneProtocol.eventsV1Capability) else {
            return
        }
        let subscribeEnvelope = DroneEnvelope(
            kind: .eventSubscribe,
            requestID: UUID(),
            body: .eventSubscribe(DroneEventSubscribeBody(
                topics: ["machine.*", "session.*", "job.*", "harvest.ready"],
                includeSnapshot: true
            ))
        )
        Task { [weak self] in
            do {
                try await connection.send(subscribeEnvelope)
                await MainActor.run {
                    guard let self, self.currentGeneration == candidate else { return }
                    self.recordDiagnostic("events.v1 subscribed")
                }
            } catch {
                // Connection teardown will be handled by the supervisor loop.
            }
        }
    }

    /// Applies an authenticated, controller-scoped `events.v1` push frame onto
    /// supervisor state and forwards it to observers.
    func applyWireEvent(_ event: DroneWireEventBody, at timestamp: Date) {
        if let status = event.machineStatus {
            applyMachineStatus(status, activeJobId: event.activeJobId)
            notifyMachineHeartbeatFromEvent(
                DroneHeartbeatBody(status: status, activeJobId: event.activeJobId),
                at: timestamp
            )
        }
        if event.topic == "harvest.ready", let artifact = event.harvestArtifact {
            notifyHarvestReadyFromEvent(artifact, at: timestamp)
        }
    }
}
