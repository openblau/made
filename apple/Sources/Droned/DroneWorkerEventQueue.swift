import Foundation
import Synchronization

/// Network.framework calls receive on the transport's serial queue. Each
/// connection has one consumer so suspending an RPC preserves its wire order
/// while other controllers continue making progress.
final class DroneWorkerEventQueue: Sendable {
    private typealias Stream = AsyncStream<DroneTransportEvent>
    private struct Reader: Sendable {
        let continuation: Stream.Continuation
        let task: Task<Void, Never>
    }
    private struct State: Sendable {
        var readers: [DroneConnectionID: Reader] = [:]
        var stopped = false
    }

    private let state = Mutex(State())
    private let handle: @Sendable (DroneTransportEvent) async -> Void
    private let disconnect: @Sendable (DroneConnectionID) -> Void

    init(
        handle: @escaping @Sendable (DroneTransportEvent) async -> Void,
        disconnect: @escaping @Sendable (DroneConnectionID) -> Void
    ) {
        self.handle = handle
        self.disconnect = disconnect
    }

    func receive(_ event: DroneTransportEvent) {
        let id: DroneConnectionID
        let ended: Bool
        switch event {
        case .connecting(let connection, _), .connected(let connection, _, _), .envelope(let connection, _, _):
            id = connection
            ended = false
        case .pairingRequired(let request):
            id = DroneConnectionID(rawValue: request.id)
            ended = false
        case .disconnected(let connection, _), .failed(.some(let connection), _):
            id = connection
            ended = true
        case .failed(nil, .connectionLimit):
            return
        case .listening, .failed(nil, _):
            Task { await handle(event) }
            return
        }
        state.withLock { state in
            guard !state.stopped else { return }
            if ended {
                let reader = state.readers.removeValue(forKey: id)
                reader?.continuation.finish()
                reader?.task.cancel()
                Task {
                    await reader?.task.value
                    await handle(event)
                }
                return
            }
            if state.readers[id] == nil {
                let (stream, continuation) = Stream.makeStream(bufferingPolicy: .bufferingOldest(64))
                let task = Task { [handle] in
                    for await next in stream {
                        guard !Task.isCancelled else { return }
                        await handle(next)
                    }
                }
                state.readers[id] = Reader(continuation: continuation, task: task)
            }
            if let reader = state.readers[id], case .dropped = reader.continuation.yield(event) {
                reader.continuation.finish()
                reader.task.cancel()
                disconnect(id)
            }
        }
    }

    func stop() {
        state.withLock { state in
            state.stopped = true
            for reader in state.readers.values {
                reader.continuation.finish()
                reader.task.cancel()
            }
            state.readers.removeAll()
        }
    }
}
