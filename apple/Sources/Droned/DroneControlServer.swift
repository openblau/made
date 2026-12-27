import Darwin
import Foundation

/// Dedicated non-blocking `DispatchSourceRead`/`DispatchSourceWrite` Unix domain
/// control server executing all POSIX `AF_UNIX` I/O strictly off Swift's cooperative
/// thread pool (`listen` backlog 64, split unary 10s vs streaming timeouts, same-UID
/// `getpeereid`, `0o700` dir + `0o600` socket, dual Control API v1 & v2 framing).
final class DroneControlServer: @unchecked Sendable {
    typealias V1Handler = @Sendable (DroneControlRequest) async throws -> DroneControlResponse
    typealias V2Handler = @Sendable (DroneControlV2Request, DroneControlStreamWriter) async -> Void

    private let paths: DronePaths
    private let socketURL: URL
    private let v1Handler: V1Handler
    private let v2Handler: V2Handler
    private let onAudit: @Sendable (String) -> Void
    private let ioQueue = DispatchQueue(label: "app.blau.drone.control-server-io", qos: .userInitiated)
    private let stateLock = NSLock()
    private var listenerFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var connections: [UUID: ControlConnection] = [:]
    private var stopped = false

    init(
        paths: DronePaths,
        v1Handler: @escaping V1Handler,
        v2Handler: @escaping V2Handler,
        onAudit: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.paths = paths
        self.socketURL = paths.resolvedControlSocket
        self.v1Handler = v1Handler
        self.v2Handler = v2Handler
        self.onAudit = onAudit
    }

    var boundSocketURL: URL { socketURL }

    func start() throws {
        try paths.prepareControlSocketDirectory(for: socketURL)
        if FileManager.default.fileExists(atPath: socketURL.path) {
            var info = stat()
            guard lstat(socketURL.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFSOCK,
                  info.st_uid == getuid()
            else { throw DroneWorkerError.unsafeFile }
            try FileManager.default.removeItem(at: socketURL)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DroneWorkerError.operationFailed }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            _ = Darwin.close(fd)
            throw DroneWorkerError.operationFailed
        }

        var address = try DroneUnixSocket.address(for: socketURL)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0,
              chmod(socketURL.path, 0o600) == 0,
              listen(fd, DroneControlV2Limits.listenBacklog) == 0
        else {
            _ = Darwin.close(fd)
            throw DroneWorkerError.operationFailed
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.acceptReadyConnectionsOnQueue()
        }
        source.setCancelHandler {
            _ = Darwin.close(fd)
        }
        stateLock.withLock {
            listenerFD = fd
            acceptSource = source
            stopped = false
        }
        source.resume()
    }

    func stop() {
        let (source, activeConnections): (DispatchSourceRead?, [ControlConnection]) = stateLock.withLock {
            guard !stopped else { return (nil, []) }
            stopped = true
            let source = acceptSource
            acceptSource = nil
            listenerFD = -1
            let active = Array(connections.values)
            connections.removeAll()
            return (source, active)
        }
        source?.cancel()
        for connection in activeConnections {
            connection.cancel()
        }
        var info = stat()
        if lstat(socketURL.path, &info) == 0,
           (info.st_mode & S_IFMT) == S_IFSOCK,
           info.st_uid == getuid() {
            try? FileManager.default.removeItem(at: socketURL)
        }
    }

    private func acceptReadyConnectionsOnQueue() {
        let fd = stateLock.withLock { listenerFD }
        guard fd >= 0 else { return }
        while true {
            var address = sockaddr_un()
            var length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let client = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    accept(fd, socketAddress, &length)
                }
            }
            if client < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                return
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var noSignal: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(client, F_GETFL)
            guard flags >= 0, fcntl(client, F_SETFL, flags | O_NONBLOCK) == 0 else {
                _ = Darwin.close(client)
                continue
            }
            var uid = uid_t()
            var gid = gid_t()
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                _ = Darwin.close(client)
                onAudit("control.peer.rejected")
                continue
            }

            let connID = UUID()
            let conn = ControlConnection(
                id: connID,
                descriptor: client,
                queue: ioQueue,
                v1Handler: v1Handler,
                v2Handler: v2Handler,
                onAudit: onAudit,
                onClosed: { [weak self] closedID in
                    _ = self?.stateLock.withLock { self?.connections.removeValue(forKey: closedID) }
                }
            )
            let inserted: Bool = stateLock.withLock {
                guard !stopped else { return false }
                connections[connID] = conn
                return true
            }
            if inserted {
                conn.startOnQueue()
            } else {
                conn.cancel()
            }
        }
    }
}

/// Thread-safe streaming/unary response writer passed to Control API v2 handlers.
final class DroneControlStreamWriter: @unchecked Sendable {
    private let onUpgradeToStreaming: @Sendable () -> Void
    private let onEnqueueFrame: @Sendable (Data, Bool) -> Bool
    private let onClose: @Sendable () -> Void
    private let onIsClosed: @Sendable () -> Bool
    private let onSetCancelHandler: @Sendable (@escaping @Sendable () -> Void) -> Void

    init(
        onUpgradeToStreaming: @escaping @Sendable () -> Void,
        onEnqueueFrame: @escaping @Sendable (Data, Bool) -> Bool,
        onClose: @escaping @Sendable () -> Void,
        onIsClosed: @escaping @Sendable () -> Bool,
        onSetCancelHandler: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void
    ) {
        self.onUpgradeToStreaming = onUpgradeToStreaming
        self.onEnqueueFrame = onEnqueueFrame
        self.onClose = onClose
        self.onIsClosed = onIsClosed
        self.onSetCancelHandler = onSetCancelHandler
    }

    var isClosed: Bool { onIsClosed() }

    func upgradeToStreaming() {
        onUpgradeToStreaming()
    }

    func setCancelHandler(_ handler: @escaping @Sendable () -> Void) {
        onSetCancelHandler(handler)
    }

    /// Writes a single NDJSON `DroneControlV2Response` line. Returns `false` if the
    /// client disconnected or hit the 8 MiB slow-consumer backpressure ceiling.
    @discardableResult
    func send(_ response: DroneControlV2Response, closeAfterWrite: Bool = false) -> Bool {
        let data: Data
        do {
            data = try DroneControlV2Codec.encodeLine(response)
        } catch {
            let fallback = DroneControlV2Response.failure(
                id: response.id,
                error: DroneControlErrorDetail(
                    code: DroneControlErrorCode.frameTooLarge,
                    message: "Response frame exceeded \(DroneControlV2Limits.maxFrameBytes) bytes.",
                    retryable: false
                )
            )
            if let errData = try? DroneControlV2Codec.encodeLine(fallback) {
                _ = onEnqueueFrame(errData, true)
            } else {
                onClose()
            }
            return false
        }
        return onEnqueueFrame(data, closeAfterWrite)
    }

    func finish() {
        onClose()
    }
}

// MARK: - Per-Connection Non-Blocking State Machine

private final class ControlConnection: @unchecked Sendable {
    let id: UUID
    private let descriptor: Int32
    private let queue: DispatchQueue
    private let v1Handler: DroneControlServer.V1Handler
    private let v2Handler: DroneControlServer.V2Handler
    private let onAudit: @Sendable (String) -> Void
    private let onClosed: @Sendable (UUID) -> Void

    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeSourceSuspended = true
    private var activeSourceCount = 0
    private var unaryTimer: DispatchSourceTimer?
    private var readBuffer = Data()
    private var requestDispatched = false
    private var isStreaming = false
    private var writeQueue: [Data] = []
    private var writeOffset = 0
    private var queuedWriteBytes = 0
    private var closeAfterWrite = false
    private let closedLock = NSLock()
    private var closed = false
    private var handlerTask: Task<Void, Never>?
    private var cancelCallback: (@Sendable () -> Void)?

    init(
        id: UUID,
        descriptor: Int32,
        queue: DispatchQueue,
        v1Handler: @escaping DroneControlServer.V1Handler,
        v2Handler: @escaping DroneControlServer.V2Handler,
        onAudit: @escaping @Sendable (String) -> Void,
        onClosed: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.descriptor = descriptor
        self.queue = queue
        self.v1Handler = v1Handler
        self.v2Handler = v2Handler
        self.onAudit = onAudit
        self.onClosed = onClosed
    }

    var isClosed: Bool { closedLock.withLock { closed } }

    func startOnQueue() {
        guard !isClosed else { return }
        activeSourceCount = 2
        let fd = descriptor
        let onSourceCancelled: () -> Void = { [weak self] in
            guard let self else { return }
            self.activeSourceCount -= 1
            if self.activeSourceCount == 0 {
                _ = Darwin.close(fd)
            }
        }
        let rSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        rSource.setEventHandler { [weak self] in self?.handleReadableOnQueue() }
        rSource.setCancelHandler(handler: onSourceCancelled)
        readSource = rSource

        let wSource = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        wSource.setEventHandler { [weak self] in self?.handleWritableOnQueue() }
        wSource.setCancelHandler(handler: onSourceCancelled)
        writeSource = wSource
        writeSourceSuspended = true

        armUnaryTimeoutOnQueue()
        rSource.resume()
    }

    func cancel() {
        queue.async { [self] in
            closeImmediatelyOnQueue()
        }
    }

    private func armUnaryTimeoutOnQueue() {
        unaryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + DroneControlV2Limits.unaryTimeoutSeconds)
        timer.setEventHandler { [weak self] in
            self?.handleUnaryTimeoutOnQueue()
        }
        unaryTimer = timer
        timer.resume()
    }

    private func cancelUnaryTimeoutOnQueue() {
        unaryTimer?.cancel()
        unaryTimer = nil
    }

    private func handleUnaryTimeoutOnQueue() {
        guard !isClosed, !isStreaming else { return }
        let envelope = DroneControlV2Response.failure(
            id: nil,
            error: DroneControlErrorDetail(
                code: DroneControlErrorCode.timeout,
                message: "Unary control request timed out after \(Int(DroneControlV2Limits.unaryTimeoutSeconds))s.",
                retryable: true
            )
        )
        if let line = try? DroneControlV2Codec.encodeLine(envelope) {
            _ = enqueueWriteOnQueue(line, closeAfter: true)
        } else {
            closeImmediatelyOnQueue()
        }
    }

    private func handleReadableOnQueue() {
        guard !isClosed else { return }
        var scratch = [UInt8](repeating: 0, count: 8_192)
        while true {
            let bytesRead = Darwin.read(descriptor, &scratch, scratch.count)
            if bytesRead > 0 {
                if requestDispatched {
                    // Ignore extra client bytes while streaming; watch only for EOF.
                    continue
                }
                let nextSize = readBuffer.count + bytesRead
                if nextSize > DroneControlV2Limits.maxFrameBytes + 1 {
                    requestDispatched = true
                    sendStructuredErrorAndCloseOnQueue(
                        id: nil,
                        error: DroneControlErrorDetail(
                            code: DroneControlErrorCode.frameTooLarge,
                            message: "Request frame exceeds \(DroneControlV2Limits.maxFrameBytes) byte limit.",
                            retryable: false
                        )
                    )
                    return
                }
                readBuffer.append(contentsOf: scratch.prefix(bytesRead))
                if let newline = readBuffer.firstIndex(of: 0x0A) {
                    let line = Data(readBuffer[..<newline])
                    readBuffer.removeAll(keepingCapacity: false)
                    requestDispatched = true
                    dispatchLineOnQueue(line)
                    return
                }
            } else if bytesRead == 0 {
                if !requestDispatched && !readBuffer.isEmpty {
                    let line = readBuffer
                    readBuffer.removeAll(keepingCapacity: false)
                    requestDispatched = true
                    dispatchLineOnQueue(line)
                } else {
                    closeImmediatelyOnQueue()
                }
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                closeImmediatelyOnQueue()
                return
            }
        }
    }

    private func dispatchLineOnQueue(_ line: Data) {
        guard !line.isEmpty else {
            sendStructuredErrorAndCloseOnQueue(
                id: nil,
                error: DroneControlErrorDetail(
                    code: DroneControlErrorCode.invalidFrame,
                    message: "Empty control request frame.",
                    retryable: false
                )
            )
            return
        }

        guard let jsonObject = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            onAudit("control.request.rejected")
            sendStructuredErrorAndCloseOnQueue(
                id: nil,
                error: DroneControlErrorDetail(
                    code: DroneControlErrorCode.invalidFrame,
                    message: "Malformed JSON control request.",
                    retryable: false
                )
            )
            return
        }

        let versionValue = jsonObject["version"] as? Int
        let requestID = jsonObject["id"] as? String

        if versionValue == DroneVersion.control || (versionValue == nil && jsonObject["command"] != nil) {
            dispatchV1OnQueue(line)
            return
        }

        if versionValue == DroneVersion.controlV2 {
            dispatchV2OnQueue(line, fallbackID: requestID)
            return
        }

        onAudit("control.request.rejected")
        sendStructuredErrorAndCloseOnQueue(
            id: requestID,
            error: DroneControlErrorDetail(
                code: DroneControlErrorCode.unsupportedVersion,
                message: "Unsupported control protocol version '\(versionValue.map(String.init) ?? "missing")'; expected 1 or 2.",
                retryable: false
            )
        )
    }

    private func dispatchV1OnQueue(_ line: Data) {
        guard line.count <= DroneControlCodec.maximumBytes else {
            onAudit("control.request.rejected")
            closeImmediatelyOnQueue()
            return
        }
        let request: DroneControlRequest
        do {
            request = try JSONDecoder().decode(DroneControlRequest.self, from: line)
            try request.validate()
        } catch {
            onAudit("control.request.rejected")
            closeImmediatelyOnQueue()
            return
        }
        let v1Handler = self.v1Handler
        handlerTask = Task { [weak self] in
            guard let self else { return }
            do {
                let response = try await v1Handler(request)
                var encoded = try DroneControlCodec.encode(response)
                encoded.append(0x0A)
                self.queue.async {
                    _ = self.enqueueWriteOnQueue(encoded, closeAfter: true)
                }
            } catch {
                self.onAudit("control.request.rejected")
                self.queue.async {
                    self.closeImmediatelyOnQueue()
                }
            }
        }
    }

    private func dispatchV2OnQueue(_ line: Data, fallbackID: String?) {
        let request: DroneControlV2Request
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            request = try decoder.decode(DroneControlV2Request.self, from: line)
        } catch {
            onAudit("control.request.rejected")
            sendStructuredErrorAndCloseOnQueue(
                id: fallbackID,
                error: DroneControlErrorDetail(
                    code: DroneControlErrorCode.invalidFrame,
                    message: "Invalid Control API v2 request envelope.",
                    retryable: false
                )
            )
            return
        }

        let writer = DroneControlStreamWriter(
            onUpgradeToStreaming: { [weak self] in
                self?.queue.async {
                    self?.isStreaming = true
                    self?.cancelUnaryTimeoutOnQueue()
                }
            },
            onEnqueueFrame: { [weak self] data, closeAfter in
                guard let self, !self.isClosed else { return false }
                self.queue.async {
                    _ = self.enqueueWriteOnQueue(data, closeAfter: closeAfter)
                }
                return true
            },
            onClose: { [weak self] in
                self?.queue.async {
                    self?.markCloseAfterWriteOnQueue()
                }
            },
            onIsClosed: { [weak self] in
                self?.isClosed ?? true
            },
            onSetCancelHandler: { [weak self] handler in
                self?.closedLock.withLock {
                    if self?.closed == true {
                        handler()
                    } else {
                        self?.cancelCallback = handler
                    }
                }
            }
        )

        let v2Handler = self.v2Handler
        handlerTask = Task { [weak self] in
            await v2Handler(request, writer)
            self?.queue.async { [weak self] in
                guard let self, !self.isClosed else { return }
                self.markCloseAfterWriteOnQueue()
            }
        }
    }

    private func sendStructuredErrorAndCloseOnQueue(id: String?, error: DroneControlErrorDetail) {
        let envelope = DroneControlV2Response.failure(id: id, error: error)
        if let encoded = try? DroneControlV2Codec.encodeLine(envelope) {
            _ = enqueueWriteOnQueue(encoded, closeAfter: true)
        } else {
            closeImmediatelyOnQueue()
        }
    }

    @discardableResult
    private func enqueueWriteOnQueue(_ data: Data, closeAfter: Bool) -> Bool {
        guard !isClosed else { return false }
        if isStreaming, queuedWriteBytes + data.count > DroneControlV2Limits.eventBusMaxSubscriberBytes {
            // Hard 8 MiB slow-consumer socket write-queue cutoff.
            closeImmediatelyOnQueue()
            return false
        }
        writeQueue.append(data)
        queuedWriteBytes += data.count
        if closeAfter { closeAfterWrite = true }
        flushWritesOnQueue()
        return true
    }

    private func markCloseAfterWriteOnQueue() {
        guard !isClosed else { return }
        closeAfterWrite = true
        if writeQueue.isEmpty {
            closeImmediatelyOnQueue()
        } else {
            flushWritesOnQueue()
        }
    }

    private func handleWritableOnQueue() {
        flushWritesOnQueue()
    }

    private func flushWritesOnQueue() {
        guard !isClosed else { return }
        while !writeQueue.isEmpty {
            let chunk = writeQueue[0]
            let remaining = chunk.count - writeOffset
            let written: Int = chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(descriptor, base.advanced(by: writeOffset), remaining)
            }
            if written > 0 {
                writeOffset += written
                queuedWriteBytes = max(0, queuedWriteBytes - written)
                if writeOffset >= chunk.count {
                    writeQueue.removeFirst()
                    writeOffset = 0
                }
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                if writeSourceSuspended {
                    writeSourceSuspended = false
                    writeSource?.resume()
                }
                return
            } else {
                closeImmediatelyOnQueue()
                return
            }
        }
        if !writeSourceSuspended {
            writeSourceSuspended = true
            writeSource?.suspend()
        }
        if closeAfterWrite {
            closeImmediatelyOnQueue()
        }
    }

    private func closeImmediatelyOnQueue() {
        let callback: (@Sendable () -> Void)? = closedLock.withLock {
            guard !closed else { return nil }
            closed = true
            let cb = cancelCallback
            cancelCallback = nil
            return cb
        }
        guard callback != nil || readSource != nil || writeSource != nil || unaryTimer != nil else {
            return
        }
        cancelUnaryTimeoutOnQueue()
        handlerTask?.cancel()
        handlerTask = nil
        callback?()
        let hadSources = readSource != nil || writeSource != nil
        readSource?.cancel()
        readSource = nil
        if let wSource = writeSource {
            if writeSourceSuspended {
                wSource.resume()
                writeSourceSuspended = false
            }
            wSource.cancel()
            writeSource = nil
        }
        writeQueue.removeAll(keepingCapacity: false)
        queuedWriteBytes = 0
        if !hadSources {
            _ = Darwin.close(descriptor)
        }
        onClosed(id)
    }
}
