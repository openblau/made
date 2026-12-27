import Foundation

struct DroneProgramStatus: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case idle, working, done, blocked, error }
    enum Kind: String, Codable, Sendable { case permission, question, auth }
    var id: String
    var state: State
    var kind: Kind?
    var app: String?
    var progress: Int?
    var title: String?
    var message: String?
}

/// OSC 7501 revision 0.4. Only a fixed capability reply can be returned to a process.
struct DroneOSCInterceptor: Sendable {
    static let reply = Data("\u{1b}]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\u{1b}\\".utf8)
    private enum Mode { case text, escape, osc, oscEscape, discard, discardEscape }
    private var mode: Mode = .text
    private var bytes: [UInt8] = []
    private var oversized = false
    private var entries: [String: DroneProgramStatus] = [:]
    private var order: [String] = []
    private(set) var revision: UInt64 = 0
    private(set) var ignoreOSC9_4Mapping = false

    var snapshot: [DroneProgramStatus] {
        order.compactMap { id in
            guard var entry = entries[id] else { return nil }
            var path = id
            while entry.app == nil, !path.isEmpty {
                path = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
                entry.app = entries[path]?.app
            }
            return entry
        }
    }

    // Keep OSC metadata (including base64-encoded messages) out of replay and captures.
    // Prefix lookahead is bounded to seven bytes and preserves other VT controls verbatim.
    private static let statusPrefix = Array("\u{1b}]7501;".utf8)
    private static let resumePrefix = Array("\u{1b}]7577;".utf8)
    private var pendingPrefix: [UInt8] = []
    private var suppressStatus = false
    private var sawEscape = false

    mutating func displayBytes(_ data: Data) -> Data {
        guard !pendingPrefix.isEmpty || suppressStatus || data.contains(27) else { return data }
        var output = Data()
        output.reserveCapacity(data.count)
        for byte in data {
            if suppressStatus {
                if byte == 7 || byte == 24 || byte == 26 || (sawEscape && byte == 92) {
                    suppressStatus = false
                }
                sawEscape = byte == 27
            } else if !pendingPrefix.isEmpty || byte == 27 {
                pendingPrefix.append(byte)
                if pendingPrefix == Self.statusPrefix || pendingPrefix == Self.resumePrefix {
                    pendingPrefix.removeAll(keepingCapacity: true)
                    suppressStatus = true
                    sawEscape = false
                } else if !Self.statusPrefix.starts(with: pendingPrefix) && !Self.resumePrefix.starts(with: pendingPrefix) {
                    if byte == 27 {
                        output.append(contentsOf: pendingPrefix.dropLast())
                        pendingPrefix = [27]
                    } else {
                        output.append(contentsOf: pendingPrefix)
                        pendingPrefix.removeAll(keepingCapacity: true)
                    }
                }
            } else {
                output.append(byte)
            }
        }
        return output
    }

    mutating func consume(_ data: Data, resume: (ArraySlice<UInt8>) -> Void = { _ in }, scrub: (String) -> String) -> Int {
        var replies = 0
        for byte in data {
            switch mode {
            case .text:
                if byte == 27 { mode = .escape }
            case .escape:
                switch byte {
                case 93: bytes.removeAll(keepingCapacity: true); oversized = false; mode = .osc
                case 80, 88, 94, 95: mode = .discard
                case 99: reset(); mode = .text
                case 27: break
                default: mode = .text
                }
            case .discard: if byte == 27 { mode = .discardEscape }
            case .discardEscape: mode = byte == 92 ? .text : (byte == 27 ? .discardEscape : .discard)
            case .osc:
                if byte == 7 {
                    if !oversized && bytes.count + 3 <= 4096 && finish(overhead: 3, resume: resume, scrub: scrub) { replies = min(8, replies + 1) }
                    mode = .text
                } else if byte == 27 {
                    mode = .oscEscape
                } else if byte == 24 || byte == 26 {
                    mode = .text
                } else if bytes.count < 4093 {
                    bytes.append(byte)
                } else {
                    oversized = true
                }
            case .oscEscape:
                if byte == 92 {
                    if !oversized && bytes.count + 4 <= 4096 && finish(overhead: 4, resume: resume, scrub: scrub) { replies = min(8, replies + 1) }
                    mode = .text
                } else { oversized = true; mode = byte == 27 ? .oscEscape : .osc }
            }
        }
        return replies
    }

    mutating func processEnded() {
        let active = order.filter { entries[$0]?.state == .working || entries[$0]?.state == .blocked }
        remove(active)
    }

    mutating func acknowledge(_ id: String) {
        if entries[id]?.state == .done || entries[id]?.state == .error { remove([id]) }
    }

    private mutating func reset() {
        ignoreOSC9_4Mapping = false
        remove(order)
    }

    private mutating func remove(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let removing = Set(ids)
        removing.forEach { entries.removeValue(forKey: $0) }
        order.removeAll { removing.contains($0) }
        revision &+= 1
    }

    private mutating func store(_ entry: DroneProgramStatus) {
        if entries[entry.id] != nil { order.removeAll { $0 == entry.id } }
        if order.count == 256 { entries.removeValue(forKey: order.removeFirst()) }
        order.append(entry.id)
        entries[entry.id] = entry
        revision &+= 1
    }

    private mutating func finish(overhead: Int, resume: (ArraySlice<UInt8>) -> Void, scrub: (String) -> String) -> Bool {
        if bytes.starts(with: "7577;".utf8) {
            if bytes.count + overhead <= 2048 { resume(bytes.dropFirst(5)) }
            return false
        }
        guard let raw = String(bytes: bytes, encoding: .ascii) else { return false }
        if raw == "7501;?" { return true }
        if raw == "133;A" || raw.hasPrefix("133;A;") { processEnded(); return false }
        if raw.hasPrefix("9;4;"), !ignoreOSC9_4Mapping {
            let fields = raw.split(separator: ";", omittingEmptySubsequences: false)
            guard fields.count >= 3 else { return false }
            let state: DroneProgramStatus.State
            switch fields[2] {
            case "0": remove(entries[""] == nil ? [] : [""]); return false
            case "1", "3": state = .working
            case "2": state = .error
            case "4": state = .blocked
            default: return false
            }
            let progress = fields.count == 4 ? Int(fields[3]) : nil
            store(DroneProgramStatus(id: "", state: state, progress: progress.flatMap { (0...100).contains($0) ? $0 : nil }))
            return false
        }
        guard raw.hasPrefix("7501;") else { return false }
        apply(raw.dropFirst(5), scrub: scrub)
        return false
    }

    private mutating func apply(_ body: Substring, scrub: (String) -> String) {
        var fields: [String: String] = [:]
        for pair in body.split(separator: ":", omittingEmptySubsequences: false) {
            guard let split = pair.firstIndex(of: "=") else { continue }
            let key = pair[..<split].trimmingCharacters(in: .whitespaces)
            let value = pair[pair.index(after: split)...].trimmingCharacters(in: .whitespaces)
            guard key.utf8.count <= 16 else { return }
            if key == "id", !Self.validID(value) { return }
            if key == "title" && value.utf8.count > 256 || key == "msg" && value.utf8.count > 2732 || key == "app" && value.utf8.count > 32 { return }
            guard !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) }), value.utf8.allSatisfy({
                Self.segmentByte($0) || [44, 47, 61].contains($0)
            }) else { continue }
            fields[key] = value
        }
        guard let state = fields["state"] else { return }
        let id = fields["id"] ?? ""
        if let app = fields["app"], app.isEmpty || !app.utf8.allSatisfy(Self.segmentByte) { return }
        guard let title = Self.decode(fields["title"], maximum: 192, scrub: scrub),
              let message = Self.decode(fields["msg"], maximum: 2048, scrub: scrub) else { return }
        if state == "clear" {
            ignoreOSC9_4Mapping = true
            remove(order.filter { id.isEmpty || $0 == id || $0.hasPrefix(id + "/") })
            return
        }
        guard let parsed = DroneProgramStatus.State(rawValue: state) else { return }
        let kind = parsed == .blocked ? fields["kind"].flatMap(DroneProgramStatus.Kind.init(rawValue:)) : nil
        let progress = (parsed == .working || parsed == .blocked) ? fields["progress"].flatMap(Int.init).flatMap { (0...100).contains($0) ? $0 : nil } : nil
        ignoreOSC9_4Mapping = true
        store(DroneProgramStatus(id: id, state: parsed, kind: kind, app: fields["app"], progress: progress, title: title, message: message))
    }

    fileprivate static func validID(_ id: String) -> Bool {
        let segments = id.split(separator: "/", omittingEmptySubsequences: false)
        return !id.isEmpty && id.utf8.count <= 128 && segments.count <= 8 && segments.allSatisfy {
            (1...32).contains($0.utf8.count) && $0.utf8.allSatisfy(segmentByte)
        }
    }

    fileprivate static func segmentByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [43, 45, 46, 95].contains(byte)
    }

    // Outer nil denotes invalid text. Inner nil denotes an omitted field.
    private static func decode(_ field: String?, maximum: Int, scrub: (String) -> String) -> String?? {
        guard let field else { return .some(nil) }
        let padded = field + String(repeating: "=", count: (4 - field.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), data.count <= maximum, let value = String(data: data, encoding: .utf8),
              !value.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) else { return nil }
        let filtered = value.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint }
        return .some(scrub(String(String.UnicodeScalarView(filtered))))
    }
}

struct DroneProgramStatusSnapshot: Codable, Equatable, Sendable {
    let revision: UInt64
    let records: [DroneProgramStatus]

    func validate() throws {
        guard records.count <= 256, Set(records.map(\.id)).count == records.count else { throw DroneProtocolError.malformedMessage }
        for record in records {
            guard record.id.isEmpty || DroneOSCInterceptor.validID(record.id),
                  record.app.map({ (1...32).contains($0.utf8.count) && $0.utf8.allSatisfy(DroneOSCInterceptor.segmentByte) }) ?? true,
                  record.progress.map({ (0...100).contains($0) }) ?? true,
                  record.title.map({ Self.safeText($0, maximum: 256) }) ?? true,
                  record.message.map({ Self.safeText($0, maximum: 2732) }) ?? true else { throw DroneProtocolError.malformedMessage }
        }
    }

    private static func safeText(_ value: String, maximum: Int) -> Bool {
        value.utf8.count <= maximum && !value.unicodeScalars.contains {
            $0.value < 32 || (127...159).contains($0.value) || $0.properties.isDefaultIgnorableCodePoint
        }
    }

    var aggregate: DroneProgramStatus.State? {
        if records.contains(where: { $0.state == .blocked }) { return .blocked }
        if records.contains(where: { $0.state == .working }) { return .working }
        return records.first(where: { $0.id.isEmpty })?.state ?? records.last?.state
    }
}

extension DroneEnvelope {
    func validateTerminalSnapshot() throws {
        guard sessionID != nil, idempotencyKey == nil, lease == nil else {
            throw DroneProtocolError.malformedMessage
        }
        if kind == .terminalStatus {
            guard requestID == nil, case .programStatus(let snapshot) = body else {
                throw DroneProtocolError.malformedMessage
            }
            try snapshot.validate()
        } else {
            guard requestID != nil else { throw DroneProtocolError.malformedMessage }
            switch body {
            case .empty: break
            case .attached(let snapshot): try snapshot.validate()
            case .programStatus(let snapshot): try snapshot.validate()
            default: throw DroneProtocolError.malformedMessage
            }
        }
    }
}
