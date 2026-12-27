import Darwin
import Foundation

// MARK: - Control API v2 Limits & Error Codes

enum DroneControlV2Limits {
    static let maxFrameBytes = 256 * 1_024
    static let unaryTimeoutSeconds: TimeInterval = 10
    static let listenBacklog: Int32 = 64
    static let eventBusMaxSubscriberBytes = 8 * 1_024 * 1_024
    static let maxEventHistoryCount = 512
    static let maxTopicsPerSubscription = 32
    static let maxTopicBytes = 64
}

enum DroneControlErrorCode {
    static let unknownMethod = "unknown_method"
    static let invalidParams = "invalid_params"
    static let invalidFrame = "invalid_frame"
    static let frameTooLarge = "frame_too_large"
    static let unsupportedVersion = "unsupported_version"
    static let unauthorized = "unauthorized"
    static let localOnlyMethod = "local_only_method"
    static let targetNotFound = "target_not_found"
    static let targetAmbiguous = "target_ambiguous"
    static let timeout = "timeout"
    static let daemonUnavailable = "daemon_unavailable"
    static let executionDisabled = "execution_disabled"
    static let workspaceLocked = "workspace_locked"
    static let droneDraining = "drone_draining"
    static let invalidTopic = "invalid_topic"
    static let backpressureDisconnect = "backpressure_disconnect"
    static let secretReferenceRejected = "secret_reference_rejected"
    static let secretResolutionFailed = "secret_resolution_failed"
    static let notFound = "not_found"
    static let conflict = "conflict"
    static let resourceLimit = "resource_limit"
    static let internalError = "internal_error"
}

// MARK: - Deterministic JSON Value & Renderer

enum DroneControlJSON: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([DroneControlJSON])
    case object([String: DroneControlJSON])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([DroneControlJSON].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: DroneControlJSON].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): Int(exactly: value)
        case .double(let value) where value.isFinite && value.rounded() == value:
            Int(exactly: value)
        default: nil
        }
    }

    var int64Value: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    var uint64Value: UInt64? {
        switch self {
        case .int(let value) where value >= 0: UInt64(value)
        default: nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): value
        case .int(let value): Double(value)
        default: nil
        }
    }

    var arrayValue: [DroneControlJSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: DroneControlJSON]? {
        if case .object(let value) = self { return value }
        return nil
    }

    subscript(key: String) -> DroneControlJSON? {
        objectValue?[key]
    }

    static func fromEncodable<T: Encodable>(_ value: T) throws -> DroneControlJSON {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        return try JSONDecoder().decode(DroneControlJSON.self, from: data)
    }

    /// Renders deterministic JSON: 2-space pretty-printed when `pretty == true`,
    /// compact single-line when `pretty == false`.
    func renderedString(pretty: Bool) -> String {
        var output = ""
        appendRendered(to: &output, pretty: pretty, indent: 0)
        return output
    }

    func renderedData(pretty: Bool) -> Data {
        Data(renderedString(pretty: pretty).utf8)
    }

    static func renderEncodable<T: Encodable>(_ value: T, pretty: Bool) throws -> String {
        try fromEncodable(value).renderedString(pretty: pretty)
    }

    private func appendRendered(to out: inout String, pretty: Bool, indent: Int) {
        switch self {
        case .null:
            out.append("null")
        case .bool(let value):
            out.append(value ? "true" : "false")
        case .int(let value):
            out.append(String(value))
        case .double(let value):
            if value.isFinite {
                out.append(String(value))
            } else {
                out.append("null")
            }
        case .string(let value):
            Self.appendEscapedString(value, to: &out)
        case .array(let elements):
            if elements.isEmpty {
                out.append("[]")
                return
            }
            out.append("[")
            let childIndent = indent + 2
            for (index, element) in elements.enumerated() {
                if index > 0 { out.append(",") }
                if pretty {
                    out.append("\n")
                    out.append(String(repeating: " ", count: childIndent))
                }
                element.appendRendered(to: &out, pretty: pretty, indent: childIndent)
            }
            if pretty {
                out.append("\n")
                out.append(String(repeating: " ", count: indent))
            }
            out.append("]")
        case .object(let dict):
            if dict.isEmpty {
                out.append("{}")
                return
            }
            out.append("{")
            let keys = dict.keys.sorted()
            let childIndent = indent + 2
            for (index, key) in keys.enumerated() {
                guard let value = dict[key] else { continue }
                if index > 0 { out.append(",") }
                if pretty {
                    out.append("\n")
                    out.append(String(repeating: " ", count: childIndent))
                }
                Self.appendEscapedString(key, to: &out)
                out.append(pretty ? ": " : ":")
                value.appendRendered(to: &out, pretty: pretty, indent: childIndent)
            }
            if pretty {
                out.append("\n")
                out.append(String(repeating: " ", count: indent))
            }
            out.append("}")
        }
    }

    private static func appendEscapedString(_ string: String, to out: inout String) {
        out.append("\"")
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            case 0x08: out.append("\\b")
            case 0x0C: out.append("\\f")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x09: out.append("\\t")
            case 0x00 ..< 0x20:
                out.append(String(format: "\\u%04x", scalar.value))
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out.append("\"")
    }
}

// MARK: - Levenshtein Suggestions

enum DroneStringSuggestions {
    static func levenshteinDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs.lowercased().utf8)
        let b = Array(rhs.lowercased().utf8)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0 ... b.count)
        var current = Array(repeating: 0, count: b.count + 1)
        for i in 1 ... a.count {
            current[0] = i
            for j in 1 ... b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(
                    previous[j] + 1,
                    current[j - 1] + 1,
                    previous[j - 1] + cost
                )
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    static func didYouMean(
        for input: String,
        candidates: [String],
        maxDistance: Int = 3,
        limit: Int = 3
    ) -> [String] {
        let normalized = input.lowercased()
        guard !normalized.isEmpty, !candidates.isEmpty else { return [] }
        let threshold = max(1, min(maxDistance, max(2, normalized.count / 2 + 1)))
        let scored: [(candidate: String, distance: Int)] = candidates.compactMap { candidate in
            let distance = levenshteinDistance(normalized, candidate)
            if distance <= threshold || candidate.lowercased().hasPrefix(normalized) {
                return (candidate, distance)
            }
            return nil
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
                return lhs.candidate < rhs.candidate
            }
            .prefix(limit)
            .map(\.candidate)
    }
}

// MARK: - Control API v2 Request, Response & Error Envelopes

struct DroneControlV2Request: Codable, Equatable, Sendable {
    let version: Int
    let id: String
    let method: String
    let params: [String: DroneControlJSON]?
    let stream: Bool?

    init(
        version: Int = DroneVersion.controlV2,
        id: String = UUID().uuidString.lowercased(),
        method: String,
        params: [String: DroneControlJSON]? = nil,
        stream: Bool? = nil
    ) {
        self.version = version
        self.id = id
        self.method = method
        self.params = params
        self.stream = stream
    }
}

struct DroneControlErrorDetail: Codable, Equatable, Sendable {
    let code: String
    let message: String
    let retryable: Bool
    let retryAfterMs: Int?
    let didYouMean: [String]?
    let details: [String: DroneControlJSON]?

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case retryable
        case retryAfterMs = "retry_after_ms"
        case didYouMean = "did_you_mean"
        case details
    }

    init(
        code: String,
        message: String,
        retryable: Bool = false,
        retryAfterMs: Int? = nil,
        didYouMean: [String]? = nil,
        details: [String: DroneControlJSON]? = nil
    ) {
        self.code = code
        self.message = message
        self.retryable = retryable
        self.retryAfterMs = retryAfterMs
        self.didYouMean = didYouMean?.isEmpty == false ? didYouMean : nil
        self.details = details?.isEmpty == false ? details : nil
    }
}

/// Structured error envelope emitted on every failed Control API v2 call instead of silent EOF.
struct DroneControlErrorEnvelope: Codable, Equatable, Sendable {
    let version: Int
    let id: String?
    let ok: Bool
    let error: DroneControlErrorDetail

    init(
        version: Int = DroneVersion.controlV2,
        id: String? = nil,
        error: DroneControlErrorDetail
    ) {
        self.version = version
        self.id = id
        self.ok = false
        self.error = error
    }

    var asResponse: DroneControlV2Response {
        DroneControlV2Response(
            version: version,
            id: id,
            ok: false,
            error: error
        )
    }
}

struct DroneControlV2Response: Codable, Equatable, Sendable {
    let version: Int
    let id: String?
    let ok: Bool
    let seq: UInt64?
    let revision: UInt64?
    let stream: Bool?
    let done: Bool?
    let result: DroneControlJSON?
    let error: DroneControlErrorDetail?

    init(
        version: Int = DroneVersion.controlV2,
        id: String? = nil,
        ok: Bool,
        seq: UInt64? = nil,
        revision: UInt64? = nil,
        stream: Bool? = nil,
        done: Bool? = nil,
        result: DroneControlJSON? = nil,
        error: DroneControlErrorDetail? = nil
    ) {
        self.version = version
        self.id = id
        self.ok = ok
        self.seq = seq
        self.revision = revision
        self.stream = stream
        self.done = done
        self.result = result
        self.error = error
    }

    static func success(
        id: String?,
        result: DroneControlJSON,
        seq: UInt64? = nil,
        revision: UInt64? = nil,
        stream: Bool? = nil,
        done: Bool? = nil
    ) -> DroneControlV2Response {
        DroneControlV2Response(
            version: DroneVersion.controlV2,
            id: id,
            ok: true,
            seq: seq,
            revision: revision,
            stream: stream,
            done: done,
            result: result,
            error: nil
        )
    }

    static func failure(
        id: String?,
        error: DroneControlErrorDetail
    ) -> DroneControlV2Response {
        DroneControlErrorEnvelope(id: id, error: error).asResponse
    }
}

enum DroneControlV2Codec {
    static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(value)
        guard data.count < DroneControlV2Limits.maxFrameBytes else {
            throw DroneControlV2Error.frameTooLarge
        }
        data.append(0x0A)
        return data
    }

    static func decodeResponse(_ line: Data) throws -> DroneControlV2Response {
        guard !line.isEmpty, line.count <= DroneControlV2Limits.maxFrameBytes else {
            throw DroneControlV2Error.invalidResponse
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(DroneControlV2Response.self, from: line)
    }
}

enum DroneControlV2Error: Error, Equatable, Sendable {
    case daemonUnavailable
    case frameTooLarge
    case invalidResponse
    case timeout
    case interrupted
    case remote(DroneControlErrorDetail)

    var errorDetail: DroneControlErrorDetail {
        switch self {
        case .remote(let detail):
            return detail
        case .daemonUnavailable:
            return DroneControlErrorDetail(
                code: DroneControlErrorCode.daemonUnavailable,
                message: "Worker control socket is unavailable.",
                retryable: true
            )
        case .frameTooLarge:
            return DroneControlErrorDetail(
                code: DroneControlErrorCode.frameTooLarge,
                message: "Control frame exceeds \(DroneControlV2Limits.maxFrameBytes) byte limit.",
                retryable: false
            )
        case .invalidResponse:
            return DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidFrame,
                message: "Received invalid control response frame.",
                retryable: false
            )
        case .timeout:
            return DroneControlErrorDetail(
                code: DroneControlErrorCode.timeout,
                message: "Control request timed out.",
                retryable: true
            )
        case .interrupted:
            return DroneControlErrorDetail(
                code: "interrupted",
                message: "Interrupted.",
                retryable: false
            )
        }
    }
}

// MARK: - Unified Event Types & Topic Validation

struct DroneEvent: Codable, Equatable, Sendable {
    let seq: UInt64
    let revision: UInt64
    let topic: String
    let timestamp: Date
    let targetID: String?
    let controllerID: UUID?
    let localOnly: Bool
    let payload: [String: DroneControlJSON]

    private enum CodingKeys: String, CodingKey {
        case seq
        case revision
        case topic
        case timestamp
        case targetID = "target_id"
        case controllerID = "controller_id"
        case localOnly = "local_only"
        case payload
    }

    init(
        seq: UInt64,
        revision: UInt64,
        topic: String,
        timestamp: Date = Date(),
        targetID: String? = nil,
        controllerID: UUID? = nil,
        localOnly: Bool = false,
        payload: [String: DroneControlJSON] = [:]
    ) {
        self.seq = seq
        self.revision = revision
        self.topic = topic
        self.timestamp = timestamp
        self.targetID = targetID
        self.controllerID = controllerID
        self.localOnly = localOnly
        self.payload = payload
    }

    func toPublicJSON() -> DroneControlJSON {
        var dict: [String: DroneControlJSON] = [
            "seq": .int(Int64(clamping: seq)),
            "revision": .int(Int64(clamping: revision)),
            "topic": .string(topic),
            "timestamp": .string(ISO8601DateFormatter().string(from: timestamp)),
            "payload": .object(payload),
        ]
        if let targetID {
            dict["target_id"] = .string(targetID)
        }
        return .object(dict)
    }
}

enum DroneEventTopicValidator {
    static let allTopics: [String] = [
        "machine.status",
        "machine.draining",
        "machine.resumed",
        "machine.health",
        "pairing.requested",
        "pairing.approved",
        "pairing.rejected",
        "pairing.progress",
        "controller.connected",
        "controller.disconnected",
        "controller.granted",
        "controller.revoked",
        "session.created",
        "session.attached",
        "session.detached",
        "session.output",
        "session.exited",
        "session.closed",
        "session.updated",
        "job.created",
        "job.started",
        "job.completed",
        "job.failed",
        "job.cancelled",
        "harvest.ready",
        "tool_lease.issued",
        "config.reloaded",
    ]

    static let wildcardFamilies: [String] = [
        "*",
        "machine.*",
        "pairing.*",
        "controller.*",
        "session.*",
        "job.*",
        "harvest.*",
        "tool_lease.*",
        "config.*",
    ]

    static let localOnlyPrefixes: [String] = [
        "pairing.",
        "config.",
    ]

    static let localOnlyExactTopics: Set<String> = [
        "pairing.*",
        "config.*",
        "controller.granted",
        "controller.revoked",
        "controller.*",
    ]

    static var validCandidates: [String] {
        allTopics + wildcardFamilies
    }

    static func validate(
        _ filters: [String],
        allowLocalOnly: Bool = true
    ) throws -> [String] {
        guard filters.count <= DroneControlV2Limits.maxTopicsPerSubscription else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidTopic,
                message: "Too many topic filters (maximum \(DroneControlV2Limits.maxTopicsPerSubscription)).",
                retryable: false
            ))
        }
        let normalized = filters.isEmpty ? ["*"] : filters
        for topic in normalized {
            guard !topic.isEmpty, topic.utf8.count <= DroneControlV2Limits.maxTopicBytes else {
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.invalidTopic,
                    message: "Invalid topic filter '\(topic)'.",
                    retryable: false,
                    didYouMean: DroneStringSuggestions.didYouMean(for: topic, candidates: validCandidates)
                ))
            }
            guard allTopics.contains(topic) || wildcardFamilies.contains(topic) else {
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.invalidTopic,
                    message: "Unknown event topic '\(topic)'.",
                    retryable: false,
                    didYouMean: DroneStringSuggestions.didYouMean(for: topic, candidates: validCandidates)
                ))
            }
            if !allowLocalOnly && isLocalOnlyTopic(topic) {
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.localOnlyMethod,
                    message: "Topic '\(topic)' is restricted to the local control socket.",
                    retryable: false
                ))
            }
        }
        return normalized
    }

    static func isLocalOnlyTopic(_ topic: String) -> Bool {
        if localOnlyExactTopics.contains(topic) { return true }
        return localOnlyPrefixes.contains { topic.hasPrefix($0) }
    }

    static func matches(topic: String, filters: [String]) -> Bool {
        if filters.isEmpty { return true }
        for filter in filters {
            if filter == "*" || filter == topic { return true }
            if filter.hasSuffix(".*") {
                let prefix = String(filter.dropLast(1))
                if topic.hasPrefix(prefix) { return true }
            }
        }
        return false
    }
}

// MARK: - Non-Blocking Control API v2 Client

/// Control API v2 client supporting both unary RPCs (up to 256 KiB frames) and
/// non-blocking `DispatchSource` NDJSON streaming strictly off Swift's cooperative pool.
struct DroneControlV2Client: Sendable {
    let paths: DronePaths
    var timeout: TimeInterval = DroneControlV2Limits.unaryTimeoutSeconds

    func call(
        method: String,
        params: [String: DroneControlJSON]? = nil,
        timeout: TimeInterval? = nil
    ) throws -> DroneControlV2Response {
        let effectiveTimeout = timeout ?? self.timeout
        let request = DroneControlV2Request(method: method, params: params, stream: false)
        let encoded = try DroneControlV2Codec.encodeLine(request)
        let descriptor = try connectSocket(timeout: effectiveTimeout)
        defer { _ = Darwin.close(descriptor) }
        do {
            try DroneUnixSocket.writeAll(encoded, to: descriptor)
        } catch {
            throw DroneControlV2Error.daemonUnavailable
        }
        let line: Data
        do {
            line = try Self.readLine(
                from: descriptor,
                maximum: DroneControlV2Limits.maxFrameBytes
            )
        } catch let error as DroneControlV2Error {
            throw error
        } catch {
            throw DroneControlV2Error.invalidResponse
        }
        let response = try DroneControlV2Codec.decodeResponse(line)
        if !response.ok, let error = response.error {
            throw DroneControlV2Error.remote(error)
        }
        return response
    }

    /// Streams NDJSON Control API v2 frames asynchronously using dedicated non-blocking
    /// `DispatchSourceRead`/`DispatchSourceWrite` off Swift's cooperative thread pool.
    func stream(
        method: String,
        params: [String: DroneControlJSON]? = nil,
        connectTimeout: TimeInterval = 5
    ) -> AsyncThrowingStream<DroneControlV2Response, any Error> {
        let paths = self.paths
        let request = DroneControlV2Request(method: method, params: params, stream: true)
        return AsyncThrowingStream { continuation in
            let session = DroneControlV2StreamSession(
                paths: paths,
                request: request,
                connectTimeout: connectTimeout,
                continuation: continuation
            )
            continuation.onTermination = { _ in
                session.cancel()
            }
            session.start()
        }
    }

    /// Synchronous streaming helper for CLI commands (runs on current thread with
    /// poll/non-blocking read, interrupting immediately when `shouldStop()` returns true).
    func streamBlocking(
        method: String,
        params: [String: DroneControlJSON]? = nil,
        timeout: TimeInterval? = nil,
        shouldStop: () -> Bool = { false },
        onFrame: (DroneControlV2Response) throws -> Bool
    ) throws {
        let request = DroneControlV2Request(method: method, params: params, stream: true)
        let encoded = try DroneControlV2Codec.encodeLine(request)
        let descriptor = try connectSocket(timeout: 5)
        defer { _ = Darwin.close(descriptor) }

        try DroneUnixSocket.writeAll(encoded, to: descriptor)

        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw DroneControlV2Error.daemonUnavailable
        }

        let deadline = timeout.map { ContinuousClock.now + .seconds($0) }
        var buffer = Data()
        var scratch = [UInt8](repeating: 0, count: 8_192)

        while true {
            if shouldStop() { throw DroneControlV2Error.interrupted }
            if let deadline, ContinuousClock.now >= deadline {
                throw DroneControlV2Error.timeout
            }
            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newlineIndex])
                buffer.removeSubrange(...newlineIndex)
                if line.isEmpty { continue }
                let response = try DroneControlV2Codec.decodeResponse(line)
                if !response.ok, let err = response.error {
                    throw DroneControlV2Error.remote(err)
                }
                let keepGoing = try onFrame(response)
                if !keepGoing || response.done == true { return }
            }

            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let waitMs: Int32
            if let deadline {
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { throw DroneControlV2Error.timeout }
                let ms = Int64(remaining.components.seconds) * 1_000
                    + remaining.components.attoseconds / 1_000_000_000_000_000
                waitMs = Int32(min(100, max(1, ms)))
            } else {
                waitMs = 100
            }
            let ready = Darwin.poll(&pollDescriptor, 1, waitMs)
            if ready < 0 {
                if errno == EINTR {
                    if shouldStop() { throw DroneControlV2Error.interrupted }
                    continue
                }
                throw DroneControlV2Error.daemonUnavailable
            }
            if ready == 0 { continue }
            if (pollDescriptor.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let bytesRead = Darwin.read(descriptor, &scratch, scratch.count)
                if bytesRead > 0 {
                    guard buffer.count + bytesRead <= DroneControlV2Limits.maxFrameBytes + 1 else {
                        throw DroneControlV2Error.frameTooLarge
                    }
                    buffer.append(contentsOf: scratch.prefix(bytesRead))
                } else if bytesRead == 0 {
                    if !buffer.isEmpty {
                        let response = try DroneControlV2Codec.decodeResponse(buffer)
                        if !response.ok, let err = response.error {
                            throw DroneControlV2Error.remote(err)
                        }
                        _ = try onFrame(response)
                    }
                    return
                } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    continue
                } else {
                    throw DroneControlV2Error.daemonUnavailable
                }
            }
        }
    }

    private func connectSocket(timeout: TimeInterval) throws -> Int32 {
        let socketURL: URL
        do {
            socketURL = try paths.discoverActiveControlSocket()
        } catch {
            throw DroneControlV2Error.daemonUnavailable
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw DroneControlV2Error.daemonUnavailable }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var noSignal: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        let clamped = max(0.1, timeout)
        var tv = timeval(
            tv_sec: Int(clamped),
            tv_usec: __darwin_suseconds_t((clamped - floor(clamped)) * 1_000_000)
        )
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var address = try DroneUnixSocket.address(for: socketURL)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                connect(descriptor, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            _ = Darwin.close(descriptor)
            throw DroneControlV2Error.daemonUnavailable
        }
        return descriptor
    }

    private static func readLine(from descriptor: Int32, maximum: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while data.count <= maximum {
            let bytesRead = Darwin.read(descriptor, &buffer, min(buffer.count, maximum + 1 - data.count))
            if bytesRead < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { throw DroneControlV2Error.timeout }
                throw DroneControlV2Error.invalidResponse
            }
            guard bytesRead > 0 else { throw DroneControlV2Error.invalidResponse }
            data.append(contentsOf: buffer.prefix(bytesRead))
            if let newline = data.firstIndex(of: 0x0A) {
                return Data(data[..<newline])
            }
        }
        throw DroneControlV2Error.frameTooLarge
    }
}

/// Non-blocking `DispatchSourceRead`/`DispatchSourceWrite` streaming session running
/// on a dedicated serial queue off Swift's cooperative pool.
private final class DroneControlV2StreamSession: @unchecked Sendable {
    private static let ioQueue = DispatchQueue(
        label: "app.blau.drone.control-v2-client-io",
        qos: .userInitiated
    )

    private let paths: DronePaths
    private let request: DroneControlV2Request
    private let connectTimeout: TimeInterval
    private let continuation: AsyncThrowingStream<DroneControlV2Response, any Error>.Continuation
    private var descriptor: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeBuffer = Data()
    private var writeOffset = 0
    private var readBuffer = Data()
    private var finished = false

    init(
        paths: DronePaths,
        request: DroneControlV2Request,
        connectTimeout: TimeInterval,
        continuation: AsyncThrowingStream<DroneControlV2Response, any Error>.Continuation
    ) {
        self.paths = paths
        self.request = request
        self.connectTimeout = connectTimeout
        self.continuation = continuation
    }

    func start() {
        Self.ioQueue.async { [self] in
            startOnQueue()
        }
    }

    func cancel() {
        Self.ioQueue.async { [self] in
            finishOnQueue(throwing: nil)
        }
    }

    private func startOnQueue() {
        guard !finished else { return }
        do {
            writeBuffer = try DroneControlV2Codec.encodeLine(request)
            let socketURL = try paths.discoverActiveControlSocket()
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw DroneControlV2Error.daemonUnavailable }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var noSignal: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            var address = try DroneUnixSocket.address(for: socketURL)
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    connect(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else {
                _ = Darwin.close(fd)
                throw DroneControlV2Error.daemonUnavailable
            }
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                _ = Darwin.close(fd)
                throw DroneControlV2Error.daemonUnavailable
            }
            descriptor = fd

            let rSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: Self.ioQueue)
            rSource.setEventHandler { [weak self] in self?.handleReadableOnQueue() }
            readSource = rSource
            rSource.resume()

            let wSource = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: Self.ioQueue)
            wSource.setEventHandler { [weak self] in self?.handleWritableOnQueue() }
            writeSource = wSource
            wSource.resume()
        } catch let error as DroneControlV2Error {
            finishOnQueue(throwing: error)
        } catch {
            finishOnQueue(throwing: DroneControlV2Error.daemonUnavailable)
        }
    }

    private func handleWritableOnQueue() {
        guard !finished, descriptor >= 0 else { return }
        while writeOffset < writeBuffer.count {
            let remaining = writeBuffer.count - writeOffset
            let written: Int = writeBuffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(descriptor, base.advanced(by: writeOffset), remaining)
            }
            if written > 0 {
                writeOffset += written
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                finishOnQueue(throwing: DroneControlV2Error.daemonUnavailable)
                return
            }
        }
        writeSource?.cancel()
        writeSource = nil
        writeBuffer.removeAll(keepingCapacity: false)
    }

    private func handleReadableOnQueue() {
        guard !finished, descriptor >= 0 else { return }
        var scratch = [UInt8](repeating: 0, count: 8_192)
        while true {
            let bytesRead = Darwin.read(descriptor, &scratch, scratch.count)
            if bytesRead > 0 {
                guard readBuffer.count + bytesRead <= DroneControlV2Limits.maxFrameBytes + 1 else {
                    finishOnQueue(throwing: DroneControlV2Error.frameTooLarge)
                    return
                }
                readBuffer.append(contentsOf: scratch.prefix(bytesRead))
                if !drainLinesOnQueue() { return }
            } else if bytesRead == 0 {
                if !readBuffer.isEmpty, !drainFinalLineOnQueue() { return }
                finishOnQueue(throwing: nil)
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                finishOnQueue(throwing: DroneControlV2Error.daemonUnavailable)
                return
            }
        }
    }

    private func drainLinesOnQueue() -> Bool {
        while let newlineIndex = readBuffer.firstIndex(of: 0x0A) {
            let line = Data(readBuffer[..<newlineIndex])
            readBuffer.removeSubrange(...newlineIndex)
            if line.isEmpty { continue }
            if !emitLineOnQueue(line) { return false }
        }
        return true
    }

    private func drainFinalLineOnQueue() -> Bool {
        let line = readBuffer
        readBuffer.removeAll(keepingCapacity: false)
        return emitLineOnQueue(line)
    }

    private func emitLineOnQueue(_ line: Data) -> Bool {
        do {
            let response = try DroneControlV2Codec.decodeResponse(line)
            if !response.ok, let err = response.error {
                finishOnQueue(throwing: DroneControlV2Error.remote(err))
                return false
            }
            continuation.yield(response)
            if response.done == true {
                finishOnQueue(throwing: nil)
                return false
            }
            return true
        } catch let error as DroneControlV2Error {
            finishOnQueue(throwing: error)
            return false
        } catch {
            finishOnQueue(throwing: DroneControlV2Error.invalidResponse)
            return false
        }
    }

    private func finishOnQueue(throwing error: (any Error)?) {
        guard !finished else { return }
        finished = true
        readSource?.cancel()
        readSource = nil
        writeSource?.cancel()
        writeSource = nil
        if descriptor >= 0 {
            _ = Darwin.close(descriptor)
            descriptor = -1
        }
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }
}
