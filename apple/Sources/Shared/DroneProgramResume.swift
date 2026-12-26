import CryptoKit
import Darwin
import Foundation
import Security

struct DroneResumeOwner: Codable, Hashable, Sendable {
    let pid: Int32
    let uid: UInt32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
}

enum DroneOSC7577Decision: Equatable, Sendable {
    case ignored
    case rejected(DroneResumeOwner)
    case clear(DroneResumeOwner)
    case command(DroneResumeOwner, argv: [String], cwd: String?)
}

/// Each native PTY has its own token and report clock. These are never encoded.
struct DroneProgramResumeVerifier: Sendable {
    let token: String
    private var clocks: [DroneResumeOwner: Int64] = [:]
    private static let keys: Set<String> = ["pid", "time", "mac", "argv", "cwd", "clear", "need"]

    init?(token: String? = nil) {
        if let token {
            self.token = token
        } else {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
            self.token = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
    }

    mutating func inspect(_ body: ArraySlice<UInt8>, now: Int64, ownerForPID: (Int32) -> DroneResumeOwner?) -> DroneOSC7577Decision {
        guard body.count <= 2040, body.count > 69 else { return .ignored }
        let signed = body.dropLast(69)
        let trailer = body.suffix(69)
        guard trailer.starts(with: ":mac=".utf8), let tag = Self.hexDigest(trailer.dropFirst(5)) else { return .ignored }
        var hash = SHA256()
        hash.update(data: Data(signed))
        hash.update(data: Data(":".utf8))
        hash.update(data: Data(token.utf8))
        let digest = Array(hash.finalize())
        guard timingsafe_bcmp(digest, tag, digest.count) == 0 else { return .ignored }

        var pid: Int32?
        var timestamp: Int64?
        var remaining = signed
        while !remaining.isEmpty {
            let end = remaining.firstIndex(of: 58) ?? remaining.endIndex
            let pair = remaining[..<end]
            if pair.starts(with: "pid=".utf8) {
                guard pid == nil, let value = Self.positiveInteger(pair.dropFirst(4), as: Int32.self) else { return .ignored }
                pid = value
            } else if pair.starts(with: "time=".utf8) {
                guard timestamp == nil, let value = Self.positiveInteger(pair.dropFirst(5), as: Int64.self) else { return .ignored }
                timestamp = value
            } else if pair.starts(with: "mac=".utf8) { return .ignored }
            remaining = end == remaining.endIndex ? remaining[end...] : remaining[remaining.index(after: end)...]
        }
        guard let pid, let timestamp, now >= 60, now <= Int64.max - 60, ((now - 60)...(now + 60)).contains(timestamp),
              let owner = ownerForPID(pid), owner.pid == pid, timestamp >= (clocks[owner] ?? 0) else { return .ignored }
        if clocks[owner] == nil, clocks.count >= 4096 {
            clocks = clocks.filter { $0.value >= now - 60 }
            guard clocks.count < 4096 else { return .ignored }
        }
        // A rejected authenticated report retires its predecessor, including the predecessor's timestamp.
        clocks[owner] = timestamp
        var fields: [String: String] = [:]
        var malformed = false
        for pair in signed.split(separator: 58, omittingEmptySubsequences: false) {
            guard let equals = pair.firstIndex(of: 61) else { malformed = true; continue }
            let key = pair[..<equals]
            let value = pair[pair.index(after: equals)...]
            guard !key.isEmpty, key.allSatisfy({ (97...122).contains($0) }) else { malformed = true; continue }
            let name = String(decoding: key, as: UTF8.self)
            if fields[name] != nil {
                malformed = true
                continue
            }
            if name == "mac" || !value.allSatisfy(Self.valueByte) { malformed = true }
            fields[name] = String(decoding: value, as: UTF8.self)
        }
        guard !malformed else { return .rejected(owner) }
        if let need = fields["need"], !need.split(separator: ",", omittingEmptySubsequences: false).allSatisfy({ Self.keys.contains(String($0)) }) {
            return .rejected(owner)
        }
        var cwd: String?
        if let raw = fields["cwd"] {
            guard let path = Self.decode(raw), path.hasPrefix("/") else { return .rejected(owner) }
            cwd = path
        }
        if let clear = fields["clear"] {
            guard clear == "1", fields["argv"] == nil else { return .rejected(owner) }
            return .clear(owner)
        }
        guard let raw = fields["argv"] else { return .rejected(owner) }
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard (1...64).contains(parts.count) else { return .rejected(owner) }
        let argv = parts.compactMap { Self.decode(String($0)) }
        guard argv.count == parts.count, let executable = argv.first, !executable.isEmpty,
              executable.hasPrefix("/") || (!executable.hasPrefix("-") && !executable.contains("/") && !executable.contains("\\")) else { return .rejected(owner) }
        return .command(owner, argv: argv, cwd: cwd)
    }

    private static func positiveInteger<T: FixedWidthInteger>(_ bytes: ArraySlice<UInt8>, as: T.Type) -> T? {
        guard let first = bytes.first, (49...57).contains(first) else { return nil }
        var result: T = 0
        for byte in bytes {
            guard (48...57).contains(byte) else { return nil }
            let (scaled, scaleOverflow) = result.multipliedReportingOverflow(by: 10)
            let (next, sumOverflow) = scaled.addingReportingOverflow(T(byte - 48))
            guard !scaleOverflow, !sumOverflow else { return nil }
            result = next
        }
        return result
    }

    private static func valueByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [95, 46, 44, 43, 47, 61, 45].contains(byte)
    }

    private static func hexDigest(_ value: ArraySlice<UInt8>) -> [UInt8]? {
        var result: [UInt8] = []
        var high: UInt8?
        for byte in value {
            let nibble: UInt8
            switch byte {
            case 48...57: nibble = byte - 48
            case 97...102: nibble = byte - 87
            default: return nil
            }
            if let first = high {
                result.append(first << 4 | nibble)
                high = nil
            } else { high = nibble }
        }
        return result.count == 32 ? result : nil
    }

    private static func decode(_ value: String) -> String? {
        let padded = value.contains("=") ? value : value + String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), bytes.base64EncodedString() == padded,
              let text = String(data: bytes, encoding: .utf8),
              !text.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) else { return nil }
        return text
    }
}

struct DroneResumeLaunchContext: Sendable {
    let workspace: String
    let searchPath: String
    var agentWorkspaceID: UUID? = nil
}

/// Owns the staged receipt until the PTY has consumed it or ended.
final class DroneResumeHandoff: Sendable {
    let environment: [String: String]
    private let cleanUp: @Sendable () -> Void

    init(environment: [String: String], cleanUp: @escaping @Sendable () -> Void) {
        self.environment = environment
        self.cleanUp = cleanUp
    }

    deinit { cleanUp() }
}

struct DroneProgramResumeHooks: Sendable {
    let owner: @Sendable (Int32, Int32) -> DroneResumeOwner?
    let tokenChanged: @Sendable (UUID, String?) -> Void
    let recover: @Sendable (DroneSessionID, UUID, String, String) async -> DroneResumeHandoff?
    let retire: @Sendable (DroneSessionID, UUID) async throws -> Void
    let report: @Sendable (DroneOSC7577Decision, DroneSessionID, UUID, Int32, DroneResumeLaunchContext) -> Void
}

final class DronePTYProgramResume: Sendable {
    private let scrubberID = UUID()
    let session: DroneSessionID
    let hooks: DroneProgramResumeHooks
    let context: DroneResumeLaunchContext
    init(session: DroneSessionID, token: String, hooks: DroneProgramResumeHooks, context: DroneResumeLaunchContext) {
        self.session = session
        self.hooks = hooks
        self.context = context
        hooks.tokenChanged(scrubberID, token)
    }
    deinit { hooks.tokenChanged(scrubberID, nil) }
}
