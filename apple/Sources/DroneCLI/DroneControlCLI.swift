import Darwin
import Foundation

extension DroneCLI {
    private enum CaptureFinished: Error { case final }

    func runTerminalControl(_ command: String, arguments: [String], client: DroneControlClient) throws {
        if arguments == ["--help"] || arguments == ["-h"] {
            switch command {
            case "capture": print("drone capture TARGET [--format text|vt|html] [--trim] [--unwrap] [--viewport | --lines N | --from-offset N] [--follow] [--json]")
            case "send": print("drone send TARGET [--submit] [--] [TEXT]  (reads stdin when TEXT is omitted)")
            default: print("drone send-key TARGET KEY...")
            }
            return
        }
        guard let target = arguments.first else { throw DroneCLIUsageError.unexpectedArguments }
        var args = Array(arguments.dropFirst())
        let json = args.contains("--json")
        let quiet = args.contains("--quiet") || args.contains("-q")
        if let separator = args.firstIndex(of: "--") {
            args = args[..<separator].filter { !["--json", "--quiet", "-q"].contains($0) } + Array(args[separator...])
        } else { args.removeAll { ["--json", "--quiet", "-q"].contains($0) } }
        var params: [String: DroneJSON] = ["target": .string(target)]
        if command == "capture" {
            var index = 0
            var rangeSpecified = false
            while index < args.count {
                let flag = args[index]
                index += 1
                if ["--lines", "--from-offset", "--viewport"].contains(flag) {
                    guard !rangeSpecified else { throw DroneCLIUsageError.unexpectedArguments }
                    rangeSpecified = true
                }
                switch flag {
                case "--format":
                    guard index < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                    params["format"] = .string(args[index]); index += 1
                case "--lines", "--from-offset":
                    guard index < args.count, let value = Int64(args[index]), value >= 0 else { throw DroneCLIUsageError.unexpectedArguments }
                    params[flag == "--lines" ? "lines" : "offset"] = .integer(value); index += 1
                case "--viewport": break
                case "--trim", "--unwrap", "--follow": params[String(flag.dropFirst(2))] = .bool(true)
                default: throw DroneCLIUsageError.unexpectedArguments
                }
            }
            do {
                try client.callV2(method: "terminal.capture", params: params, streaming: params["follow"] == .bool(true)) { result in
                    if !quiet {
                        if json { try Self.printJSON(result, pretty: isatty(STDOUT_FILENO) != 0) } else if let text = result.fields?["data"]?.text { try FileHandle.standardOutput.write(contentsOf: Data(text.utf8)) }
                    }
                    if result.fields?["final"] == .bool(true) { throw CaptureFinished.final }
                }
            } catch CaptureFinished.final { return }
            return
        }
        var parts: [DroneJSON] = []
        if command == "send-key" {
            guard !args.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
            parts = args.map { .object(["key": .string($0)]) }
        } else {
            let split = args.firstIndex(of: "--") ?? args.endIndex
            let submit = args[..<split].contains("--submit")
            let words = args[..<split].filter { $0 != "--submit" } + (split == args.endIndex ? [] : Array(args.dropFirst(split + 1)))
            guard words.count <= 1 else { throw DroneCLIUsageError.unexpectedArguments }
            var text: String
            if let first = words.first { text = first } else {
                guard isatty(STDIN_FILENO) == 0, let value = String(data: try Self.readParams(.standardInput), encoding: .utf8) else { throw DroneCLIUsageError.unexpectedArguments }
                text = value
                if text.hasSuffix("\r\n") { text.removeLast() } else if text.hasSuffix("\n") { text.removeLast() }
            }
            if !text.isEmpty { parts.append(.object(["paste": .string(text)])) }
            if submit { parts.append(.object(["key": .string("enter")])) }
        }
        params["parts"] = .array(parts)
        try client.callV2(method: "terminal.send", params: params) { result in
            if json && !quiet { try Self.printJSON(result, pretty: isatty(STDOUT_FILENO) != 0) }
        }
    }

    func runTargetCommand(_ command: String, arguments: [String], client: DroneControlClient) throws {
        if arguments.contains("--help") || arguments.contains("-h") {
            let usage = ["resume-records": " [--drone ID|LABEL]", "sessions": "", "describe": " TARGET", "label": " TARGET LABEL", "resolve": " TARGET..."]
            print("drone " + command + (usage[command] ?? "") + " [--json] [--quiet]")
            return
        }
        let quiet = arguments.contains("--quiet") || arguments.contains("-q")
        let args = arguments.filter { !["--quiet", "-q", "--json"].contains($0) }
        let method: String
        let params: [String: DroneJSON]
        switch command {
        case "resume-records" where args.count == 2 && args[0] == "--drone":
            return try remoteResumeRecords(drone: args[1], paths: client.paths, quiet: quiet)
        case "resume-records" where args.isEmpty: method = "resume.records"; params = [:]
        case "config" where args == ["check"]: method = "config.check"; params = [:]
        case "sessions" where args.isEmpty: method = "target.list"; params = [:]
        case "describe" where args.count == 1: method = "target.describe"; params = ["target": .string(args[0])]
        case "label" where args.count == 2: method = "target.label"; params = ["target": .string(args[0]), "label": .string(args[1])]
        case "resolve" where !args.isEmpty: method = "target.resolve"; params = ["targets": .array(args.map(DroneJSON.string))]
        default: throw DroneCLIUsageError.unexpectedArguments
        }
        try client.callV2(method: method, params: params) { result in
            guard !quiet else { return }
            if !arguments.contains("--json"), let text = result.text { print(text) } else { try Self.printJSON(result, pretty: isatty(STDOUT_FILENO) != 0) }
        }
    }

    private func remoteResumeRecords(drone: String, paths: DronePaths, quiet: Bool) throws {
        let url = DroneControlV2.pilotFleetDirectory.appendingPathComponent("fleet.sock")
        let fleet = DroneControlClient(paths: paths, timeout: 10, endpoint: url)
        var offset: Int64? = 0
        var records: [DroneJSON] = []
        while let current = offset {
            offset = nil
            try fleet.callV2(method: "fleet.resume-records", params: ["drone": .string(drone), "offset": .integer(current)]) { result in
                guard case .array(let page) = result.fields?["records"], page.count <= 48 else { throw DroneWorkerError.invalidResponse }
                records.append(contentsOf: page)
                switch result.fields?["next_offset"] {
                case .null: break
                case .integer(let next) where !page.isEmpty && next == current + Int64(page.count) && next <= 8192: offset = next
                default: throw DroneWorkerError.invalidResponse
                }
            }
        }
        if !quiet { try Self.printJSON(.array(records), pretty: isatty(STDOUT_FILENO) != 0) }
    }

    func runAPI(_ arguments: [String], client: DroneControlClient) throws {
        let args = arguments.filter { $0 != "--json" && $0 != "--quiet" && $0 != "-q" }
        let quiet = arguments.contains("--quiet") || arguments.contains("-q")
        if args == ["--help"] || args == ["-h"] {
            print("drone api list | describe METHOD | llms | call METHOD [JSON|@FILE|-]")
            return
        }
        let method: String
        let params: [String: DroneJSON]
        switch args.first {
        case "list" where args.count == 1: method = "api.list"; params = [:]
        case "llms" where args.count == 1: method = "api.llms"; params = [:]
        case "describe" where args.count == 2: method = "api.describe"; params = ["method": .string(args[1])]
        case "call" where args.count == 2 || args.count == 3:
            method = args[1]
            if args.count == 2 { params = [:] } else {
                let source = args[2]
                let data: Data
                if source == "-" {
                    data = try Self.readParams(FileHandle.standardInput)
                } else if source.hasPrefix("@") {
                    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: String(source.dropFirst())))
                    defer { try? handle.close() }
                    data = try Self.readParams(handle)
                } else { data = Data(source.utf8) }
                guard data.count <= DroneControlV2.maximumBytes else { throw DroneWorkerError.invalidArguments }
                params = try JSONDecoder().decode([String: DroneJSON].self, from: data)
            }
        default: throw DroneWorkerError.invalidArguments
        }
        try client.callV2(method: method, params: params) { result in
            if quiet { return }
            if method == "api.llms", !arguments.contains("--json"), let text = result.text {
                print(text)
            } else { try Self.printJSON(result, pretty: isatty(STDOUT_FILENO) == 1) }
        }
    }

    func runEvents(_ arguments: [String], client: DroneControlClient) throws {
        if arguments == ["--help"] || arguments == ["-h"] {
            print("drone events [--topic TOPIC] [--for TARGET] [--json]")
            return
        }
        var topics: [DroneJSON] = []
        var params: [String: DroneJSON] = [:]
        var args = arguments.makeIterator()
        while let flag = args.next() {
            switch flag {
            case "--json", "-q", "--quiet": continue
            case "--topic":
                guard let topic = args.next() else { throw DroneWorkerError.invalidArguments }
                topics.append(.string(topic))
            case "--for":
                guard params["target"] == nil, let target = args.next() else { throw DroneWorkerError.invalidArguments }
                params["target"] = .string(target)
            default: throw DroneWorkerError.invalidArguments
            }
        }
        params["topics"] = .array(topics)
        let quiet = arguments.contains("-q") || arguments.contains("--quiet")
        try client.callV2(method: "events.subscribe", params: params, streaming: true) {
            if !quiet { try Self.printJSON($0, pretty: false) }
        }
    }

    func runJob(_ arguments: [String], client: DroneControlClient) throws {
        if arguments == ["--help"] {
            print("drone run [--wait] [--pty] [--keep-open] [--json] [--label NAME] [--workspace ID] [--cwd DIR] [--env KEY=VALUE] [--env-ref KEY=REF] -- PROGRAM [ARG...]")
            return
        }
        guard let delimiter = arguments.firstIndex(of: "--"), delimiter + 1 < arguments.count else { throw DroneWorkerError.invalidArguments }
        var params: [String: DroneJSON] = ["argv": .array(arguments[(delimiter + 1)...].map(DroneJSON.string))]
        var flags = arguments[..<delimiter].makeIterator()
        var wait = false, json = false, quiet = false
        var environment: [String: DroneJSON] = [:], refs: [String: DroneJSON] = [:]
        while let flag = flags.next() {
            switch flag {
            case "--wait": wait = true
            case "--json": json = true
            case "--quiet", "-q": quiet = true
            case "--shell=none": break
            case "--pty": params["pty"] = .bool(true)
            case "--keep-open": params["keep_open"] = .bool(true)
            case "--label", "--workspace", "--cwd":
                guard let value = flags.next() else { throw DroneWorkerError.invalidArguments }
                params[String(flag.dropFirst(2))] = .string(value)
            case "--timeout":
                guard let value = flags.next(), let seconds = Int64(value), (1...3600).contains(seconds) else { throw DroneWorkerError.invalidArguments }
                params["timeout_ms"] = .integer(seconds * 1_000)
            case "--env", "--env-ref":
                guard let value = flags.next(), let equal = value.firstIndex(of: "="), equal != value.startIndex else { throw DroneWorkerError.invalidArguments }
                let name = String(value[..<equal]), body = DroneJSON.string(String(value[value.index(after: equal)...]))
                guard environment[name] == nil, refs[name] == nil else { throw DroneWorkerError.invalidArguments }
                if flag == "--env" { environment[name] = body } else { refs[name] = body }
            default: throw DroneWorkerError.invalidArguments
            }
        }
        params["env"] = .object(environment)
        params["env_ref"] = .object(refs)
        var id: String?
        try client.callV2(method: "job.run", params: params) { result in
            guard let created = result.fields?["id"]?.text else { throw DroneWorkerError.invalidResponse }
            id = created
            if !quiet {
                if json {
                    try Self.printJSON(result, pretty: isatty(STDOUT_FILENO) == 1)
                } else { try FileHandle.standardOutput.write(contentsOf: Data((created + "\n").utf8)) }
            }
        }
        if wait, let id { try waitJob(id, json: json, quiet: quiet, client: client) }
    }

    func waitJob(_ target: String, json: Bool, quiet: Bool, client: DroneControlClient) throws {
        var code: Int32 = 1
        try client.callV2(method: "job.wait", params: ["target": .string(target)]) { result in
            guard case .integer(let status) = result.fields?["exit_code"] else { throw DroneWorkerError.invalidResponse }
            code = Int32(truncatingIfNeeded: status) & 255
            if json && !quiet { try Self.printJSON(result, pretty: isatty(STDOUT_FILENO) == 1) }
        }
        exit(code)
    }

    private static func readParams(_ handle: FileHandle) throws -> Data {
        var data = Data()
        while data.count <= DroneControlV2.maximumBytes {
            guard let bytes = try handle.read(upToCount: min(8192, DroneControlV2.maximumBytes + 1 - data.count)), !bytes.isEmpty else { return data }
            data.append(bytes)
        }
        throw DroneWorkerError.invalidArguments
    }

    private static func printJSON(_ result: DroneJSON, pretty: Bool) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        var bytes = try encoder.encode(result)
        bytes.append(10)
        try FileHandle.standardOutput.write(contentsOf: bytes)
    }
}

final class DroneCLIConsole {
    private var json = false
    private var quiet = false
    private var messages: [String] = []
    var value: DroneJSON?

    func configure(json: Bool, quiet: Bool) {
        self.json = json
        self.quiet = quiet
        messages.removeAll()
        value = nil
    }

    func write(_ message: String, terminator: String) {
        if terminator.isEmpty, json || quiet {
            try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
        } else if !quiet {
            if json {
                if value == nil { messages.append(message) }
            } else { Swift.print(message, terminator: terminator) }
        }
    }

    func finish(command: String) throws {
        guard json, !quiet else { return }
        let result = value ?? .object(["command": .string(command), "messages": .array(messages.map(DroneJSON.string))])
        let encoder = JSONEncoder()
        encoder.outputFormatting = isatty(STDOUT_FILENO) != 0 ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        var bytes = try encoder.encode(result)
        bytes.append(10)
        try FileHandle.standardOutput.write(contentsOf: bytes)
    }
}

extension DroneCLI {
    func runWaitCommand(_ tail: [String], paths: DronePaths) throws {
        if tail == ["--help"] { print("drone wait TARGET [--json] [-q]"); return }
        let flags = ["--json", "--quiet", "-q"]
        let targets = tail.filter { !flags.contains($0) }
        guard targets.count == 1 else { throw DroneWorkerError.invalidArguments }
        try waitJob(targets[0], json: tail.contains("--json"), quiet: tail.contains("-q") || tail.contains("--quiet"), client: DroneControlClient(paths: paths))
    }

    func openBrowserURL(_ tail: [String], paths: DronePaths) throws {
        guard tail.count == 1, DroneBrowserURL.web(tail[0]) != nil,
              let session = ProcessInfo.processInfo.environment["DRONE_SESSION"] else { throw DroneWorkerError.invalidArguments }
        try DroneControlClient(paths: paths).callV2(method: "browser.open", params: ["target": .string(session), "url": .string(tail[0])]) { _ in }
    }

    func runForward(_ arguments: [String], paths: DronePaths) throws {
        if arguments.contains("--help") || arguments.contains("-h") {
            print("drone forward new|open SESSION [--drone ID|LABEL] [--port PORT] [--local-port PORT] [--json]")
            print("drone forward ls [--drone ID|LABEL] [--orphaned] [--json]")
            print("drone forward close ID|--orphaned [--drone ID|LABEL] [--json]")
            return
        }
        guard let verb = arguments.first, ["new", "open", "ls", "close"].contains(verb) else { throw DroneWorkerError.invalidArguments }
        var fields: [String: DroneJSON] = [:], position: String?
        var quiet = false
        var index = 1
        while index < arguments.count {
            let word = arguments[index]; index += 1
            switch word {
            case "--port", "--local-port", "--drone":
                guard index < arguments.count else { throw DroneWorkerError.invalidArguments }
                let value = arguments[index]; index += 1
                if word == "--drone" { fields["drone"] = .string(value) } else {
                    guard ["new", "open"].contains(verb), let port = UInt16(value), port > 0 else { throw DroneWorkerError.invalidArguments }
                    fields[word == "--port" ? "port" : "local_port"] = .integer(Int64(port))
                }
            case "--orphaned":
                guard verb == "close" || verb == "ls" else { throw DroneWorkerError.invalidArguments }
                fields["orphaned"] = .bool(true)
            case "--json": continue
            case "-q", "--quiet": quiet = true
            default:
                guard position == nil, !word.hasPrefix("-") else { throw DroneWorkerError.invalidArguments }
                position = word
            }
        }
        switch verb {
        case "new", "open":
            guard let position else { throw DroneWorkerError.invalidArguments }
            fields["session"] = .string(position)
        case "close":
            guard (position != nil) != (fields["orphaned"] != nil) else { throw DroneWorkerError.invalidArguments }
            if let position { fields["id"] = .string(position) }
        default: guard position == nil else { throw DroneWorkerError.invalidArguments }
        }
        let url = DroneControlV2.pilotFleetDirectory.appendingPathComponent("fleet.sock")
        try DroneControlClient(paths: paths, timeout: 10, endpoint: url).callV2(method: "forward." + verb, params: fields) {
            if !quiet { try Self.printJSON($0, pretty: isatty(STDOUT_FILENO) == 1) }
        }
    }

    func runFleet(_ arguments: [String], paths: DronePaths) throws {
        if arguments.contains("--help") && !arguments.prefix(while: { $0 != "--help" }).contains("--") {
            print("drone fleet status|jobs [--drone ID|LABEL|smart] [--json]")
            print("drone fleet sync|run [--workspace DIR] [--drone ID|LABEL|smart] [--harness NAME] [--harvest-pattern GLOB] [--wait] [--json] [-- PROGRAM ARGS...]")
            print("drone fleet capture|cancel JOB [--json]")
            print("drone fleet harvest JOB DESTINATION [--json]")
            return
        }
        guard let verb = arguments.first, ["status", "sync", "run", "jobs", "capture", "cancel", "harvest"].contains(verb) else {
            throw DroneWorkerError.invalidArguments
        }
        var fields: [String: DroneJSON] = [:]
        var positions: [String] = []
        var patterns: [DroneJSON] = []
        var json = false
        var quiet = false
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            switch argument {
            case "--":
                guard verb == "run" else { throw DroneWorkerError.invalidArguments }
                fields["argv"] = .array(arguments[index...].map(DroneJSON.string))
                index = arguments.count
            case "--drone", "--workspace", "--harness", "--harvest-pattern":
                guard index < arguments.count else { throw DroneWorkerError.invalidArguments }
                let value = arguments[index]
                index += 1
                if argument == "--harvest-pattern" { patterns.append(.string(value)) } else if argument == "--workspace" { fields["workspace"] = .string(URL(fileURLWithPath: value).standardizedFileURL.path) } else { fields[String(argument.dropFirst(2))] = .string(value) }
            case "--wait": fields["wait"] = .bool(true)
            case "--json": json = true
            case "-q", "--quiet": quiet = true
            default:
                guard !argument.hasPrefix("-") else { throw DroneWorkerError.invalidArguments }
                positions.append(argument)
            }
        }
        if !patterns.isEmpty { fields["patterns"] = .array(patterns) }
        switch verb {
        case "capture", "cancel", "harvest":
            guard positions.count == (verb == "harvest" ? 2 : 1) else { throw DroneWorkerError.invalidArguments }
            fields["job"] = .string(positions[0])
            if verb == "harvest" { fields["destination"] = .string(URL(fileURLWithPath: positions[1]).standardizedFileURL.path) }
        default:
            guard positions.isEmpty else { throw DroneWorkerError.invalidArguments }
            if verb == "sync" || verb == "run", fields["workspace"] == nil { fields["workspace"] = .string(FileManager.default.currentDirectoryPath) }
        }
        let url = DroneControlV2.pilotFleetDirectory.appendingPathComponent("fleet.sock")
        let client = DroneControlClient(paths: paths, timeout: 10, endpoint: url)
        try client.callV2(method: "fleet." + verb, params: fields) { result in
            if !quiet {
                if !json, let text = result.text { print(text) } else { try Self.printJSON(result, pretty: !json) }
            }
            if verb == "sync" || fields["wait"] == .bool(true), let state = result.fields?["status"]?.text, state != "done" {
                let code: Int32
                if case .integer(let value) = result.fields?["exit_code"] { code = Int32(truncatingIfNeeded: value) & 255 } else { code = state == "cancelled" ? 130 : 1 }
                throw DroneCLIExit(code: code)
            }
        }
    }

    private enum CopyFinished: Error { case done }

    func runCopy(_ arguments: [String], paths: DronePaths) throws {
        if arguments.contains("--help") || arguments.contains("-h") {
            print("drone cp [-r] [--progress] [--drone ID|LABEL|smart] [--workspace KEY] [--json] [-q] <source> <destination>")
            print("  Remote paths use DRONE:PATH (or :PATH with --drone). Supports atomic file/directory copies including non-Git folders and .env.")
            return
        }
        let spec = try DroneCopySpec.parse(arguments)
        var fields: [String: DroneJSON] = [
            "drone": .string(spec.drone),
            "direction": .string(spec.direction.rawValue),
            "source": .string(spec.direction == .push ? spec.localPath : spec.remotePath),
            "destination": .string(spec.direction == .push ? spec.remotePath : spec.localPath),
            "recursive": .bool(spec.recursive),
            "progress": .bool(spec.progress),
        ]
        if let workspace = spec.workspace { fields["workspace"] = .string(workspace) }
        let url = DroneControlV2.pilotFleetDirectory.appendingPathComponent("fleet.sock")
        let client = DroneControlClient(paths: paths, timeout: 10, endpoint: url)
        let stderrIsTTY = isatty(STDERR_FILENO) != 0
        do {
            try client.callV2(method: "fleet.copy", params: fields, streaming: spec.progress) { result in
                if result.fields?["phase"]?.text == "progress" {
                    guard !spec.quiet else { return }
                    if spec.json {
                        try Self.printJSON(result, pretty: false)
                    } else if case .integer(let sent) = result.fields?["sent"],
                              case .integer(let total) = result.fields?["total"],
                              case .integer(let pct) = result.fields?["percent"] {
                        let line = stderrIsTTY
                            ? "\r\u{1B}[2K\(pct)% (\(sent)/\(total) bytes)"
                            : "\(pct)% (\(sent)/\(total) bytes)\n"
                        try FileHandle.standardError.write(contentsOf: Data(line.utf8))
                    }
                    return
                }
                if spec.progress && stderrIsTTY && !spec.json && !spec.quiet {
                    try? FileHandle.standardError.write(contentsOf: Data("\r\u{1B}[2K".utf8))
                }
                if !spec.quiet {
                    if spec.json {
                        try Self.printJSON(result, pretty: isatty(STDOUT_FILENO) != 0)
                    } else if let destination = result.fields?["destination"]?.text,
                              case .integer(let files) = result.fields?["files"],
                              case .integer(let bytes) = result.fields?["bytes"] {
                        let unit = files == 1 ? "file" : "files"
                        print("copied \(files) \(unit) (\(bytes) bytes) -> \(destination)")
                    }
                }
                if spec.progress { throw CopyFinished.done }
            }
        } catch CopyFinished.done { return }
    }
}
