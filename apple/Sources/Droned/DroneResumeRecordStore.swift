import Foundation

struct DroneSavedResumeRecord: Codable, Equatable, Sendable {
    let session: DroneSessionID
    let pairing: UUID
    let owner: DroneResumeOwner
    let argv: [String]
    let cwd: String?
    let receivedAt: Date
    var alreadyTried: Bool
}

final class DroneResumeRecordStore: @unchecked Sendable {
    private struct Header: Decodable { let schemaVersion: Int }
    private struct Catalog: Codable {
        let schemaVersion: Int
        var records: [DroneSavedResumeRecord]
    }

    private let queue = DispatchQueue(label: "app.blau.drone.program-resume", qos: .utility)
    private let url: URL
    private var records: [DroneSavedResumeRecord]
    private let maximumBytes = 2 * 1024 * 1024
    private let pairingBytes = 128 * 1024

    init(directory: URL) throws {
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
        DroneProgramResumeHooks(owner: DroneResumeOwner.resolve, tokenChanged: { session, token in
            let key = "resume-" + session.rawValue.uuidString
            if let token {
                scrubbers.register(DroneSecretScrubber(secretValues: [token]), for: key)
            } else { scrubbers.remove(for: key) }
        }, report: { [self] decision, session, pairing in
            let scrubber = scrubbers.snapshot().scrubber
            submit(decision, session: session, pairing: pairing, scrub: { scrubber.scrubText($0) }) {
                audit?("program_resume.storage_failed")
            }
        })
    }

    func submit(_ decision: DroneOSC7577Decision, session: DroneSessionID, pairing: UUID,
                scrub: @escaping @Sendable (String) -> String, onFailure: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            do { try apply(decision, session: session, pairing: pairing, scrub: scrub) } catch { onFailure() }
        }
    }

    private func apply(_ decision: DroneOSC7577Decision, session: DroneSessionID, pairing: UUID,
               now: Date = Date(), scrub: (String) -> String) throws {
        let owner: DroneResumeOwner
        var replacement: DroneSavedResumeRecord?
        switch decision {
        case .ignored: return
        case .clear(let value), .rejected(let value): owner = value
        case let .command(value, argv, cwd):
            owner = value
            // A scrubbed command cannot be executed faithfully. Retire its predecessor.
            if argv.allSatisfy({ scrub($0) == $0 }), cwd.map({ scrub($0) == $0 }) ?? true {
                replacement = DroneSavedResumeRecord(session: session, pairing: pairing, owner: owner,
                                                     argv: argv, cwd: cwd, receivedAt: now, alreadyTried: false)
            }
        }
        var next = Self.fresh(records, now: now).filter { $0.session != session || $0.pairing != pairing || $0.owner != owner }
        if let replacement { next.append(replacement) }
        if next == records { return }
        try save(next)
        records = next
    }

    func takeOnce(session: DroneSessionID, pairing: UUID, owner: DroneResumeOwner, now: Date = Date()) throws -> DroneSavedResumeRecord? {
        try queue.sync {
            var next = Self.fresh(records, now: now)
            guard let index = next.firstIndex(where: { $0.session == session && $0.pairing == pairing && $0.owner == owner && !$0.alreadyTried }) else { return nil }
            next[index].alreadyTried = true
            try save(next)
            records = next
            return next[index]
        }
    }

    func list(pairing: UUID, now: Date = Date()) -> [DroneSavedResumeRecord] {
        queue.sync { Self.fresh(records, now: now).filter { $0.pairing == pairing } }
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
