import Darwin
import Foundation

extension DroneCLI {
    func runTargetCommand(_ command: String, arguments: [String], client: DroneControlClient) throws {
        if arguments.contains("--help") || arguments.contains("-h") {
            let usage = ["sessions": "", "describe": " TARGET", "label": " TARGET LABEL", "resolve": " TARGET..."]
            print("drone " + command + (usage[command] ?? "") + " [--json] [--quiet]")
            return
        }
        let quiet = arguments.contains("--quiet") || arguments.contains("-q")
        let args = arguments.filter { !["--quiet", "-q", "--json"].contains($0) }
        let method: String
        let params: [String: DroneJSON]
        switch command {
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
            case "--json": continue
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
        try client.callV2(method: "events.subscribe", params: params, streaming: true) { try Self.printJSON($0, pretty: false) }
    }

    func runJob(_ arguments: [String], client: DroneControlClient) throws {
        if arguments == ["--help"] {
            print("drone run [--wait] [--json] [--label NAME] [--workspace ID] [--cwd DIR] [--env KEY=VALUE] [--env-ref KEY=REF] -- PROGRAM [ARG...]")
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
