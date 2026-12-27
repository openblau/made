import Darwin
import Foundation

// MARK: - `drone capture`, `drone send --submit`, `drone send-key`

extension DroneCLI {
    func runCaptureCommand(_ args: [String], output: DroneCLIOutput) throws {
        var target: String?
        var format = "text"
        var trim = false
        var unwrap = false
        var viewport = false
        var lines: Int?
        var fromOffset: UInt64?
        var follow = false

        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--format":
                guard index + 1 < args.count else { throw DroneCLIUsageError.unexpectedArguments }
                format = args[index + 1]; index += 2
            case "--trim":
                trim = true; index += 1
            case "--unwrap":
                unwrap = true; index += 1
            case "--viewport":
                viewport = true; index += 1
            case "--lines":
                guard index + 1 < args.count, let count = Int(args[index + 1]), count > 0 else {
                    throw DroneCLIUsageError.unexpectedArguments
                }
                lines = count; index += 2
            case "--from-offset":
                guard index + 1 < args.count, let off = UInt64(args[index + 1]) else {
                    throw DroneCLIUsageError.unexpectedArguments
                }
                fromOffset = off; index += 2
            case "--follow", "-f":
                follow = true; index += 1
            default:
                if arg.hasPrefix("--format=") {
                    format = String(arg.dropFirst("--format=".count)); index += 1
                } else if arg.hasPrefix("--lines="), let count = Int(String(arg.dropFirst("--lines=".count))), count > 0 {
                    lines = count; index += 1
                } else if arg.hasPrefix("--from-offset="), let off = UInt64(String(arg.dropFirst("--from-offset=".count))) {
                    fromOffset = off; index += 1
                } else if arg.hasPrefix("-") {
                    throw DroneCLIUsageError.unexpectedArguments
                } else if target == nil {
                    target = arg; index += 1
                } else {
                    throw DroneCLIUsageError.unexpectedArguments
                }
            }
        }

        guard let target else { throw DroneCLIUsageError.unexpectedArguments }
        var params: [String: DroneControlJSON] = [
            "target": .string(target),
            "format": .string(format),
            "trim": .bool(trim),
            "unwrap": .bool(unwrap),
            "viewport": .bool(viewport),
            "follow": .bool(follow),
        ]
        if let lines { params["lines"] = .int(Int64(lines)) }
        if let fromOffset { params["from_offset"] = .int(Int64(clamping: fromOffset)) }

        let client = DroneControlV2Client(paths: paths)
        if follow {
            try client.streamBlocking(
                method: "terminal.capture",
                params: params,
                shouldStop: { DroneCLISignalGuard.isInterrupted },
                onFrame: { frame in
                    guard let result = frame.result else { return frame.done != true }
                    if output.jsonMode {
                        output.printJSON(result, forceCompact: true)
                    } else if let content = result["content"]?.stringValue, !content.isEmpty {
                        output.printRaw(content)
                    }
                    return frame.done != true
                }
            )
            return
        }

        let response = try client.call(method: "terminal.capture", params: params)
        let result = response.result ?? .object([:])
        if output.jsonMode {
            output.printJSON(result)
        } else {
            let content = result["content"]?.stringValue ?? ""
            if !content.isEmpty {
                output.printLine(content)
            }
        }
    }

    func runSendCommand(
        _ args: [String],
        output: DroneCLIOutput,
        stdinProvider: (() throws -> Data)? = nil
    ) throws {
        var submit = false
        var positional: [String] = []
        var sawDoubleDash = false

        for arg in args {
            if sawDoubleDash {
                positional.append(arg)
                continue
            }
            if arg == "--" {
                sawDoubleDash = true
                continue
            }
            if arg == "--submit" {
                submit = true
            } else if arg.hasPrefix("-") {
                throw DroneCLIUsageError.unexpectedArguments
            } else {
                positional.append(arg)
            }
        }

        guard let target = positional.first else { throw DroneCLIUsageError.unexpectedArguments }
        let inlineText: String?
        if positional.count > 1 {
            inlineText = positional.dropFirst().joined(separator: " ")
        } else if let stdinProvider {
            let raw = try stdinProvider()
            inlineText = Self.stripAtMostOneTrailingNewline(String(decoding: raw, as: UTF8.self))
        } else if isatty(STDIN_FILENO) == 0 {
            let raw = try readBoundedStandardInput(maxBytes: DroneControlV2Limits.maxFrameBytes)
            inlineText = Self.stripAtMostOneTrailingNewline(String(decoding: raw, as: UTF8.self))
        } else {
            inlineText = nil
        }

        var parts: [DroneControlJSON] = []
        if let text = inlineText, !text.isEmpty {
            parts.append(.object(["paste": .string(text)]))
        }
        if submit {
            parts.append(.object(["key": .string("enter")]))
        }
        guard !parts.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }

        let response = try DroneControlV2Client(paths: paths).call(
            method: "terminal.send",
            params: [
                "target": .string(target),
                "parts": .array(parts),
            ]
        )
        let result = response.result ?? .object([:])
        if output.jsonMode {
            output.printJSON(result)
        } else if !output.quiet {
            let tid = result["target_id"]?.stringValue ?? target
            let bytes = result["bytes_written"]?.intValue ?? 0
            output.printLine("sent \(bytes) bytes to \(tid)")
        }
    }

    func runSendKeyCommand(_ args: [String], output: DroneCLIOutput) throws {
        var repeatCount = 1
        var positional: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--repeat" {
                guard index + 1 < args.count, let count = Int(args[index + 1]), (1 ... 100).contains(count) else {
                    throw DroneCLIUsageError.unexpectedArguments
                }
                repeatCount = count; index += 2
            } else if arg.hasPrefix("--repeat="),
                      let count = Int(String(arg.dropFirst("--repeat=".count))),
                      (1 ... 100).contains(count) {
                repeatCount = count; index += 1
            } else if arg.hasPrefix("-") {
                throw DroneCLIUsageError.unexpectedArguments
            } else {
                positional.append(arg); index += 1
            }
        }
        guard positional.count >= 2 else { throw DroneCLIUsageError.unexpectedArguments }
        let target = positional[0]
        let keys = Array(positional.dropFirst())
        // Validate key names locally too for fast feedback if offline.
        for key in keys {
            _ = try DroneTerminalKeyEncoder.encode(key)
        }
        let response = try DroneControlV2Client(paths: paths).call(
            method: "terminal.send_key",
            params: [
                "target": .string(target),
                "keys": .array(keys.map { .string($0) }),
                "repeat": .int(Int64(repeatCount)),
            ]
        )
        let result = response.result ?? .object([:])
        if output.jsonMode {
            output.printJSON(result)
        } else if !output.quiet {
            let tid = result["target_id"]?.stringValue ?? target
            let sent = result["keys_sent"]?.intValue ?? keys.count
            output.printLine("sent \(sent) key(s) to \(tid)")
        }
    }

    /// Strips at most one trailing newline (`\r\n` or `\n`) from piped stdin text,
    /// preserving any intentional earlier blank lines verbatim.
    static func stripAtMostOneTrailingNewline(_ text: String) -> String {
        if text.hasSuffix("\r\n") {
            return String(text.dropLast(2))
        }
        if text.hasSuffix("\n") {
            return String(text.dropLast(1))
        }
        return text
    }
}
