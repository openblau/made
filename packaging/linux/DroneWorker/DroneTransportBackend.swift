import DronePOSIX
import Foundation
#if os(Linux)
import Dispatch
import Glibc
#else
import Darwin
#endif

public enum DroneTransportBackendError: Error, Equatable, Sendable {
    case listenFailed(Int32)
    case connectFailed(Int32)
    case disconnected
    case timedOut
    case invalidFrameLength
    case frameTooLarge
    case ioFailed(Int32)
}

/// 4-byte unsigned big-endian length-prefixed record framing identical to
/// macOS Pilot's `DroneWire` (`DroneLANTransport`).
public enum DroneWireRecordFraming {
    public static let headerSize = 4
    public static let maxHandshakeBytes = 16 * 1_024
    public static let maxFrameBytes = 1_048_576
    public static let recvChunkBytes = Int(DRONE_TCP_RECV_MAX_CHUNK)

    public static func encodeFrame(_ payload: Data, maxBytes: Int = maxFrameBytes) throws -> Data {
        guard !payload.isEmpty else { throw DroneTransportBackendError.invalidFrameLength }
        guard payload.count <= maxBytes, let count = UInt32(exactly: payload.count) else {
            throw DroneTransportBackendError.frameTooLarge
        }
        var length = count.bigEndian
        var framed = Data(capacity: headerSize + payload.count)
        withUnsafeBytes(of: &length) { framed.append(contentsOf: $0) }
        framed.append(payload)
        return framed
    }

    public static func decodeLength(_ prefix: Data, maxBytes: Int = maxFrameBytes) throws -> Int {
        guard prefix.count == headerSize else { throw DroneTransportBackendError.invalidFrameLength }
        let length = prefix.withUnsafeBytes { raw in
            Int(UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self)))
        }
        guard length > 0 else { throw DroneTransportBackendError.invalidFrameLength }
        guard length <= maxBytes else { throw DroneTransportBackendError.frameTooLarge }
        return length
    }
}

/// Streaming 4-byte big-endian length-prefixed record decoder matching macOS
/// `DroneWire.StreamDecoder`. Enforces per-record and total-buffer ceilings
/// before allocation and avoids O(n^2) front-trimming.
public struct DroneWireStreamDecoder: Sendable {
    private var storage = Data()
    private var readOffset = 0
    public private(set) var maxRecordBytes: Int
    public let maxBufferedBytes: Int

    public var bufferedByteCount: Int {
        storage.count - readOffset
    }

    public init(
        maxRecordBytes: Int = DroneWireRecordFraming.maxFrameBytes,
        maxBufferedBytes: Int = DroneWireRecordFraming.maxFrameBytes
            + DroneWireRecordFraming.headerSize
            + DroneWireRecordFraming.recvChunkBytes
    ) {
        self.maxRecordBytes = maxRecordBytes
        self.maxBufferedBytes = maxBufferedBytes
    }

    public mutating func setMaxRecordBytes(_ limit: Int) {
        maxRecordBytes = max(1, min(limit, DroneWireRecordFraming.maxFrameBytes))
    }

    public mutating func append(_ incoming: Data) throws -> [Data] {
        try incoming.withUnsafeBytes { try append($0) }
    }

    public mutating func append(_ incoming: UnsafeRawBufferPointer) throws -> [Data] {
        let unconsumed = storage.count - readOffset
        let (newCount, overflow) = unconsumed.addingReportingOverflow(incoming.count)
        guard !overflow, newCount <= maxBufferedBytes else {
            reset()
            throw DroneTransportBackendError.frameTooLarge
        }
        if readOffset > 0 && unconsumed == 0 {
            storage.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        if incoming.count > 0, let base = incoming.baseAddress {
            storage.append(base.assumingMemoryBound(to: UInt8.self), count: incoming.count)
        }
        return try extractRecords()
    }

    public mutating func extractRecords() throws -> [Data] {
        var records: [Data] = []
        while storage.count - readOffset >= DroneWireRecordFraming.headerSize {
            let rawLength: UInt32 = storage.withUnsafeBytes { raw in
                UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: readOffset, as: UInt32.self))
            }
            guard rawLength > 0 else {
                reset()
                throw DroneTransportBackendError.invalidFrameLength
            }
            guard let length = Int(exactly: rawLength), length <= maxRecordBytes else {
                reset()
                throw DroneTransportBackendError.frameTooLarge
            }
            let total = DroneWireRecordFraming.headerSize + length
            guard storage.count - readOffset >= total else { break }
            let payloadStart = readOffset + DroneWireRecordFraming.headerSize
            let payloadEnd = readOffset + total
            records.append(storage.subdata(in: payloadStart ..< payloadEnd))
            readOffset = payloadEnd
        }
        if readOffset == storage.count {
            storage.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65_536 {
            storage.removeSubrange(0 ..< readOffset)
            readOffset = 0
        }
        return records
    }

    public mutating func reset() {
        storage.removeAll(keepingCapacity: false)
        readOffset = 0
    }
}

/// Narrow transport abstraction decoupling Drone's Noise IK record layer from
/// Apple's `Network.framework` so Linux uses POSIX TCP sockets with identical
/// wire framing.
public protocol DroneTransportConnection: Sendable {
    func sendRecord(_ payload: Data, timeoutMilliseconds: Int32) throws
    func receiveRecord(maxBytes: Int, timeoutMilliseconds: Int32) throws -> Data
    func close()
}

public protocol DroneTransportListener: Sendable {
    var port: UInt16 { get }
    func accept(timeoutMilliseconds: Int32) throws -> (any DroneTransportConnection)?
    func close()
}

public protocol DroneTransportBackend: Sendable {
    func listen(host: String, port: UInt16) throws -> any DroneTransportListener
    func connect(host: String, port: UInt16, timeoutMilliseconds: Int32) throws -> any DroneTransportConnection
}

/// Helper invoking `body` with a stack-scoped `drone_iovec` buffer pointing
/// directly at `[4B big-endian length prefix, slice0, slice1, ...]` with zero
/// contiguous payload re-copy.
@inline(__always)
internal func withScopedVectoredFrame<R>(
    lengthPrefix: UInt32,
    parts: ArraySlice<Data>,
    _ body: (UnsafeBufferPointer<drone_iovec>) throws -> R
) rethrows -> R {
    var beLength = lengthPrefix.bigEndian
    return try withUnsafeBytes(of: &beLength) { prefixRaw in
        var iovs: [drone_iovec] = []
        iovs.reserveCapacity(1 + parts.count)
        iovs.append(drone_iovec(base: prefixRaw.baseAddress, len: 4))
        return try appendVectoredParts(parts, into: &iovs, body)
    }
}

private func appendVectoredParts<R>(
    _ remaining: ArraySlice<Data>,
    into iovs: inout [drone_iovec],
    _ body: (UnsafeBufferPointer<drone_iovec>) throws -> R
) rethrows -> R {
    guard let first = remaining.first else {
        return try iovs.withUnsafeBufferPointer(body)
    }
    return try first.withUnsafeBytes { raw in
        if raw.count > 0, let base = raw.baseAddress {
            iovs.append(drone_iovec(base: base, len: raw.count))
        }
        return try appendVectoredParts(remaining.dropFirst(), into: &iovs, body)
    }
}

/// POSIX TCP implementation of `DroneTransportBackend` supporting IPv4, IPv6,
/// LAN, and Tailscale addresses on both Linux (`MSG_NOSIGNAL`, `SOCK_CLOEXEC`)
/// and Darwin (`SO_NOSIGPIPE`, `FD_CLOEXEC`). Uses buffered `256 KiB`
/// `drone_tcp_recv_some` reads + `DroneWireStreamDecoder` (eliminating 2-syscall
/// `readExact(4)+readExact(len)`) and `writev`/`sendmsg` scatter-gather writes
/// (`drone_tcp_send_vectored_all`) avoiding contiguous frame re-copy.
public final class DronePOSIXTCPConnection: DroneTransportConnection, @unchecked Sendable {
    private let fdLock = NSLock()
    private var fd: Int32
    private let sendLock = NSLock()
    private let receiveLock = NSLock()
    private var decoder = DroneWireStreamDecoder()
    private var pendingRecords: [Data] = []
    private var pendingIndex = 0
    private var readScratch = [UInt8](repeating: 0, count: DroneWireRecordFraming.recvChunkBytes)

    public init(descriptor: Int32) {
        fd = descriptor
    }

    deinit {
        close()
    }

    public var fileDescriptor: Int32 {
        fdLock.withLock { fd }
    }

    public func keepaliveParameters() -> (idle: Int32, interval: Int32, count: Int32)? {
        let descriptor = fdLock.withLock { fd }
        guard descriptor >= 0 else { return nil }
        var idle: Int32 = -1
        var interval: Int32 = -1
        var count: Int32 = -1
        guard drone_tcp_get_keepalive(descriptor, &idle, &interval, &count) == 0 else {
            return nil
        }
        return (idle, interval, count)
    }

    public func sendRecord(_ payload: Data, timeoutMilliseconds: Int32 = 10_000) throws {
        guard !payload.isEmpty else { throw DroneTransportBackendError.invalidFrameLength }
        guard payload.count <= DroneWireRecordFraming.maxFrameBytes,
              let count = UInt32(exactly: payload.count)
        else { throw DroneTransportBackendError.frameTooLarge }

        try sendLock.withLock {
            let descriptor = fdLock.withLock { fd }
            guard descriptor >= 0 else { throw DroneTransportBackendError.disconnected }
            var beLength = count.bigEndian
            let rc: Int32 = withUnsafeBytes(of: &beLength) { prefixRaw in
                payload.withUnsafeBytes { payloadRaw in
                    var iovs = (
                        drone_iovec(base: prefixRaw.baseAddress, len: 4),
                        drone_iovec(base: payloadRaw.baseAddress, len: payloadRaw.count)
                    )
                    return withUnsafePointer(to: &iovs) { ptr in
                        ptr.withMemoryRebound(to: drone_iovec.self, capacity: 2) { rebound in
                            drone_tcp_send_vectored_all(descriptor, rebound, 2, timeoutMilliseconds)
                        }
                    }
                }
            }
            guard rc == 0 else {
                let err = errno
                if err == ETIMEDOUT { throw DroneTransportBackendError.timedOut }
                if err == EPIPE || err == ECONNRESET { throw DroneTransportBackendError.disconnected }
                throw DroneTransportBackendError.ioFailed(err)
            }
        }
    }

    /// Scatter-gather framed write of `[4B length + part0 + part1 + ...]` without
    /// copying segments into a contiguous buffer.
    public func sendVectoredRecord(parts: [Data], timeoutMilliseconds: Int32 = 10_000) throws {
        let nonEmpty = parts.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty, nonEmpty.count < Int(DRONE_TCP_IOV_MAX) else {
            throw DroneTransportBackendError.invalidFrameLength
        }
        let total = nonEmpty.reduce(0) { $0 + $1.count }
        guard total > 0, total <= DroneWireRecordFraming.maxFrameBytes,
              let count = UInt32(exactly: total)
        else { throw DroneTransportBackendError.frameTooLarge }

        try sendLock.withLock {
            let descriptor = fdLock.withLock { fd }
            guard descriptor >= 0 else { throw DroneTransportBackendError.disconnected }
            let rc: Int32 = withScopedVectoredFrame(lengthPrefix: count, parts: nonEmpty[...]) { iovBuf in
                guard let base = iovBuf.baseAddress else { return -1 }
                return drone_tcp_send_vectored_all(descriptor, base, iovBuf.count, timeoutMilliseconds)
            }
            guard rc == 0 else {
                let err = errno
                if err == ETIMEDOUT { throw DroneTransportBackendError.timedOut }
                if err == EPIPE || err == ECONNRESET { throw DroneTransportBackendError.disconnected }
                throw DroneTransportBackendError.ioFailed(err)
            }
        }
    }

    public func receiveRecord(
        maxBytes: Int = DroneWireRecordFraming.maxFrameBytes,
        timeoutMilliseconds: Int32 = 10_000
    ) throws -> Data {
        try receiveLock.withLock {
            if let queued = try popPendingRecord(maxBytes: maxBytes) {
                return queued
            }
            decoder.setMaxRecordBytes(maxBytes)
            let alreadyBuffered = try decoder.extractRecords()
            if !alreadyBuffered.isEmpty {
                enqueuePendingRecords(alreadyBuffered)
                if let queued = try popPendingRecord(maxBytes: maxBytes) {
                    return queued
                }
            }

            let deadline: ContinuousClock.Instant? = timeoutMilliseconds > 0
                ? ContinuousClock.now + .milliseconds(Int(timeoutMilliseconds))
                : nil

            while true {
                let descriptor = fdLock.withLock { fd }
                guard descriptor >= 0 else { throw DroneTransportBackendError.disconnected }

                let bytesRead: Int = readScratch.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress else { return -1 }
                    return Int(drone_tcp_recv_some(descriptor, base, raw.count))
                }
                if bytesRead > 0 {
                    let records: [Data] = try readScratch.withUnsafeBytes { raw in
                        let slice = UnsafeRawBufferPointer(rebasing: raw[0 ..< bytesRead])
                        return try decoder.append(slice)
                    }
                    if !records.isEmpty {
                        enqueuePendingRecords(records)
                        if let queued = try popPendingRecord(maxBytes: maxBytes) {
                            return queued
                        }
                    }
                    continue
                }
                if bytesRead == 0 {
                    throw DroneTransportBackendError.disconnected
                }
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    let waitMs: Int32
                    if let deadline {
                        let remaining = ContinuousClock.now.duration(to: deadline).components
                        let ms = remaining.seconds * 1_000 + remaining.attoseconds / 1_000_000_000_000_000
                        if ms <= 0 { throw DroneTransportBackendError.timedOut }
                        waitMs = Int32(clamping: ms)
                    } else if timeoutMilliseconds == 0 {
                        throw DroneTransportBackendError.timedOut
                    } else {
                        waitMs = -1
                    }
                    var entry = drone_poll_entry(fd: descriptor, events: UInt16(DRONE_POLL_IN), revents: 0)
                    let ready = drone_poll_wait(&entry, 1, waitMs)
                    if ready == 0 { throw DroneTransportBackendError.timedOut }
                    if ready < 0 {
                        let pollErr = errno
                        if pollErr == EBADF { throw DroneTransportBackendError.disconnected }
                        throw DroneTransportBackendError.ioFailed(pollErr)
                    }
                    if (entry.revents & UInt16(DRONE_POLL_ERR)) != 0, (entry.revents & UInt16(DRONE_POLL_IN)) == 0 {
                        throw DroneTransportBackendError.disconnected
                    }
                    continue
                }
                if err == ECONNRESET || err == EPIPE || err == EBADF {
                    throw DroneTransportBackendError.disconnected
                }
                throw DroneTransportBackendError.ioFailed(err)
            }
        }
    }

    public func close() {
        let toClose = fdLock.withLock { () -> Int32 in
            let current = fd
            fd = -1
            return current
        }
        if toClose >= 0 {
            drone_tcp_close(toClose)
        }
    }

    private func enqueuePendingRecords(_ records: [Data]) {
        if pendingIndex == pendingRecords.count {
            pendingRecords.removeAll(keepingCapacity: true)
            pendingIndex = 0
        }
        pendingRecords.append(contentsOf: records)
    }

    private func popPendingRecord(maxBytes: Int) throws -> Data? {
        guard pendingIndex < pendingRecords.count else { return nil }
        let next = pendingRecords[pendingIndex]
        pendingIndex += 1
        if pendingIndex == pendingRecords.count {
            pendingRecords.removeAll(keepingCapacity: true)
            pendingIndex = 0
        }
        guard next.count <= maxBytes else {
            throw DroneTransportBackendError.frameTooLarge
        }
        return next
    }
}

public final class DronePOSIXTCPListener: DroneTransportListener, @unchecked Sendable {
    public let port: UInt16
    private let lock = NSLock()
    private var fd: Int32

    public init(host: String = "0.0.0.0", port: UInt16 = 0) throws {
        var bound: UInt16 = 0
        let descriptor = host.withCString { hostPtr in
            drone_tcp_listen(hostPtr, port, &bound)
        }
        guard descriptor >= 0 else {
            throw DroneTransportBackendError.listenFailed(errno)
        }
        fd = descriptor
        self.port = bound
    }

    deinit {
        close()
    }

    public var fileDescriptor: Int32 {
        lock.withLock { fd }
    }

    internal func detachDescriptor() -> Int32 {
        lock.withLock {
            let current = fd
            fd = -1
            return current
        }
    }

    public func accept(timeoutMilliseconds: Int32 = 250) throws -> (any DroneTransportConnection)? {
        let descriptor = lock.withLock { fd }
        guard descriptor >= 0 else { throw DroneTransportBackendError.disconnected }
        let client = drone_tcp_accept(descriptor, timeoutMilliseconds)
        if client >= 0 {
            return DronePOSIXTCPConnection(descriptor: client)
        }
        let err = errno
        if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
            return nil
        }
        throw DroneTransportBackendError.disconnected
    }

    public func close() {
        let toClose = lock.withLock { () -> Int32 in
            let current = fd
            fd = -1
            return current
        }
        if toClose >= 0 {
            drone_tcp_close(toClose)
        }
    }
}

public struct DronePOSIXTCPTransportBackend: DroneTransportBackend {
    public init() {}

    public func listen(host: String = "0.0.0.0", port: UInt16 = 0) throws -> any DroneTransportListener {
        try DronePOSIXTCPListener(host: host, port: port)
    }

    public func connect(host: String, port: UInt16, timeoutMilliseconds: Int32 = 5_000) throws -> any DroneTransportConnection {
        let fd = host.withCString { hostPtr in
            drone_tcp_connect(hostPtr, port, timeoutMilliseconds)
        }
        guard fd >= 0 else {
            let err = errno
            if err == ETIMEDOUT { throw DroneTransportBackendError.timedOut }
            throw DroneTransportBackendError.connectFailed(err)
        }
        return DronePOSIXTCPConnection(descriptor: fd)
    }
}

// MARK: - Single-Thread Non-Blocking poll(2) Multiplexed Event Loop

public struct DronePollLoopCallbacks: Sendable {
    public var onAccept: @Sendable (UUID) -> Void
    public var onRecord: @Sendable (UUID, Data) -> Void
    public var onClose: @Sendable (UUID, Bool) -> Void
    public var onTick: @Sendable (ContinuousClock.Instant) -> Int32

    public init(
        onAccept: @escaping @Sendable (UUID) -> Void,
        onRecord: @escaping @Sendable (UUID, Data) -> Void,
        onClose: @escaping @Sendable (UUID, Bool) -> Void,
        onTick: @escaping @Sendable (ContinuousClock.Instant) -> Int32 = { _ in 50 }
    ) {
        self.onAccept = onAccept
        self.onRecord = onRecord
        self.onClose = onClose
        self.onTick = onTick
    }
}

/// Single-thread non-blocking `poll(2)` multiplexed I/O event loop handling the
/// listening socket + all active client sockets (bounded at `maxConnections = 8`),
/// with per-connection `256 KiB` buffered stream decoders and non-blocking
/// scatter-gather write queues (`drone_tcp_send_vectored`).
public final class DroneNonBlockingPollLoop: @unchecked Sendable {
    public static let maxConnectionsPerWorker = 8
    public static let maxWriteQueueBytes = 16 * 1_024 * 1_024
    public static let maxWriteQueueRecords = 512
    private static let perConnectionReadBudgetBytes = 512 * 1_024

    private struct OutboundFrame {
        let segments: [Data] // segment 0 is 4-byte BE length prefix; segments 1... are payload parts
        let totalBytes: Int
        var segmentIndex = 0
        var segmentOffset = 0

        init(payloadParts: [Data]) throws {
            let nonEmpty = payloadParts.filter { !$0.isEmpty }
            guard !nonEmpty.isEmpty, nonEmpty.count < Int(DRONE_TCP_IOV_MAX) else {
                throw DroneTransportBackendError.invalidFrameLength
            }
            let payloadLen = nonEmpty.reduce(0) { $0 + $1.count }
            guard payloadLen > 0, payloadLen <= DroneWireRecordFraming.maxFrameBytes,
                  let count = UInt32(exactly: payloadLen)
            else { throw DroneTransportBackendError.frameTooLarge }
            var beLen = count.bigEndian
            let prefix = withUnsafeBytes(of: &beLen) { Data($0) }
            segments = [prefix] + nonEmpty
            totalBytes = 4 + payloadLen
        }

        var isComplete: Bool {
            segmentIndex >= segments.count
        }

        mutating func advance(by written: Int) {
            var remaining = written
            while segmentIndex < segments.count && remaining > 0 {
                let avail = segments[segmentIndex].count - segmentOffset
                if remaining >= avail {
                    remaining -= avail
                    segmentIndex += 1
                    segmentOffset = 0
                } else {
                    segmentOffset += remaining
                    remaining = 0
                }
            }
        }
    }

    private final class ClientSlot {
        let id: UUID
        let fd: Int32
        var decoder: DroneWireStreamDecoder
        var writeQueue: [OutboundFrame] = []
        var writeHead = 0
        var queuedWriteBytes = 0
        var closeAfterFlush = false

        init(id: UUID, fd: Int32, initialMaxRecordBytes: Int) {
            self.id = id
            self.fd = fd
            decoder = DroneWireStreamDecoder(maxRecordBytes: initialMaxRecordBytes)
        }

        var hasPendingWrites: Bool {
            writeHead < writeQueue.count
        }

        var pendingFrameCount: Int {
            writeQueue.count - writeHead
        }
    }

    private enum Command: Sendable {
        case send(UUID, [Data], Bool)
        case setMaxRecordBytes(UUID, Int)
        case close(UUID, Bool)
    }

    public let maxConnections: Int
    private let listenFD: Int32
    private let wakeReadFD: Int32
    private let wakeWriteFD: Int32
    private let initialMaxRecordBytes: Int
    private let callbacks: DronePollLoopCallbacks
    private let controlLock = NSLock()
    private var pendingCommands: [Command] = []
    private var stopped = false
    private var activeCount = 0
    private var rejectedExcessCount = 0
    private var loopThread: Thread?
    private let stopFinished = DispatchSemaphore(value: 0)
    private var started = false

    public init(
        listenFD: Int32,
        maxConnections: Int = DroneNonBlockingPollLoop.maxConnectionsPerWorker,
        initialMaxRecordBytes: Int = DroneWireRecordFraming.maxHandshakeBytes,
        callbacks: DronePollLoopCallbacks
    ) throws {
        guard listenFD >= 0 else { throw DroneTransportBackendError.listenFailed(EINVAL) }
        guard drone_tcp_set_nonblock(listenFD, 1) == 0 else {
            throw DroneTransportBackendError.listenFailed(errno)
        }
        var rfd: Int32 = -1
        var wfd: Int32 = -1
        guard drone_wakeup_pipe_open(&rfd, &wfd) == 0 else {
            throw DroneTransportBackendError.ioFailed(errno)
        }
        self.listenFD = listenFD
        wakeReadFD = rfd
        wakeWriteFD = wfd
        self.maxConnections = max(1, maxConnections)
        self.initialMaxRecordBytes = initialMaxRecordBytes
        self.callbacks = callbacks
    }

    deinit {
        stop()
    }

    public var activeConnectionCount: Int {
        controlLock.withLock { activeCount }
    }

    public var rejectedConnectionCount: Int {
        controlLock.withLock { rejectedExcessCount }
    }

    public func start() {
        let shouldStart = controlLock.withLock { () -> Bool in
            guard !started, !stopped else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        let thread = Thread { [weak self] in
            self?.runLoop()
        }
        thread.name = "app.blau.drone.portable.poll"
        controlLock.withLock { loopThread = thread }
        thread.start()
    }

    public func enqueueSend(connectionID: UUID, record: Data, closeAfterFlush: Bool = false) {
        enqueueVectoredSend(connectionID: connectionID, parts: [record], closeAfterFlush: closeAfterFlush)
    }

    public func enqueueVectoredSend(connectionID: UUID, parts: [Data], closeAfterFlush: Bool = false) {
        let wake: Int32 = controlLock.withLock {
            guard !stopped else { return -1 }
            pendingCommands.append(.send(connectionID, parts, closeAfterFlush))
            return wakeWriteFD
        }
        if wake >= 0 {
            drone_wakeup_pipe_signal(wake)
        }
    }

    public func setMaxRecordBytes(_ limit: Int, for connectionID: UUID) {
        let wake: Int32 = controlLock.withLock {
            guard !stopped else { return -1 }
            pendingCommands.append(.setMaxRecordBytes(connectionID, limit))
            return wakeWriteFD
        }
        if wake >= 0 {
            drone_wakeup_pipe_signal(wake)
        }
    }

    public func closeConnection(_ connectionID: UUID, unexpected: Bool = false) {
        let wake: Int32 = controlLock.withLock {
            guard !stopped else { return -1 }
            pendingCommands.append(.close(connectionID, unexpected))
            return wakeWriteFD
        }
        if wake >= 0 {
            drone_wakeup_pipe_signal(wake)
        }
    }

    public func stop() {
        let (wasStarted, wake) = controlLock.withLock { () -> (Bool, Int32) in
            if stopped { return (false, -1) }
            stopped = true
            return (started, wakeWriteFD)
        }
        if wake >= 0 {
            drone_wakeup_pipe_signal(wake)
        }
        if wasStarted {
            _ = stopFinished.wait(timeout: .now() + .seconds(5))
        } else {
            drone_tcp_close(listenFD)
            _ = close(wakeReadFD)
            _ = close(wakeWriteFD)
        }
    }

    private func isStopped() -> Bool {
        controlLock.withLock { stopped }
    }

    private func runLoop() {
        defer {
            drone_tcp_close(listenFD)
            _ = close(wakeReadFD)
            _ = close(wakeWriteFD)
            stopFinished.signal()
        }

        var slotsByID: [UUID: ClientSlot] = [:]
        var slotOrder: [UUID] = []
        var readScratch = [UInt8](repeating: 0, count: DroneWireRecordFraming.recvChunkBytes)
        var pollEntries: [drone_poll_entry] = []
        pollEntries.reserveCapacity(2 + maxConnections)

        func closeSlot(_ id: UUID, unexpected: Bool) {
            guard let slot = slotsByID.removeValue(forKey: id) else { return }
            slotOrder.removeAll { $0 == id }
            drone_tcp_close(slot.fd)
            controlLock.withLock { activeCount = slotsByID.count }
            callbacks.onClose(id, unexpected)
        }

        func drainWrites(for slot: ClientSlot) -> Bool {
            while slot.hasPendingWrites {
                var frame = slot.writeQueue[slot.writeHead]
                let written = sendFrameVectored(fd: slot.fd, frame: frame)
                if written > 0 {
                    frame.advance(by: written)
                    slot.queuedWriteBytes = max(0, slot.queuedWriteBytes - written)
                    if frame.isComplete {
                        slot.writeHead += 1
                        if slot.writeHead == slot.writeQueue.count {
                            slot.writeQueue.removeAll(keepingCapacity: true)
                            slot.writeHead = 0
                        } else if slot.writeHead >= 64 {
                            slot.writeQueue.removeFirst(slot.writeHead)
                            slot.writeHead = 0
                        }
                    } else {
                        slot.writeQueue[slot.writeHead] = frame
                    }
                    continue
                }
                if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    return true
                }
                return false
            }
            return true
        }

        func processCommands() {
            while true {
                let batch = controlLock.withLock { () -> [Command] in
                    guard !pendingCommands.isEmpty else { return [] }
                    let current = pendingCommands
                    pendingCommands.removeAll(keepingCapacity: true)
                    return current
                }
                if batch.isEmpty { break }
                for command in batch {
                    switch command {
                    case .send(let id, let parts, let closeAfterFlush):
                        guard let slot = slotsByID[id] else { continue }
                        guard let frame = try? OutboundFrame(payloadParts: parts),
                              slot.pendingFrameCount < Self.maxWriteQueueRecords,
                              slot.queuedWriteBytes + frame.totalBytes <= Self.maxWriteQueueBytes
                        else {
                            closeSlot(id, unexpected: true)
                            continue
                        }
                        slot.writeQueue.append(frame)
                        slot.queuedWriteBytes += frame.totalBytes
                        if closeAfterFlush { slot.closeAfterFlush = true }
                        if !drainWrites(for: slot) {
                            closeSlot(id, unexpected: true)
                        } else if slot.closeAfterFlush && !slot.hasPendingWrites {
                            closeSlot(id, unexpected: false)
                        }
                    case .setMaxRecordBytes(let id, let limit):
                        slotsByID[id]?.decoder.setMaxRecordBytes(limit)
                    case .close(let id, let unexpected):
                        closeSlot(id, unexpected: unexpected)
                    }
                }
            }
        }

        while !isStopped() {
            processCommands()

            let suggestedTimeout = max(1, min(250, callbacks.onTick(.now)))
            processCommands()
            if isStopped() { break }

            pollEntries.removeAll(keepingCapacity: true)
            pollEntries.append(drone_poll_entry(fd: wakeReadFD, events: UInt16(DRONE_POLL_IN), revents: 0))
            pollEntries.append(drone_poll_entry(fd: listenFD, events: UInt16(DRONE_POLL_IN), revents: 0))
            var polledIDs: [UUID] = []
            polledIDs.reserveCapacity(slotOrder.count)
            for id in slotOrder {
                guard let slot = slotsByID[id] else { continue }
                var ev = UInt16(DRONE_POLL_IN)
                if slot.hasPendingWrites {
                    ev |= UInt16(DRONE_POLL_OUT)
                }
                pollEntries.append(drone_poll_entry(fd: slot.fd, events: ev, revents: 0))
                polledIDs.append(id)
            }

            let ready: Int32 = pollEntries.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return -1 }
                return drone_poll_wait(base, buf.count, suggestedTimeout)
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { continue }

            // Index 0: wakeup pipe
            if (pollEntries[0].revents & UInt16(DRONE_POLL_IN)) != 0 {
                drone_wakeup_pipe_drain(wakeReadFD)
            }

            // Index 1: listening socket
            if (pollEntries[1].revents & UInt16(DRONE_POLL_IN)) != 0 {
                while !isStopped() {
                    let clientFD = drone_tcp_accept_nonblock(listenFD)
                    if clientFD < 0 {
                        break
                    }
                    if slotsByID.count >= maxConnections {
                        drone_tcp_close(clientFD)
                        controlLock.withLock { rejectedExcessCount += 1 }
                        continue
                    }
                    let id = UUID()
                    let slot = ClientSlot(id: id, fd: clientFD, initialMaxRecordBytes: initialMaxRecordBytes)
                    slotsByID[id] = slot
                    slotOrder.append(id)
                    controlLock.withLock { activeCount = slotsByID.count }
                    callbacks.onAccept(id)
                }
            }

            // Indices 2...: active client connections
            for idx in 0 ..< polledIDs.count {
                let revents = pollEntries[2 + idx].revents
                if revents == 0 { continue }
                let id = polledIDs[idx]
                guard let slot = slotsByID[id] else { continue }

                if (revents & UInt16(DRONE_POLL_OUT)) != 0 {
                    if !drainWrites(for: slot) {
                        closeSlot(id, unexpected: true)
                        continue
                    }
                    if slot.closeAfterFlush && !slot.hasPendingWrites {
                        closeSlot(id, unexpected: false)
                        continue
                    }
                }

                if (revents & UInt16(DRONE_POLL_IN | DRONE_POLL_HUP | DRONE_POLL_ERR)) != 0 {
                    var readTotal = 0
                    var shouldClose = false
                    while readTotal < Self.perConnectionReadBudgetBytes {
                        guard slotsByID[id] != nil else { break }
                        let n: Int = readScratch.withUnsafeMutableBytes { raw in
                            guard let base = raw.baseAddress else { return -1 }
                            return Int(drone_tcp_recv_some(slot.fd, base, raw.count))
                        }
                        if n > 0 {
                            readTotal += n
                            do {
                                let records: [Data] = try readScratch.withUnsafeBytes { raw in
                                    let slice = UnsafeRawBufferPointer(rebasing: raw[0 ..< n])
                                    return try slot.decoder.append(slice)
                                }
                                for record in records {
                                    guard slotsByID[id] != nil else { break }
                                    callbacks.onRecord(id, record)
                                    processCommands()
                                }
                            } catch {
                                shouldClose = true
                                break
                            }
                            continue
                        }
                        if n == 0 {
                            shouldClose = true
                            break
                        }
                        if errno == EAGAIN || errno == EWOULDBLOCK {
                            break
                        }
                        shouldClose = true
                        break
                    }
                    if shouldClose {
                        closeSlot(id, unexpected: true)
                    }
                }
            }
        }

        // Shutdown: close all remaining client sockets cleanly.
        for id in Array(slotOrder) {
            closeSlot(id, unexpected: false)
        }
    }

    private func sendFrameVectored(fd: Int32, frame: OutboundFrame) -> Int {
        var slices: [Data] = []
        slices.reserveCapacity(frame.segments.count - frame.segmentIndex)
        for idx in frame.segmentIndex ..< frame.segments.count {
            let segment = frame.segments[idx]
            let offset = idx == frame.segmentIndex ? frame.segmentOffset : 0
            if offset == 0 {
                slices.append(segment)
            } else if offset < segment.count {
                slices.append(segment.subdata(in: offset ..< segment.count))
            }
        }
        guard !slices.isEmpty else { return 0 }
        var iovs: [drone_iovec] = []
        iovs.reserveCapacity(slices.count)
        return appendVectoredParts(slices[...], into: &iovs) { buf in
            guard let base = buf.baseAddress else { return -1 }
            return Int(drone_tcp_send_vectored(fd, base, buf.count))
        }
    }
}
