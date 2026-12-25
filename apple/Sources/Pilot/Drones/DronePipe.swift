import Foundation

/// The connection a pipe uses. A Drone that reconnects provides a new one.
protocol DronePipeClient: AnyObject, Sendable {
    func createPipe(_ command: String, key: String) async throws -> UUID
    func attachPipe(
        _ id: UUID, after cursor: DroneTerminalCursor, handler: @escaping @Sendable (DroneOutputBody) -> Void
    ) async throws
    func sendPipeInput(_ data: Data, at offset: UInt64, to id: UUID) async throws
    func acknowledgePipe(_ id: UUID, through cursor: DroneTerminalCursor) async
    func closePipe(_ id: UUID) async throws
}

extension DroneRemoteTerminalClient: DronePipeClient {}

/// One program on a Drone with its stdin and stdout.
///
/// The Drone keeps the program running through a dropped connection. The pipe
/// attaches again when `endpoint` offers a new client, and offsets make sure
/// no byte is lost or repeated. One caller reads and one caller writes.
actor DronePipe {
    enum Failure: Error, Equatable { case unavailable, closed, corrupted, tooMuchOutput, timedOut }

    typealias Endpoint = @Sendable () async -> (any DronePipeClient)?

    private static let acknowledgeBytes: UInt64 = 256 * 1_024
    private static let acknowledgeRecords: UInt64 = 64
    /// More than the Drone sends without an acknowledgement.
    private static let maximumPendingRecords = 20_000

    private let id: UUID
    private let endpoint: Endpoint
    private var client: (any DronePipeClient)?
    private var failure: (any Error)?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isAttaching = false
    private var clientMayHaveChanged = false
    private nonisolated(unsafe) var observer: (any NSObjectProtocol)?

    /// Chunks can arrive out of order; `consumed` is the last one read.
    private var pending: [UInt64: DroneOutputBody] = [:]
    private var consumed = DroneTerminalCursor.zero
    private var acknowledged = DroneTerminalCursor.zero
    private var isFinished = false
    private var inputOffset: UInt64 = 0

    static func open(_ command: String, endpoint: @escaping Endpoint) async throws -> DronePipe {
        guard let client = await endpoint() else { throw Failure.unavailable }
        let id = try await client.createPipe(command, key: "pipe-\(UUID().uuidString)")
        let pipe = DronePipe(id: id, endpoint: endpoint)
        await pipe.start()
        return pipe
    }

    private init(id: UUID, endpoint: @escaping Endpoint) {
        self.id = id
        self.endpoint = endpoint
    }

    deinit { observer.map(NotificationCenter.default.removeObserver) }

    private func start() async {
        observer = NotificationCenter.default.addObserver(
            forName: .droneTerminalClientDidChange, object: nil, queue: nil
        ) { [weak self] _ in Task { await self?.attach() } }
        await attach()
    }

    /// The program's next output, or nil once it has ended.
    func read() async throws -> Data? {
        await acknowledgeIfNeeded()
        while true {
            try Task.checkCancellation()
            if isFinished { return nil }
            if let chunk = pending.removeValue(forKey: consumed.sequence) {
                guard chunk.offset == consumed.offset else { throw fail(Failure.corrupted) }
                consumed = DroneTerminalCursor(output: chunk)
                isFinished = chunk.isFinal
                if !chunk.data.isEmpty { return chunk.data }
                continue
            }
            if let failure { throw failure }
            await waitForChange()
        }
    }

    /// Returns once the program has taken all of `data`.
    func write(_ data: Data) async throws {
        var rest = data[...]
        while !rest.isEmpty {
            let chunk = Data(rest.prefix(DroneLimits.maxInputBytes))
            try await send(chunk)
            rest = rest.dropFirst(chunk.count)
        }
    }

    /// Ends the program. A Drone that cannot be reached ends it by itself later.
    func close() async {
        guard !(failure is Failure) else { return }
        _ = fail(Failure.closed)
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
        let client = client
        self.client = nil
        try? await client?.closePipe(id)
    }

    private func send(_ chunk: Data) async throws {
        while true {
            try Task.checkCancellation()
            if let failure { throw failure }
            guard let current = client else {
                await waitForChange()
                continue
            }
            do {
                try await current.sendPipeInput(chunk, at: inputOffset, to: id)
                inputOffset += UInt64(chunk.count)
                return
            } catch let error as DroneRemoteTerminalError {
                throw fail(error)
            } catch {
                // Sent again to the next connection; the Drone skips a repeat.
                if client === current { client = nil }
                Task { await self.attach() }
            }
        }
    }

    private func attach() async {
        clientMayHaveChanged = true
        guard !isAttaching else { return }
        isAttaching = true
        defer { isAttaching = false }
        while clientMayHaveChanged, failure == nil, !isFinished {
            clientMayHaveChanged = false
            guard let current = await endpoint() else {
                client = nil
                continue
            }
            guard current !== client else { continue }
            do {
                try await current.attachPipe(id, after: resumeCursor) { [weak self] output in
                    Task { await self?.receive(output) }
                }
                client = current
                wake()
            } catch let error as DroneRemoteTerminalError {
                _ = fail(error)
            } catch {
                try? await Task.sleep(for: .milliseconds(250))
                clientMayHaveChanged = true
            }
        }
    }

    /// Everything before this has arrived; acknowledging it early would only
    /// free space on the Drone for output that is already held here.
    private var resumeCursor: DroneTerminalCursor {
        var cursor = consumed
        while let chunk = pending[cursor.sequence] { cursor = DroneTerminalCursor(output: chunk) }
        return cursor
    }

    private func receive(_ output: DroneOutputBody) {
        guard failure == nil, output.sequence >= consumed.sequence, pending[output.sequence] == nil else { return }
        guard pending.count < Self.maximumPendingRecords, output.data.count <= DroneLimits.maxOutputChunkBytes else {
            _ = fail(Failure.corrupted)
            return
        }
        pending[output.sequence] = output
        wake()
    }

    private func acknowledgeIfNeeded() async {
        guard consumed.offset - acknowledged.offset >= Self.acknowledgeBytes
            || consumed.sequence - acknowledged.sequence >= Self.acknowledgeRecords,
            let client else { return }
        acknowledged = consumed
        await client.acknowledgePipe(id, through: consumed)
    }

    private func fail(_ error: any Error) -> any Error {
        if failure == nil { failure = error }
        wake()
        return error
    }

    private func wake() {
        let current = waiters
        waiters.removeAll()
        current.forEach { $0.resume() }
    }

    private func waitForChange() async {
        await withTaskCancellationHandler {
            guard !Task.isCancelled else { return }
            await withCheckedContinuation { waiters.append($0) }
        } onCancel: {
            Task { await self.wake() }
        }
    }
}

// MARK: - Using a pipe

extension DronePipe {
    /// Runs `command` with `input` and returns everything it printed.
    static func output(
        of command: String, input: Data = Data(), limit: Int = 1_048_576, timeout: Duration = .seconds(60),
        endpoint: @escaping Endpoint
    ) async throws -> Data {
        let pipe = try await open(command, endpoint: endpoint)
        return try await pipe.finish(within: timeout) {
            async let written: Void = pipe.write(input)
            var output = Data()
            while let data = try await pipe.read() {
                guard output.count + data.count <= limit else { throw Failure.tooMuchOutput }
                output.append(data)
            }
            // A command may stop before it has read everything.
            _ = try? await written
            return output
        }
    }

    /// Joins the program to a local one until either of them ends. With
    /// `waitsForRemote`, only the program on the Drone decides that.
    func join(_ bridge: DroneTerminalBridge, waitsForRemote: Bool = false, maximumOutput: Int = .max) async throws {
        defer { bridge.close() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while let data = await bridge.readInput() { try await self.write(data) }
                if !waitsForRemote { await self.close() }
            }
            group.addTask {
                defer { bridge.close() }
                var total = 0
                while let data = try await self.read() {
                    total += data.count
                    guard total <= maximumOutput else { throw Failure.tooMuchOutput }
                    guard await bridge.writeAll(data) || waitsForRemote else { return }
                }
            }
            do {
                while try await group.next() != nil {}
            } catch {
                bridge.close()
                await close()
                if (error as? Failure) != .closed { throw error }
            }
        }
        await close()
    }

    /// Runs `body`, then ends the program, also when time runs out.
    func finish<Value: Sendable>(within timeout: Duration, _ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let deadline = Task {
            try await Task.sleep(for: timeout)
            await self.expire()
        }
        defer { deadline.cancel() }
        do {
            let value = try await withTaskCancellationHandler { try await body() } onCancel: { Task { await self.close() } }
            await close()
            return value
        } catch {
            await close()
            throw error
        }
    }

    private func expire() async {
        let client = client
        _ = fail(Failure.timedOut)
        self.client = nil
        try? await client?.closePipe(id)
    }
}
