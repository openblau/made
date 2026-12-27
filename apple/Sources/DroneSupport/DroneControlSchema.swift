import CryptoKit
import Foundation

// MARK: - Self-Describing Control API v2 Schema Registry

enum DroneSchemaType: String, Codable, Equatable, Sendable {
    case string
    case integer
    case number
    case boolean
    case array
    case object
}

struct DroneSchemaProperty: Codable, Equatable, Sendable {
    let name: String
    let type: DroneSchemaType
    let description: String
    let required: Bool
    let enumValues: [String]?
    let itemType: DroneSchemaType?

    private enum CodingKeys: String, CodingKey {
        case name
        case type
        case description
        case required
        case enumValues = "enum"
        case itemType = "item_type"
    }

    init(
        name: String,
        type: DroneSchemaType,
        description: String,
        required: Bool = false,
        enumValues: [String]? = nil,
        itemType: DroneSchemaType? = nil
    ) {
        self.name = name
        self.type = type
        self.description = description
        self.required = required
        self.enumValues = enumValues
        self.itemType = itemType
    }

    func toJSONSchema() -> DroneControlJSON {
        var obj: [String: DroneControlJSON] = [
            "type": .string(type.rawValue),
            "description": .string(description),
        ]
        if let enumValues {
            obj["enum"] = .array(enumValues.map { .string($0) })
        }
        if type == .array, let itemType {
            obj["items"] = .object(["type": .string(itemType.rawValue)])
        }
        return .object(obj)
    }
}

struct DroneControlMethodSchema: Equatable, Sendable {
    let name: String
    let category: String
    let summary: String
    let streaming: Bool
    let localOnly: Bool
    let properties: [DroneSchemaProperty]
    let outputSummary: String
    let exampleParams: [String: DroneControlJSON]

    init(
        name: String,
        category: String,
        summary: String,
        streaming: Bool = false,
        localOnly: Bool = true,
        properties: [DroneSchemaProperty] = [],
        outputSummary: String,
        exampleParams: [String: DroneControlJSON] = [:]
    ) {
        self.name = name
        self.category = category
        self.summary = summary
        self.streaming = streaming
        self.localOnly = localOnly
        self.properties = properties
        self.outputSummary = outputSummary
        self.exampleParams = exampleParams
    }

    var propertyNames: [String] { properties.map(\.name) }

    func summaryJSON() -> DroneControlJSON {
        .object([
            "name": .string(name),
            "category": .string(category),
            "summary": .string(summary),
            "streaming": .bool(streaming),
            "local_only": .bool(localOnly),
        ])
    }

    func describeJSON() -> DroneControlJSON {
        var propMap: [String: DroneControlJSON] = [:]
        var required: [DroneControlJSON] = []
        for prop in properties {
            propMap[prop.name] = prop.toJSONSchema()
            if prop.required {
                required.append(.string(prop.name))
            }
        }
        let inputSchema: DroneControlJSON = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object(propMap),
            "required": .array(required),
        ])
        return .object([
            "name": .string(name),
            "category": .string(category),
            "summary": .string(summary),
            "streaming": .bool(streaming),
            "local_only": .bool(localOnly),
            "input_schema": inputSchema,
            "output_summary": .string(outputSummary),
            "example_params": .object(exampleParams),
        ])
    }
}

enum DroneControlSchemaRegistry {
    static let methods: [DroneControlMethodSchema] = [
        // MARK: Introspection & Metadata
        DroneControlMethodSchema(
            name: "api.list",
            category: "introspection",
            summary: "List every Control API v2 method supported by this droned binary.",
            localOnly: true,
            outputSummary: "{ methods: [{ name, category, summary, streaming, local_only }], schema_hash }"
        ),
        DroneControlMethodSchema(
            name: "api.describe",
            category: "introspection",
            summary: "Describe a Control API v2 method including its strict JSON Schema (additionalProperties: false).",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "method", type: .string, description: "Method name to describe.", required: true),
            ],
            outputSummary: "{ name, category, summary, streaming, local_only, input_schema, output_summary, example_params }",
            exampleParams: ["method": .string("jobs.run")]
        ),
        DroneControlMethodSchema(
            name: "api.llms",
            category: "introspection",
            summary: "Return live, binary-matched Markdown documentation for LLM coding agents.",
            localOnly: true,
            outputSummary: "{ markdown, api_revision, schema_hash, version }"
        ),
        DroneControlMethodSchema(
            name: "server.version",
            category: "introspection",
            summary: "Report worker version, protocol version, api_revision, schema_hash, and capabilities.",
            localOnly: true,
            outputSummary: "{ version, build, protocol_version, control_version, api_revision, schema_hash, capabilities }"
        ),

        // MARK: Push Event Bus
        DroneControlMethodSchema(
            name: "events.subscribe",
            category: "events",
            summary: "Subscribe to NDJSON DroneEventBus push events with Subscribe-Before-Snapshot semantics.",
            streaming: true,
            localOnly: false,
            properties: [
                DroneSchemaProperty(
                    name: "topics",
                    type: .array,
                    description: "Topic filters (e.g. machine.*, session.*, job.*, pairing.*, *).",
                    itemType: .string
                ),
                DroneSchemaProperty(name: "target", type: .string, description: "Optional target filter (resolved via target.resolve)."),
                DroneSchemaProperty(name: "include_snapshot", type: .boolean, description: "Emit an initial snapshot frame with snapshot_seq (default true)."),
                DroneSchemaProperty(name: "since_seq", type: .integer, description: "Replay retained events with seq > since_seq."),
            ],
            outputSummary: "Stream of NDJSON frames: initial snapshot (snapshot_seq, revision) followed by live events.",
            exampleParams: ["topics": .array([.string("machine.*"), .string("job.*")]), "include_snapshot": .bool(true)]
        ),

        // MARK: Targets & Sessions
        DroneControlMethodSchema(
            name: "target.resolve",
            category: "targets",
            summary: "Resolve one or more target queries via 4-tier fail-closed precedence (full ID -> label -> 1-based index -> >=4 hex suffix).",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "target", type: .string, description: "Single target query."),
                DroneSchemaProperty(name: "targets", type: .array, description: "Multi-target pre-flight all-or-nothing queries.", itemType: .string),
                DroneSchemaProperty(
                    name: "kind",
                    type: .string,
                    description: "Optional kind restriction.",
                    enumValues: ["term", "job", "agent", "pipe", "ws"]
                ),
            ],
            outputSummary: "{ resolved: [TargetDescriptor] }",
            exampleParams: ["target": .string("1")]
        ),
        DroneControlMethodSchema(
            name: "sessions.list",
            category: "sessions",
            summary: "List terminals, jobs, agent sessions, pipes, and workspaces with immutable typed IDs and 1-based indices.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(
                    name: "kind",
                    type: .string,
                    description: "Filter by typed handle kind.",
                    enumValues: ["term", "job", "agent", "pipe", "ws"]
                ),
                DroneSchemaProperty(name: "workspace", type: .string, description: "Optional workspace ID or key filter."),
                DroneSchemaProperty(name: "include_finished", type: .boolean, description: "Include exited/closed/completed targets."),
            ],
            outputSummary: "{ sessions: [TargetDescriptor], revision }"
        ),
        DroneControlMethodSchema(
            name: "sessions.describe",
            category: "sessions",
            summary: "Inspect detailed metadata for a single resolved target.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "target", type: .string, description: "Target query resolved via target.resolve.", required: true),
            ],
            outputSummary: "{ target: TargetDescriptor, details: {...} }",
            exampleParams: ["target": .string("1")]
        ),
        DroneControlMethodSchema(
            name: "sessions.label",
            category: "sessions",
            summary: "Assign or update the mutable label on a session or job target.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "target", type: .string, description: "Target query.", required: true),
                DroneSchemaProperty(name: "label", type: .string, description: "New human-readable label (1-64 chars).", required: true),
            ],
            outputSummary: "{ target_id, label, revision }"
        ),
        DroneControlMethodSchema(
            name: "sessions.close",
            category: "sessions",
            summary: "Close or cancel one or more targets after pre-flight all-or-nothing resolution.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "target", type: .string, description: "Single target query."),
                DroneSchemaProperty(name: "targets", type: .array, description: "Multiple targets resolved all-or-nothing before closing.", itemType: .string),
            ],
            outputSummary: "{ closed: [String] }"
        ),

        // MARK: Execution & Waiting
        DroneControlMethodSchema(
            name: "jobs.run",
            category: "execution",
            summary: "Execute a command shell-free (--shell=none default via DroneJobEngine) or in an opt-in raw PTY (--pty/--keep-open).",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "argv", type: .array, description: "Executable path/name and arguments (never passed to /bin/sh -c when shell=none).", required: true, itemType: .string),
                DroneSchemaProperty(name: "workspace", type: .string, description: "Workspace ID or key (defaults to default workspace)."),
                DroneSchemaProperty(name: "cwd", type: .string, description: "Relative working directory within the workspace."),
                DroneSchemaProperty(name: "label", type: .string, description: "Optional mutable label for the created job or terminal."),
                DroneSchemaProperty(name: "pty", type: .boolean, description: "Opt-in raw PTY execution instead of pipe-backed DroneJobEngine."),
                DroneSchemaProperty(
                    name: "shell",
                    type: .string,
                    description: "Shell mode (default: none).",
                    enumValues: ["none", "sh", "zsh", "bash"]
                ),
                DroneSchemaProperty(name: "keep_open", type: .boolean, description: "Keep PTY target inspectable after child exit."),
                DroneSchemaProperty(name: "env", type: .object, description: "Non-secret environment variables (rejects secret refs and loader vars)."),
                DroneSchemaProperty(name: "env_ref", type: .object, description: "Keychain secret references mapping ENV_NAME -> secret_ref_name."),
                DroneSchemaProperty(name: "timeout_ms", type: .integer, description: "Execution timeout in milliseconds."),
                DroneSchemaProperty(name: "cols", type: .integer, description: "PTY columns when pty=true."),
                DroneSchemaProperty(name: "rows", type: .integer, description: "PTY rows when pty=true."),
            ],
            outputSummary: "{ target_id, kind, state, workspace, label?, seq, revision }",
            exampleParams: ["argv": .array([.string("/usr/bin/env")]), "shell": .string("none")]
        ),
        DroneControlMethodSchema(
            name: "jobs.wait",
            category: "execution",
            summary: "Block on DroneEventBus push events (zero polling) until target(s) reach a terminal state.",
            streaming: true,
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "target", type: .string, description: "Single target query."),
                DroneSchemaProperty(name: "targets", type: .array, description: "Multiple targets resolved pre-flight all-or-nothing.", itemType: .string),
                DroneSchemaProperty(name: "timeout_ms", type: .integer, description: "Maximum wait duration in milliseconds."),
            ],
            outputSummary: "{ results: [{ target_id, state, exit_code?, signal?, failure_code? }] }"
        ),

        // MARK: Terminal Capture & Atomic Send
        DroneControlMethodSchema(
            name: "terminal.capture",
            category: "terminal",
            summary: "Capture viewport or scrollback in text|vt|html with --trim, --unwrap, alt-screen awareness, and guaranteed secret scrubbing.",
            streaming: true,
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "target", type: .string, description: "Target terminal/job/agent query.", required: true),
                DroneSchemaProperty(
                    name: "format",
                    type: .string,
                    description: "Output format (default text).",
                    enumValues: ["text", "vt", "html"]
                ),
                DroneSchemaProperty(name: "trim", type: .boolean, description: "Strip trailing spaces and trailing blank rows."),
                DroneSchemaProperty(name: "unwrap", type: .boolean, description: "Rejoin soft-wrapped lines."),
                DroneSchemaProperty(name: "viewport", type: .boolean, description: "Capture only the current visible viewport."),
                DroneSchemaProperty(name: "lines", type: .integer, description: "Capture up to the last N lines."),
                DroneSchemaProperty(name: "from_offset", type: .integer, description: "Capture bytes starting from scrollback byte offset."),
                DroneSchemaProperty(name: "follow", type: .boolean, description: "Stream subsequent scrubbed output chunks as NDJSON."),
            ],
            outputSummary: "{ target_id, format, content, alt_screen, columns, rows, offset, truncated }"
        ),
        DroneControlMethodSchema(
            name: "terminal.send",
            category: "terminal",
            summary: "Deliver multi-part paste/text/key input atomically in a single server-side PTY write without bracketed-paste submit races.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "target", type: .string, description: "Target terminal/agent query.", required: true),
                DroneSchemaProperty(name: "parts", type: .array, description: "Ordered parts: [{ paste } | { text } | { key }].", required: true, itemType: .object),
            ],
            outputSummary: "{ target_id, bytes_written, bracketed_paste }",
            exampleParams: [
                "target": .string("1"),
                "parts": .array([.object(["paste": .string("echo hello")]), .object(["key": .string("enter")])]),
            ]
        ),
        DroneControlMethodSchema(
            name: "terminal.send_key",
            category: "terminal",
            summary: "Deliver structured named keys (enter, tab, escape, ctrl+c, up/down/left/right, f1-f12, etc.) safely to a terminal.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "target", type: .string, description: "Target terminal/agent query.", required: true),
                DroneSchemaProperty(name: "keys", type: .array, description: "Named key tokens to send.", required: true, itemType: .string),
                DroneSchemaProperty(name: "repeat", type: .integer, description: "Repeat count (1-100, default 1)."),
            ],
            outputSummary: "{ target_id, keys_sent, bytes_written }"
        ),

        // MARK: Machine & Local Owner Administration (Local-Socket-Only)
        DroneControlMethodSchema(
            name: "machine.status",
            category: "machine",
            summary: "Read current daemon health, machine status, controllers, approvals, activity, and bootstrap state.",
            localOnly: true,
            outputSummary: "{ version, protocol_version, pid, execution_enabled, paired, machine_status, drain_requested, ... }"
        ),
        DroneControlMethodSchema(
            name: "machine.drain",
            category: "machine",
            summary: "Pause new work on this worker and optionally block on DroneEventBus until active work finishes.",
            streaming: true,
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "wait", type: .boolean, description: "Wait on DroneEventBus until machine_status reaches draining."),
                DroneSchemaProperty(name: "timeout_ms", type: .integer, description: "Optional wait timeout in milliseconds."),
            ],
            outputSummary: "{ machine_status, drain_requested, active_job_id }"
        ),
        DroneControlMethodSchema(
            name: "machine.resume",
            category: "machine",
            summary: "Clear maintenance drain and resume accepting work.",
            localOnly: true,
            outputSummary: "{ machine_status, drain_requested }"
        ),
        DroneControlMethodSchema(
            name: "machine.bench",
            category: "machine",
            summary: "Run a local loopback throughput/latency benchmark and update the benchmark cache.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "bytes", type: .integer, description: "Optional probe byte count (1..67108864)."),
            ],
            outputSummary: "{ latency_ms, throughput_mbps, link_class, measured_at, expires_at, probe_bytes }"
        ),
        DroneControlMethodSchema(
            name: "controllers.list",
            category: "admin",
            summary: "List connected controllers, pairing approvals, and pairing progress.",
            localOnly: true,
            outputSummary: "{ controllers, approvals, pairing_progress }"
        ),
        DroneControlMethodSchema(
            name: "controllers.approve",
            category: "admin",
            summary: "Approve a pending pairing request with optional initial permission grants.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "request_id", type: .string, description: "Pending pairing request UUID.", required: true),
                DroneSchemaProperty(name: "permissions", type: .array, description: "Initial permissions to grant upon connect.", itemType: .string),
            ],
            outputSummary: "{ approved: true, request_id }"
        ),
        DroneControlMethodSchema(
            name: "controllers.reject",
            category: "admin",
            summary: "Reject a pending pairing request.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "request_id", type: .string, description: "Pending pairing request UUID.", required: true),
            ],
            outputSummary: "{ rejected: true, request_id }"
        ),
        DroneControlMethodSchema(
            name: "controllers.grant",
            category: "admin",
            summary: "Grant capabilities to a paired controller.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "controller_id", type: .string, description: "Controller UUID.", required: true),
                DroneSchemaProperty(name: "permissions", type: .array, description: "Permission names.", required: true, itemType: .string),
            ],
            outputSummary: "{ granted: true, controller_id, permissions }"
        ),
        DroneControlMethodSchema(
            name: "controllers.revoke_grants",
            category: "admin",
            summary: "Revoke specific capabilities from a paired controller.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "controller_id", type: .string, description: "Controller UUID.", required: true),
                DroneSchemaProperty(name: "permissions", type: .array, description: "Permission names to revoke.", required: true, itemType: .string),
            ],
            outputSummary: "{ revoked_grants: true, controller_id, permissions }"
        ),
        DroneControlMethodSchema(
            name: "controllers.grant_tools",
            category: "admin",
            summary: "Mint a short-lived tool lease for a paired controller.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "controller_id", type: .string, description: "Controller UUID.", required: true),
                DroneSchemaProperty(name: "workspace_id", type: .string, description: "Workspace UUID.", required: true),
                DroneSchemaProperty(name: "permissions", type: .array, description: "Tool permissions (files,jobs,git,agent).", required: true, itemType: .string),
                DroneSchemaProperty(name: "lifetime_seconds", type: .integer, description: "Lease lifetime in seconds.", required: true),
            ],
            outputSummary: "{ tool_lease: DroneControlToolLease }"
        ),
        DroneControlMethodSchema(
            name: "controllers.revoke",
            category: "admin",
            summary: "Revoke a paired controller and optionally revoke stored Keychain secrets.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "controller_id", type: .string, description: "Controller UUID.", required: true),
                DroneSchemaProperty(name: "revoke_secrets", type: .boolean, description: "Also revoke Keychain secrets."),
            ],
            outputSummary: "{ revoked: true, controller_id, revoked_secret_count }"
        ),
        DroneControlMethodSchema(
            name: "controllers.reload_trusted",
            category: "admin",
            summary: "Reload trusted-controllers.json and apply changes to the running worker.",
            localOnly: true,
            outputSummary: "{ reloaded: true }"
        ),
        DroneControlMethodSchema(
            name: "secrets.list",
            category: "secrets",
            summary: "List registered Keychain secret reference metadata (never plaintext values).",
            localOnly: true,
            outputSummary: "{ references: [DroneSecretReferenceMetadata], count }"
        ),
        DroneControlMethodSchema(
            name: "secrets.register",
            category: "secrets",
            summary: "Register a Keychain secret reference name in secret-refs.json.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "name", type: .string, description: "Secret reference name.", required: true),
            ],
            outputSummary: "{ registered: true, name }"
        ),
        DroneControlMethodSchema(
            name: "secrets.remove",
            category: "secrets",
            summary: "Delete a Keychain secret and remove its metadata reference.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "name", type: .string, description: "Secret reference name.", required: true),
            ],
            outputSummary: "{ removed: true, name }"
        ),
        DroneControlMethodSchema(
            name: "secrets.verify",
            category: "secrets",
            summary: "Verify one or all Keychain secret references are readable.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "name", type: .string, description: "Optional single secret reference name."),
            ],
            outputSummary: "{ verified: Bool, count }"
        ),
        DroneControlMethodSchema(
            name: "secrets.revoke",
            category: "secrets",
            summary: "Revoke one or all Keychain secrets.",
            localOnly: true,
            properties: [
                DroneSchemaProperty(name: "name", type: .string, description: "Optional single secret reference name."),
            ],
            outputSummary: "{ revoked: true }"
        ),
    ]

    static let methodsByName: [String: DroneControlMethodSchema] = {
        Dictionary(uniqueKeysWithValues: methods.map { ($0.name, $0) })
    }()

    static let methodNames: [String] = methods.map(\.name)

    static let schemaHash: String = {
        let canonical = DroneControlJSON.array(methods.map { $0.describeJSON() }).renderedData(pretty: false)
        let digest = SHA256.hash(data: canonical)
        return digest.map { String(format: "%02x", $0) }.joined()
    }()

    static func method(named name: String) -> DroneControlMethodSchema? {
        methodsByName[name]
    }

    static func validate(
        method name: String,
        params: [String: DroneControlJSON]?
    ) throws -> DroneControlMethodSchema {
        guard let schema = methodsByName[name] else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.unknownMethod,
                message: "Unknown Control API v2 method '\(name)'.",
                retryable: false,
                didYouMean: DroneStringSuggestions.didYouMean(for: name, candidates: methodNames)
            ))
        }
        let provided = params ?? [:]
        let propertyByName = Dictionary(uniqueKeysWithValues: schema.properties.map { ($0.name, $0) })

        // additionalProperties: false — reject every unknown property with did_you_mean.
        for key in provided.keys.sorted() where propertyByName[key] == nil {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "Unknown property '\(key)' for method '\(name)' (additionalProperties: false).",
                retryable: false,
                didYouMean: DroneStringSuggestions.didYouMean(for: key, candidates: schema.propertyNames)
            ))
        }

        // Verify required fields and types.
        for prop in schema.properties {
            guard let value = provided[prop.name] else {
                if prop.required {
                    throw DroneControlV2Error.remote(DroneControlErrorDetail(
                        code: DroneControlErrorCode.invalidParams,
                        message: "Missing required property '\(prop.name)' for method '\(name)'.",
                        retryable: false
                    ))
                }
                continue
            }
            if case .null = value, !prop.required { continue }
            try validateValue(value, against: prop, method: name)
        }
        return schema
    }

    private static func validateValue(
        _ value: DroneControlJSON,
        against prop: DroneSchemaProperty,
        method: String
    ) throws {
        let valid: Bool = switch prop.type {
        case .string: value.stringValue != nil
        case .integer: value.int64Value != nil
        case .number: value.doubleValue != nil
        case .boolean: value.boolValue != nil
        case .array: value.arrayValue != nil
        case .object: value.objectValue != nil
        }
        guard valid else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "Property '\(prop.name)' for '\(method)' must be of type \(prop.type.rawValue).",
                retryable: false
            ))
        }
        if let enumValues = prop.enumValues, let stringValue = value.stringValue,
           !enumValues.contains(stringValue) {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "Invalid value '\(stringValue)' for '\(prop.name)'; expected one of: \(enumValues.joined(separator: ", ")).",
                retryable: false,
                didYouMean: DroneStringSuggestions.didYouMean(for: stringValue, candidates: enumValues)
            ))
        }
        if prop.type == .array, let itemType = prop.itemType, let items = value.arrayValue {
            for item in items {
                let itemValid: Bool = switch itemType {
                case .string: item.stringValue != nil
                case .integer: item.int64Value != nil
                case .number: item.doubleValue != nil
                case .boolean: item.boolValue != nil
                case .array: item.arrayValue != nil
                case .object: item.objectValue != nil
                }
                guard itemValid else {
                    throw DroneControlV2Error.remote(DroneControlErrorDetail(
                        code: DroneControlErrorCode.invalidParams,
                        message: "Elements of '\(prop.name)' for '\(method)' must be of type \(itemType.rawValue).",
                        retryable: false
                    ))
                }
            }
        }
    }

    static func serverVersionJSON() -> DroneControlJSON {
        .object([
            "version": .string(DroneVersion.marketing),
            "build": .string(DroneVersion.build),
            "protocol_version": .int(Int64(DroneVersion.protocolVersion)),
            "control_version": .int(Int64(DroneVersion.controlV2)),
            "api_revision": .string(DroneVersion.controlAPIRevision),
            "schema_hash": .string(schemaHash),
            "capabilities": .array(DroneVersion.controlV2Capabilities.map { .string($0) }),
        ])
    }

    static func apiListJSON() -> DroneControlJSON {
        .object([
            "methods": .array(methods.map { $0.summaryJSON() }),
            "api_revision": .string(DroneVersion.controlAPIRevision),
            "schema_hash": .string(schemaHash),
        ])
    }

    static func apiDescribeJSON(method name: String) throws -> DroneControlJSON {
        guard let schema = methodsByName[name] else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.unknownMethod,
                message: "Unknown Control API v2 method '\(name)'.",
                retryable: false,
                didYouMean: DroneStringSuggestions.didYouMean(for: name, candidates: methodNames)
            ))
        }
        return schema.describeJSON()
    }

    /// Generates live, binary-matched Markdown documentation directly from the compiled schema registry.
    static func renderLLMsMarkdown() -> String {
        var lines: [String] = [
            "# drone — Self-Describing Control API v2 & Agent Guide",
            "",
            "- **Binary version**: `\(DroneVersion.marketing)` (`build \(DroneVersion.build)`)",
            "- **Control API**: `v\(DroneVersion.controlV2)` (`api_revision: \(DroneVersion.controlAPIRevision)`)",
            "- **Schema hash**: `\(schemaHash)`",
            "- **Capabilities**: `\(DroneVersion.controlV2Capabilities.joined(separator: ", "))`",
            "",
            "## Turn-0 Environment",
            "",
            "Drone-backed and Pilot-hosted terminals inject these variables automatically at turn 0:",
            "- `DRONE_SESSION`: immutable typed handle of the current terminal (`term:<uuid>`)",
            "- `DRONE_WORKSPACE`: active workspace key or UUID",
            "- `DRONE_HOST`: display name / host identifier of this worker",
            "- `DRONE_BIN_DIR`: version-pinned directory prepended to `PATH` so `drone` always matches `droned`",
            "",
            "## Universal CLI Conventions & Semantic Exit Codes",
            "",
            "- `--json`: structured JSON output (2-space pretty on TTY, compact single-line when piped)",
            "- `-q` / `--quiet`: minimal machine-friendly output",
            "- `<subcommand> --help`: detailed per-subcommand usage",
            "- Exit codes: `0` success, `1` operational error, `2` usage/validation/unhealthy, `3` target not found or ambiguous, `4` timeout, `130` interrupted (`SIGINT`)",
            "",
            "## Immutable Typed Targets & 4-Tier Resolution (`target.resolve`)",
            "",
            "Targets use immutable typed prefixes: `term:<uuid>`, `job:<uuid>`, `agent:<uuid>`, `pipe:<uuid>`, `ws:<id>`.",
            "Every target query resolves fail-closed in strict 4-tier precedence (exit `3` on miss or ambiguity):",
            "1. Exact full typed ID (e.g. `term:<uuid>`)",
            "2. Case-insensitive mutable `--label`",
            "3. 1-based index from `drone sessions`",
            "4. `>=4`-character hex suffix of the target UUID",
            "Multi-target commands resolve all targets pre-flight all-or-nothing before mutating any state.",
            "",
            "## Compositional Agent Workflows",
            "",
            "```sh",
            "drone sessions --json",
            "drone run --wait --json -- /usr/bin/swift test",
            "drone run --pty --keep-open --label dev -- /bin/zsh",
            "drone capture dev --format text --trim --unwrap --viewport",
            "drone send dev --submit 'echo ready'",
            "drone send-key dev ctrl+c",
            "drone wait job:<uuid> --timeout 60s --json",
            "drone events --topic job.* --topic machine.* --json",
            "drone drain --wait --json",
            "drone doctor --json",
            "```",
            "",
            "## Security & Secret Boundaries",
            "",
            "- `drone run -- <argv...>` executes shell-free by default (`--shell=none`); pass `--shell=sh|zsh|bash` only when shell expansion is explicitly required.",
            "- Plain `--env KEY=VAL` is for non-secret variables only and rejects secret references (`keychain:`, `secret:`, `ref:`) and loader/injection variables (`DYLD_*`, `LD_*`, `BASH_ENV`, etc.).",
            "- Use `--env-ref KEY=SECRET_REF` to inject macOS Keychain secrets server-side; all `drone capture` and job outputs are scrubbed via `DroneStreamingSecretScrubber` before emission.",
            "- Admin, pairing, grant/revoke, secret metadata, execution, and capture verbs are strictly local-socket-only (same-UID `getpeereid`, `0700` dir, `0600` socket) and fail closed over Noise IK TCP.",
            "",
            "## Live Control API v2 Methods (`additionalProperties: false`)",
            "",
            "| Method | Category | Streaming | Local-Only | Summary |",
            "| --- | --- | --- | --- | --- |",
        ]
        for method in methods {
            lines.append(
                "| `\(method.name)` | \(method.category) | \(method.streaming ? "yes" : "no") | \(method.localOnly ? "yes" : "no") | \(method.summary) |"
            )
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}
