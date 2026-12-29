import Foundation

/// Per-connection ingress queue wiring `DroneLANTransport` events and
/// `acceptInbound` watermark backpressure into `DroneWorkerIngressScheduler`.
final class DroneWorkerEventQueue: Sendable {
    static let defaultHighWatermark = DroneWorkerIngressScheduler<DroneConnectionID, DroneTransportEvent>.defaultHighWatermark
    static let defaultLowWatermark = DroneWorkerIngressScheduler<DroneConnectionID, DroneTransportEvent>.defaultLowWatermark
    static let defaultMaxConcurrentIO = DroneWorkerIngressScheduler<DroneConnectionID, DroneTransportEvent>.defaultMaxConcurrentIO

    private static let placeholderPeerID = DronePeerID(
        rawValue: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    )

    private let scheduler: DroneWorkerIngressScheduler<DroneConnectionID, DroneTransportEvent>
    private let handle: @Sendable (DroneTransportEvent) async -> Void

    init(
        highWatermark: Int = DroneWorkerEventQueue.defaultHighWatermark,
        lowWatermark: Int = DroneWorkerEventQueue.defaultLowWatermark,
        maxConcurrentIO: Int = DroneWorkerEventQueue.defaultMaxConcurrentIO,
        handle: @escaping @Sendable (DroneTransportEvent) async -> Void,
        onBackpressureChanged: (@Sendable (DroneConnectionID, Bool) -> Void)? = nil
    ) {
        self.handle = handle
        self.scheduler = DroneWorkerIngressScheduler(
            highWatermark: highWatermark,
            lowWatermark: lowWatermark,
            maxConcurrentIO: maxConcurrentIO,
            handle: handle,
            onBackpressureChanged: onBackpressureChanged
        )
    }

    static func dispatchLane(for envelope: DroneEnvelope) -> DroneWorkerDispatchLane {
        DroneWorkerIngressScheduler<DroneConnectionID, DroneTransportEvent>.dispatchLane(for: envelope)
    }

    func acceptEnvelope(_ envelope: DroneEnvelope, on connectionID: DroneConnectionID) -> Bool {
        let event = DroneTransportEvent.envelope(
            id: connectionID,
            peerID: Self.placeholderPeerID,
            envelope: envelope
        )
        return scheduler.acceptEnvelope(event, envelope: envelope, on: connectionID)
    }

    func receive(_ event: DroneTransportEvent) {
        switch event {
        case .connecting(let connection, _), .connected(let connection, _, _):
            scheduler.enqueueLifecycle(event, on: connection)
        case .pairingRequired(let request):
            scheduler.enqueueLifecycle(event, on: DroneConnectionID(rawValue: request.id))
        case .envelope(let connection, _, let envelope):
            scheduler.enqueueEnvelopeUnbounded(event, envelope: envelope, on: connection)
        case .disconnected(let connection, _), .failed(.some(let connection), _):
            scheduler.endConnection(connection, with: event)
        case .failed(nil, .connectionLimit):
            return
        case .listening, .failed(nil, _):
            Task { [handle] in await handle(event) }
        }
    }

    func cancelConnection(_ connectionID: DroneConnectionID) {
        scheduler.cancelConnection(connectionID)
    }

    func stop() {
        scheduler.stop()
    }
}
