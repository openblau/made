#if os(Linux)
import Dispatch
import DronePOSIX
import Foundation
import Glibc

/// The per-user control socket used by the Linux CLI and systemd service.
/// Supports systemd socket activation (`LISTEN_PID`/`LISTEN_FDS`), `sd_notify(READY=1)`,
/// `SO_PEERCRED` same-UID auth, `MSG_NOSIGNAL`, host telemetry sampling, secret-reference
/// diagnostics, per-job cgroup v2 scoped execution, and clean `SIGTERM`/`SIGINT` shutdown.
public enum DroneLinuxControl {
    private static let methods = ["machine.status", "api.list", "api.describe", "api.llms", "server.version", "job.run", "job.wait"]

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false

        var isStopped: Bool { lock.withLock { stopped } }
        func stop() { lock.withLock { stopped = true } }
    }

    public static func serve(
        paths: DronePaths = DronePaths(),
        listeningPortProvider: (@Sendable () -> UInt16?)? = nil,
        onShutdown: (@Sendable () -> Void)? = nil
    ) throws {
        guard getuid() != 0, getuid() == geteuid() else { throw DroneWorkerError.unsafeFile }
        try paths.prepareWorkerDirectories()
        let lock = open(paths.daemonLock.path, O_CLOEXEC | O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw DroneWorkerError.unsafeFile }
        defer { _ = close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, lockf(lock, F_TLOCK, 0) == 0 else { throw DroneWorkerError.operationFailed }

        let env = ProcessInfo.processInfo.environment
        let activated = env["LISTEN_PID"] == String(getpid())
        let fd: Int32
        if activated {
            guard env["LISTEN_FDS"] == "1" else { throw DroneWorkerError.invalidArguments }
            fd = drone_activated_control(paths.controlSocket.path, 3)
        } else {
            fd = try DronePlatformSocket.listenControl(at: paths.controlSocket)
        }
        guard fd >= 0 else { throw DroneWorkerError.operationFailed }
        defer {
            _ = close(fd)
            if !activated { _ = unlink(paths.controlSocket.path) }
            onShutdown?()
        }

        let stopFlag = StopFlag()
        let signalQueue = DispatchQueue(label: "app.blau.drone.linux.signals")
        var signalSources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            source.setEventHandler { stopFlag.stop() }
            source.resume()
            signalSources.append(source)
        }
        defer { signalSources.forEach { $0.cancel() } }

        let serviceManager = DroneSystemdServiceManager()
        try serviceManager.notifyReady()

        let jobs = DroneLinuxJobs(paths: paths)
        let telemetry = DroneHostTelemetrySampler(
            workspace: paths.workspace ?? paths.state,
            state: paths.state
        )
        let slots = DispatchSemaphore(value: 32)
        let queue = DispatchQueue(label: "app.blau.drone.linux.control", attributes: .concurrent)

        while !stopFlag.isStopped {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 250)
            if ready < 0 {
                if errno == EINTR { continue }
                throw DroneWorkerError.operationFailed
            }
            if ready == 0 { continue }

            slots.wait()
            let peer = drone_accept_control(fd)
            guard peer >= 0 else {
                slots.signal()
                if errno == EINTR || errno == EPERM || errno == EAGAIN { continue }
                throw DroneWorkerError.operationFailed
            }
            queue.async {
                defer { _ = close(peer); slots.signal() }
                try? answer(
                    peer,
                    paths: paths,
                    jobs: jobs,
                    telemetry: telemetry,
                    socketActivated: activated,
                    listeningPort: listeningPortProvider?()
                )
            }
        }
    }

    public static func status(paths: DronePaths = DronePaths()) throws -> Data {
        try call("machine.status", fields: [:], paths: paths)
    }

    public static func run(arguments: [String], paths: DronePaths = DronePaths()) throws -> String {
        let reply = try call("job.run", fields: ["argv": .array(arguments.map(DroneJSON.string))], paths: paths)
        guard let id = try JSONDecoder().decode(DroneJSON.self, from: reply).fields?["id"]?.text else {
            throw DroneWorkerError.invalidResponse
        }
        return id
    }

    public static func wait(target: String, paths: DronePaths = DronePaths()) throws -> (data: Data, exitCode: Int32) {
        let data = try call("job.wait", fields: ["target": .string(target)], paths: paths)
        guard case .integer(let status) = try JSONDecoder().decode(DroneJSON.self, from: data).fields?["exit_code"] else {
            throw DroneWorkerError.invalidResponse
        }
        return (data, Int32(clamping: status))
    }

    private static func call(_ method: String, fields: [String: DroneJSON], paths: DronePaths) throws -> Data {
        let fd = try DronePlatformSocket.connectControl(at: paths.controlSocket)
        defer { _ = close(fd) }
        let id = DroneJSON.string(UUID().uuidString)
        let request = DroneJSON.object(["version": .integer(2), "id": id, "method": .string(method), "params": .object(fields)])
        try write(try JSONEncoder().encode(request), to: fd)
        let response = try JSONDecoder().decode(DroneJSON.self, from: read(fd, timeout: method == "job.wait" ? .seconds(3610) : .seconds(10)))
        guard let fields = response.fields, fields["id"] == id, fields["ok"] == .bool(true), let value = fields["result"] else {
            throw DroneWorkerError.invalidResponse
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private static func answer(
        _ fd: Int32,
        paths: DronePaths,
        jobs: DroneLinuxJobs,
        telemetry: DroneHostTelemetrySampler,
        socketActivated: Bool,
        listeningPort: UInt16?
    ) throws {
        var id = DroneJSON.null
        do {
            let value = try JSONDecoder().decode(DroneJSON.self, from: read(fd))
            let request = try DroneControlV2.request(value)
            id = request.id
            guard methods.contains(request.method) else {
                throw DroneControlErrorEnvelope(code: "unsupported_method", message: "Method unavailable on this worker")
            }
            let result: DroneJSON
            if request.method == "machine.status" {
                let sample = sampleTelemetrySynchronously(telemetry)
                var statusFields: [String: DroneJSON] = [
                    "platform": .string("linux"),
                    "workerVersion": .string(DroneVersion.marketing),
                    "protocolVersion": .integer(Int64(DroneVersion.protocolVersion)),
                    "controlAPIVersion": .integer(2),
                    "processIdentifier": .integer(Int64(getpid())),
                    "socketActivated": .bool(socketActivated),
                    "thermalState": .integer(Int64(sample.thermal)),
                    "cgroupScopeAvailable": .bool(DroneLinuxCgroupScope.isDelegatedScopeAvailable()),
                ]
                if let port = listeningPort { statusFields["listeningPort"] = .integer(Int64(port)) }
                if let cpu = sample.cpu { statusFields["cpuFraction"] = .number(cpu) }
                if let memory = sample.memory { statusFields["memoryFraction"] = .number(memory) }
                if let avail = sample.availableMemory { statusFields["availableMemoryBytes"] = .integer(Int64(clamping: avail)) }
                if let free = sample.workspaceFree { statusFields["workspaceFreeBytes"] = .integer(Int64(clamping: free)) }
                if let onAC = sample.onACPower { statusFields["onACPower"] = .bool(onAC) }
                result = .object(statusFields)
            } else if request.method == "job.run" {
                result = try jobs.run(request.params, operation: JSONEncoder().encode(id).base64EncodedString())
            } else if request.method == "job.wait" {
                guard let target = request.params["target"]?.text else { throw DroneWorkerError.invalidArguments }
                result = try jobs.wait(target, peer: fd)
            } else if request.method == "api.list" {
                result = try .from(DroneControlSchemaRegistry.methods.filter { methods.contains($0.name) })
            } else {
                if request.method == "api.describe" {
                    guard request.params["method"]?.text.map({ methods.contains($0) }) == true else {
                        throw DroneControlErrorEnvelope(code: "unknown_method", message: "Method unavailable on this worker")
                    }
                }
                guard let description = try DroneControlSchemaRegistry.describe(request.method, params: request.params) else {
                    throw DroneWorkerError.invalidResponse
                }
                result = description
            }
            try write(try DroneControlV2.response(id: id, result: result, seq: 0, revision: 0), to: fd)
        } catch {
            let failure = error as? DroneControlErrorEnvelope ?? DroneControlErrorEnvelope(code: "invalid_request", message: "Invalid control request")
            try write(try DroneControlV2.response(id: id, result: .from(failure), seq: 0, revision: 0, failed: true), to: fd)
        }
    }

    private static func sampleTelemetrySynchronously(_ sampler: DroneHostTelemetrySampler) -> DroneHostSample {
        final class Box: @unchecked Sendable {
            var value: DroneHostSample?
        }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task {
            box.value = await sampler.sample()
            done.signal()
        }
        _ = done.wait(timeout: .now() + .seconds(2))
        return box.value ?? DroneHostSample(cpu: nil, memory: nil, availableMemory: nil, workspaceFree: nil, stateFree: nil, thermal: 0, onACPower: nil)
    }

    private static func ready(_ fd: Int32, events: Int16, until deadline: ContinuousClock.Instant) throws {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while true {
            let left = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = left.seconds * 1000 + left.attoseconds / 1_000_000_000_000_000
            guard milliseconds > 0 else { throw DroneWorkerError.processTimedOut }
            let count = poll(&descriptor, 1, Int32(clamping: milliseconds))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw DroneWorkerError.processTimedOut }
            return
        }
    }

    private static func read(_ fd: Int32, timeout: Duration = .seconds(10)) throws -> Data {
        let deadline = ContinuousClock.now + timeout
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try ready(fd, events: Int16(POLLIN), until: deadline)
            let count = recv(fd, &buffer, buffer.count, Int32(MSG_DONTWAIT))
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { throw DroneWorkerError.invalidResponse }
            let bytes = buffer.prefix(count)
            let part = bytes.prefix { $0 != 10 }
            guard result.count <= DroneControlV2.maximumBytes - part.count else { throw DroneWorkerError.invalidResponse }
            result.append(contentsOf: part)
            if part.count != count { return result }
        }
    }

    private static func write(_ body: Data, to fd: Int32) throws {
        guard body.count <= DroneControlV2.maximumBytes else { throw DroneWorkerError.invalidResponse }
        let bytes = body + Data([10])
        let deadline = ContinuousClock.now + .seconds(10)
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try ready(fd, events: Int16(POLLOUT), until: deadline)
                let count = drone_socket_send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard count > 0 else { throw DroneWorkerError.operationFailed }
                offset += count
            }
        }
    }
}
#endif
