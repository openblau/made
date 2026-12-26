#if os(Linux)
import DronePOSIX
import Foundation
import Glibc

/// Runs as a separate process inside the job scope. The worker and other
/// jobs retain their own memory budgets when a build exceeds its limit.
public enum DroneLinuxJobSupervisor {
    public static func run() throws -> Int32 {
        let arguments = CommandLine.arguments
        guard getuid() != 0, getuid() == geteuid(), arguments.count >= 6,
              arguments[1] == "--job-supervisor", let limit = Int32(arguments[2]), (1...3_600_000).contains(limit),
              arguments[4] == "--", arguments[5].hasPrefix("/") else { throw DroneWorkerError.invalidArguments }
        var usage = drone_job_usage()
        guard drone_run_job(CommandLine.unsafeArgv.advanced(by: 5), limit, &usage) == 0 else { throw DroneWorkerError.operationFailed }
        var metrics: [String: UInt64] = ["peakRssBytes": usage.peak_bytes, "userCpuMicros": usage.user_cpu_microseconds, "sysCpuMicros": usage.system_cpu_microseconds]
        // A cgroup remains present until this supervisor returns. Only report
        // scope-wide counters if this process belongs to the requested job.
        let receipt = URL(fileURLWithPath: arguments[3])
        let owner = receipt.deletingPathExtension().lastPathComponent
        if let membership = try? String(contentsOfFile: "/proc/self/cgroup", encoding: .utf8),
           let row = membership.split(separator: "\n").first(where: { $0.hasPrefix("0::/") }) {
            let relative = String(row.dropFirst(3))
            if relative.hasSuffix("/blau-drone-job-" + owner + ".scope"), !relative.split(separator: "/").contains("..") {
                let root = "/sys/fs/cgroup" + relative
                if let value = try? String(contentsOfFile: root + "/memory.peak", encoding: .utf8) {
                    metrics["peakRssBytes"] = UInt64(value.trimmingCharacters(in: .whitespacesAndNewlines)) ?? usage.peak_bytes
                }
                if let value = try? String(contentsOfFile: root + "/cpu.stat", encoding: .utf8) {
                    for line in value.split(separator: "\n") {
                        let parts = line.split(separator: " ")
                        guard parts.count == 2, let count = UInt64(parts[1]) else { continue }
                        if parts[0] == "user_usec" { metrics["userCpuMicros"] = count }
                        if parts[0] == "system_usec" { metrics["sysCpuMicros"] = count }
                    }
                }
            }
        }
        try DroneFileSystem.writeAtomically(JSONEncoder().encode(metrics), to: receipt, mode: 0o600)
        return Int32(usage.exit_code)
    }
}

final class DroneLinuxJobs: @unchecked Sendable {
    private struct Job {
        let id: String
        let request: [String: DroneJSON]
        let process: Process
        let receipt: URL
        let scoped: Bool
    }

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var operations: [String: String] = [:]
    private var order: [String] = []
    private let paths: DronePaths

    init(paths: DronePaths) { self.paths = paths }

    func run(_ fields: [String: DroneJSON], operation: String) throws -> DroneJSON {
        guard let root = paths.workspace, let grants = paths.permissionsPolicy,
              grants == "all" || grants.split(separator: ",").contains("jobs") else {
            throw DroneControlErrorEnvelope(code: "execution_disabled", message: "Configure a worker workspace with jobs permission")
        }
        let supported: Set<String> = ["argv", "cwd", "timeout_ms", "pty", "keep_open", "env", "env_ref"]
        guard Set(fields.keys).isSubset(of: supported),
              case .array(let values) = fields["argv"], (1...256).contains(values.count),
              values.allSatisfy({ $0.text.map { !$0.utf8.contains(0) && $0.utf8.count <= 32_768 } == true }),
              let program = values.first?.text, !program.isEmpty,
              case .integer(let timeout) = fields["timeout_ms"] ?? .integer(30_000), (1...3_600_000).contains(timeout),
              case .string(let relative) = fields["cwd"] ?? .string("."), !relative.hasPrefix("/"), !relative.utf8.contains(0),
              fields["pty"] ?? .bool(false) == .bool(false), fields["keep_open"] ?? .bool(false) == .bool(false),
              fields["env_ref"] ?? .object([:]) == .object([:]), fields["env"] ?? .object([:]) == .object([:]) else {
            throw DroneWorkerError.invalidArguments
        }
        let cwd = root.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        var rootStat = stat()
        guard stat(root.path, &rootStat) == 0, rootStat.st_uid == getuid(),
              cwd.path == root.path || cwd.path.hasPrefix(root.path + "/"),
              FileManager.default.fileExists(atPath: cwd.path, isDirectory: &directory), directory.boolValue else { throw DroneWorkerError.unsafeFile }
        let locations = program.hasPrefix("/") ? [program] : ["/usr/local/bin/", "/usr/bin/", "/bin/"].map { $0 + program }
        guard program.hasPrefix("/") || !program.contains("/"), let executable = locations.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw DroneControlErrorEnvelope(code: "executable_not_found", message: "The executable is unavailable")
        }

        lock.lock()
        defer { lock.unlock() }
        if let existing = operations[operation], let job = jobs[existing] {
            guard job.request == fields else { throw DroneWorkerError.invalidArguments }
            return .object(["id": .string(job.id)])
        }
        guard jobs.values.filter({ $0.process.isRunning }).count < 4 else { throw DroneWorkerError.operationFailed }
        if order.count >= 128, let retired = order.first(where: { jobs[$0]?.process.isRunning == false }) {
            if let receipt = jobs.removeValue(forKey: retired)?.receipt { try? FileManager.default.removeItem(at: receipt) }
            order.removeAll { $0 == retired }
            operations = operations.filter { $0.value != retired }
        }
        let uuid = UUID().uuidString.lowercased(), id = "job:" + uuid
        let receipt = paths.state.appendingPathComponent(uuid + ".usage")
        let supervisor = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
        let childArgs = ["--job-supervisor", String(timeout), receipt.path, "--", executable] + values.dropFirst().compactMap(\.text)
        let environment = ProcessInfo.processInfo.environment
        let runtime = environment["XDG_RUNTIME_DIR"] ?? "/run/user/" + String(getuid())
        let scoped = FileManager.default.fileExists(atPath: runtime + "/systemd/private") &&
            ((try? String(contentsOfFile: "/sys/fs/cgroup/cgroup.controllers", encoding: .utf8))?.split(whereSeparator: \.isWhitespace).contains("memory") == true)
        let process = Process()
        process.currentDirectoryURL = cwd
        process.environment = environment.filter { ["HOME", "PATH", "LANG", "LC_ALL", "USER", "LOGNAME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"].contains($0.key) }
        if scoped {
            let memory = environment["BLAU_DRONE_MAX_AGENT_MEMORY_BYTES"].flatMap(Int64.init) ?? 4_294_967_296
            guard (1...68_719_476_736).contains(memory) else { throw DroneWorkerError.invalidArguments }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/systemd-run")
            process.arguments = ["--user", "--scope", "--quiet", "--unit=blau-drone-job-" + uuid, "--property=MemoryMax=" + String(memory),
                                 "--property=OOMPolicy=kill", "--", supervisor] + childArgs
        } else {
            process.executableURL = URL(fileURLWithPath: supervisor)
            process.arguments = childArgs
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        jobs[id] = Job(id: id, request: fields, process: process, receipt: receipt, scoped: scoped)
        operations[operation] = id
        order.append(id)
        return .object(["id": .string(id), "state": .string("running")])
    }

    func wait(_ target: String, peer: Int32) throws -> DroneJSON {
        let job = lock.withLock { jobs[target] }
        guard let job else { throw DroneControlErrorEnvelope(code: "not_found", message: "Unknown job") }
        var connection = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
        while job.process.isRunning {
            let count = poll(&connection, 1, 100)
            if count < 0 && errno == EINTR { continue }
            guard count == 0 else { throw DroneWorkerError.invalidResponse }
        }
        job.process.waitUntilExit()
        let status = job.process.terminationStatus + (job.process.terminationReason == .uncaughtSignal ? 128 : 0)
        let data = try DroneFileSystem.readPrivateRegularFile(at: job.receipt, maxBytes: 2048)
        return .object(["id": .string(job.id), "state": .string(status == 0 ? "succeeded" : "failed"), "exit_code": .integer(Int64(status)),
                        "memory_scope": .string(job.scoped ? "systemd" : "unavailable"),
                        "rusage": try data.map { try JSONDecoder().decode(DroneJSON.self, from: $0) } ?? .null])
    }
}
#endif
