#if os(Linux)
import Dispatch
import DronePOSIX
import Foundation
import Glibc

/// Runs as a separate process inside the per-job `systemd --user` cgroup v2 scope.
/// When a build exceeds `MemoryMax`, `OOMPolicy=kill` kills only this job's scope
/// while `droned` and sibling jobs survive with their own budgets.
public enum DroneLinuxJobSupervisor {
    public static func run() throws -> Int32 {
        let arguments = CommandLine.arguments
        guard getuid() != 0, getuid() == geteuid(), arguments.count >= 6,
              arguments[1] == "--job-supervisor", let limit = Int32(arguments[2]), (1 ... 3_600_000).contains(limit),
              arguments[4] == "--", arguments[5].hasPrefix("/") else { throw DroneWorkerError.invalidArguments }
        var usage = drone_job_usage()
        guard drone_run_job(CommandLine.unsafeArgv.advanced(by: 5), limit, &usage) == 0 else {
            throw DroneWorkerError.operationFailed
        }
        let receipt = URL(fileURLWithPath: arguments[3])
        let owner = receipt.deletingPathExtension().lastPathComponent
        let baseUsage = DronePortableResourceUsage(
            userCpuMicros: usage.user_cpu_microseconds,
            sysCpuMicros: usage.system_cpu_microseconds,
            peakRssBytes: usage.peak_bytes
        )
        // A cgroup remains present until this supervisor returns. Only report
        // scope-wide counters if this process belongs to the requested job.
        let effective = DroneLinuxCgroupScope.readScopeResourceUsage(unitID: owner, fallback: baseUsage)
        try DroneFileSystem.writeAtomically(JSONEncoder().encode(effective), to: receipt, mode: 0o600)
        return Int32(usage.exit_code)
    }
}

/// Runs bounded Linux jobs inside a per-job `systemd --user` cgroup v2 scope when
/// delegated (enforcing `max_agent_memory_bytes` / `maxMemoryBytes` via `MemoryMax`
/// and `OOMPolicy=kill`), degrading cleanly inside unprivileged containers without
/// cgroup delegation, resolving secret `env_ref` via `DroneLinuxSecretStore` in memory,
/// zeroing child `envp` with `explicit_bzero`, and capturing bounded stdout/stderr.
public final class DroneLinuxJobs: @unchecked Sendable {
    public struct JobOutcome: Sendable {
        public let id: String
        public let exitCode: Int32
        public let stdout: Data
        public let stderr: Data
        public let memoryScope: String
        public let rusage: DronePortableResourceUsage?
    }

    private struct Job {
        let id: String
        let request: [String: DroneJSON]
        let process: Process
        let receipt: URL
        let stdoutURL: URL
        let stderrURL: URL
        let scoped: Bool
        let secretsToScrub: [String]
    }

    private static let maxCapturedStreamBytes = 1_048_576

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var operations: [String: String] = [:]
    private var order: [String] = []
    private let paths: DronePaths
    private let secretStore: DroneLinuxSecretStore

    public init(paths: DronePaths, secretStore: DroneLinuxSecretStore? = nil) {
        self.paths = paths
        self.secretStore = secretStore ?? DroneLinuxSecretStore(paths: paths)
    }

    public func run(_ fields: [String: DroneJSON], operation: String) throws -> DroneJSON {
        guard let root = paths.workspace, let grants = paths.permissionsPolicy,
              grants == "all" || grants.split(separator: ",").contains("jobs") else {
            throw DroneControlErrorEnvelope(code: "execution_disabled", message: "Configure a worker workspace with jobs permission")
        }
        let supported: Set<String> = ["argv", "cwd", "timeout_ms", "pty", "keep_open", "env", "env_ref", "max_memory_bytes"]
        guard Set(fields.keys).isSubset(of: supported),
              case .array(let values) = fields["argv"], (1 ... 256).contains(values.count),
              values.allSatisfy({ $0.text.map { !$0.utf8.contains(0) && $0.utf8.count <= 32_768 } == true }),
              let program = values.first?.text, !program.isEmpty,
              case .integer(let timeout) = fields["timeout_ms"] ?? .integer(30_000), (1 ... 3_600_000).contains(timeout),
              case .string(let relative) = fields["cwd"] ?? .string("."), !relative.hasPrefix("/"), !relative.utf8.contains(0),
              fields["pty"] ?? .bool(false) == .bool(false), fields["keep_open"] ?? .bool(false) == .bool(false) else {
            throw DroneWorkerError.invalidArguments
        }

        let requestedMemory: Int64?
        if let rawMem = fields["max_memory_bytes"] {
            guard case .integer(let memVal) = rawMem else { throw DroneWorkerError.invalidArguments }
            requestedMemory = memVal
        } else {
            requestedMemory = nil
        }
        let memoryLimit = try DroneLinuxCgroupScope.resolveMemoryLimitBytes(
            requestedBytes: requestedMemory,
            configDirectory: paths.configuration
        )

        var requestedEnv: [String: String] = [:]
        if let rawEnv = fields["env"] {
            guard case .object(let envObj) = rawEnv, envObj.count <= 32 else { throw DroneWorkerError.invalidArguments }
            for (key, value) in envObj {
                guard let text = value.text,
                      DroneEnvironmentPolicy.allowedStandardEnvironmentNames.contains(key),
                      !text.utf8.contains(0), text.utf8.count <= 4_096
                else { throw DroneWorkerError.invalidArguments }
                requestedEnv[key] = text
            }
        }

        var secretReferences: [String: String] = [:]
        if let rawRefs = fields["env_ref"] {
            guard case .object(let refObj) = rawRefs else { throw DroneWorkerError.invalidArguments }
            for (key, value) in refObj {
                guard let secretName = value.text else { throw DroneWorkerError.invalidArguments }
                secretReferences[key] = secretName
            }
        }
        let resolvedSecrets: [String: String]
        if !secretReferences.isEmpty {
            guard grants == "all" || grants.split(separator: ",").contains("agent") else {
                throw DroneControlErrorEnvelope(code: "execution_disabled", message: "Secret references require agent permission")
            }
            resolvedSecrets = try secretStore.resolveEnvironment(references: secretReferences)
        } else {
            resolvedSecrets = [:]
        }

        let cwd = root.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        var rootStat = stat()
        guard stat(root.path, &rootStat) == 0, rootStat.st_uid == getuid(),
              cwd.path == root.path || cwd.path.hasPrefix(root.path + "/"),
              FileManager.default.fileExists(atPath: cwd.path, isDirectory: &directory), directory.boolValue else {
            throw DroneWorkerError.unsafeFile
        }
        let locations = program.hasPrefix("/") ? [program] : ["/usr/local/bin/", "/usr/bin/", "/bin/"].map { $0 + program }
        guard program.hasPrefix("/") || !program.contains("/"),
              let executable = locations.first(where: FileManager.default.isExecutableFile(atPath:)) else {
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
            if let old = jobs.removeValue(forKey: retired) {
                try? FileManager.default.removeItem(at: old.receipt)
                try? FileManager.default.removeItem(at: old.stdoutURL)
                try? FileManager.default.removeItem(at: old.stderrURL)
            }
            order.removeAll { $0 == retired }
            operations = operations.filter { $0.value != retired }
        }

        let uuid = UUID().uuidString.lowercased()
        let id = "job:" + uuid
        let receipt = paths.state.appendingPathComponent(uuid + ".usage")
        let stdoutURL = paths.state.appendingPathComponent(uuid + ".stdout")
        let stderrURL = paths.state.appendingPathComponent(uuid + ".stderr")
        let supervisor = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
        let childArgs = ["--job-supervisor", String(timeout), receipt.path, "--", executable] + values.dropFirst().compactMap(\.text)

        let hostEnv = ProcessInfo.processInfo.environment
        var childEnv = DroneEnvironmentPolicy.sanitizedBaseEnvironment(requested: requestedEnv, includeTemporaryDirectory: true)
        for key in ["USER", "LOGNAME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"] {
            if let value = hostEnv[key] { childEnv[key] = value }
        }
        for (key, value) in resolvedSecrets {
            childEnv[key] = value
        }

        let (process, scoped) = try launchSupervised(
            unitID: uuid,
            memoryMaxBytes: memoryLimit,
            supervisor: supervisor,
            childArgs: childArgs,
            cwd: cwd,
            environment: childEnv,
            stdoutURL: stdoutURL,
            stderrURL: stderrURL
        )

        jobs[id] = Job(
            id: id,
            request: fields,
            process: process,
            receipt: receipt,
            stdoutURL: stdoutURL,
            stderrURL: stderrURL,
            scoped: scoped,
            secretsToScrub: Array(resolvedSecrets.values)
        )
        operations[operation] = id
        order.append(id)
        return .object(["id": .string(id), "state": .string("running")])
    }

    public func wait(_ target: String, peer: Int32) throws -> DroneJSON {
        let outcome = try waitOutcome(target, peer: peer)
        var result: [String: DroneJSON] = [
            "id": .string(outcome.id),
            "state": .string(outcome.exitCode == 0 ? "succeeded" : "failed"),
            "exit_code": .integer(Int64(outcome.exitCode)),
            "memory_scope": .string(outcome.memoryScope),
            "rusage": try outcome.rusage.map { try .from($0) } ?? .null,
        ]
        if !outcome.stdout.isEmpty {
            result["stdout"] = .string(String(decoding: outcome.stdout, as: UTF8.self))
        }
        if !outcome.stderr.isEmpty {
            result["stderr"] = .string(String(decoding: outcome.stderr, as: UTF8.self))
        }
        return .object(result)
    }

    public func waitOutcome(_ target: String, peer: Int32? = nil) throws -> JobOutcome {
        let job = lock.withLock { jobs[target] }
        guard let job else { throw DroneControlErrorEnvelope(code: "not_found", message: "Unknown job") }
        if let peer, peer >= 0 {
            var connection = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            while job.process.isRunning {
                let count = poll(&connection, 1, 100)
                if count < 0 && errno == EINTR { continue }
                guard count == 0 else { throw DroneWorkerError.invalidResponse }
            }
        }
        job.process.waitUntilExit()
        let status = job.process.terminationStatus + (job.process.terminationReason == .uncaughtSignal ? 128 : 0)
        let usageData = try? DroneFileSystem.readPrivateRegularFile(at: job.receipt, maxBytes: 2048)
        let rusage = usageData.flatMap { try? JSONDecoder().decode(DronePortableResourceUsage.self, from: $0) }
        let rawStdout = (try? DroneFileSystem.readPrivateRegularFile(at: job.stdoutURL, maxBytes: Self.maxCapturedStreamBytes)) ?? Data()
        let rawStderr = (try? DroneFileSystem.readPrivateRegularFile(at: job.stderrURL, maxBytes: Self.maxCapturedStreamBytes)) ?? Data()
        return JobOutcome(
            id: job.id,
            exitCode: status,
            stdout: Self.scrub(rawStdout, secrets: job.secretsToScrub),
            stderr: Self.scrub(rawStderr, secrets: job.secretsToScrub),
            memoryScope: job.scoped ? "systemd" : "unavailable",
            rusage: rusage
        )
    }

    private func launchSupervised(
        unitID: String,
        memoryMaxBytes: Int64,
        supervisor: String,
        childArgs: [String],
        cwd: URL,
        environment: [String: String],
        stdoutURL: URL,
        stderrURL: URL
    ) throws -> (Process, Bool) {
        let canScope = DroneLinuxCgroupScope.isDelegatedScopeAvailable()
        if canScope {
            if let scopedProcess = try? startProcess(
                executable: "/usr/bin/systemd-run",
                arguments: DroneLinuxCgroupScope.systemdRunArguments(
                    unitID: unitID,
                    memoryMaxBytes: memoryMaxBytes,
                    command: [supervisor] + childArgs
                ),
                cwd: cwd,
                environment: environment,
                stdoutURL: stdoutURL,
                stderrURL: stderrURL
            ) {
                return (scopedProcess, true)
            }
        }
        // Clean degradation inside unprivileged containers without cgroup delegation.
        let direct = try startProcess(
            executable: supervisor,
            arguments: childArgs,
            cwd: cwd,
            environment: environment,
            stdoutURL: stdoutURL,
            stderrURL: stderrURL
        )
        return (direct, false)
    }

    private func startProcess(
        executable: String,
        arguments: [String],
        cwd: URL,
        environment: [String: String],
        stdoutURL: URL,
        stderrURL: URL
    ) throws -> Process {
        let outFD = open(stdoutURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outFD >= 0 else { throw DroneWorkerError.operationFailed }
        let errFD = open(stderrURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard errFD >= 0 else { _ = close(outFD); throw DroneWorkerError.operationFailed }
        let outHandle = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
        let errHandle = FileHandle(fileDescriptor: errFD, closeOnDealloc: true)

        let process = Process()
        process.currentDirectoryURL = cwd
        process.environment = environment
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outHandle
        process.standardError = errHandle
        try process.run()
        return process
    }

    private static func scrub(_ data: Data, secrets: [String]) -> Data {
        guard !data.isEmpty, !secrets.isEmpty else { return data }
        var text = String(decoding: data, as: UTF8.self)
        for secret in secrets where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        return Data(text.utf8)
    }
}
#endif
