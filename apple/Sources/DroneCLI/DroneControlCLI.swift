import Darwin
import Foundation

extension DroneCLI {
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
