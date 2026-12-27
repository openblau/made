import Darwin
import Foundation

/// Local control of a user's paired workers. The listener owns its directory
/// lock until every accepted channel has been stopped and the socket retired.
final class PilotFleetControlServer: @unchecked Sendable {
    typealias ProgressEmitter = @Sendable (DroneJSON) async throws -> Void
    typealias Handler = @MainActor @Sendable (String, [String: DroneJSON], @escaping ProgressEmitter) async throws -> DroneJSON
    private let queue = DispatchQueue(label: "app.blau.pilot.fleet-control")
    private let url: URL
    private let handler: Handler
    private var listener: DispatchSourceRead?
    private var clients: [UUID: DroneControlChannel] = [:]
    private var revision: Int64 = 0

    init(directory: URL, handler: @escaping Handler) {
        url = directory.appendingPathComponent("fleet.sock")
        self.handler = handler
    }

    func start() throws {
        try queue.sync {
            guard listener == nil else { return }
            let folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var info = stat()
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw DroneWorkerError.unsafeFile }
            let lockFD = open(folder.appendingPathComponent("fleet.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lockFD >= 0 else { throw DroneWorkerError.operationFailed }
            var started = false
            defer { if !started { close(lockFD) } }
            guard fstat(lockFD, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_mode & 0o077 == 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw DroneWorkerError.unsafeFile }
            if lstat(url.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid(), unlink(url.path) == 0 else { throw DroneWorkerError.unsafeFile }
            } else if errno != ENOENT { throw DroneWorkerError.unsafeFile }
            var address = try DroneUnixSocket.address(for: url)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw DroneWorkerError.operationFailed }
            defer { if !started { close(fd) } }
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw DroneWorkerError.operationFailed }
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard bound == 0, chmod(url.path, 0o600) == 0, listen(fd, 64) == 0 else { throw DroneWorkerError.operationFailed }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptConnections(fd) }
            source.setCancelHandler { [url] in unlink(url.path); close(fd); close(lockFD) }
            listener = source
            started = true
            source.resume()
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for channel in clients.values { channel.stop() }
            clients.removeAll()
        }
    }

    private func acceptConnections(_ fd: Int32) {
        while true {
            let peer = accept(fd, nil, nil)
            if peer < 0 { if errno == EINTR { continue }; return }
            var user: uid_t = 0, group: gid_t = 0, enabled: Int32 = 1
            guard clients.count < 64, getpeereid(peer, &user, &group) == 0, user == getuid(),
                  fcntl(peer, F_SETFD, FD_CLOEXEC) == 0,
                  setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  let channel = try? DroneControlChannel(peer) else { close(peer); continue }
            let token = UUID()
            clients[token] = channel
            Task { [self] in
                await serve(channel)
                queue.async { [self] in clients.removeValue(forKey: token)?.stop() }
            }
        }
    }

    private func serve(_ channel: DroneControlChannel) async {
        var id = DroneJSON.null
        do {
            let frame = try await channel.readRequest()
            let value = try JSONDecoder().decode(DroneJSON.self, from: frame)
            id = value.fields?["id"] ?? .null
            let request = try DroneControlV2.request(value, validate: PilotFleetControlMethods.validate)
            let emit: ProgressEmitter = { [self] payload in
                try await self.reply(payload, id: request.id, channel: channel, failed: false)
            }
            let operation = Task { try await handler(request.method, request.params, emit) }
            channel.onDisconnect { operation.cancel() }
            let result = try await operation.value
            try await reply(result, id: request.id, channel: channel, failed: false)
        } catch {
            let failure = error as? DroneControlErrorEnvelope ?? DroneControlErrorEnvelope(code: "fleet_failed", message: "Fleet request failed")
            guard let payload = try? JSONDecoder().decode(DroneJSON.self, from: JSONEncoder().encode(failure)) else { return }
            try? await reply(payload, id: id, channel: channel, failed: true)
        }
    }

    private func reply(_ value: DroneJSON, id: DroneJSON, channel: DroneControlChannel, failed: Bool) async throws {
        let sequence = queue.sync { revision += 1; return revision }
        let frame = try DroneControlV2.response(id: id, result: value, seq: sequence, revision: sequence, failed: failed)
        try await channel.writeFrame(frame)
    }
}

enum PilotFleetControlMethods {
    static let parameters: [String: Set<String>] = [
        "fleet.resume-records": ["drone", "offset"], "fleet.status": ["drone"], "fleet.sync": ["drone", "workspace"], "fleet.jobs": ["drone"],
        "fleet.run": ["drone", "workspace", "argv", "harness", "wait", "patterns"],
        "forward.new": ["drone", "session", "port", "local_port"], "forward.open": ["drone", "session", "port", "local_port"],
        "forward.ls": ["drone", "orphaned"], "forward.close": ["drone", "id", "orphaned"],
        "fleet.capture": ["drone", "job"], "fleet.cancel": ["drone", "job"], "fleet.harvest": ["drone", "job", "destination"],
        "fleet.copy": ["drone", "source", "destination", "direction", "recursive", "progress", "workspace"],
    ]

    static func validate(_ method: String, _ values: [String: DroneJSON]) throws {
        guard let allowed = parameters[method] else {
            throw DroneControlErrorEnvelope(code: "unknown_method", message: "Unknown fleet method")
        }
        guard Set(values.keys).isSubset(of: allowed) else {
            throw DroneControlErrorEnvelope(code: "invalid_params", message: "Unrecognized fleet parameter")
        }
    }
}
