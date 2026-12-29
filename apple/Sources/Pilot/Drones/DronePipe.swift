import Foundation

/// The connection a pipe uses. A Drone that reconnects provides a new one.
protocol DronePipeClient: AnyObject, Sendable {
    /// The Drone takes large pieces of input, many at once. Drones before
    /// 0.0.8 take one small piece at a time.
    var takesPipeInputAhead: Bool { get }
    var pipeInputWindowBytes: Int { get }
    var supportsHalfClose: Bool { get }
    var supportsWarmExec: Bool { get }
    func finishPipeInput(at offset: UInt64, to id: UUID) async throws
    func createPipe(_ command: String, key: String) async throws -> UUID
    func attachPipe(
        _ id: UUID, after cursor: DroneTerminalCursor, handler: @escaping @Sendable (DroneOutputBody) -> Void
    ) async throws
    func sendPipeInput(_ data: Data, at offset: UInt64, to id: UUID) async throws
    func acknowledgePipe(_ id: UUID, through cursor: DroneTerminalCursor) async
    func closePipe(_ id: UUID) async throws
    func probeWarmCopy(folder: String) async throws -> DroneExecProbeResultBody
    func startWarmExec(
        _ request: DroneExecStartBody,
        onOutput: @escaping @Sendable (DroneExecOutputBody) -> Void,
        onExit: @escaping @Sendable (DroneExecExitedBody) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> (sessionID: DroneSessionID, started: DroneExecStartedBody)
    func attachWarmExec(
        _ sessionID: DroneSessionID,
        afterSequence: UInt64,
        inputOffset: UInt64?,
        onOutput: @escaping @Sendable (DroneExecOutputBody) -> Void,
        onExit: @escaping @Sendable (DroneExecExitedBody) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws
    func sendWarmExecInput(_ data: Data, at offset: UInt64?, isFinal: Bool?, to sessionID: DroneSessionID) async throws
    func resizeWarmExec(_ size: DroneExecResizeBody, to sessionID: DroneSessionID) async throws
    func cancelWarmExec(_ sessionID: DroneSessionID) async throws
    func closeWarmExec(_ sessionID: DroneSessionID) async throws
}

extension DronePipeClient {
    var pipeInputWindowBytes: Int { takesPipeInputAhead ? DroneLimits.maxPipeWindowBytes : 0 }
    var supportsHalfClose: Bool { false }
    var supportsWarmExec: Bool { false }
    func finishPipeInput(at offset: UInt64, to id: UUID) async throws { throw DroneProtocolError.negotiationFailed }
    func probeWarmCopy(folder: String) async throws -> DroneExecProbeResultBody { throw DroneProtocolError.negotiationFailed }
    func startWarmExec(
        _ request: DroneExecStartBody,
        onOutput: @escaping @Sendable (DroneExecOutputBody) -> Void,
        onExit: @escaping @Sendable (DroneExecExitedBody) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> (sessionID: DroneSessionID, started: DroneExecStartedBody) { throw DroneProtocolError.negotiationFailed }
    func attachWarmExec(
        _ sessionID: DroneSessionID,
        afterSequence: UInt64,
        inputOffset: UInt64?,
        onOutput: @escaping @Sendable (DroneExecOutputBody) -> Void,
        onExit: @escaping @Sendable (DroneExecExitedBody) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws { throw DroneProtocolError.negotiationFailed }
    func sendWarmExecInput(_ data: Data, at offset: UInt64?, isFinal: Bool?, to sessionID: DroneSessionID) async throws {
        throw DroneProtocolError.negotiationFailed
    }
    func resizeWarmExec(_ size: DroneExecResizeBody, to sessionID: DroneSessionID) async throws {
        throw DroneProtocolError.negotiationFailed
    }
    func cancelWarmExec(_ sessionID: DroneSessionID) async throws { throw DroneProtocolError.negotiationFailed }
    func closeWarmExec(_ sessionID: DroneSessionID) async throws { throw DroneProtocolError.negotiationFailed }
}

extension DroneRemoteTerminalClient: DronePipeClient {}

/// One program on a Drone with its stdin and stdout.
///
/// The Drone keeps the program running through a dropped connection. The pipe
/// attaches again when `endpoint` offers a new client, and offsets make sure
/// no byte is lost or repeated. One caller reads and one caller writes.
actor DronePipe {
    enum Failure: Error, Equatable { case unavailable, closed, corrupted, tooMuchOutput, timedOut, abandoned }

    /// One piece of output and where it starts and ends.
    struct Piece: Sendable { var start: DroneTerminalCursor, end: DroneTerminalCursor, data: Data }

    typealias Endpoint = @Sendable () async -> (any DronePipeClient)?

    private static let acknowledgeBytes: UInt64 = 256 * 1_024
    private static let acknowledgeRecords: UInt64 = 64
    /// More than the Drone sends without an acknowledgement.
    private static let maximumPendingRecords = 20_000

    /// The program's session on the Drone.
    let id: UUID
    /// The reader says itself which output it no longer needs.
    private let readerAcknowledges: Bool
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
    /// Where the next input starts, and how much of it is still unanswered.
    private var inputOffset: UInt64 = 0
    private var activeWriters = 0
    private var inputClosing = false
    private var inputInFlight = 0
    private(set) var acceptedInput: UInt64 = 0
    private var inputAcceptedHandler: (@Sendable (Int) -> Void)?
    /// When the program last took input or printed something.
    private var lastActivity = ContinuousClock.now

    static func open(
        _ command: String,
        readerAcknowledges: Bool = false,
        onInputAccepted: (@Sendable (Int) -> Void)? = nil,
        endpoint: @escaping Endpoint
    ) async throws -> DronePipe {
        guard let client = await endpoint() else { throw Failure.unavailable }
        let id = try await client.createPipe(command, key: "pipe-\(UUID().uuidString)")
        let pipe = DronePipe(
            id: id,
            readerAcknowledges: readerAcknowledges,
            onInputAccepted: onInputAccepted,
            endpoint: endpoint
        )
        await pipe.start()
        return pipe
    }

    /// Returns to a program an earlier Pilot started, from a place in its
    /// output that was never acknowledged. It attaches once the Drone connects.
    static func resume(_ id: UUID, after cursor: DroneTerminalCursor, endpoint: @escaping Endpoint) async -> DronePipe {
        let pipe = DronePipe(id: id, readerAcknowledges: true, endpoint: endpoint)
        await pipe.start(after: cursor)
        return pipe
    }

    private init(
        id: UUID,
        readerAcknowledges: Bool,
        onInputAccepted: (@Sendable (Int) -> Void)? = nil,
        endpoint: @escaping Endpoint
    ) {
        self.id = id
        self.readerAcknowledges = readerAcknowledges
        self.inputAcceptedHandler = onInputAccepted
        self.endpoint = endpoint
    }

    deinit { observer.map(NotificationCenter.default.removeObserver) }

    private func start(after cursor: DroneTerminalCursor = .zero) async {
        consumed = cursor
        acknowledged = cursor
        observer = NotificationCenter.default.addObserver(
            forName: .droneTerminalClientDidChange, object: nil, queue: nil
        ) { [weak self] _ in Task { await self?.attach() } }
        await attach()
    }

    /// Whether the Drone has answered: the program is there, or is known to be gone.
    var isSettled: Bool { client != nil || failure != nil }

    /// Where the next `write` continues in the program's input.
    func continueInput(at offset: UInt64) { inputOffset = offset }

    /// The program's next output, or nil once it has ended.
    func read() async throws -> Data? { try await readPiece()?.data }

    func readPiece() async throws -> Piece? {
        if !readerAcknowledges { await acknowledgeIfNeeded() }
        while true {
            try Task.checkCancellation()
            if isFinished { return nil }
            if let chunk = pending.removeValue(forKey: consumed.sequence) {
                guard chunk.offset == consumed.offset else { throw fail(Failure.corrupted) }
                let start = consumed
                consumed = DroneTerminalCursor(output: chunk)
                isFinished = chunk.isFinal
                if !chunk.data.isEmpty { return Piece(start: start, end: consumed, data: chunk.data) }
                continue
            }
            if let failure { throw failure }
            await waitForChange()
        }
    }

    /// The size of input the Drone takes at once.
    var pieceBytes: Int { client?.takesPipeInputAhead == true ? DroneLimits.maxPipeInputBytes : DroneLimits.maxInputBytes }

    /// Whether the connected peer negotiated `pipe.v3` stdin EOF half-close.
    var supportsHalfClose: Bool { client?.supportsHalfClose == true }

    func setOnInputAccepted(_ handler: (@Sendable (Int) -> Void)?) {
        inputAcceptedHandler = handler
    }

    /// Returns once all of `data` is on its way. A Drone that takes input
    /// ahead holds some of it for the program; `flush` waits for the program.
    func write(_ data: Data) async throws {
        guard !inputClosing else { throw Failure.closed }
        activeWriters += 1
        defer { activeWriters -= 1; wake() }
        var rest = data[...]
        while !rest.isEmpty {
            let chunk = Data(rest.prefix(pieceBytes))
            while inputInFlight > 0, inputInFlight + chunk.count > windowBytes {
                try checkUsable()
                await waitForChange()
            }
            try checkUsable()
            let offset = inputOffset
            inputOffset += UInt64(chunk.count)
            inputInFlight += chunk.count
            // The offset puts each piece in its place, whichever arrives first.
            Task { await self.deliver(chunk, at: offset) }
            rest = rest.dropFirst(chunk.count)
        }
        if client?.takesPipeInputAhead != true { try await flush() }
    }

    /// Returns once the program has taken everything written so far.
    func flush() async throws {
        while inputInFlight > 0 {
            try checkUsable()
            await waitForChange()
        }
        try checkUsable()
    }

    private func finishFiniteInput(_ bytes: Data) async throws {
        try await write(bytes)
        if client?.supportsHalfClose == true { try await finishInput() }
    }

    func finishInput() async throws {
        if let client, !client.supportsHalfClose { throw DroneProtocolError.negotiationFailed }
        inputClosing = true
        while activeWriters > 0 { try checkUsable(); await waitForChange() }
        try await flush()
        try await send(Data(), at: inputOffset, final: true)
    }

    private var windowBytes: Int { client?.pipeInputWindowBytes ?? 0 }

    private func checkUsable() throws {
        try Task.checkCancellation()
        if let failure { throw failure }
    }

    private func deliver(_ chunk: Data, at offset: UInt64) async {
        do {
            try await send(chunk, at: offset)
            acceptedInput += UInt64(chunk.count)
            inputAcceptedHandler?(chunk.count)
        } catch { _ = fail(error) }
        inputInFlight -= chunk.count
        lastActivity = .now
        wake()
    }

    /// Ends the program. A Drone that cannot be reached ends it by itself later.
    /// There is nothing to wait for when the program has already ended.
    func close(waiting: Bool = true) async {
        guard !(failure is Failure) else { return }
        _ = fail(Failure.closed)
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
        let client = client
        self.client = nil
        let closing = Task { [id] in try? await client?.closePipe(id) }
        if waiting { _ = await closing.value }
    }

    /// Lets go of the program without ending it, for a later `resume`.
    func abandon() {
        _ = fail(Failure.abandoned)
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
        client = nil
    }

    private func send(_ chunk: Data, at offset: UInt64, final: Bool = false) async throws {
        while true {
            if let failure { throw failure }
            guard let current = client else {
                await waitForChange()
                continue
            }
            do {
                if final { return try await current.finishPipeInput(at: offset, to: id) }
                return try await current.sendPipeInput(chunk, at: offset, to: id)
            } catch {
                guard Self.isTransient(error) else { throw error }
                // Sent again to the next connection; the Drone skips a repeat.
                if client === current { client = nil }
                Task { await self.attach() }
            }
        }
    }

    private static func isTransient(_ error: any Error) -> Bool {
        if error as? DroneProtocolError == .disconnected { return true }
        if case DroneRemoteTerminalError.remote(let code) = error, code == "disconnected" { return true }
        guard let transport = error as? DroneTransportError else { return false }
        switch transport {
        case .transportUnavailable, .connectionFailed, .timedOut, .disconnected, .heartbeatTimedOut: return true
        default: return false
        }
    }

    private func attach() async {
        clientMayHaveChanged = true
        guard !isAttaching else { return }
        isAttaching = true
        defer { isAttaching = false }
        while clientMayHaveChanged, failure == nil {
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
            } catch {
                guard Self.isTransient(error) else { _ = fail(error); return }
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
        lastActivity = .now
        wake()
    }

    private func acknowledgeIfNeeded() async {
        guard consumed.offset - acknowledged.offset >= Self.acknowledgeBytes
            || consumed.sequence - acknowledged.sequence >= Self.acknowledgeRecords,
            let client else { return }
        acknowledged = consumed
        await client.acknowledgePipe(id, through: consumed)
    }

    func acknowledge(through cursor: DroneTerminalCursor) async {
        acknowledged = cursor
        await client?.acknowledgePipe(id, through: cursor)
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
            async let written: Void = pipe.finishFiniteInput(input)
            var output = Data()
            while let data = try await pipe.read() {
                guard output.count + data.count <= limit else { throw Failure.tooMuchOutput }
                output.append(data)
            }
            // A command may stop before it has read everything.
            _ = try? await written
            await pipe.close(waiting: false)
            return output
        }
    }

    /// Joins the program to a local one until either of them ends. With
    /// `waitsForRemote`, only the program on the Drone decides that.
    func join(_ bridge: DroneSocketBridge, waitsForRemote: Bool = false, maximumOutput: Int = .max) async throws {
        defer { bridge.close() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while let data = await bridge.readInput() { try await self.write(data) }
                if await self.client?.supportsHalfClose == true {
                    try await self.finishInput()
                } else if !waitsForRemote { await self.close() }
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

    /// Runs `body` for as long as the program keeps taking input or printing,
    /// however long that is, and ends the program once it stops moving.
    func finish<Value: Sendable>(
        stallingAfter limit: Duration, _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        lastActivity = .now
        let watch = Task {
            while true {
                let idle = self.idleTime
                guard idle < limit else { return await self.expire() }
                try await Task.sleep(for: limit - idle)
            }
        }
        defer { watch.cancel() }
        do {
            let value = try await withTaskCancellationHandler { try await body() } onCancel: { Task { await self.close() } }
            await close()
            return value
        } catch {
            await close()
            throw error
        }
    }

    private var idleTime: Duration { ContinuousClock.now - lastActivity }

    private func expire() async {
        let client = client
        _ = fail(Failure.timedOut)
        self.client = nil
        try? await client?.closePipe(id)
    }
}

/// Runs Pilot's own helper commands on one Drone.
struct DroneShell: Sendable {
    let endpoint: DronePipe.Endpoint

    func output(_ script: String, input: Data = Data(), limit: Int = 65_536, timeout: Duration = .seconds(60)) async throws -> Data {
        try await DronePipe.output(of: script, input: input, limit: limit, timeout: timeout, endpoint: endpoint)
    }

    func text(_ script: String, timeout: Duration = .seconds(60)) async throws -> String {
        String(decoding: try await output(script, timeout: timeout), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
