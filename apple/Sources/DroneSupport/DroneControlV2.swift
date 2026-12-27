#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

public enum DroneJSON: Codable, Equatable, Sendable {
    case null, bool(Bool), string(String), integer(Int64), number(Double), array([Self]), object([String: Self])

    public init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        if box.decodeNil() {
            self = .null
        } else if let value = try? box.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? box.decode(String.self) {
            self = .string(value)
        } else if let value = try? box.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? box.decode(Double.self) {
            self = .number(value)
        } else if let value = try? box.decode([Self].self) {
            self = .array(value)
        } else { self = .object(try box.decode([String: Self].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        switch self {
        case .null: try box.encodeNil()
        case .bool(let value): try box.encode(value)
        case .integer(let value): try box.encode(value)
        case .string(let value): try box.encode(value)
        case .number(let value): try box.encode(value)
        case .object(let value): try box.encode(value)
        case .array(let value): try box.encode(value)
        }
    }

    public static func from<T: Encodable>(_ object: T) throws -> Self {
        try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(object))
    }

    public var fields: [String: Self]? { if case .object(let fields) = self { return fields }; return nil }
    public var text: String? { if case .string(let text) = self { return text }; return nil }
}

public struct DroneControlErrorEnvelope: Error, Codable, Sendable {
    let code: String
    let message: String
    var retryable = false
    var retryAfterMs: Int?
    var didYouMean: String?

    enum CodingKeys: String, CodingKey {
        case code, message, retryable
        case retryAfterMs = "retry_after_ms"
        case didYouMean = "did_you_mean"
    }

    static func unknown(_ value: String, candidates: [String], code: String) -> Self {
        var error = Self(code: code, message: "Unrecognized name")
        guard value.utf8.count <= 128 else { return error }
        let input = Array(value.lowercased().utf8)
        let distances = candidates.sorted().map { candidate in
            var row = Array(0...input.count)
            for (index, byte) in candidate.utf8.enumerated() {
                var next = [index + 1]
                for (column, expected) in input.enumerated() {
                    next.append(min(row[column + 1] + 1, next[column] + 1, row[column] + (byte == expected ? 0 : 1)))
                }
                row = next
            }
            return (candidate, row[input.count])
        }
        if let best = distances.min(by: { $0.1 < $1.1 }), best.1 <= max(2, input.count / 3) { error.didYouMean = best.0 }
        return error
    }
}

struct DroneControlSchemaRegistry {
    struct Method: Encodable, Sendable {
        let name: String
        let summary: String
        let properties: [String]
        let required: [String]
        let additionalProperties = false

        init(_ name: String, _ summary: String, properties: [String] = [], required: [String] = []) {
            self.name = name
            self.summary = summary
            self.properties = properties
            self.required = required
        }
    }

    static let methods = [
        Method("resume.records", "List owner-bound program resume decisions"),
        Method("config.check", "Validate the local harness and resume policy"),
        Method("api.list", "List supported local methods"),
        Method("api.describe", "Describe one method", properties: ["method"], required: ["method"]),
        Method("api.llms", "Read the CLI and API guide for this binary"),
        Method("server.version", "Return the control API revision and schema hash"),
        Method("browser.open", "Open a web URL on the controller of the calling session", properties: ["target", "url"], required: ["target", "url"]),
        Method("job.run", "Launch an argv directly in a worker workspace", properties: ["argv", "cwd", "workspace", "label", "timeout_ms", "env", "env_ref", "pty", "keep_open"], required: ["argv"]),
        Method("job.wait", "Wait for a local job to finish", properties: ["target"], required: ["target"]),
        Method("terminal.capture", "Capture a scrubbed terminal viewport or replay from a byte offset", properties: ["target", "format", "trim", "unwrap", "lines", "offset", "follow"], required: ["target"]),
        Method("terminal.send", "Write validated paste and key parts atomically", properties: ["target", "parts"], required: ["target", "parts"]),
        Method("ports", "List listening ports of a local terminal and its children", properties: ["target"], required: ["target"]),
        Method("target.list", "List known targets in index order"),
        Method("target.describe", "Describe a target by selector", properties: ["target"], required: ["target"]),
        Method("target.label", "Set or clear a target label", properties: ["target", "label"], required: ["target", "label"]),
        Method("target.resolve", "Resolve one selector or a complete batch", properties: ["target", "targets"]),
        Method("events.subscribe", "Subscribe to local changes", properties: ["topics", "target"]),
        Method("machine.status", "Inspect the worker"),
        Method("config.reload", "Reload worker settings and harness definitions"),
        Method("machine.drain", "Stop accepting new work"),
        Method("machine.resume", "Accept new work"),
        Method("controller.list", "List connected controllers")
    ]

    static func method(_ name: String) throws -> Method {
        guard let method = methods.first(where: { $0.name == name }) else {
            throw DroneControlErrorEnvelope.unknown(name, candidates: methods.map(\.name), code: "unknown_method")
        }
        return method
    }

    static func validate(_ name: String, params: [String: DroneJSON]) throws {
        let method = try method(name)
        if let unknown = Set(params.keys).subtracting(method.properties).sorted().first {
            throw DroneControlErrorEnvelope.unknown(unknown, candidates: method.properties, code: "unknown_property")
        }
        guard method.required.allSatisfy({ params[$0] != nil }) else {
            throw DroneControlErrorEnvelope(code: "missing_property", message: "A required parameter is missing")
        }
    }

    static func describe(_ name: String, params: [String: DroneJSON]) throws -> DroneJSON? {
        switch name {
        case "api.list": return try .from(methods)
        case "api.describe":
            guard let target = params["method"]?.text else { throw DroneControlErrorEnvelope(code: "invalid_params", message: "method requires a string") }
            return try .from(method(target))
        case "api.llms": return .string(methods.map { "- \($0.name) — \($0.summary)" }.joined(separator: "\n") + "\nUse drone api call METHOD JSON. Keep credentials in the worker's secret store.")
        case "server.version":
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let hash = SHA256.hash(data: try encoder.encode(methods)).map { String(format: "%02x", $0) }.joined()
            return .object(["api_revision": .integer(2), "schema_hash": .string(hash), "capabilities": .array([.string("events.v1")])])
        default: return nil
        }
    }
}

struct DroneControlV2 {
    #if os(macOS)
    static var pilotFleetDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pilot", isDirectory: true)
    }
    #endif

    static let maximumBytes = 256 * 1_024
    static func request(_ value: DroneJSON, validate: (String, [String: DroneJSON]) throws -> Void = DroneControlSchemaRegistry.validate) throws -> (id: DroneJSON, method: String, params: [String: DroneJSON]) {
        guard let fields = value.fields, Set(fields.keys).isSubset(of: ["version", "id", "method", "params", "stream"]),
              fields["version"] == .integer(2), let id = fields["id"], let method = fields["method"]?.text,
              method.utf8.count <= 128, let params = (fields["params"] ?? .object([:])).fields else {
            throw DroneControlErrorEnvelope(code: "invalid_request", message: "Expected a version 2 request with id, method and object parameters")
        }
        switch id {
        case .integer: break
        case .string(let text) where !text.isEmpty && text.utf8.count <= 128: break
        default: throw DroneControlErrorEnvelope(code: "invalid_request", message: "Invalid request id")
        }
        let streams = method == "events.subscribe"
            || (method == "terminal.capture" && params["follow"] == .bool(true))
            || (method == "fleet.copy" && params["progress"] == .bool(true))
        if let streaming = fields["stream"], streaming != .bool(streams) {
            throw DroneControlErrorEnvelope(code: "invalid_request", message: "Invalid stream flag for this method")
        }
        try validate(method, params)
        return (id, method, params)
    }

    static func response(id: DroneJSON, result: DroneJSON, seq: Int64, revision: Int64, failed: Bool = false) throws -> Data {
        let value = DroneJSON.object(["version": .integer(2), "id": id, "ok": .bool(!failed),
                                     "seq": .integer(seq), "revision": .integer(revision), failed ? "error" : "result": result])
        let data = try JSONEncoder().encode(value)
        guard data.count <= maximumBytes else { throw DroneControlErrorEnvelope(code: "frame_too_large", message: "Response exceeds the frame limit") }
        return data
    }
}

/// Parsed arguments for `drone cp [-r] [--progress] [--drone ID|LABEL|smart] [--workspace KEY] <src> <dst>`.
struct DroneCopySpec: Equatable, Sendable {
    enum Direction: String, Equatable, Sendable { case push, pull }

    let drone: String
    let direction: Direction
    let localPath: String
    let remotePath: String
    let recursive: Bool
    let progress: Bool
    let workspace: String?
    let json: Bool
    let quiet: Bool

    static func parse(_ arguments: [String], currentDirectory: String = FileManager.default.currentDirectoryPath) throws -> DroneCopySpec {
        var recursive = false, progress = false, json = false, quiet = false
        var droneFlag: String?
        var workspace: String?
        var positionals: [String] = []
        var index = 0
        var afterDoubleDash = false
        while index < arguments.count {
            let arg = arguments[index]
            index += 1
            if !afterDoubleDash && arg == "--" { afterDoubleDash = true; continue }
            if !afterDoubleDash && arg.hasPrefix("-") && arg.count > 1 {
                switch arg {
                case "-r", "-R", "--recursive": recursive = true
                case "--progress": progress = true
                case "--json": json = true
                case "-q", "--quiet": quiet = true
                case "--drone":
                    guard index < arguments.count, droneFlag == nil else { throw DroneWorkerError.invalidArguments }
                    droneFlag = arguments[index]; index += 1
                case "--workspace":
                    guard index < arguments.count, workspace == nil else { throw DroneWorkerError.invalidArguments }
                    workspace = arguments[index]; index += 1
                default: throw DroneWorkerError.invalidArguments
                }
            } else {
                positionals.append(arg)
            }
        }
        guard positionals.count == 2 else { throw DroneWorkerError.invalidArguments }
        let src = parseEndpoint(positionals[0], defaultDrone: droneFlag, cwd: currentDirectory)
        let dst = parseEndpoint(positionals[1], defaultDrone: droneFlag, cwd: currentDirectory)
        switch (src, dst) {
        case (.local(let local), .remote(let drone, let remote)):
            guard let drone, !drone.isEmpty else { throw DroneWorkerError.invalidArguments }
            if let droneFlag, droneFlag != drone { throw DroneWorkerError.invalidArguments }
            return DroneCopySpec(
                drone: drone, direction: .push, localPath: local, remotePath: remote,
                recursive: recursive, progress: progress, workspace: workspace, json: json, quiet: quiet
            )
        case (.remote(let drone, let remote), .local(let local)):
            guard let drone, !drone.isEmpty else { throw DroneWorkerError.invalidArguments }
            if let droneFlag, droneFlag != drone { throw DroneWorkerError.invalidArguments }
            return DroneCopySpec(
                drone: drone, direction: .pull, localPath: local, remotePath: remote,
                recursive: recursive, progress: progress, workspace: workspace, json: json, quiet: quiet
            )
        default:
            throw DroneWorkerError.invalidArguments
        }
    }

    private enum Endpoint { case local(String), remote(drone: String?, path: String) }

    private static func parseEndpoint(_ raw: String, defaultDrone: String?, cwd: String) -> Endpoint {
        if raw.hasPrefix(":") {
            return .remote(drone: defaultDrone, path: String(raw.dropFirst()))
        }
        if !raw.hasPrefix("/"), !raw.hasPrefix("./"), !raw.hasPrefix("../"), !raw.hasPrefix("~"),
           let colon = raw.firstIndex(of: ":") {
            let prefix = String(raw[..<colon])
            if !prefix.isEmpty, !prefix.contains("/") {
                return .remote(drone: prefix, path: String(raw[raw.index(after: colon)...]))
            }
        }
        let expanded = (raw as NSString).expandingTildeInPath
        let resolved = expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded).standardizedFileURL.path
            : URL(fileURLWithPath: cwd).appendingPathComponent(expanded).standardizedFileURL.path
        return .local(resolved)
    }
}
