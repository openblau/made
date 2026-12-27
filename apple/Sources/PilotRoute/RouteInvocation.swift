import Darwin
import Foundation

struct RouteInvocation {
    let pane: UUID?
    let token: UUID?
    let tty: Bool
    let shell: String
    let original: String
    let command: String
    let cwdRecord: String?
    let wantsRemote: Bool
    let base: URL

    init(arguments: [String], environment: [String: String], executable: String) {
        var args = ArraySlice(arguments)
        tty = args.first == "--tty"
        if tty { args = args.dropFirst() }
        let resume = args.first == "--resume"
        if resume { args = args.dropFirst() }
        token = resume ? args.first.flatMap(UUID.init(uuidString:)) : nil
        if resume { args = args.dropFirst() }
        pane = environment["PILOT_PANE"].flatMap(UUID.init(uuidString:))
        original = args.joined(separator: " ")
        base = URL(fileURLWithPath: executable).standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent()
        shell = tty || original.contains("/shell-snapshots/snapshot-zsh") ? "/bin/zsh" : "/bin/bash"
        if resume {
            command = original; cwdRecord = environment["PILOT_CWD_FILE"]; wantsRemote = pane != nil && token != nil
            return
        }
        let text: String
        if tty {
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
            let usesLocalTemp = text.range(of: temp, options: .regularExpression) != nil &&
                FileManager.default.currentDirectoryPath.range(of: temp, options: .regularExpression) == nil
            wantsRemote = access(enabled, R_OK) == 0 && !usesLocalTemp && !RouteShell.requiresMac(text)
            if usesLocalTemp { FileHandle.standardError.write(Data("[Pilot] This uses Claude's temporary files, so it ran on this Mac.\n".utf8)) }
        } else { wantsRemote = false }
    }

    func runLocally() -> Int32 {
        let argv = [shell, "-c", original].map { strdup($0) } + [nil]
        defer { for argument in argv { free(argument) } }
        _ = argv.withUnsafeBufferPointer { execv(shell, $0.baseAddress!) }
        return 127
    }
}
