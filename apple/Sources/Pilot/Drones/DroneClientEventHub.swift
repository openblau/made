import Foundation

/// Lock-protected fan-out table allowing Pilot callers on `DroneRemoteTerminalClient`
/// to observe pushed `events.v1` frames off `@MainActor` with zero polling.
final class DroneClientEventHub: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var subscribers: [UUID: AsyncStream<DroneWireEventBody>.Continuation] = [:]

    func subscribe() -> AsyncStream<DroneWireEventBody> {
        let id = UUID()
        return AsyncStream { continuation in
            let registered: Bool = lock.withLock {
                guard !closed else { return false }
                subscribers[id] = continuation
                return true
            }
            if !registered {
                continuation.finish()
                return
            }
            continuation.onTermination = { [weak self] _ in
                _ = self?.lock.withLock { self?.subscribers.removeValue(forKey: id) }
            }
        }
    }

    func publish(_ event: DroneWireEventBody) {
        let targets = lock.withLock { Array(subscribers.values) }
        for continuation in targets {
            continuation.yield(event)
        }
    }

    func close() {
        let targets: [AsyncStream<DroneWireEventBody>.Continuation] = lock.withLock {
            closed = true
            let list = Array(subscribers.values)
            subscribers.removeAll()
            return list
        }
        for continuation in targets {
            continuation.finish()
        }
    }
}

extension DroneRemoteTerminalClient {
    /// Returns an async push stream of controller-scoped `events.v1` events for this worker.
    nonisolated func wireEvents() -> AsyncStream<DroneWireEventBody> {
        eventHub.subscribe()
    }
}
