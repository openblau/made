import Darwin
import Foundation

// MARK: - Semantic Exit Codes, SIGINT Handling & Output Formatting

enum DroneCLIExitCode {
    static let ok: Int32 = 0
    static let error: Int32 = 1
    static let usage: Int32 = 2
    static let targetNotFound: Int32 = 3
    static let timeout: Int32 = 4
    static let interrupted: Int32 = 130

    static func forControlError(_ detail: DroneControlErrorDetail) -> Int32 {
        switch detail.code {
        case DroneControlErrorCode.targetNotFound, DroneControlErrorCode.targetAmbiguous:
            return targetNotFound
        case DroneControlErrorCode.timeout:
            return timeout
        case DroneControlErrorCode.invalidParams,
             DroneControlErrorCode.unknownMethod,
             DroneControlErrorCode.invalidTopic,
             DroneControlErrorCode.invalidFrame,
             DroneControlErrorCode.secretReferenceRejected:
            return usage
        case "interrupted":
            return interrupted
        default:
            return error
        }
    }

    static func childExitCode(exitCode: Int32?, signal: Int32?) -> Int32 {
        if let signal, signal > 0 {
            return Int32((128 + Int(signal)) & 0xFF)
        }
        if let exitCode {
            let mod = Int(exitCode) % 256
            return Int32(mod < 0 ? mod + 256 : mod)
        }
        return error
    }
}

private nonisolated(unsafe) var droneCLIInterruptedFlag: sig_atomic_t = 0

private func droneCLISIGINTHandler(_: Int32) {
    droneCLIInterruptedFlag = 1
}

enum DroneCLISignalGuard {
    static func installSIGINTHandler() {
        droneCLIInterruptedFlag = 0
        var action = sigaction()
        action.__sigaction_u.__sa_handler = droneCLISIGINTHandler
        sigemptyset(&action.sa_mask)
        action.sa_flags = 0
        _ = sigaction(SIGINT, &action, nil)
    }

    static func resetForTesting() {
        droneCLIInterruptedFlag = 0
    }

    static func triggerForTesting() {
        droneCLIInterruptedFlag = 1
    }

    static var isInterrupted: Bool {
        droneCLIInterruptedFlag != 0
    }
}

/// Output router supporting universal `--json` (2-space pretty on TTY, compact
/// single-line when piped), `-q/--quiet`, and per-event stdout flushing.
final class DroneCLIOutput: @unchecked Sendable {
    let jsonMode: Bool
    let quiet: Bool
    let isTTY: Bool
    private let writeStdout: @Sendable (Data) -> Void
    private let writeStderr: @Sendable (Data) -> Void

    init(
        jsonMode: Bool = false,
        quiet: Bool = false,
        isTTY: Bool = isatty(STDOUT_FILENO) != 0,
        writeStdout: @escaping @Sendable (Data) -> Void = { data in
            FileHandle.standardOutput.write(data)
            fflush(stdout)
        },
        writeStderr: @escaping @Sendable (Data) -> Void = { data in
            FileHandle.standardError.write(data)
            fflush(stderr)
        }
    ) {
        self.jsonMode = jsonMode
        self.quiet = quiet
        self.isTTY = isTTY
        self.writeStdout = writeStdout
        self.writeStderr = writeStderr
    }

    func withFlags(jsonMode: Bool, quiet: Bool) -> DroneCLIOutput {
        DroneCLIOutput(
            jsonMode: jsonMode,
            quiet: quiet,
            isTTY: isTTY,
            writeStdout: writeStdout,
            writeStderr: writeStderr
        )
    }

    func printLine(_ text: String) {
        writeStdout(Data((text + "\n").utf8))
    }

    func printRaw(_ text: String) {
        writeStdout(Data(text.utf8))
    }

    func printJSON(_ value: DroneControlJSON, forceCompact: Bool = false) {
        let pretty = forceCompact ? false : isTTY
        printLine(value.renderedString(pretty: pretty))
    }

    func printEncodableJSON<T: Encodable>(_ value: T, forceCompact: Bool = false) throws {
        let json = try DroneControlJSON.fromEncodable(value)
        printJSON(json, forceCompact: forceCompact)
    }

    func writeErrorLine(_ text: String) {
        writeStderr(Data((text + "\n").utf8))
    }

    func writeErrorEnvelope(_ detail: DroneControlErrorDetail) {
        if jsonMode {
            let envelope = DroneControlErrorEnvelope(error: detail)
            if let rendered = try? DroneControlJSON.renderEncodable(envelope, pretty: isTTY) {
                writeErrorLine(rendered)
                return
            }
        }
        var message = "drone: \(detail.message)"
        if let suggestions = detail.didYouMean, !suggestions.isEmpty {
            message += " (did you mean: \(suggestions.joined(separator: ", "))?)"
        }
        writeErrorLine(message)
    }
}

// MARK: - Global Option Parsing & Per-Subcommand Help

struct DroneCLIGlobalOptions {
    var json = false
    var quiet = false
    var help = false
    var command: String?
    var subcommandArguments: [String] = []

    /// Extracts universal `--json`, `-q`/`--quiet`, and `-h`/`--help` flags anywhere
    /// BEFORE a `--` separator (preserving every token after `--` verbatim).
    static func parse(_ arguments: [String]) -> DroneCLIGlobalOptions {
        var opts = DroneCLIGlobalOptions()
        var remaining: [String] = []
        var sawDoubleDash = false

        for arg in arguments {
            if sawDoubleDash {
                remaining.append(arg)
                continue
            }
            if arg == "--" {
                sawDoubleDash = true
                remaining.append(arg)
                continue
            }
            switch arg {
            case "--json":
                opts.json = true
            case "-q", "--quiet":
                opts.quiet = true
            case "-h", "--help":
                opts.help = true
            default:
                remaining.append(arg)
            }
        }

        if let first = remaining.first, first != "--" {
            if first == "help" {
                opts.help = true
                if remaining.count >= 2 {
                    opts.command = remaining[1]
                    opts.subcommandArguments = Array(remaining.dropFirst(2))
                }
            } else {
                opts.command = first
                opts.subcommandArguments = Array(remaining.dropFirst())
            }
        }
        return opts
    }
}

enum DroneCLIHelpCatalog {
    static let rootUsage = """
    usage: drone [--json] [-q|--quiet] <command> [options]

    Compositional agent & execution commands:
      api <list|describe|llms|call>    Inspect live schema, LLM docs, or invoke Control API v2
      events [--topic T]... [--for X]  Stream NDJSON push events (zero polling)
      sessions [--kind K] [--all]      List typed handles (term:/job:/agent:/pipe:/ws:)
      describe <target>                Inspect a resolved target (4-tier fail-closed)
      label <target> <name>            Assign or update mutable label on a target
      close <target...>                Pre-flight all-or-nothing close/cancel of targets
      run [options] -- <argv...>       Run shell-free (--shell=none default) or opt-in --pty
      wait <target...> [--timeout D]   Block on DroneEventBus push events until done
      capture <target> [options]       Capture viewport/scrollback (text|vt|html, scrubbed)
      send <target> [--submit] [TEXT]  Atomic multi-part paste + Enter (no paste races)
      send-key <target> <key...>       Send structured named keys (enter, ctrl+c, up, ...)

    Worker lifecycle & administration:
      setup | install | uninstall | start | stop | restart | status | doctor
      drain [--wait] [--timeout D] | resume
      pair | pairings | enroll | trust | untrust | trusted | controllers
      approve | reject | grant | revoke-grants | grant-tools | revoke | secrets | version

    Universal flags: --json (2-space pretty on TTY, compact when piped), -q/--quiet, --help
    Exit codes: 0 ok, 1 error, 2 usage/unhealthy, 3 target not found/ambiguous, 4 timeout, 130 SIGINT
    """

    static func help(for command: String?) -> String {
        guard let command else { return rootUsage }
        switch command {
        case "api":
            return """
            usage: drone api list [--json]
                   drone api describe <method> [--json]
                   drone api llms [--json]
                   drone api call <method> [JSON|@file|-] [--stream] [--json]
            Inspect live Control API v2 schemas from droned or invoke any method directly.
            """
        case "events":
            return """
            usage: drone events [--topic <pattern>]... [--for <target>] [--since <seq>] [--no-snapshot] [--json]
            Stream per-event-flushed NDJSON push events from DroneEventBus (Ctrl+C exits 130).
            """
        case "sessions":
            return """
            usage: drone sessions [--kind term|job|agent|pipe|ws] [--workspace <ws>] [--all] [--json]
            List active sessions, jobs, agents, pipes, and workspaces with typed IDs and 1-based indices.
            """
        case "describe":
            return """
            usage: drone describe <target> [--json]
            Resolve a target via 4-tier fail-closed lookup (ID -> label -> index -> >=4 hex suffix) and show details.
            """
        case "label":
            return """
            usage: drone label <target> <label> [--json]
            Assign or update a mutable label on a resolved target.
            """
        case "close":
            return """
            usage: drone close <target...> [--json]
            Pre-flight all-or-nothing resolve and close/cancel one or more targets.
            """
        case "run":
            return """
            usage: drone run [--workspace <ws>] [--cwd <relpath>] [--label <name>]
                             [--pty] [--shell=none|sh|zsh|bash] [--keep-open]
                             [--env KEY=VAL]... [--env-ref KEY=SECRET]...
                             [--timeout <duration>] [--wait] [--json] -- <argv...>
            Execute a command shell-free by default (--shell=none via DroneJobEngine).
            With --wait --json, prints creation JSON immediately before blocking and returns child exit code mod 256.
            """
        case "wait":
            return """
            usage: drone wait <target...> [--timeout <duration>] [--json]
            Pre-flight all-or-nothing resolve targets and block purely on DroneEventBus push events (zero polling).
            """
        case "drain":
            return """
            usage: drone drain [--wait] [--timeout <duration>] [--json]
            Pause new work on this worker; with --wait, block on DroneEventBus until active work finishes.
            """
        case "capture":
            return """
            usage: drone capture <target> [--format text|vt|html] [--trim] [--unwrap]
                                 [--viewport | --lines <N> | --from-offset <N>] [--follow] [--json]
            Capture viewport or scrollback with secret scrubbing guaranteed via DroneStreamingSecretScrubber.
            """
        case "send":
            return """
            usage: drone send <target> [--submit] [TEXT] [--json]
            Deliver multi-line text (+ Enter with --submit) atomically in one server-side write.
            When TEXT is omitted and stdin is piped, reads stdin stripping at most one trailing newline.
            """
        case "send-key":
            return """
            usage: drone send-key <target> <key...> [--repeat <N>] [--json]
            Send structured named keys (enter, tab, escape, ctrl+c, up, down, left, right, f1-f12, ...).
            """
        case "doctor":
            return """
            usage: drone doctor [--skip-brew-check | --brewfile <path>] [--json]
                   drone doctor --bench [--local | --host <host> [--port <port>]] [--bytes <n>] [--json]
            Inspect worker health, control socket, exact permission paths/modes, signatures, logs, and optional bootstrap.
            """
        case "status":
            return """
            usage: drone status [--json]
            Show worker operational state, machine status, version, listener, and workspace summary.
            """
        default:
            return rootUsage
        }
    }
}

// MARK: - Duration Parsing & Compositional CLI Commands

enum DroneDurationParser {
    /// Parses `<n>ms`, `<n>s`, `<n>m`, `<n>h`, or bare numeric seconds into milliseconds.
    static func parseMilliseconds(_ raw: String) throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
        let multiplier: Double
        let numberPart: String
        if trimmed.hasSuffix("ms") {
            multiplier = 1
            numberPart = String(trimmed.dropLast(2))
        } else if trimmed.hasSuffix("s") {
            multiplier = 1_000
            numberPart = String(trimmed.dropLast(1))
        } else if trimmed.hasSuffix("m") {
            multiplier = 60_000
            numberPart = String(trimmed.dropLast(1))
        } else if trimmed.hasSuffix("h") {
            multiplier = 3_600_000
            numberPart = String(trimmed.dropLast(1))
        } else {
            multiplier = 1_000
            numberPart = trimmed
        }
        guard let value = Double(numberPart), value.isFinite, value > 0 else {
            throw DroneCLIUsageError.unexpectedArguments
        }
        let ms = Int((value * multiplier).rounded())
        guard ms >= 1, ms <= 86_400_000 else { throw DroneCLIUsageError.unexpectedArguments }
        return ms
    }
}

extension DroneCLI {
    // MARK: - `drone api <list|describe|llms|call>`

    func runAPICommand(
        _ args: [String],
        output: DroneCLIOutput,
        stdinProvider: (() throws -> Data)? = nil
    ) throws {
        guard let sub = args.first else { throw DroneCLIUsageError.unexpectedArguments }
        let tail = Array(args.dropFirst())
        let client = DroneControlV2Client(paths: paths)
        switch sub {
        case "list":
            guard tail.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
            let result: DroneControlJSON
            if let resp = try? client.call(method: "api.list"), let r = resp.result {
                result = r
            } else {
                result = DroneControlSchemaRegistry.apiListJSON()
            }
            if output.jsonMode {
                output.printJSON(result)
            } else {
                for method in result["methods"]?.arrayValue ?? [] {
                    let name = method["name"]?.stringValue ?? ""
                    let summary = method["summary"]?.stringValue ?? ""
                    output.printLine(output.quiet ? name : "\(name)\t\(summary)")
                }
            }

        case "describe":
            guard tail.count == 1 else { throw DroneCLIUsageError.unexpectedArguments }
            let methodName = tail[0]
            let result: DroneControlJSON
            do {
                let resp = try client.call(method: "api.describe", params: ["method": .string(methodName)])
                guard let r = resp.result else { throw DroneControlV2Error.invalidResponse }
                result = r
            } catch DroneControlV2Error.daemonUnavailable {
                result = try DroneControlSchemaRegistry.apiDescribeJSON(method: methodName)
            }
            output.printJSON(result)

        case "llms":
            guard tail.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
            let result: DroneControlJSON
            if let resp = try? client.call(method: "api.llms"), let r = resp.result {
                result = r
            } else {
                result = .object([
                    "markdown": .string(DroneControlSchemaRegistry.renderLLMsMarkdown()),
                    "api_revision": .string(DroneVersion.controlAPIRevision),
                    "schema_hash": .string(DroneControlSchemaRegistry.schemaHash),
                    "version": .string(DroneVersion.marketing),
                ])
            }
            if output.jsonMode {
                output.printJSON(result)
            } else {
                output.printRaw(result["markdown"]?.stringValue ?? "")
            }

        case "call":
            try runAPICallCommand(tail, client: client, output: output, stdinProvider: stdinProvider)

        default:
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "Unknown 'api' subcommand '\(sub)'.",
                retryable: false,
                didYouMean: DroneStringSuggestions.didYouMean(for: sub, candidates: ["list", "describe", "llms", "call"])
            ))
        }
    }

    private func runAPICallCommand(
        _ args: [String],
        client: DroneControlV2Client,
        output: DroneCLIOutput,
        stdinProvider: (() throws -> Data)?
    ) throws {
        var streamRequested = false
        var positional: [String] = []
        for arg in args {
            if arg == "--stream" {
                streamRequested = true
            } else if arg.hasPrefix("--") {
                throw DroneCLIUsageError.unexpectedArguments
            } else {
                positional.append(arg)
            }
        }
        guard (1 ... 2).contains(positional.count) else {
            throw DroneCLIUsageError.unexpectedArguments
        }
        let method = positional[0]
        let params: [String: DroneControlJSON]?
        if positional.count == 2 {
            params = try loadJSONParams(positional[1], stdinProvider: stdinProvider)
        } else {
            params = nil
        }

        let isStreamingMethod = streamRequested
            || DroneControlSchemaRegistry.method(named: method)?.streaming == true
        if isStreamingMethod && (streamRequested || method == "events.subscribe") {
            try client.streamBlocking(
                method: method,
                params: params,
                shouldStop: { DroneCLISignalGuard.isInterrupted },
                onFrame: { frame in
                    let encoded = try DroneControlJSON.fromEncodable(frame)
                    output.printJSON(encoded, forceCompact: true)
                    return frame.done != true
                }
            )
            return
        }
        let response = try client.call(method: method, params: params)
        let encoded = try DroneControlJSON.fromEncodable(response)
        output.printJSON(encoded)
    }

    private func loadJSONParams(
        _ spec: String,
        stdinProvider: (() throws -> Data)?
    ) throws -> [String: DroneControlJSON] {
        let data: Data
        if spec == "-" {
            if let stdinProvider {
                let raw = try stdinProvider()
                guard raw.count <= DroneControlV2Limits.maxFrameBytes else {
                    throw DroneControlV2Error.frameTooLarge
                }
                data = raw
            } else {
                data = try readBoundedStandardInput(maxBytes: DroneControlV2Limits.maxFrameBytes)
            }
        } else if spec.hasPrefix("@") {
            let path = String(spec.dropFirst())
            guard !path.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
            let url = URL(fileURLWithPath: path)
            guard let loaded = try? Data(contentsOf: url),
                  loaded.count <= DroneControlV2Limits.maxFrameBytes
            else {
                throw DroneCLIError("could not read JSON params file: \(path)", exitCode: DroneCLIExitCode.usage)
            }
            data = loaded
        } else {
            data = Data(spec.utf8)
        }
        guard !data.isEmpty else { return [:] }
        let decoded: DroneControlJSON
        do {
            decoded = try JSONDecoder().decode(DroneControlJSON.self, from: data)
        } catch {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidFrame,
                message: "Invalid JSON params payload.",
                retryable: false
            ))
        }
        guard let object = decoded.objectValue else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "Control API v2 params must be a JSON object.",
                retryable: false
            ))
        }
        return object
    }

    // MARK: - `drone events`

    func runEventsCommand(_ args: [String], output: DroneCLIOutput) throws {
        var topics: [String] = []
        var target: String?
        var sinceSeq: UInt64?
        var includeSnapshot = true
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--topic":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                topics.append(args[index + 1]); index += 2
            case "--for":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                target = args[index + 1]; index += 2
            case "--since":
                guard index + 1 < args.count, let seq = UInt64(args[index + 1]) else {
                    throw DroneCLIUsageError.unexpectedArguments
                }
                sinceSeq = seq; index += 2
            case "--no-snapshot":
                includeSnapshot = false; index += 1
            default:
                if arg.hasPrefix("--topic=") {
                    topics.append(String(arg.dropFirst("--topic=".count))); index += 1
                } else if arg.hasPrefix("--for=") {
                    target = String(arg.dropFirst("--for=".count)); index += 1
                } else if arg.hasPrefix("--since="), let seq = UInt64(String(arg.dropFirst("--since=".count))) {
                    sinceSeq = seq; index += 1
                } else {
                    throw DroneCLIUsageError.unexpectedArguments
                }
            }
        }
        var params: [String: DroneControlJSON] = [
            "include_snapshot": .bool(includeSnapshot),
        ]
        if !topics.isEmpty {
            params["topics"] = .array(topics.map { .string($0) })
        }
        if let target { params["target"] = .string(target) }
        if let sinceSeq { params["since_seq"] = .int(Int64(clamping: sinceSeq)) }

        let client = DroneControlV2Client(paths: paths)
        try client.streamBlocking(
            method: "events.subscribe",
            params: params,
            shouldStop: { DroneCLISignalGuard.isInterrupted },
            onFrame: { frame in
                guard let result = frame.result else { return true }
                if output.jsonMode {
                    output.printJSON(result, forceCompact: true)
                } else if result["type"]?.stringValue == "snapshot" {
                    if !output.quiet {
                        let seq = result["snapshot_seq"]?.int64Value ?? 0
                        let rev = result["revision"]?.int64Value ?? 0
                        output.printLine("snapshot seq=\(seq) rev=\(rev)")
                    }
                } else if let event = result["event"] {
                    let seq = event["seq"]?.int64Value ?? 0
                    let topic = event["topic"]?.stringValue ?? ""
                    let tid = event["target_id"]?.stringValue.map { " target=\($0)" } ?? ""
                    output.printLine("seq=\(seq) topic=\(topic)\(tid)")
                }
                return true
            }
        )
    }

    // MARK: - `drone sessions`, `describe`, `label`, `close`

    func runSessionsCommand(_ args: [String], output: DroneCLIOutput) throws {
        var kind: String?
        var workspace: String?
        var includeFinished = false
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--kind":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                kind = args[index + 1]; index += 2
            case "--workspace":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                workspace = args[index + 1]; index += 2
            case "--all":
                includeFinished = true; index += 1
            default:
                throw DroneCLIUsageError.unexpectedArguments
            }
        }
        var params: [String: DroneControlJSON] = ["include_finished": .bool(includeFinished)]
        if let kind { params["kind"] = .string(kind) }
        if let workspace { params["workspace"] = .string(workspace) }

        let response = try DroneControlV2Client(paths: paths).call(method: "sessions.list", params: params)
        let result = response.result ?? .object(["sessions": .array([])])
        if output.jsonMode {
            output.printJSON(result)
            return
        }
        let sessions = result["sessions"]?.arrayValue ?? []
        for item in sessions {
            let id = item["id"]?.stringValue ?? ""
            if output.quiet {
                output.printLine(id)
            } else {
                let idx = item["index"]?.intValue ?? 0
                let label = item["label"]?.stringValue ?? "-"
                let state = item["state"]?.stringValue ?? ""
                let ws = item["workspace"]?.stringValue ?? "-"
                output.printLine("\(idx)\t\(id)\t\(label)\t\(state)\t\(ws)")
            }
        }
    }

    func runDescribeCommand(_ args: [String], output: DroneCLIOutput) throws {
        guard args.count == 1 else { throw DroneCLIUsageError.unexpectedArguments }
        let response = try DroneControlV2Client(paths: paths).call(
            method: "sessions.describe",
            params: ["target": .string(args[0])]
        )
        let result = response.result ?? .object([:])
        if output.jsonMode {
            output.printJSON(result)
            return
        }
        let target = result["target"]
        output.printLine("id=\(target?["id"]?.stringValue ?? "")")
        output.printLine("kind=\(target?["kind"]?.stringValue ?? "")")
        output.printLine("state=\(target?["state"]?.stringValue ?? "")")
        if let label = target?["label"]?.stringValue { output.printLine("label=\(label)") }
        if let ws = target?["workspace"]?.stringValue { output.printLine("workspace=\(ws)") }
        if let details = result["details"]?.objectValue {
            for key in details.keys.sorted() {
                if let val = details[key] {
                    output.printLine("\(key)=\(val.renderedString(pretty: false))")
                }
            }
        }
    }

    func runLabelCommand(_ args: [String], output: DroneCLIOutput) throws {
        guard args.count == 2 else { throw DroneCLIUsageError.unexpectedArguments }
        let response = try DroneControlV2Client(paths: paths).call(
            method: "sessions.label",
            params: ["target": .string(args[0]), "label": .string(args[1])]
        )
        let result = response.result ?? .object([:])
        if output.jsonMode {
            output.printJSON(result)
        } else if !output.quiet {
            output.printLine("\(result["target_id"]?.stringValue ?? args[0]) label=\(args[1])")
        }
    }

    func runCloseCommand(_ args: [String], output: DroneCLIOutput) throws {
        guard !args.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
        let response = try DroneControlV2Client(paths: paths).call(
            method: "sessions.close",
            params: ["targets": .array(args.map { .string($0) })]
        )
        let result = response.result ?? .object([:])
        if output.jsonMode {
            output.printJSON(result)
        } else if !output.quiet {
            for id in result["closed"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
                output.printLine("closed \(id)")
            }
        }
    }

    // MARK: - `drone run [--wait] [--json] -- <argv...>` & `drone wait`

    func runExecCommand(_ args: [String], output: DroneCLIOutput) throws -> Int32 {
        var workspace: String?
        var cwd: String?
        var label: String?
        var pty = false
        var keepOpen = false
        var shellMode = "none"
        var wait = false
        var timeoutMs: Int?
        var env: [String: DroneControlJSON] = [:]
        var envRef: [String: DroneControlJSON] = [:]
        var argv: [String] = []

        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" {
                argv = Array(args[(index + 1)...])
                break
            }
            switch arg {
            case "--workspace":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                workspace = args[index + 1]; index += 2
            case "--cwd":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                cwd = args[index + 1]; index += 2
            case "--label":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                label = args[index + 1]; index += 2
            case "--pty":
                pty = true; index += 1
            case "--keep-open":
                keepOpen = true; index += 1
            case "--wait":
                wait = true; index += 1
            case "--shell":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                shellMode = args[index + 1]; index += 2
            case "--timeout":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                timeoutMs = try DroneDurationParser.parseMilliseconds(args[index + 1]); index += 2
            case "--env":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                try parseEnvPair(args[index + 1], into: &env, isSecretRef: false); index += 2
            case "--env-ref":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                try parseEnvPair(args[index + 1], into: &envRef, isSecretRef: true); index += 2
            default:
                if arg.hasPrefix("--shell=") {
                    shellMode = String(arg.dropFirst("--shell=".count)); index += 1
                } else if arg.hasPrefix("--timeout=") {
                    timeoutMs = try DroneDurationParser.parseMilliseconds(String(arg.dropFirst("--timeout=".count))); index += 1
                } else if arg.hasPrefix("--workspace=") {
                    workspace = String(arg.dropFirst("--workspace=".count)); index += 1
                } else if arg.hasPrefix("--cwd=") {
                    cwd = String(arg.dropFirst("--cwd=".count)); index += 1
                } else if arg.hasPrefix("--label=") {
                    label = String(arg.dropFirst("--label=".count)); index += 1
                } else if arg.hasPrefix("--env=") {
                    try parseEnvPair(String(arg.dropFirst("--env=".count)), into: &env, isSecretRef: false); index += 1
                } else if arg.hasPrefix("--env-ref=") {
                    try parseEnvPair(String(arg.dropFirst("--env-ref=".count)), into: &envRef, isSecretRef: true); index += 1
                } else if arg.hasPrefix("-") {
                    throw DroneCLIUsageError.unexpectedArguments
                } else {
                    argv = Array(args[index...])
                    index = args.count
                }
            }
        }

        guard !argv.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
        var params: [String: DroneControlJSON] = [
            "argv": .array(argv.map { .string($0) }),
            "shell": .string(shellMode),
            "pty": .bool(pty),
            "keep_open": .bool(keepOpen),
        ]
        if let workspace { params["workspace"] = .string(workspace) }
        if let cwd { params["cwd"] = .string(cwd) }
        if let label { params["label"] = .string(label) }
        if !env.isEmpty { params["env"] = .object(env) }
        if !envRef.isEmpty { params["env_ref"] = .object(envRef) }
        if let timeoutMs { params["timeout_ms"] = .int(Int64(timeoutMs)) }

        let client = DroneControlV2Client(paths: paths)
        let createdResp = try client.call(method: "jobs.run", params: params)
        let createdResult = createdResp.result ?? .object([:])
        let targetID = createdResult["target_id"]?.stringValue ?? ""

        // Print creation JSON immediately BEFORE blocking on --wait!
        if output.jsonMode {
            output.printJSON(createdResult)
        } else if !output.quiet {
            output.printLine(targetID)
        } else if !wait {
            output.printLine(targetID)
        }

        guard wait, !targetID.isEmpty else { return DroneCLIExitCode.ok }

        var waitParams: [String: DroneControlJSON] = ["target": .string(targetID)]
        if let timeoutMs { waitParams["timeout_ms"] = .int(Int64(timeoutMs)) }
        var finalEntry: DroneControlJSON?
        try client.streamBlocking(
            method: "jobs.wait",
            params: waitParams,
            timeout: timeoutMs.map { TimeInterval($0) / 1_000.0 + 5.0 },
            shouldStop: { DroneCLISignalGuard.isInterrupted },
            onFrame: { frame in
                if let results = frame.result?["results"]?.arrayValue, let first = results.first {
                    finalEntry = first
                    return false
                }
                return frame.done != true
            }
        )
        guard let finalEntry else { return DroneCLIExitCode.error }
        if output.jsonMode {
            output.printJSON(finalEntry)
        }
        let exitCode = finalEntry["exit_code"]?.intValue.map { Int32(clamping: $0) }
        let signal = finalEntry["signal"]?.intValue.map { Int32(clamping: $0) }
        let state = finalEntry["state"]?.stringValue ?? ""
        if finalEntry["failure_code"]?.stringValue == "deadlineExceeded" {
            return DroneCLIExitCode.timeout
        }
        if exitCode != nil || signal != nil {
            return DroneCLIExitCode.childExitCode(exitCode: exitCode, signal: signal)
        }
        return state == "completed" || state == "exited" ? DroneCLIExitCode.ok : DroneCLIExitCode.error
    }

    func runWaitCommand(_ args: [String], output: DroneCLIOutput) throws -> Int32 {
        var targets: [String] = []
        var timeoutMs: Int?
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--timeout" {
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                timeoutMs = try DroneDurationParser.parseMilliseconds(args[index + 1]); index += 2
            } else if arg.hasPrefix("--timeout=") {
                timeoutMs = try DroneDurationParser.parseMilliseconds(String(arg.dropFirst("--timeout=".count))); index += 1
            } else if arg.hasPrefix("-") {
                throw DroneCLIUsageError.unexpectedArguments
            } else {
                targets.append(arg); index += 1
            }
        }
        guard !targets.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
        var params: [String: DroneControlJSON] = ["targets": .array(targets.map { .string($0) })]
        if let timeoutMs { params["timeout_ms"] = .int(Int64(timeoutMs)) }

        let client = DroneControlV2Client(paths: paths)
        var resultJSON: DroneControlJSON?
        try client.streamBlocking(
            method: "jobs.wait",
            params: params,
            timeout: timeoutMs.map { TimeInterval($0) / 1_000.0 + 5.0 },
            shouldStop: { DroneCLISignalGuard.isInterrupted },
            onFrame: { frame in
                if let r = frame.result {
                    resultJSON = r
                    return false
                }
                return frame.done != true
            }
        )
        let payload = resultJSON ?? .object(["results": .array([])])
        if output.jsonMode {
            output.printJSON(payload)
        } else if !output.quiet {
            for item in payload["results"]?.arrayValue ?? [] {
                let id = item["id"]?.stringValue ?? item["target_id"]?.stringValue ?? ""
                let state = item["state"]?.stringValue ?? ""
                let code = item["exit_code"]?.intValue.map { " exit_code=\($0)" } ?? ""
                output.printLine("\(id) state=\(state)\(code)")
            }
        }
        return DroneCLIExitCode.ok
    }

    func runDrainV2Command(_ args: [String], output: DroneCLIOutput) throws {
        var wait = false
        var timeoutMs: Int?
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--wait" {
                wait = true; index += 1
            } else if arg == "--timeout" {
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                timeoutMs = try DroneDurationParser.parseMilliseconds(args[index + 1]); index += 2
            } else if arg.hasPrefix("--timeout=") {
                timeoutMs = try DroneDurationParser.parseMilliseconds(String(arg.dropFirst("--timeout=".count))); index += 1
            } else {
                throw DroneCLIUsageError.unexpectedArguments
            }
        }

        var params: [String: DroneControlJSON] = ["wait": .bool(wait)]
        if let timeoutMs { params["timeout_ms"] = .int(Int64(timeoutMs)) }
        let client = DroneControlV2Client(paths: paths)
        var finalResult: DroneControlJSON?
        if wait {
            try client.streamBlocking(
                method: "machine.drain",
                params: params,
                timeout: timeoutMs.map { TimeInterval($0) / 1_000.0 + 5.0 },
                shouldStop: { DroneCLISignalGuard.isInterrupted },
                onFrame: { frame in
                    if let r = frame.result {
                        finalResult = r
                        return false
                    }
                    return frame.done != true
                }
            )
        } else {
            do {
                finalResult = try client.call(method: "machine.drain", params: params).result
            } catch DroneControlV2Error.daemonUnavailable {
                throw DroneControlV2Error.daemonUnavailable
            } catch {
                // Fallback to v1 if speaking to a legacy daemon.
                let v1 = try DroneControlClient(paths: paths, timeout: 10).drain()
                let status = v1.machineStatus ?? .draining
                var obj: [String: DroneControlJSON] = [
                    "machine_status": .string(status.rawValue),
                    "drain_requested": .bool(true),
                ]
                if let jobId = v1.activeJobId { obj["active_job_id"] = .string(jobId) }
                finalResult = .object(obj)
            }
        }
        let result = finalResult ?? .object(["machine_status": .string("draining"), "drain_requested": .bool(true)])
        if output.jsonMode {
            output.printJSON(result)
        } else if !output.quiet {
            output.printLine("machine_status=\(result["machine_status"]?.stringValue ?? "draining")")
            if let jobId = result["active_job_id"]?.stringValue {
                output.printLine("active_job_id=\(jobId)")
            }
            output.printLine("drain_requested=true")
        }
    }

    private func parseEnvPair(
        _ raw: String,
        into dict: inout [String: DroneControlJSON],
        isSecretRef: Bool
    ) throws {
        guard let eq = raw.firstIndex(of: "=") else {
            throw DroneCLIUsageError.unexpectedArguments
        }
        let key = String(raw[..<eq])
        let value = String(raw[raw.index(after: eq)...])
        guard !key.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
        if !isSecretRef {
            if DroneEnvironmentPolicy.looksLikeSecretReferenceValue(value) {
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.secretReferenceRejected,
                    message: "Plain --env rejects secret reference '\(key)'; pass --env-ref \(key)=<secret-name> instead.",
                    retryable: false
                ))
            }
            guard DroneEnvironmentPolicy.isValidEnvironmentVariableIdentifier(key),
                  !DroneEnvironmentPolicy.isAlwaysForbiddenEnvironmentVariableName(key)
            else {
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.invalidParams,
                    message: "Forbidden or invalid environment variable '\(key)'.",
                    retryable: false
                ))
            }
        } else {
            guard DroneKeychainSecretValidation.isValidEnvironmentVariableName(key),
                  DroneKeychainSecretValidation.isValidSecretName(value)
            else {
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.invalidParams,
                    message: "Invalid Keychain secret binding '\(key)=\(value)'.",
                    retryable: false
                ))
            }
        }
        dict[key] = .string(value)
    }

    func readBoundedStandardInput(maxBytes: Int) throws -> Data {
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let n = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(STDIN_FILENO, base, raw.count)
            }
            if n > 0 {
                guard result.count + n <= maxBytes else {
                    throw DroneControlV2Error.frameTooLarge
                }
                result.append(contentsOf: chunk.prefix(n))
            } else if n == 0 {
                return result
            } else if errno == EINTR {
                if DroneCLISignalGuard.isInterrupted { throw DroneControlV2Error.interrupted }
                continue
            } else {
                throw DroneCLIError("failed reading stdin")
            }
        }
    }
}
