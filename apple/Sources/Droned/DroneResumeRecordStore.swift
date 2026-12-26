import Foundation

struct DroneSavedResumeRecord: Codable, Equatable, Sendable {
    let session: DroneSessionID
    let pairing: UUID
    let owner: DroneResumeOwner
    let argv: [String]
    let cwd: String?
    let receivedAt: Date
    var alreadyTried: Bool
    var skip: DroneResumeSkip? = nil
    var trust: DroneResumeAssessment?
    var agentWorkspaceID: UUID? = nil

    var hint: DroneJobResumeHint {
        DroneJobResumeHint(session: session.rawValue, pid: owner.pid, trusted: trust?.programPath != nil,
                           alreadyTried: alreadyTried, untrustedReason: trust?.reason?.rawValue, restartSkip: skip?.rawValue)
    }
}

final class DroneResumeRecordStore: @unchecked Sendable {
    private struct Header: Decodable { let schemaVersion: Int }
    private struct Catalog: Codable {
        let schemaVersion: Int
        var records: [DroneSavedResumeRecord]
    }

    private let queue = DispatchQueue(label: "app.blau.drone.program-resume", qos: .utility)
    private let url: URL
    private let configuration: URL
    private var records: [DroneSavedResumeRecord]
    private struct OwnerKey: Hashable {
        let session: DroneSessionID
        let pairing: UUID
        let owner: DroneResumeOwner
    }
    private let inboxLock = NSLock()
    private var pending: [OwnerKey: @Sendable () -> Void] = [:]
    private let pendingLimit = 256
    private var observedOwners = Set<OwnerKey>()
    private var missingSince: [OwnerKey: ContinuousClock.Instant] = [:]
    private var sweep: DispatchSourceTimer?
    private var shuttingDown = false
    private let maximumBytes = 2 * 1024 * 1024
    private let pairingBytes = 128 * 1024

    init(directory: URL, configuration: URL) throws {
        self.configuration = configuration
        try DroneFileSystem.ensurePrivateDirectory(directory)
        url = directory.appendingPathComponent("resume-records.json")
        records = []
        guard let data = try DroneFileSystem.readPrivateRegularFile(at: url, maxBytes: maximumBytes) else { return }
        let decoder = JSONDecoder()
        if let header = try? decoder.decode(Header.self, from: data), header.schemaVersion > 1 {
            throw DroneWorkerError.invalidInstallation
        }
        guard let catalog = try? decoder.decode(Catalog.self, from: data), catalog.schemaVersion == 1 else {
            let quarantine = directory.appendingPathComponent("quarantine", isDirectory: true)
            try DroneFileSystem.ensurePrivateDirectory(quarantine)
            try FileManager.default.moveItem(at: url, to: quarantine.appendingPathComponent("program-resume-" + UUID().uuidString + ".json"))
            return
        }
        let fresh = Self.fresh(catalog.records, now: Date())
        records = fresh
        if fresh.count != catalog.records.count { try save(fresh) }
    }

    func hooks(scrubbers: DroneActiveSecretScrubberRegistry, audit: (@Sendable (String) -> Void)?) -> DroneProgramResumeHooks {
        DroneProgramResumeHooks(owner: DroneResumeOwner.resolve, tokenChanged: { registration, token in
            let key = "resume-" + registration.uuidString
            if let token {
                scrubbers.register(DroneSecretScrubber(secretValues: [token]), for: key)
            } else { scrubbers.remove(for: key) }
        }, recover: { [self] session, pairing, workspace, shell in
            await prepare(session: session, pairing: pairing, workspace: workspace, shell: shell)
        }, retire: { [self] session, pairing in
            try await retire(session: session, pairing: pairing)
        }, report: { [self] decision, session, pairing, leader, context in
            let scrubber = scrubbers.snapshot().scrubber
            submit(decision, session: session, pairing: pairing, leader: leader, context: context, scrub: { scrubber.scrubText($0) }) {
                audit?("program_resume.storage_failed")
            }
        })
    }

    func submit(_ decision: DroneOSC7577Decision, session: DroneSessionID, pairing: UUID, leader: Int32, context: DroneResumeLaunchContext,
                scrub: @escaping @Sendable (String) -> String, onFailure: @escaping @Sendable () -> Void) {
        let owner: DroneResumeOwner
        switch decision {
        case .ignored: return
        case .clear(let value), .rejected(let value), .command(let value, _, _): owner = value
        }
        let key = OwnerKey(session: session, pairing: pairing, owner: owner)
        let work: @Sendable () -> Void = { [self] in
            do { try apply(decision, session: session, pairing: pairing, leader: leader, context: context, scrub: scrub, onFailure: onFailure) } catch { onFailure() }
        }
        let admitted = inboxLock.withLock {
            if pending[key] != nil {
                pending[key] = work
                return true
            }
            guard pending.count < pendingLimit else { return false }
            pending[key] = work
            queue.async { [self] in
                let latest = inboxLock.withLock { pending.removeValue(forKey: key) }
                latest?()
            }
            return true
        }
        // Apply backpressure only when every pending report belongs to a different owner.
        // Dropping a clear here could leave a superseded command eligible for restoration.
        if !admitted { queue.sync(execute: work) }
    }

    private func apply(_ decision: DroneOSC7577Decision, session: DroneSessionID, pairing: UUID, leader: Int32, context: DroneResumeLaunchContext,
               now: Date = Date(), scrub: (String) -> String, onFailure: @escaping @Sendable () -> Void) throws {
        let owner: DroneResumeOwner
        var replacement: DroneSavedResumeRecord?
        switch decision {
        case .ignored: return
        case .clear(let value), .rejected(let value): owner = value
        case let .command(value, argv, cwd):
            owner = value
            // A scrubbed command cannot be executed faithfully. Retire its predecessor.
            if argv.allSatisfy({ scrub($0) == $0 }), cwd.map({ scrub($0) == $0 }) ?? true {
                let assessment = DroneResumeAssessment.inspect(owner: owner, leader: leader, argv: argv, cwd: cwd, context: context, configuration: configuration)
                guard assessment.programPath.map({ scrub($0) == $0 }) ?? true else {
                    try remove(session: session, pairing: pairing, owner: owner)
                    return
                }
                replacement = DroneSavedResumeRecord(session: session, pairing: pairing, owner: owner,
                                                     argv: argv, cwd: cwd, receivedAt: now, alreadyTried: false, trust: assessment, agentWorkspaceID: context.agentWorkspaceID)
            }
        }
        var next = Self.fresh(records, now: now).filter { $0.session != session || $0.pairing != pairing || $0.owner != owner }
        if let replacement { next.append(replacement) }
        let key = OwnerKey(session: session, pairing: pairing, owner: owner)
        if replacement == nil {
            observedOwners.remove(key)
            missingSince.removeValue(forKey: key)
        }
        if next == records { return }
        do { try save(next) } catch {
            if replacement != nil { try remove(session: session, pairing: pairing, owner: owner) }
            throw error
        }
        records = next
        if replacement != nil, !shuttingDown {
            observedOwners.insert(key)
            startExitSweepIfNeeded(onFailure: onFailure)
        }
    }

    private func startExitSweepIfNeeded(onFailure: @escaping @Sendable () -> Void) {
        guard sweep == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            do { try self?.retireExitedOwners() } catch { onFailure() }
        }
        sweep = timer
        timer.resume()
    }

    private func retireExitedOwners() throws {
        let now = ContinuousClock.now
        var expired = Set<OwnerKey>()
        for key in observedOwners {
            let owner = key.owner
            if let process = DroneProcessTable.entry(owner.pid), !process.isZombie, process.userID == owner.uid,
               process.startSeconds == owner.startSeconds, process.startMicroseconds == owner.startMicroseconds {
                missingSince.removeValue(forKey: key)
            } else if let firstMissing = missingSince[key] {
                if now - firstMissing >= .milliseconds(1500) { expired.insert(key) }
            } else {
                missingSince[key] = now
            }
        }
        if !expired.isEmpty {
            let retained = records.filter { !expired.contains(OwnerKey(session: $0.session, pairing: $0.pairing, owner: $0.owner)) }
            if retained.count != records.count {
                try save(retained)
                records = retained
            }
            observedOwners.subtract(expired)
            for key in expired { missingSince.removeValue(forKey: key) }
        }
        if observedOwners.isEmpty { sweep?.cancel(); sweep = nil }
    }

    /// Preserve the last report when the daemon itself terminates the PTY.
    func beginShutdown() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                shuttingDown = true
                sweep?.cancel()
                sweep = nil
                continuation.resume()
            }
        }
    }

    private func remove(session: DroneSessionID, pairing: UUID, owner: DroneResumeOwner) throws {
        let retained = records.filter { $0.session != session || $0.pairing != pairing || $0.owner != owner }
        guard retained.count != records.count else { return }
        records = retained
        try save(retained)
    }

    func retire(session: DroneSessionID, pairing: UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    let retained = records.filter { $0.session != session || $0.pairing != pairing }
                    if retained.count != records.count {
                        try save(retained)
                        records = retained
                    }
                    let retired = observedOwners.filter { $0.session == session && $0.pairing == pairing }
                    observedOwners.subtract(retired)
                    for key in retired { missingSince.removeValue(forKey: key) }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func prepare(session: DroneSessionID, pairing: UUID, workspace: String, shell: String) async -> DroneResumeHandoff? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                var next = Self.fresh(records, now: Date())
                guard let index = next.indices.filter({ next[$0].session == session && next[$0].pairing == pairing })
                    .max(by: { next[$0].receivedAt < next[$1].receivedAt }) else { continuation.resume(returning: nil); return }
                do {
                    let record = next[index]
                    guard !record.alreadyTried else { throw DroneResumeSkip.alreadyTried }
                    guard let trust = record.trust, trust.programPath != nil else { throw DroneResumeSkip.notTrusted }
                    let bootstrap = DroneResumeBootstrap(workspace: workspace, directory: record.cwd ?? workspace,
                        configuration: configuration, reported: record.argv, assessment: trust)
                    let environment = try bootstrap.stage(in: url.deletingLastPathComponent(), shell: shell)
                    next[index].alreadyTried = true
                    next[index].skip = nil
                    do { try save(next) } catch {
                        DroneResumeBootstrap.removeUnclaimed(environment: environment)
                        throw error
                    }
                    records = next
                    let handoff = DroneResumeHandoff(environment: environment) { [queue] in
                        queue.async { DroneResumeBootstrap.removeUnclaimed(environment: environment) }
                    }
                    continuation.resume(returning: handoff)
                } catch {
                    next[index].skip = error as? DroneResumeSkip ?? .settingsIncomplete
                    if (try? save(next)) != nil { records = next }
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// The job engine consumes this immutable snapshot during startup, before accepting sessions.
    func recoveryHints() -> [DroneResumeJobScope: DroneJobResumeHint] {
        queue.sync {
            var hints: [DroneResumeJobScope: DroneJobResumeHint] = [:]
            for record in Self.fresh(records, now: Date()).sorted(by: { $0.receivedAt < $1.receivedAt }) {
                guard let workspace = record.agentWorkspaceID else { continue }
                let scope = DroneResumeJobScope(controller: record.pairing, workspace: workspace, job: record.session.rawValue)
                hints[scope] = record.hint
            }
            return hints
        }
    }

    func list(pairing: UUID, now: Date = Date()) -> [DroneSavedResumeRecord] {
        queue.sync { Self.fresh(records, now: now).filter { $0.pairing == pairing } }
    }

    func page(pairing: UUID, offset: Int) async -> DroneResumeRecordsPage {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let owned = Self.fresh(records, now: Date()).filter { $0.pairing == pairing }
                let slice = owned.dropFirst(offset).prefix(48)
                let hints = slice.map(\.hint)
                let end = offset + hints.count
                continuation.resume(returning: .init(records: hints, nextOffset: end < owned.count ? end : nil))
            }
        }
    }

    func diagnostics(pairing: UUID? = nil) async -> DroneJSON {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let output = Self.fresh(records, now: Date()).filter { pairing == nil || $0.pairing == pairing }.map { record in
                    DroneJSON.object([
                        "session": .string(record.session.rawValue.uuidString.lowercased()),
                        "pid": .integer(Int64(record.owner.pid)),
                        "trusted": .bool(record.trust?.programPath != nil),
                        "untrusted_reason": record.trust?.reason.map { .string($0.rawValue) } ?? .null,
                        "already_tried": .bool(record.alreadyTried),
                        "restart_skip": record.skip.map { .string($0.rawValue) } ?? .null
                    ])
                }
                continuation.resume(returning: .array(output))
            }
        }
    }

    func configCheck() async throws -> DroneJSON {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    let policy = try DroneResumeAssessment.policy(at: configuration)
                    let defaults = policy.defaultsEnabled != false
                    var names = Set(defaults ? Array(DroneResumePolicy.builtIn.keys) : [])
                    names.formUnion(policy.rules?.keys.map { $0 } ?? [])
                    names = names.filter { policy.overrides?[$0] != false }
                    continuation.resume(returning: .object(["defaults_enabled": .bool(defaults), "rules": .array(names.sorted().map(DroneJSON.string)),
                        "restart_skip_codes": .array(DroneResumeSkip.allCases.map { .string($0.rawValue) }),
                        "untrusted_reason_codes": .array(DroneResumeTrustReason.allCases.map { .string($0.rawValue) })]))
                } catch {
                    continuation.resume(throwing: DroneControlErrorEnvelope(code: "config_incomplete", message: "Invalid owner resume policy"))
                }
            }
        }
    }

    private static func fresh(_ records: [DroneSavedResumeRecord], now: Date) -> [DroneSavedResumeRecord] {
        let cutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)
        return records.filter { $0.receivedAt > cutoff }
    }

    private func save(_ next: [DroneSavedResumeRecord]) throws {
        let encoder = JSONEncoder()
        let data = try encoder.encode(Catalog(schemaVersion: 1, records: next))
        guard data.count <= maximumBytes else { throw DroneTerminalError.resourceLimit }
        for group in Dictionary(grouping: next, by: \.pairing).values {
            guard try encoder.encode(group).count <= pairingBytes else { throw DroneTerminalError.resourceLimit }
        }
        try DroneFileSystem.writeAtomically(data, to: url, mode: 0o600)
    }
}

extension DroneResumeOwner {
    static func resolve(_ pid: Int32, terminalLeader: Int32) -> Self? {
        let user = getuid()
        guard user != 0, let child = DroneProcessTable.entry(pid), !child.isZombie, child.userID == user,
              let leader = DroneProcessTable.entry(terminalLeader), !leader.isZombie, leader.userID == user,
              leader.terminalDevice != -1, child.terminalDevice == leader.terminalDevice else { return nil }
        var ancestor = pid
        for _ in 0..<128 {
            if ancestor == terminalLeader {
                guard let again = DroneProcessTable.entry(pid), again.startSeconds == child.startSeconds,
                      again.startMicroseconds == child.startMicroseconds, again.userID == user,
                      !again.isZombie, again.terminalDevice == leader.terminalDevice else { return nil }
                return Self(pid: pid, uid: user, startSeconds: child.startSeconds, startMicroseconds: child.startMicroseconds)
            }
            guard ancestor > 1, let entry = DroneProcessTable.entry(ancestor), entry.userID == user,
                  entry.parentPID != ancestor else { break }
            ancestor = entry.parentPID
        }
        return nil
    }
}

struct DroneResumeAssessment: Codable, Equatable, Sendable {
    let reason: DroneResumeTrustReason?
    let programPath: String?
    let arguments: [String]?
    var interpreter: String? = nil

    static func inspect(owner: DroneResumeOwner, leader: Int32, argv: [String], cwd: String?,
                        context: DroneResumeLaunchContext, configuration: URL) -> Self {
        do {
            let policy = try policy(at: configuration)
            let directory = cwd ?? context.workspace
            let command = try policy.reconstruct(argv: argv, directory: directory, workspace: context.workspace)
            guard DroneResumeOwner.resolve(owner.pid, terminalLeader: leader) == owner,
                  let live = executable(owner.pid) else { throw DroneResumeTrustReason.launchUnreadable }
            let name = (command[0] as NSString).lastPathComponent
            let path = context.searchPath.split(separator: ":").filter { $0.hasPrefix("/") }
                .map { String($0) + "/" + name }.first { access($0, X_OK) == 0 }
            guard let path, let pinned = DroneResumePolicy.canonical(path) else { throw DroneResumeTrustReason.programNotFound }
            guard !DroneResumePolicy.inside(pinned, context.workspace, allowRoot: true),
                  !DroneResumePolicy.inside(path, directory, allowRoot: true) else { throw DroneResumeTrustReason.programInDirectory }
            guard !command[0].hasPrefix("/") || DroneResumePolicy.canonical(command[0]) == pinned,
                  let launch = launchArguments(owner.pid), !launch.isEmpty else { throw DroneResumeTrustReason.launchUnreadable }
            var interpreter: String?
            let arguments: [String]
            if live == pinned {
                arguments = Array(launch.dropFirst())
            } else {
                // npm's executable shim resolves to the script. Pin both script and interpreter.
                let node = context.searchPath.split(separator: ":").filter { $0.hasPrefix("/") }
                    .map { String($0) + "/node" }.first { access($0, X_OK) == 0 }
                guard let node, DroneResumePolicy.canonical(node) == live, launch.count >= 2,
                      DroneResumePolicy.canonical(launch[1]) == pinned,
                      !DroneResumePolicy.inside(live, context.workspace, allowRoot: true) else { throw DroneResumeTrustReason.programDiffers }
                interpreter = live
                arguments = Array(launch.dropFirst(2))
            }
            try policy.verifyLaunch(arguments: arguments, report: command, directory: directory, workspace: context.workspace)
            if owner.pid != leader {
                guard let entry = DroneProcessTable.entry(owner.pid), entry.parentPID == leader,
                      let parent = executable(leader), ["/bin/bash", "/bin/zsh", "/bin/sh", "/opt/homebrew/bin/fish", "/usr/local/bin/fish"]
                        .contains(where: { DroneResumePolicy.canonical($0) == parent }) else { throw DroneResumeTrustReason.wrapped }
            }
            guard DroneResumeOwner.resolve(owner.pid, terminalLeader: leader) == owner else { throw DroneResumeTrustReason.launchUnreadable }
            return Self(reason: nil, programPath: pinned, arguments: Array(command.dropFirst()), interpreter: interpreter)
        } catch {
            return Self(reason: error as? DroneResumeTrustReason ?? .configIncomplete, programPath: nil, arguments: nil)
        }
    }

    static func policy(at configuration: URL) throws -> DroneResumePolicy {
        let file = DroneAgentHarnessRegistry.defaultConfigURL(in: configuration)
        var info = stat()
        if lstat(file.path, &info) == 0 { return try DroneAgentHarnessConfigFile.load(from: file).resumePolicy ?? DroneResumePolicy() }
        guard errno == ENOENT else { throw DroneResumeTrustReason.configIncomplete }
        return DroneResumePolicy()
    }

    private static func launchArguments(_ pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, (5...262144).contains(size) else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size >= 5, size <= bytes.count else { return nil }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard (1...66).contains(count), let pathEnd = bytes[4..<size].firstIndex(of: 0),
              let first = bytes[pathEnd..<size].firstIndex(where: { $0 != 0 }) else { return nil }
        var index = first
        var arguments: [String] = []
        for _ in 0..<count {
            guard index < size, let end = bytes[index..<size].firstIndex(of: 0), end - index <= 4096,
                  let value = String(bytes: bytes[index..<end], encoding: .utf8) else { return nil }
            arguments.append(value)
            index = end + 1
        }
        return arguments
    }

    private static func executable(_ pid: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return DroneResumePolicy.canonical(String(decoding: buffer.prefix(Int(length)).prefix { $0 != 0 }, as: UTF8.self))
    }
}
