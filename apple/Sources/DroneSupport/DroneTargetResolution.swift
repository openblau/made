import Foundation

// MARK: - Immutable Typed Handles

enum DroneTargetKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case term
    case job
    case agent
    case pipe
    case ws

    var prefix: String { "\(rawValue):" }
}

struct DroneTargetID: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    let kind: DroneTargetKind
    let rawID: String

    var canonical: String { "\(kind.rawValue):\(rawID)" }
    var description: String { canonical }

    init(kind: DroneTargetKind, uuid: UUID) {
        self.kind = kind
        self.rawID = uuid.uuidString.lowercased()
    }

    init?(kind: DroneTargetKind, rawID: String) {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128, !trimmed.utf8.contains(0) else { return nil }
        self.kind = kind
        if let uuid = UUID(uuidString: trimmed) {
            self.rawID = uuid.uuidString.lowercased()
        } else {
            self.rawID = trimmed
        }
    }

    init?(parsing value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        let prefix = String(trimmed[..<colon]).lowercased()
        let remainder = String(trimmed[trimmed.index(after: colon)...])
        guard let kind = DroneTargetKind(rawValue: prefix) else { return nil }
        self.init(kind: kind, rawID: remainder)
    }

    var uuid: UUID? { UUID(uuidString: rawID) }

    /// Lowercase hex characters stripped of hyphens for Tier 4 suffix matching.
    var normalizedHex: String {
        rawID.lowercased().filter { $0.isASCII && $0.isHexDigit }
    }
}

struct DroneTargetDescriptor: Codable, Equatable, Sendable {
    let id: String
    let kind: DroneTargetKind
    let index: Int
    let label: String?
    let workspace: String?
    let state: String
    let createdAt: Date
    let summary: String?
    let exitCode: Int32?
    let signal: Int32?

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case index
        case label
        case workspace
        case state
        case createdAt = "created_at"
        case summary
        case exitCode = "exit_code"
        case signal
    }

    init(
        id: String,
        kind: DroneTargetKind,
        index: Int,
        label: String? = nil,
        workspace: String? = nil,
        state: String,
        createdAt: Date = Date(),
        summary: String? = nil,
        exitCode: Int32? = nil,
        signal: Int32? = nil
    ) {
        self.id = id
        self.kind = kind
        self.index = index
        self.label = label
        self.workspace = workspace
        self.state = state
        self.createdAt = createdAt
        self.summary = summary
        self.exitCode = exitCode
        self.signal = signal
    }

    var parsedID: DroneTargetID? { DroneTargetID(parsing: id) }

    func toJSON() -> DroneControlJSON {
        var obj: [String: DroneControlJSON] = [
            "id": .string(id),
            "kind": .string(kind.rawValue),
            "index": .int(Int64(index)),
            "state": .string(state),
            "created_at": .string(ISO8601DateFormatter().string(from: createdAt)),
        ]
        if let label { obj["label"] = .string(label) }
        if let workspace { obj["workspace"] = .string(workspace) }
        if let summary { obj["summary"] = .string(summary) }
        if let exitCode { obj["exit_code"] = .int(Int64(exitCode)) }
        if let signal { obj["signal"] = .int(Int64(signal)) }
        return .object(obj)
    }
}

// MARK: - 4-Tier Fail-Closed Target Resolution

enum DroneTargetResolveError: Error, Equatable, Sendable {
    case notFound(query: String)
    case ambiguous(query: String, candidates: [String])
    case invalidLabel(String)

    var errorDetail: DroneControlErrorDetail {
        switch self {
        case .notFound(let query):
            return DroneControlErrorDetail(
                code: DroneControlErrorCode.targetNotFound,
                message: "Target '\(query)' was not found.",
                retryable: false,
                details: ["query": .string(query)]
            )
        case .ambiguous(let query, let candidates):
            return DroneControlErrorDetail(
                code: DroneControlErrorCode.targetAmbiguous,
                message: "Target '\(query)' is ambiguous; matches: \(candidates.joined(separator: ", ")).",
                retryable: false,
                details: [
                    "query": .string(query),
                    "candidates": .array(candidates.map { .string($0) }),
                ]
            )
        case .invalidLabel(let raw):
            return DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "Invalid label '\(raw)': must be 1-64 printable characters without control characters.",
                retryable: false
            )
        }
    }
}

enum DroneTargetResolver {
    static let minimumHexSuffixLength = 4
    static let maxLabelBytes = 64

    static func validateLabel(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maxLabelBytes,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
        else {
            throw DroneTargetResolveError.invalidLabel(raw)
        }
        return trimmed
    }

    /// 4-tier fail-closed resolution:
    /// 1. Exact full typed ID (`term:<uuid>`, etc., or unique bare full UUID)
    /// 2. Case-insensitive mutable label
    /// 3. 1-based index
    /// 4. `>=4`-character hex suffix (optionally prefixed with `<kind>:`)
    static func resolve(
        _ rawQuery: String,
        in descriptors: [DroneTargetDescriptor],
        kindFilter: DroneTargetKind? = nil
    ) throws -> DroneTargetDescriptor {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw DroneTargetResolveError.notFound(query: rawQuery)
        }
        let scoped = kindFilter.map { kind in descriptors.filter { $0.kind == kind } } ?? descriptors

        // Tier 1: Exact full ID (case-insensitive for typed UUIDs).
        let lowered = query.lowercased()
        let exactMatches = scoped.filter { descriptor in
            descriptor.id.lowercased() == lowered
                || (UUID(uuidString: query) != nil
                    && descriptor.parsedID?.rawID.lowercased() == lowered)
        }
        if exactMatches.count == 1 { return exactMatches[0] }
        if exactMatches.count > 1 {
            throw DroneTargetResolveError.ambiguous(query: query, candidates: exactMatches.map(\.id))
        }

        // Tier 2: Case-insensitive label match.
        let labelMatches = scoped.filter { descriptor in
            descriptor.label?.lowercased() == lowered
        }
        if labelMatches.count == 1 { return labelMatches[0] }
        if labelMatches.count > 1 {
            throw DroneTargetResolveError.ambiguous(query: query, candidates: labelMatches.map(\.id))
        }

        // Tier 3: 1-based index (pure ASCII digits matching an active 1-based index).
        if query.allSatisfy({ $0.isASCII && $0.isNumber }),
           let index = Int(query), index >= 1 {
            let indexMatches = scoped.filter { $0.index == index }
            if indexMatches.count == 1 { return indexMatches[0] }
            if indexMatches.count > 1 {
                throw DroneTargetResolveError.ambiguous(query: query, candidates: indexMatches.map(\.id))
            }
        }

        // Tier 4: >= 4-character hex suffix (with optional `<kind>:` prefix).
        let suffixScope: [DroneTargetDescriptor]
        let rawSuffix: String
        if let colon = query.firstIndex(of: ":"),
           let prefixKind = DroneTargetKind(rawValue: String(query[..<colon]).lowercased()) {
            suffixScope = scoped.filter { $0.kind == prefixKind }
            rawSuffix = String(query[query.index(after: colon)...])
        } else {
            suffixScope = scoped
            rawSuffix = query
        }
        let normalizedSuffix = rawSuffix.lowercased().filter { $0 != "-" }
        if normalizedSuffix.count >= minimumHexSuffixLength,
           normalizedSuffix.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            let suffixMatches = suffixScope.filter { descriptor in
                guard let parsed = descriptor.parsedID else { return false }
                let hex = parsed.normalizedHex
                return !hex.isEmpty && hex.hasSuffix(normalizedSuffix)
            }
            if suffixMatches.count == 1 { return suffixMatches[0] }
            if suffixMatches.count > 1 {
                throw DroneTargetResolveError.ambiguous(query: query, candidates: suffixMatches.map(\.id))
            }
        }

        throw DroneTargetResolveError.notFound(query: query)
    }

    /// Pre-flight all-or-nothing multi-target resolution: fails with the first unresolved
    /// or ambiguous query before any mutation runs.
    static func resolveAll(
        _ queries: [String],
        in descriptors: [DroneTargetDescriptor],
        kindFilter: DroneTargetKind? = nil
    ) throws -> [DroneTargetDescriptor] {
        guard !queries.isEmpty else {
            throw DroneTargetResolveError.notFound(query: "")
        }
        var resolved: [DroneTargetDescriptor] = []
        resolved.reserveCapacity(queries.count)
        var seen = Set<String>()
        for query in queries {
            let match = try resolve(query, in: descriptors, kindFilter: kindFilter)
            if seen.insert(match.id).inserted {
                resolved.append(match)
            }
        }
        return resolved
    }
}

// MARK: - Structured Terminal Key Encoder

/// Translates structured key names (`enter`, `tab`, `escape`, `ctrl+c`, `up`, `f1`, ...)
/// into raw VT byte sequences and safe tmux key names without command injection.
enum DroneTerminalKeyEncoder {
    static let knownKeyNames: [String] = [
        "enter", "return", "tab", "btab", "shift+tab", "escape", "esc",
        "space", "backspace", "bs", "delete", "del", "insert",
        "up", "down", "left", "right", "home", "end", "pageup", "pgup", "pagedown", "pgdn",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
        "ctrl+a", "ctrl+b", "ctrl+c", "ctrl+d", "ctrl+e", "ctrl+f", "ctrl+g", "ctrl+h",
        "ctrl+k", "ctrl+l", "ctrl+n", "ctrl+o", "ctrl+p", "ctrl+r", "ctrl+t", "ctrl+u",
        "ctrl+w", "ctrl+x", "ctrl+y", "ctrl+z",
    ]

    struct EncodedKey: Equatable, Sendable {
        let bytes: Data
        let tmuxKeyName: String
    }

    static func encode(
        _ rawName: String,
        applicationCursorKeys: Bool = false
    ) throws -> EncodedKey {
        let key = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty, key.utf8.count <= 32 else {
            throw invalidKeyError(rawName)
        }
        if let fixed = fixedKey(key, applicationCursorKeys: applicationCursorKeys) {
            return fixed
        }
        if key.hasPrefix("ctrl+") || key.hasPrefix("c-") {
            let suffix = key.hasPrefix("ctrl+") ? String(key.dropFirst(5)) : String(key.dropFirst(2))
            if let ctrl = controlKey(suffix) { return ctrl }
        }
        if key.hasPrefix("alt+") || key.hasPrefix("m-") {
            let suffix = key.hasPrefix("alt+") ? String(key.dropFirst(4)) : String(key.dropFirst(2))
            if suffix.count == 1, let scalar = suffix.unicodeScalars.first,
               (0x20 ... 0x7E).contains(scalar.value) {
                return EncodedKey(
                    bytes: Data([0x1B, UInt8(scalar.value)]),
                    tmuxKeyName: "M-\(suffix)"
                )
            }
        }
        throw invalidKeyError(rawName)
    }

    private static func fixedKey(_ key: String, applicationCursorKeys app: Bool) -> EncodedKey? {
        switch key {
        case "enter", "return", "cr": return EncodedKey(bytes: Data([0x0D]), tmuxKeyName: "Enter")
        case "tab": return EncodedKey(bytes: Data([0x09]), tmuxKeyName: "Tab")
        case "btab", "shift+tab": return EncodedKey(bytes: Data("\u{1B}[Z".utf8), tmuxKeyName: "BTab")
        case "escape", "esc": return EncodedKey(bytes: Data([0x1B]), tmuxKeyName: "Escape")
        case "space": return EncodedKey(bytes: Data([0x20]), tmuxKeyName: "Space")
        case "backspace", "bs": return EncodedKey(bytes: Data([0x7F]), tmuxKeyName: "BSpace")
        case "delete", "del": return EncodedKey(bytes: Data("\u{1B}[3~".utf8), tmuxKeyName: "DC")
        case "insert": return EncodedKey(bytes: Data("\u{1B}[2~".utf8), tmuxKeyName: "IC")
        case "up": return EncodedKey(bytes: Data((app ? "\u{1B}OA" : "\u{1B}[A").utf8), tmuxKeyName: "Up")
        case "down": return EncodedKey(bytes: Data((app ? "\u{1B}OB" : "\u{1B}[B").utf8), tmuxKeyName: "Down")
        case "right": return EncodedKey(bytes: Data((app ? "\u{1B}OC" : "\u{1B}[C").utf8), tmuxKeyName: "Right")
        case "left": return EncodedKey(bytes: Data((app ? "\u{1B}OD" : "\u{1B}[D").utf8), tmuxKeyName: "Left")
        case "home": return EncodedKey(bytes: Data((app ? "\u{1B}OH" : "\u{1B}[H").utf8), tmuxKeyName: "Home")
        case "end": return EncodedKey(bytes: Data((app ? "\u{1B}OF" : "\u{1B}[F").utf8), tmuxKeyName: "End")
        case "pageup", "pgup": return EncodedKey(bytes: Data("\u{1B}[5~".utf8), tmuxKeyName: "PageUp")
        case "pagedown", "pgdn": return EncodedKey(bytes: Data("\u{1B}[6~".utf8), tmuxKeyName: "PageDown")
        case "f1": return EncodedKey(bytes: Data("\u{1B}OP".utf8), tmuxKeyName: "F1")
        case "f2": return EncodedKey(bytes: Data("\u{1B}OQ".utf8), tmuxKeyName: "F2")
        case "f3": return EncodedKey(bytes: Data("\u{1B}OR".utf8), tmuxKeyName: "F3")
        case "f4": return EncodedKey(bytes: Data("\u{1B}OS".utf8), tmuxKeyName: "F4")
        case "f5": return EncodedKey(bytes: Data("\u{1B}[15~".utf8), tmuxKeyName: "F5")
        case "f6": return EncodedKey(bytes: Data("\u{1B}[17~".utf8), tmuxKeyName: "F6")
        case "f7": return EncodedKey(bytes: Data("\u{1B}[18~".utf8), tmuxKeyName: "F7")
        case "f8": return EncodedKey(bytes: Data("\u{1B}[19~".utf8), tmuxKeyName: "F8")
        case "f9": return EncodedKey(bytes: Data("\u{1B}[20~".utf8), tmuxKeyName: "F9")
        case "f10": return EncodedKey(bytes: Data("\u{1B}[21~".utf8), tmuxKeyName: "F10")
        case "f11": return EncodedKey(bytes: Data("\u{1B}[23~".utf8), tmuxKeyName: "F11")
        case "f12": return EncodedKey(bytes: Data("\u{1B}[24~".utf8), tmuxKeyName: "F12")
        default: return nil
        }
    }

    private static func controlKey(_ suffix: String) -> EncodedKey? {
        guard suffix.count == 1, let scalar = suffix.unicodeScalars.first else { return nil }
        switch scalar.value {
        case 0x61 ... 0x7A: // a...z
            let code = UInt8(scalar.value - 0x60)
            return EncodedKey(bytes: Data([code]), tmuxKeyName: "C-\(suffix)")
        case 0x5B: return EncodedKey(bytes: Data([0x1B]), tmuxKeyName: "Escape")
        case 0x5C: return EncodedKey(bytes: Data([0x1C]), tmuxKeyName: "C-\\")
        case 0x5D: return EncodedKey(bytes: Data([0x1D]), tmuxKeyName: "C-]")
        case 0x5E: return EncodedKey(bytes: Data([0x1E]), tmuxKeyName: "C-^")
        case 0x5F: return EncodedKey(bytes: Data([0x1F]), tmuxKeyName: "C-_")
        default: return nil
        }
    }

    private static func invalidKeyError(_ rawName: String) -> DroneControlV2Error {
        .remote(DroneControlErrorDetail(
            code: DroneControlErrorCode.invalidParams,
            message: "Unknown key name '\(rawName)'.",
            retryable: false,
            didYouMean: DroneStringSuggestions.didYouMean(for: rawName, candidates: knownKeyNames)
        ))
    }

    /// Wraps pasted text in bracketed-paste delimiters when enabled, neutralizing any
    /// embedded bracketed-paste terminator (`ESC [ 2 0 1 ~`) so untrusted paste payloads
    /// cannot break out of bracketed paste mode.
    static func encodePaste(_ text: String, bracketedPaste: Bool) -> Data {
        guard bracketedPaste else { return Data(text.utf8) }
        let sanitized = text
            .replacingOccurrences(of: "\u{1B}[201~", with: "")
            .replacingOccurrences(of: "\u{1B}[200~", with: "")
        var data = Data("\u{1B}[200~".utf8)
        data.append(contentsOf: sanitized.utf8)
        data.append(contentsOf: "\u{1B}[201~".utf8)
        return data
    }
}
