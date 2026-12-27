import Darwin
import Foundation

struct RouteInvocation {
    let kind: String
    let pane: UUID?
    let token: UUID?
    let tty: Bool
    let shell: String
    let original: String
    let command: String
    let cwdRecord: String?
    let wantsRemote: Bool
    let base: URL

    init(arguments: [String], environment: [String: String], executable: String, agentPrompt: String? = nil) {
        var args = ArraySlice(arguments)
        tty = args.first == "--tty"
        if tty { args = args.dropFirst() }
        let resume = args.first == "--resume"
        if resume { args = args.dropFirst() }
        token = resume ? args.first.flatMap(UUID.init(uuidString:)) : nil
        if resume { args = args.dropFirst() }
        pane = environment["PILOT_PANE"].flatMap(UUID.init(uuidString:))
        let worker = args.first == "--worker"
        let agent = args.first == "--agent"
        if worker || agent { args = args.dropFirst() }
        var provider = "claude"
        if agent, args.first == "--provider" {
            args = args.dropFirst()
            provider = args.first ?? ""
            args = args.dropFirst()
        }
        let mode = args.first ?? "manual"
        kind = agent ? "agent/" + provider + "/" + mode : worker ? "worker" : tty ? "1" : "0"
        original = args.joined(separator: " ")
        base = URL(fileURLWithPath: executable).standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent()
        shell = worker || tty || original.contains("/shell-snapshots/snapshot-zsh") ? "/bin/zsh" : "/bin/bash"
        if agent {
            command = agentPrompt ?? ""
            cwdRecord = nil
            let routeBase = base
            let enabled = pane.map { access(routeBase.appendingPathComponent("on/" + $0.uuidString.lowercased()).path, R_OK) == 0 } == true
            wantsRemote = ["claude", "codex", "agy", "kimi", "grok"].contains(provider)
                && ["auto", "manual", "acceptEdits", "plan", "dontAsk"].contains(mode)
                && !command.isEmpty && command.utf8.count <= 65_536 && args.count <= 1
                && enabled
            return
        }
        if resume {
            command = original; cwdRecord = environment["PILOT_CWD_FILE"]; wantsRemote = pane != nil && token != nil
            return
        }
        let text: String
        if tty || worker {
            command = original; cwdRecord = environment["PILOT_CWD_FILE"]; text = original
        } else if original.contains("/shell-snapshots/"), let trailer = original.range(of: " && pwd -P >| ", options: .backwards),
                  let evaluate = original[..<trailer.lowerBound].range(of: "&& eval "),
                  let evalTokens = RouteShell.tokenize(String(original[evaluate.upperBound..<trailer.lowerBound])),
                  case .word(let inner, false)? = evalTokens.first,
                  let whereTokens = RouteShell.tokenize(String(original[trailer.upperBound...])), whereTokens.count == 1,
                  case .word(let file, false) = whereTokens[0] {
            command = String(original[..<trailer.lowerBound]) + " && pwd -P >&8"; cwdRecord = file; text = inner
        } else {
            command = original; cwdRecord = nil; wantsRemote = false; return
        }
        if let pane {
            let enabled = base.appendingPathComponent("on/" + pane.uuidString.lowercased()).path
            let temp = #"/tmp/claude-[0-9]+/"#
            let smart = access(base.appendingPathComponent("smart/" + pane.uuidString.lowercased()).path, R_OK) == 0
            let usesLocalTemp = !smart && text.range(of: temp, options: .regularExpression) != nil &&
                FileManager.default.currentDirectoryPath.range(of: temp, options: .regularExpression) == nil
            wantsRemote = access(enabled, R_OK) == 0 && !usesLocalTemp && (!worker || smart) && !RouteShell.requiresMac(text)
            if usesLocalTemp { FileHandle.standardError.write(Data("[Pilot] This uses Claude's temporary files, so it ran on this Mac.\n".utf8)) }
        } else { wantsRemote = false }
    }

    func runLocally() -> Int32 {
        if kind.hasPrefix("agent/") {
            FileHandle.standardError.write(Data("[Pilot] Smart agent dispatch unavailable; the assignment was not started locally.\n".utf8))
            return 1
        }
        let argv = [shell, "-c", original].map { strdup($0) } + [nil]
        defer { for argument in argv { free(argument) } }
        _ = argv.withUnsafeBufferPointer { execv(shell, $0.baseAddress!) }
        return 127
    }
}
