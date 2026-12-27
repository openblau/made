import Foundation
import Network
import os

protocol DronePipeBackend: AnyObject, Sendable {
    var processGroup: DroneProcessGroupRecord? { get }
    func read() async -> Data?
    func write(_ data: Data) async -> Bool
    func closeInput()
    func close()
}

/// A TCP endpoint inside an existing authenticated pipe. The worker chooses
/// the loopback family from its own process-tree snapshot.
final class DroneForwardSocket: DronePipeBackend, @unchecked Sendable {
    let processGroup: DroneProcessGroupRecord? = nil
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "app.blau.drone.forward")
    private let ended = OSAllocatedUnfairLock(initialState: false)

    init(port: UInt16, ipv6: Bool) throws {
        guard port > 0, let number = NWEndpoint.Port(rawValue: port) else { throw DroneTerminalError.invalidState }
        let host: NWEndpoint.Host = ipv6 ? .ipv6(.loopback) : .ipv4(.loopback)
        connection = NWConnection(host: host, port: number, using: .tcp)
    }

    func connect() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
                let pending = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: reply)
                let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                    let waiter = pending.withLock { saved in defer { saved = nil }; return saved }
                    waiter?.resume(with: result)
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(.success(()))
                    case .failed(let error): finish(.failure(error))
                    case .cancelled: finish(.failure(CancellationError()))
                    default: break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                    if pending.withLock({ $0 != nil }) { self?.close(); finish(.failure(DroneTerminalError.processFailed)) }
                }
            }
        } onCancel: { close() }
    }

    func read() async -> Data? {
        guard !ended.withLock({ $0 }) else { return nil }
        return await withCheckedContinuation { reply in
            connection.receive(minimumIncompleteLength: 1, maximumLength: DroneLimits.maxOutputChunkBytes) { [self] data, _, done, error in
                if done || error != nil { ended.withLock { $0 = true } }
                reply.resume(returning: data.flatMap { $0.isEmpty ? nil : $0 })
            }
        }
    }

    func write(_ data: Data) async -> Bool {
        await withCheckedContinuation { reply in
            connection.send(content: data, completion: .contentProcessed { reply.resume(returning: $0 == nil) })
        }
    }

    func closeInput() { connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent) }
    func close() { connection.cancel() }
    deinit { connection.cancel() }
}
