import Foundation
import os

/// What Pilot needs to return to a command on a Drone after it was closed.
///
/// It names the command's session there and how far its output and input got.
/// The command itself, its output, and typed keys are never written to disk.
struct RoutedCommand: Codable, Sendable {
    /// A place in the command's output to continue from. The same bytes after
    /// it always give the same text, so what was already shown can be skipped.
    struct Checkpoint: Codable, Sendable {
        var cursor = DroneTerminalCursor.zero
        /// Bytes of the piece at `cursor` that belong to earlier records.
        var skip = 0
        /// The start of a path each stream held back, by stream.
        var held: [String: Data] = [:]
        /// How much output was passed on before this place.
        var shown: UInt64 = 0
    }

    var paneID: UUID, droneID: UUID, droneName: String
    /// The project here, and its copy on the Drone.
    var root: String, folder: String
    var isTerminal: Bool
    var pipeID: UUID
    var scratch: DroneScratchpad?
    var agentWorkspace: UUID?

    var returnPaths: [(from: String, to: String)] {
        var paths = [(from: folder, to: root)]
        if let scratch, scratch.remote != folder { paths.append((scratch.remote, scratch.root)) }
        return paths
    }
    /// Whether this command runs over persistent warm `exec.v1` rather than legacy `DronePipe`.
    var isWarmExec: Bool
    /// Whether the Drone has the whole command. Until then nothing has run.
    var isSent = false
    var output = Checkpoint()
    /// Where typed keys start in the program's input.
    var inputBase: UInt64 = 0
    /// The last keys sent. The Drone may or may not have taken them.
    var inputStart: UInt64 = 0
    var inputEnd: UInt64 = 0

    init(
        paneID: UUID, droneID: UUID, droneName: String,
        root: String, folder: String, isTerminal: Bool,
        pipeID: UUID, isWarmExec: Bool = false, scratch: DroneScratchpad? = nil, agentWorkspace: UUID? = nil
    ) {
        self.paneID = paneID
        self.droneID = droneID
        self.droneName = droneName
        self.root = root
        self.folder = folder
        self.isTerminal = isTerminal
        self.scratch = scratch
        self.agentWorkspace = agentWorkspace
        self.pipeID = pipeID
        self.isWarmExec = isWarmExec
    }

    private enum CodingKeys: String, CodingKey {
        case paneID, droneID, droneName, root, folder, isTerminal, pipeID, isWarmExec
        case scratch, agentWorkspace, isSent, output, inputBase, inputStart, inputEnd
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paneID = try c.decode(UUID.self, forKey: .paneID)
        droneID = try c.decode(UUID.self, forKey: .droneID)
        droneName = try c.decode(String.self, forKey: .droneName)
        root = try c.decode(String.self, forKey: .root)
        folder = try c.decode(String.self, forKey: .folder)
        isTerminal = try c.decode(Bool.self, forKey: .isTerminal)
        pipeID = try c.decode(UUID.self, forKey: .pipeID)
        scratch = try c.decodeIfPresent(DroneScratchpad.self, forKey: .scratch)
        agentWorkspace = try c.decodeIfPresent(UUID.self, forKey: .agentWorkspace)
        isWarmExec = try c.decodeIfPresent(Bool.self, forKey: .isWarmExec) ?? false
        isSent = try c.decodeIfPresent(Bool.self, forKey: .isSent) ?? false
        output = try c.decodeIfPresent(Checkpoint.self, forKey: .output) ?? Checkpoint()
        inputBase = try c.decodeIfPresent(UInt64.self, forKey: .inputBase) ?? 0
        inputStart = try c.decodeIfPresent(UInt64.self, forKey: .inputStart) ?? 0
        inputEnd = try c.decodeIfPresent(UInt64.self, forKey: .inputEnd) ?? 0
    }
}

/// A `RoutedCommand` in `~/.pilot/commands`. The name tells a new shell in the
/// same pane that there is a typed command (`t`) to return to.
final class RoutedCommandFile: Sendable {
    private static let maximumBytes = 65_536
    private static let maximumFiles = 256

    let token: UUID
    private let folder: URL
    private let name: String
    private let state: OSAllocatedUnfairLock<RoutedCommand>

    var value: RoutedCommand { state.withLock { $0 } }
    /// Written by a command that was stopped while Pilot was closed.
    var isStopped: Bool { FileManager.default.fileExists(atPath: stopMark.path) }
    private var stopMark: URL { folder.appendingPathComponent(token.uuidString.lowercased() + ".stop") }

    init(_ command: RoutedCommand, token: UUID = UUID(), in folder: URL) {
        self.token = token
        self.folder = folder
        name = "\(command.paneID.uuidString.lowercased()).\(command.isTerminal ? "t" : "c").\(token.uuidString.lowercased()).json"
        state = OSAllocatedUnfairLock(initialState: command)
        update { _ in }
    }

    func update(_ change: @Sendable (inout RoutedCommand) -> Void) {
        state.withLock { command in
            change(&command)
            guard let data = try? JSONEncoder().encode(command) else { return }
            let file = folder.appendingPathComponent(name)
            // Without a record the command still runs; it just can't be found again.
            try? data.write(to: file, options: .atomic)
            chmod(file.path, 0o600)
        }
    }

    func remove() {
        state.withLock { _ in
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            try? FileManager.default.removeItem(at: stopMark)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(token.uuidString.lowercased() + ".lock"))
        }
    }

    /// The commands an earlier Pilot left. Anything unreadable is removed.
    static func load(from folder: URL) -> [RoutedCommandFile] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.filter { $0.pathExtension == "json" }.prefix(maximumFiles).compactMap { file in
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maximumBytes,
                  let data = try? Data(contentsOf: file), let command = try? JSONDecoder().decode(RoutedCommand.self, from: data),
                  let token = UUID(uuidString: file.deletingPathExtension().pathExtension), command.root.hasPrefix("/"), command.folder.hasPrefix("/"),
                  command.output.skip >= 0, command.inputStart <= command.inputEnd, command.inputEnd - command.inputStart <= UInt64(DroneLimits.maxInputBytes)
            else {
                try? FileManager.default.removeItem(at: file)
                return nil
            }
            return RoutedCommandFile(command, token: token, in: folder)
        }
    }
}

/// What a returning `pilot-route` has already shown and had confirmed. A new
/// shell that takes over a command knows neither.
struct RoutedCommandPosition: Sendable {
    var shown: UInt64?
    var confirmed: UInt64?
}

/// Decodes framed (`'I'` input / `'W'` resize) or legacy raw bytes from `pilot-route`.
struct RoutedClientStream {
    enum Event: Sendable {
        case input(Data)
        case resize(DroneExecResizeBody)
    }

    private let client: DroneSocketBridge
    private let framed: Bool
    private var buffer: Data

    init(client: DroneSocketBridge, framed: Bool, initial: Data) {
        self.client = client
        self.framed = framed
        self.buffer = initial
    }

    mutating func next() async throws -> Event? {
        if !framed {
            if !buffer.isEmpty {
                let data = buffer
                buffer = Data()
                return .input(data)
            }
            guard let more = await client.readInput() else { return nil }
            return .input(more)
        }
        while true {
            if buffer.count >= 5 {
                let kind = buffer[buffer.startIndex]
                let length = buffer.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self))) }
                guard length <= RoutedCommandRelay.maximumFrameBytes else { throw RoutedCommandRelay.Failure.malformed }
                if buffer.count >= 5 + length {
                    let payload = Data(buffer.dropFirst(5).prefix(length))
                    buffer = Data(buffer.dropFirst(5 + length))
                    switch kind {
                    case 73: // "I"
                        if !payload.isEmpty { return .input(payload) }
                    case 87: // "W"
                        guard payload.count == 8 else { throw RoutedCommandRelay.Failure.malformed }
                        let rows = payload.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt16.self)) }
                        let cols = payload.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self)) }
                        let xpixel = payload.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt16.self)) }
                        let ypixel = payload.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self)) }
                        guard rows > 0, cols > 0, rows <= DroneLimits.maxTerminalRows, cols <= DroneLimits.maxTerminalColumns else {
                            continue
                        }
                        return .resize(DroneExecResizeBody(columns: cols, rows: rows, xpixel: xpixel, ypixel: ypixel))
                    default:
                        throw RoutedCommandRelay.Failure.malformed
                    }
                    continue
                }
            }
            guard let more = await client.readInput() else { return nil }
            buffer.append(more)
        }
    }
}

/// Passes one command's output and keys between its terminal and a legacy `DronePipe`.
enum RoutedCommandRelay {
    enum Failure: Error { case malformed }

    static let maximumFrameBytes = 65_536
    private static let checkpointBytes: UInt64 = 256 * 1_024
    private static let checkpointRecords: UInt64 = 256

    /// Returns the command's `X` record, or nil when the program here went
    /// away first, which stops the command.
    static func run(
        _ pipe: DronePipe, _ file: RoutedCommandFile, from position: RoutedCommandPosition,
        typed: Data, framed: Bool = false, client: DroneSocketBridge
    ) async throws -> Data? {
        let start = file.value
        let keys = Task {
            try await passKeys(pipe, file, from: position, typed: typed, framed: framed, client: client)
            if !Task.isCancelled { await pipe.close() }
        }
        defer { keys.cancel() }

        let back = start.returnPaths
        var rewriters = ["O": PathRewriter(back, held: start.output.held["O"]), "R": PathRewriter(back, held: start.output.held["R"])]
        var shown = start.output.shown
        var repeated = position.shown.map { $0 > shown ? $0 - shown : 0 } ?? 0
        func pass(_ kind: String, _ text: Data) async {
            shown += UInt64(text.count)
            let known = min(repeated, UInt64(text.count))
            repeated -= known
            let new = Data(text.dropFirst(Int(known)))
            if !new.isEmpty { await send(kind, new, to: client) }
        }

        var buffer = Data(), pieces: [(start: DroneTerminalCursor, size: Int)] = [], used = 0
        func drop(_ count: Int) {
            buffer = Data(buffer.dropFirst(count))
            used += count
            while let first = pieces.first, used >= first.size {
                used -= first.size
                pieces.removeFirst()
            }
        }
        var skip = start.output.skip
        var saved = start.output.cursor
        while true {
            let piece: DronePipe.Piece?
            do { piece = try await pipe.readPiece() } catch DronePipe.Failure.closed { return nil }
            guard let piece else { throw DronePipe.Failure.closed }
            buffer.append(piece.data)
            pieces.append((piece.start, piece.data.count))
            guard buffer.count >= skip else { throw Failure.malformed }
            if skip > 0 { drop(skip); skip = 0 }
            while buffer.count >= 5 {
                let size = buffer.dropFirst().prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard size <= maximumFrameBytes else { throw Failure.malformed }
                guard buffer.count >= 5 + size else { break }
                let kind = String(decoding: buffer.prefix(1), as: UTF8.self)
                let content = Data(buffer.dropFirst(5).prefix(size))
                if kind == "X" {
                    guard !content.isEmpty else { throw Failure.malformed }
                    for kind in ["O", "R"] { await pass(kind, rewriters[kind]?.rewrite(Data(), isLast: true) ?? Data()) }
                    return content
                }
                drop(5 + size)
                guard let text = rewriters[kind]?.rewrite(content) else { throw Failure.malformed }
                await pass(kind, text)
            }
            let place = pieces.first?.start ?? piece.end
            guard place.offset - saved.offset >= checkpointBytes || place.sequence - saved.sequence >= checkpointRecords else { continue }
            saved = place
            let checkpoint = RoutedCommand.Checkpoint(cursor: place, skip: used, held: rewriters.mapValues(\.held), shown: shown)
            // The Drone may forget what comes before, so this goes first.
            file.update { $0.output = checkpoint }
            await pipe.acknowledge(through: place)
        }
    }

    /// Sends one piece at a time and confirms it, so a command that returns
    /// knows which keys to send again. Reading is also how its end is noticed.
    private static func passKeys(
        _ pipe: DronePipe, _ file: RoutedCommandFile, from position: RoutedCommandPosition,
        typed: Data, framed: Bool, client: DroneSocketBridge
    ) async throws {
        let command = file.value
        var next = position.confirmed == command.inputEnd ? command.inputEnd : command.inputStart
        // The Drone skips a piece it already has, but not a part of one. A new
        // shell can't repeat the last piece, so it goes past it byte by byte.
        let doubtful = Int(command.inputEnd - next)
        var sizes = position.confirmed == nil ? Array(repeating: 1, count: doubtful) : doubtful > 0 ? [doubtful] : []
        await pipe.continueInput(at: command.inputBase + next)
        var stream = RoutedClientStream(client: client, framed: framed, initial: typed)
        var waiting = Data()
        while true {
            let wanted = sizes.first ?? 1
            while waiting.count < wanted {
                guard let event = try await stream.next() else { return }
                switch event {
                case .input(let more): waiting.append(more)
                case .resize: continue // Legacy DronePipe runner has no resize channel.
                }
            }
            let piece = Data(waiting.prefix(sizes.first ?? DroneLimits.maxInputBytes))
            waiting = Data(waiting.dropFirst(piece.count))
            if !sizes.isEmpty { sizes.removeFirst() }
            guard command.isTerminal else { continue }
            let from = next, to = next + UInt64(piece.count)
            file.update { $0.inputStart = from; $0.inputEnd = to }
            try await pipe.write(piece)
            try await pipe.flush()
            next = to
            await send("A", withUnsafeBytes(of: to.bigEndian) { Data($0) }, to: client)
        }
    }

    static func send(_ kind: String, _ data: Data, to client: DroneSocketBridge) async {
        _ = await client.writeAll(Data(kind.utf8) + length(data.count) + data)
    }

    static func length(_ count: Int) -> Data {
        withUnsafeBytes(of: UInt32(count).bigEndian) { Data($0) }
    }
}

/// Passes one command's output, keystrokes, and `SIGWINCH` resizes over persistent `exec.v1`.
enum RoutedWarmExecRelay {
    enum Event: Sendable {
        case output(DroneExecOutputBody)
        case exited(DroneExecExitedBody)
    }

    struct Result: Sendable {
        let exitCode: UInt8
        let cwd: String?
        let dirtyGeneration: UInt64?
    }

    static func run(
        sessionID: DroneSessionID,
        stream: AsyncStream<Event>,
        remoteClient: any DronePipeClient,
        file: RoutedCommandFile,
        from position: RoutedCommandPosition,
        typed: Data,
        framed: Bool,
        client: DroneSocketBridge
    ) async throws -> Result? {
        let start = file.value
        let keys = Task {
            try await passClientEvents(
                sessionID: sessionID, remoteClient: remoteClient, file: file,
                from: position, typed: typed, framed: framed, client: client
            )
            if !Task.isCancelled {
                try? await remoteClient.cancelWarmExec(sessionID)
            }
        }
        defer { keys.cancel() }

        let back = [(from: start.folder, to: start.root)]
        var rewriters: [DroneExecStream: PathRewriter] = [
            .stdout: PathRewriter(back, held: start.output.held["O"]),
            .stderr: PathRewriter(back, held: start.output.held["R"]),
        ]
        var shown = start.output.shown
        var repeated = position.shown.map { $0 > shown ? $0 - shown : 0 } ?? 0
        func pass(_ streamKind: DroneExecStream, _ text: Data) async {
            shown += UInt64(text.count)
            let known = min(repeated, UInt64(text.count))
            repeated -= known
            let new = Data(text.dropFirst(Int(known)))
            if !new.isEmpty {
                await RoutedCommandRelay.send(streamKind == .stdout ? "O" : "R", new, to: client)
            }
        }

        var lastSequence = start.output.cursor.sequence
        var sinceCheckpoint = 0
        for await event in stream {
            switch event {
            case .output(let chunk):
                guard chunk.sequence >= lastSequence else { continue }
                lastSequence = chunk.sequence + 1
                let rewritten = rewriters[chunk.stream]?.rewrite(chunk.data) ?? chunk.data
                await pass(chunk.stream, rewritten)
                sinceCheckpoint += chunk.data.count
                if sinceCheckpoint >= 256 * 1_024 {
                    sinceCheckpoint = 0
                    let checkpoint = RoutedCommand.Checkpoint(
                        cursor: DroneTerminalCursor(sequence: lastSequence, offset: 0),
                        skip: 0,
                        held: ["O": rewriters[.stdout]?.held ?? Data(), "R": rewriters[.stderr]?.held ?? Data()],
                        shown: shown
                    )
                    file.update { $0.output = checkpoint }
                }
            case .exited(let exited):
                for kind in [DroneExecStream.stdout, .stderr] {
                    await pass(kind, rewriters[kind]?.rewrite(Data(), isLast: true) ?? Data())
                }
                let code = UInt8(clamping: max(0, min(exited.exitCode, 255)))
                return Result(exitCode: code, cwd: exited.cwd, dirtyGeneration: exited.dirtyGeneration)
            }
        }
        if client.isPeerGone { return nil }
        throw DronePipe.Failure.closed
    }

    private static func passClientEvents(
        sessionID: DroneSessionID,
        remoteClient: any DronePipeClient,
        file: RoutedCommandFile,
        from position: RoutedCommandPosition,
        typed: Data,
        framed: Bool,
        client: DroneSocketBridge
    ) async throws {
        let command = file.value
        var next = position.confirmed == command.inputEnd ? command.inputEnd : command.inputStart
        var stream = RoutedClientStream(client: client, framed: framed, initial: typed)
        while let event = try await stream.next() {
            switch event {
            case .resize(let size):
                guard command.isTerminal else { continue }
                try? await remoteClient.resizeWarmExec(size, to: sessionID)
            case .input(let data):
                guard command.isTerminal, !data.isEmpty else { continue }
                var rest = data[...]
                while !rest.isEmpty {
                    let piece = Data(rest.prefix(DroneLimits.maxInputBytes))
                    rest = rest.dropFirst(piece.count)
                    let from = next, to = next + UInt64(piece.count)
                    file.update { $0.inputStart = from; $0.inputEnd = to }
                    try await remoteClient.sendWarmExecInput(piece, at: from, isFinal: nil, to: sessionID)
                    next = to
                    await RoutedCommandRelay.send("A", withUnsafeBytes(of: to.bigEndian) { Data($0) }, to: client)
                }
            }
        }
    }
}
