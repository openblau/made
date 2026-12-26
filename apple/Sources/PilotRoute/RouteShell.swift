import Foundation

/// Classifies command positions without expanding variables or executing shell input.
struct RouteShell {
    enum Token: Equatable { case word(String, dynamic: Bool), boundary, redirect }

    static let desktopPrograms: Set<String> = [
        "git", "gh", "git-lfs", "lazygit", "claude", "codex", "kimi", "cursor-agent", "grok", "gemini", "agy", "opencode",
        "ssh", "scp", "sftp", "mosh", "tmux", "screen", "vi", "vim", "nvim", "nano", "emacs", "hx", "code", "cursor", "zed", "xed",
        "open", "less", "more", "man", "pbcopy", "pbpaste", "osascript", "security", "drone", "sudo", "pilot-route",
    ]

    private static let shellPrograms: Set<String> = ["sh", "bash", "zsh", "dash"]
    private static let prefixWords: Set<String> = ["!", "time", "command", "builtin", "exec", "nohup", "env", "xargs"]
    private static let reserved: Set<String> = ["if", "then", "elif", "else", "while", "until", "do", "{"]

    static func requiresMac(_ input: String, depth: Int = 0) -> Bool {
        guard depth <= 8, input.utf8.count <= 1_048_576, let tokens = tokenize(input) else { return true }
        var commandPosition = true
        var redirectTarget = false
        var wrapper: String?
        var optionArgument = false
        var interpreter: String?
        var shellArgument = false
        for token in tokens {
            switch token {
            case .boundary:
                commandPosition = true; redirectTarget = false; wrapper = nil
                interpreter = nil; shellArgument = false; optionArgument = false
            case .redirect: redirectTarget = true
            case .word(let word, let dynamic):
                if redirectTarget { redirectTarget = false; continue }
                if shellArgument {
                    if dynamic || requiresMac(word, depth: depth + 1) { return true }
                    shellArgument = false; interpreter = nil
                    continue
                }
                if interpreter != nil {
                    if word.hasPrefix("-"), word.dropFirst().contains("c") {
                        shellArgument = true
                    } else if !word.hasPrefix("-") { interpreter = nil }
                    continue
                }
                guard commandPosition else { continue }
                if optionArgument { optionArgument = false; continue }
                if let wrapper, word.hasPrefix("-") {
                    if wrapper == "env" && ["-u", "--unset", "-C", "--chdir"].contains(word) ||
                       wrapper == "xargs" && ["-I", "-J", "-n", "-P", "-s", "-L", "-E"].contains(word) {
                        optionArgument = true
                    } else if wrapper == "env", word == "-S" || word.hasPrefix("--split-string") { return true }
                    continue
                }
                if let equals = word.firstIndex(of: "="), isName(word[..<equals]) { continue }
                if reserved.contains(word) { continue }
                // A bare "[" invokes the POSIX test utility. Longer bracket
                // patterns in command position can expand to an unknown program.
                guard !word.isEmpty, !dynamic || word == "[" else { return true }
                let name = (word as NSString).lastPathComponent
                if desktopPrograms.contains(name) { return true }
                if prefixWords.contains(name) { wrapper = name; continue }
                if ["eval", "source", "."].contains(name) { return true }
                if shellPrograms.contains(name) { interpreter = name }
                commandPosition = false
            }
        }
        return redirectTarget || optionArgument || shellArgument
    }

    private static func isName(_ word: Substring) -> Bool {
        func letter(_ c: UInt8) -> Bool { c == 95 || (65...90).contains(c) || (97...122).contains(c) }
        guard let first = word.utf8.first, letter(first) else { return false }
        return word.utf8.dropFirst().allSatisfy { letter($0) || (48...57).contains($0) }
    }

    static func tokenize(_ text: String) -> [Token]? {
        let bytes = Array(text.utf8)
        var result: [Token] = [], word: [UInt8] = []
        var quote: UInt8 = 0, index = 0
        var hasWord = false, dynamic = false
        func flush() {
            if hasWord { result.append(.word(String(decoding: word, as: UTF8.self), dynamic: dynamic)) }
            word.removeAll(keepingCapacity: true); hasWord = false; dynamic = false
        }
        while index < bytes.count {
            let c = bytes[index]; index += 1
            if c == 0 { return nil }
            if quote == 39 {
                if c == quote { quote = 0 } else { word.append(c) }
                continue
            }
            if c == 92 {
                guard index < bytes.count else { return nil }
                let next = bytes[index]
                if quote == 34, ![34, 36, 92, 96, 10].contains(next) { word.append(c); continue }
                index += 1
                if next != 10 { word.append(next); hasWord = true }
                continue
            }
            // Shell substitutions may themselves invoke a desktop program.
            if c == 96 || (c == 36 && index < bytes.count && bytes[index] == 40) { return nil }
            if quote == 34 {
                if c == 34 { quote = 0 } else { word.append(c); if c == 36 { dynamic = true } }
                continue
            }
            switch c {
            case 34, 39: quote = c; hasWord = true
            case 32, 9, 13: flush()
            case 10, 59, 38, 124, 40, 41: flush(); result.append(.boundary)
            case 60, 62:
                if c == 60, index < bytes.count, bytes[index] == 60 { return nil }
                if hasWord && word.allSatisfy({ (48...57).contains($0) }) { word.removeAll(); hasWord = false }
                flush(); result.append(.redirect)
                if index < bytes.count && [38, 62, 124].contains(bytes[index]) { index += 1 }
            case 35 where !hasWord:
                while index < bytes.count && bytes[index] != 10 { index += 1 }
            default:
                if c == 36 || c == 42 || c == 63 || c == 91 { dynamic = true }
                word.append(c); hasWord = true
            }
        }
        guard quote == 0 else { return nil }
        flush()
        return result
    }
}
