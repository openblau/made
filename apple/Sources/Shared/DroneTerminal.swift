import Foundation

struct DroneTerminalCursor: Codable, Equatable, Sendable {
    static let zero = DroneTerminalCursor(sequence: 0, offset: 0)

    let sequence: UInt64
    let offset: UInt64

    init(sequence: UInt64, offset: UInt64) {
        self.sequence = sequence
        self.offset = offset
    }

    init(output: DroneOutputBody) {
        sequence = output.sequence + 1
        offset = output.offset + UInt64(output.data.count)
    }

    var attachBody: DroneAttachBody {
        DroneAttachBody(afterSequence: sequence, afterOffset: offset)
    }

    func attachBody(
        dimensions: DroneResizeBody? = nil,
        resyncIfGapped: Bool? = nil
    ) -> DroneAttachBody {
        DroneAttachBody(
            afterSequence: sequence,
            afterOffset: offset,
            columns: dimensions?.columns,
            rows: dimensions?.rows,
            xpixel: dimensions?.xpixel,
            ypixel: dimensions?.ypixel,
            resyncIfGapped: resyncIfGapped
        )
    }
}

extension DroneAttachedBody {
    var terminalCursor: DroneTerminalCursor {
        DroneTerminalCursor(sequence: cursor.sequence, offset: cursor.offset)
    }

    var resizeBody: DroneResizeBody {
        DroneResizeBody(columns: columns, rows: rows, xpixel: xpixel, ypixel: ypixel)
    }

    init(
        cursor: DroneTerminalCursor,
        didResync: Bool = false,
        droppedBytes: UInt64 = 0,
        columns: UInt16,
        rows: UInt16,
        xpixel: UInt16? = nil,
        ypixel: UInt16? = nil
    ) {
        self.init(
            cursor: Cursor(sequence: cursor.sequence, offset: cursor.offset),
            didResync: didResync,
            droppedBytes: droppedBytes,
            columns: columns,
            rows: rows,
            xpixel: xpixel,
            ypixel: ypixel
        )
    }
}

struct DroneTerminalAttachResult: Equatable, Sendable {
    let snapshot: DroneTerminalSnapshot
    let attachedBody: DroneAttachedBody
}

struct DroneTerminalConfiguration: Sendable {
    var maximumLiveSessions = DroneLimits.maxLiveSessions
    var maximumInputBytes = DroneLimits.maxInputBytes
    var maximumInputsPerSecond = 128
    var maximumInputBurst = 256
    var maximumScrollbackBytes = DroneLimits.maxTerminalScrollbackBytes
    var maximumScrollbackRecords = 16_384
    var maximumReconnectQueueBytes = DroneLimits.maxReconnectQueueBytes
    var maximumReconnectQueueRecords = DroneLimits.maxReconnectQueueRecords
    var maximumFastCommandBytes = 4 * 1_024
    var persistenceDebounceInterval: TimeInterval = 1.0
    var idleCompactionDelay: TimeInterval = 5.0
    var maximumIdempotencyEntries = DroneLimits.maxIdempotencyEntries
    var idempotencyLifetime = DroneLimits.idempotencyLifetime
    /// Finished (closed or exited) terminals kept per pairing (#442). One that
    /// an unexpired create record references is never dropped, so a pairing
    /// keeps at most this many or its referenced ones, whichever is larger.
    var maximumRetainedSessionsPerPairing = DroneLimits.maxIdempotencyEntries
    /// Upper-bound encoded bytes of the terminal and create-idempotency records
    /// one pairing may hold in `terminals.json` (#442). It fits a full create
    /// allowance plus retained terminals with an empty environment; a create
    /// that would pass it returns `resourceLimit` for that pairing only.
    var maximumPairingCatalogBytes = 2 * 1_048_576
    /// The whole catalog: every pairing the worker can hold at its full budget,
    /// plus the envelope, so one pairing never fills the file for another.
    var maximumCatalogBytes = DroneLimits.maxPairedWorkers * 2 * 1_048_576 + 65_536

    init() {}
}

enum DroneTerminalRuntimeState: String, Codable, Sendable {
    case detached
    case attached
    case exited
    case closed
}

struct DroneTerminalSnapshot: Equatable, Sendable {
    let sessionID: DroneSessionID
    let workspaceID: UUID
    let state: DroneTerminalRuntimeState
    let columns: UInt16
    let rows: UInt16
    let cursor: DroneTerminalCursor
    let isBackpressured: Bool
    let requiresResynchronization: Bool
}

struct DroneTerminalOutputPage: Equatable, Sendable {
    let chunks: [DroneOutputBody]
    let cursor: DroneTerminalCursor
    let isBackpressured: Bool
    let isFinal: Bool
}

enum DroneTerminalError: Error, Equatable {
    case invalidSession
    case unauthorized
    case invalidState
    case attachmentConflict
    case invalidCursor
    case outputGap
    case resourceLimit
    case inputRateLimit
    case malformedInput
    case persistenceFailed
    case processFailed
    case tmuxUnavailable
}

protocol DroneTerminalServicing: Actor {
    func create(
        _ body: DroneCreateBody,
        pairingID: UUID,
        idempotencyKey: String
    ) async throws -> DroneTerminalSnapshot
    func attach(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID,
        after cursor: DroneTerminalCursor
    ) async throws -> DroneTerminalSnapshot
    func resynchronize(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) async throws -> DroneTerminalSnapshot
    func input(
        _ data: Data,
        sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) throws
    func readOutput(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID,
        maximumChunks: Int
    ) throws -> DroneTerminalOutputPage
    func acknowledge(
        _ cursor: DroneTerminalCursor,
        sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) throws
    func resize(
        columns: UInt16,
        rows: UInt16,
        sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) async throws
    func detach(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) throws
    func disconnect(pairingID: UUID, connectionID: UUID)
    func interrupt(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) throws
    func runFastCommand(
        _ command: String,
        sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) async throws
    func activity(
        _ sessionID: DroneSessionID,
        pairingID: UUID
    ) async throws -> DroneActivityBody
    func workingDirectory(
        _ sessionID: DroneSessionID,
        pairingID: UUID
    ) async throws -> DroneWorkingDirectoryBody
    func close(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID?
    ) async throws
}

struct DroneTerminalOutputBuffer {
    private var storage: [DroneOutputBody?] = []
    private var head = 0
    private var chunkCount = 0
    private(set) var baseCursor: DroneTerminalCursor
    private(set) var endCursor: DroneTerminalCursor
    private(set) var byteCount = 0
    let maximumBytes: Int
    let maximumRecords: Int

    var chunks: [DroneOutputBody] {
        guard chunkCount > 0 else { return [] }
        var ordered: [DroneOutputBody] = []
        ordered.reserveCapacity(chunkCount)
        let mask = storage.count - 1
        for offset in 0 ..< chunkCount {
            if let chunk = storage[(head + offset) & mask] {
                ordered.append(chunk)
            }
        }
        return ordered
    }

    init(
        baseCursor: DroneTerminalCursor = .zero,
        maximumBytes: Int = DroneLimits.maxTerminalScrollbackBytes,
        maximumRecords: Int = 16_384
    ) {
        self.baseCursor = baseCursor
        endCursor = baseCursor
        self.maximumBytes = maximumBytes
        self.maximumRecords = maximumRecords
    }

    mutating func append(data: Data, isFinal: Bool = false) throws {
        guard data.count <= DroneLimits.maxOutputChunkBytes,
              !data.isEmpty || isFinal,
              endCursor.sequence < UInt64.max,
              endCursor.offset <= UInt64.max - UInt64(data.count)
        else { throw DroneTerminalError.resourceLimit }
        let output = DroneOutputBody(
            sequence: endCursor.sequence,
            offset: endCursor.offset,
            data: data,
            isFinal: isFinal
        )
        if chunkCount == storage.count {
            growStorage()
        }
        let mask = storage.count - 1
        storage[(head + chunkCount) & mask] = output
        chunkCount += 1
        byteCount += data.count
        endCursor = DroneTerminalCursor(output: output)
        trim()
    }

    func replay(after cursor: DroneTerminalCursor) throws -> [DroneOutputBody] {
        try replay(after: cursor, maximumChunks: chunkCount)
    }

    func replay(after cursor: DroneTerminalCursor, maximumChunks: Int) throws -> [DroneOutputBody] {
        if cursor == endCursor { return [] }
        guard let start = logicalIndex(for: cursor) else { throw DroneTerminalError.outputGap }
        let limit = min(chunkCount - start, max(0, maximumChunks))
        guard limit > 0 else { return [] }
        var result: [DroneOutputBody] = []
        result.reserveCapacity(limit)
        let mask = storage.count - 1
        for offset in 0 ..< limit {
            if let chunk = storage[(head + start + offset) & mask] {
                result.append(chunk)
            }
        }
        return result
    }

    var storageCapacity: Int { storage.count }

    func contains(_ cursor: DroneTerminalCursor) -> Bool {
        cursor == endCursor || logicalIndex(for: cursor) != nil
    }

    /// Shrinks the ring backing storage to the smallest power-of-two capacity
    /// fitting `chunkCount` (or empty when zero) without changing any stored
    /// `(sequence, offset)` cursor boundary.
    mutating func compactStorage() {
        guard chunkCount > 0 else {
            storage.removeAll(keepingCapacity: false)
            head = 0
            return
        }
        var targetCapacity = 16
        while targetCapacity < chunkCount {
            targetCapacity *= 2
        }
        guard targetCapacity < storage.count else { return }
        var compacted = [DroneOutputBody?](repeating: nil, count: targetCapacity)
        let oldMask = storage.count - 1
        for offset in 0 ..< chunkCount {
            if let chunk = storage[(head + offset) & oldMask] {
                compacted[offset] = DroneOutputBody(
                    sequence: chunk.sequence,
                    offset: chunk.offset,
                    data: Data(chunk.data),
                    isFinal: chunk.isFinal
                )
            }
        }
        storage = compacted
        head = 0
    }

    private func logicalIndex(for cursor: DroneTerminalCursor) -> Int? {
        guard chunkCount > 0, cursor.sequence >= baseCursor.sequence else { return nil }
        let delta = cursor.sequence - baseCursor.sequence
        guard delta < UInt64(chunkCount) else { return nil }
        let index = Int(delta)
        let slot = (head + index) & (storage.count - 1)
        guard let chunk = storage[slot],
              chunk.sequence == cursor.sequence,
              chunk.offset == cursor.offset
        else { return nil }
        return index
    }

    private mutating func growStorage() {
        let newCapacity = max(16, storage.count * 2)
        var newStorage = [DroneOutputBody?](repeating: nil, count: newCapacity)
        if chunkCount > 0 {
            let oldMask = storage.count - 1
            for offset in 0 ..< chunkCount {
                newStorage[offset] = storage[(head + offset) & oldMask]
            }
        }
        storage = newStorage
        head = 0
    }

    private mutating func trim() {
        guard chunkCount > 1 else { return }
        let mask = storage.count - 1
        while chunkCount > 1,
              byteCount > maximumBytes || chunkCount > maximumRecords {
            guard let removed = storage[head] else { break }
            storage[head] = nil
            head = (head + 1) & mask
            chunkCount -= 1
            byteCount -= removed.data.count
            baseCursor = DroneTerminalCursor(
                sequence: removed.sequence + 1,
                offset: removed.offset + UInt64(removed.data.count)
            )
        }
    }
}
