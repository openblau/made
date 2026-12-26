import Foundation

/// POSIX/zsh state-machine shell lexer and command-position classifier.
/// Inspects command positions, wrappers, subshells, and substitutions without
/// expanding variables or executing shell input.
struct ShellTokenizer {
    enum Token: Equatable, Sendable {
        case word(String, dynamic: Bool)
        case boundary
        case redirect
    }

    struct Parsed: Equatable, Sendable {
        let tokens: [Token]
        let substitutions: [String]
    }

    static let localPrograms: Set<String> = [
        "git", "gh", "git-lfs", "lazygit", "claude", "codex", "kimi", "cursor-agent", "grok", "gemini", "agy", "opencode",
        "ssh", "scp", "sftp", "mosh", "tmux", "screen", "vi", "vim", "nvim", "nano", "emacs", "hx", "code", "cursor", "zed", "xed",
        "open", "less", "more", "man", "pbcopy", "pbpaste", "osascript", "security", "drone", "sudo", "pilot-route",
    ]

    private static let shellPrograms: Set<String> = ["sh", "bash", "zsh", "dash"]
    private static let prefixWords: Set<String> = ["!", "time", "command", "builtin", "exec", "nohup", "env", "xargs"]
    private static let reserved: Set<String> = ["if", "then", "elif", "else", "while", "until", "do", "{"]
    private static let envOptionArgs: Set<String> = ["-u", "--unset", "-C", "--chdir"]
    private static let xargsOptionArgs: Set<String> = ["-I", "-J", "-n", "-P", "-s", "-L", "-E", "-R", "-d", "-a", "-S"]

    static func requiresMac(_ input: String, depth: Int = 0) -> Bool {
        guard depth <= 8, input.utf8.count <= 1_048_576, let parsed = parse(input) else { return true }
        for nested in parsed.substitutions where requiresMac(nested, depth: depth + 1) {
            return true
        }
        return classify(tokens: parsed.tokens, depth: depth)
    }

    static func tokenize(_ text: String) -> [Token]? {
        parse(text)?.tokens
    }

    static func parse(_ text: String) -> Parsed? {
        var scanner = Scanner(Array(text.utf8))
        return scanner.parseAll()
    }

    private static func classify(tokens: [Token], depth: Int) -> Bool {
        var commandPosition = true
        var redirectTarget = false
        var wrapper: String?
        var optionArgument = false
        var interpreter: String?
        var interpreterOptionArg = false
        var shellArgument = false

        for token in tokens {
            switch token {
            case .boundary:
                commandPosition = true; redirectTarget = false; wrapper = nil
                interpreter = nil; interpreterOptionArg = false
                shellArgument = false; optionArgument = false
            case .redirect:
                redirectTarget = true
            case .word(let word, let dynamic):
                if redirectTarget { redirectTarget = false; continue }
                if shellArgument {
                    if dynamic || requiresMac(word, depth: depth + 1) { return true }
                    shellArgument = false; interpreter = nil
                    continue
                }
                if interpreter != nil {
                    if interpreterOptionArg { interpreterOptionArg = false; continue }
                    if word == "-o" || word == "+o" {
                        interpreterOptionArg = true
                    } else if word == "--" {
                        interpreter = nil
                    } else if word.hasPrefix("-"), !word.hasPrefix("--"), word.dropFirst().contains("c") {
                        shellArgument = true
                    } else if !word.hasPrefix("-"), !word.hasPrefix("+") {
                        interpreter = nil
                    }
                    continue
                }
                guard commandPosition else { continue }
                if optionArgument { optionArgument = false; continue }
                if let currentWrapper = wrapper, word.hasPrefix("-") {
                    if word == "--" {
                        wrapper = nil
                        continue
                    }
                    if currentWrapper == "env", envOptionArgs.contains(word) {
                        optionArgument = true
                    } else if currentWrapper == "env", word == "-S" || word.hasPrefix("--split-string") {
                        return true
                    } else if currentWrapper == "exec", word == "-a" {
                        optionArgument = true
                    } else if currentWrapper == "xargs", xargsOptionArgs.contains(word) {
                        optionArgument = true
                    }
                    continue
                }
                if wrapper == nil || wrapper == "env", let equals = word.firstIndex(of: "="), isName(word[..<equals]) {
                    continue
                }
                if wrapper == nil, reserved.contains(word) { continue }
                // A bare "[" invokes the POSIX test utility. Longer bracket
                // patterns in command position can expand to an unknown program.
                guard !word.isEmpty, !dynamic || word == "[" else { return true }
                let name = (word as NSString).lastPathComponent
                if localPrograms.contains(name) { return true }
                if prefixWords.contains(name) { wrapper = name; continue }
                if ["eval", "source", "."].contains(name) { return true }
                if shellPrograms.contains(name) { interpreter = name }
                wrapper = nil
                commandPosition = false
            }
        }
        return redirectTarget || optionArgument || shellArgument || interpreterOptionArg
    }

    private static func isName(_ word: Substring) -> Bool {
        func letter(_ c: UInt8) -> Bool { c == 95 || (65...90).contains(c) || (97...122).contains(c) }
        guard let first = word.utf8.first, letter(first) else { return false }
        return word.utf8.dropFirst().allSatisfy { letter($0) || (48...57).contains($0) }
    }

    // MARK: - State-Machine Lexer

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        var tokens: [Token] = []
        var substitutions: [String] = []
        var word: [UInt8] = []
        var hasWord = false
        var dynamic = false

        init(_ bytes: [UInt8]) {
            self.bytes = bytes
        }

        mutating func flush() {
            if hasWord {
                tokens.append(.word(String(decoding: word, as: UTF8.self), dynamic: dynamic))
            }
            word.removeAll(keepingCapacity: true)
            hasWord = false
            dynamic = false
        }

        mutating func parseAll() -> Parsed? {
            while index < bytes.count {
                let c = bytes[index]
                index += 1
                if c == 0 { return nil }
                switch c {
                case 39: // '
                    guard scanSingleQuote() else { return nil }
                case 34: // "
                    guard scanDoubleQuote() else { return nil }
                case 92: // \
                    guard index < bytes.count else { return nil }
                    let next = bytes[index]
                    index += 1
                    if next == 0 { return nil }
                    if next != 10 { word.append(next); hasWord = true }
                case 36: // $
                    guard scanDollar(inDoubleQuote: false) else { return nil }
                case 96: // `
                    guard scanBacktick(inDoubleQuote: false) else { return nil }
                case 32, 9, 13: // space, tab, CR
                    flush()
                case 10, 59, 38, 124, 40, 41: // \n ; & | ( )
                    flush()
                    tokens.append(.boundary)
                case 60, 62: // < >
                    guard scanRedirectOrProcessSub(c) else { return nil }
                case 35 where !hasWord: // # comment
                    while index < bytes.count && bytes[index] != 10 { index += 1 }
                default:
                    if c == 42 || c == 63 || c == 91 { dynamic = true } // * ? [
                    word.append(c)
                    hasWord = true
                }
            }
            flush()
            return Parsed(tokens: tokens, substitutions: substitutions)
        }

        private mutating func scanSingleQuote() -> Bool {
            hasWord = true
            while index < bytes.count {
                let c = bytes[index]
                index += 1
                if c == 0 { return false }
                if c == 39 { return true }
                word.append(c)
            }
            return false
        }

        private mutating func scanDoubleQuote() -> Bool {
            hasWord = true
            while index < bytes.count {
                let c = bytes[index]
                index += 1
                if c == 0 { return false }
                if c == 34 { return true }
                if c == 92 {
                    guard index < bytes.count else { return false }
                    let next = bytes[index]
                    if next == 0 { return false }
                    if [34, 36, 92, 96, 10].contains(next) {
                        index += 1
                        if next != 10 { word.append(next) }
                    } else {
                        word.append(c)
                    }
                } else if c == 36 {
                    guard scanDollar(inDoubleQuote: true) else { return false }
                } else if c == 96 {
                    guard scanBacktick(inDoubleQuote: true) else { return false }
                } else {
                    word.append(c)
                }
            }
            return false
        }

        private mutating func scanDollar(inDoubleQuote: Bool) -> Bool {
            guard index < bytes.count else {
                word.append(36); hasWord = true
                return true
            }
            let next = bytes[index]
            if !inDoubleQuote, next == 39 { // $'...' ANSI-C quoting
                index += 1
                return scanANSICQuote()
            }
            if !inDoubleQuote, next == 34 { // $"..." locale string
                index += 1
                return scanDoubleQuote()
            }
            if next == 40 { // $( or $((
                index += 1
                hasWord = true
                dynamic = true
                if index < bytes.count, bytes[index] == 40 {
                    index += 1
                    return scanArithmeticExpansion()
                }
                return scanCommandSubstitution()
            }
            dynamic = true
            hasWord = true
            word.append(36)
            return true
        }

        private mutating func scanANSICQuote() -> Bool {
            hasWord = true
            while index < bytes.count {
                let c = bytes[index]
                index += 1
                if c == 0 { return false }
                if c == 39 { return true }
                if c != 92 {
                    word.append(c)
                    continue
                }
                guard index < bytes.count else { return false }
                let esc = bytes[index]
                index += 1
                if esc == 0 { return false }
                switch esc {
                case 39, 34, 92, 63: word.append(esc)
                case 97: word.append(7)   // \a
                case 98: word.append(8)   // \b
                case 101, 69: word.append(27) // \e \E
                case 102: word.append(12) // \f
                case 110: word.append(10) // \n
                case 114: word.append(13) // \r
                case 116: word.append(9)  // \t
                case 118: word.append(11) // \v
                case 99: // \cX
                    guard index < bytes.count else { return false }
                    let ctrl = bytes[index]
                    index += 1
                    if ctrl == 0 { return false }
                    word.append(ctrl & 0x1F)
                case 120: // \xHH
                    guard let value = readHex(maxDigits: 2), value != 0 else {
                        word.append(92); word.append(esc)
                        continue
                    }
                    word.append(UInt8(value & 0xFF))
                case 117, 85: // \uHHHH, \UHHHHHHHH
                    let limit = esc == 117 ? 4 : 8
                    guard let value = readHex(maxDigits: limit), value != 0,
                          let scalar = UnicodeScalar(value) else { return false }
                    word.append(contentsOf: String(scalar).utf8)
                case 48...55: // octal \NNN
                    var value = UInt32(esc - 48)
                    for _ in 0 ..< 2 where index < bytes.count && (48...55).contains(bytes[index]) {
                        value = (value << 3) | UInt32(bytes[index] - 48)
                        index += 1
                    }
                    let byte = UInt8(value & 0xFF)
                    if byte == 0 { return false }
                    word.append(byte)
                default:
                    word.append(92)
                    word.append(esc)
                }
            }
            return false
        }

        private mutating func readHex(maxDigits: Int) -> UInt32? {
            var count = 0
            var value: UInt32 = 0
            while count < maxDigits, index < bytes.count, let digit = hexValue(bytes[index]) {
                value = (value << 4) | digit
                index += 1
                count += 1
            }
            return count > 0 ? value : nil
        }

        private func hexValue(_ byte: UInt8) -> UInt32? {
            switch byte {
            case 48...57: UInt32(byte - 48)
            case 65...70: UInt32(byte - 55)
            case 97...102: UInt32(byte - 87)
            default: nil
            }
        }

        private mutating func scanArithmeticExpansion() -> Bool {
            var depth = 0
            while index < bytes.count {
                let c = bytes[index]
                index += 1
                if c == 0 { return false }
                if c == 92 {
                    guard index < bytes.count else { return false }
                    index += 1
                    continue
                }
                if c == 96 {
                    guard scanBacktick(inDoubleQuote: false) else { return false }
                    continue
                }
                if c == 36, index < bytes.count, bytes[index] == 40 {
                    index += 1
                    if index < bytes.count, bytes[index] == 40 {
                        index += 1
                        guard scanArithmeticExpansion() else { return false }
                    } else {
                        guard scanCommandSubstitution() else { return false }
                    }
                    continue
                }
                if c == 40 {
                    depth += 1
                } else if c == 41 {
                    if depth == 0 {
                        guard index < bytes.count, bytes[index] == 41 else { return false }
                        index += 1
                        return true
                    }
                    depth -= 1
                }
            }
            return false
        }

        private mutating func scanCommandSubstitution() -> Bool {
            guard let inner = readBalancedParens() else { return false }
            substitutions.append(inner)
            return true
        }

        private mutating func scanBacktick(inDoubleQuote: Bool) -> Bool {
            hasWord = true
            dynamic = true
            var inner: [UInt8] = []
            while index < bytes.count {
                let c = bytes[index]
                index += 1
                if c == 0 { return false }
                if c == 96 {
                    substitutions.append(String(decoding: inner, as: UTF8.self))
                    return true
                }
                if c == 92 {
                    guard index < bytes.count else { return false }
                    let next = bytes[index]
                    if next == 0 { return false }
                    if next == 36 || next == 96 || next == 92 || (inDoubleQuote && next == 34) {
                        index += 1
                        inner.append(next)
                    } else {
                        inner.append(c)
                    }
                } else {
                    inner.append(c)
                }
            }
            return false
        }

        private mutating func scanRedirectOrProcessSub(_ op: UInt8) -> Bool {
            if index < bytes.count, bytes[index] == 40 { // <(...) or >(...)
                index += 1
                flush()
                guard let inner = readBalancedParens() else { return false }
                substitutions.append(inner)
                tokens.append(.word("", dynamic: true))
                return true
            }
            if op == 60, index < bytes.count, bytes[index] == 60 {
                if index + 1 < bytes.count, bytes[index + 1] == 60 { // <<< here-string
                    index += 2
                    if hasWord && word.allSatisfy({ (48...57).contains($0) }) { word.removeAll(); hasWord = false }
                    flush()
                    tokens.append(.redirect)
                    return true
                }
                // Heredoc body could hide unparsed commands; fail closed.
                return false
            }
            if hasWord && word.allSatisfy({ (48...57).contains($0) }) { word.removeAll(); hasWord = false }
            flush()
            tokens.append(.redirect)
            if index < bytes.count, [38, 62, 124].contains(bytes[index]) { index += 1 }
            return true
        }

        private mutating func readBalancedParens() -> String? {
            let start = index
            var depth = 1
            var quote: UInt8 = 0
            while index < bytes.count {
                let c = bytes[index]
                index += 1
                if c == 0 { return nil }
                if quote == 39 {
                    if c == 39 { quote = 0 }
                    continue
                }
                if c == 92 {
                    guard index < bytes.count else { return nil }
                    if quote == 34, ![34, 36, 92, 96, 10].contains(bytes[index]) { continue }
                    index += 1
                    continue
                }
                if quote == 34 {
                    if c == 34 { quote = 0 }
                    continue
                }
                if c == 36, index < bytes.count, bytes[index] == 39 {
                    index += 1
                    while index < bytes.count {
                        let ac = bytes[index]; index += 1
                        if ac == 0 { return nil }
                        if ac == 92 { guard index < bytes.count else { return nil }; index += 1; continue }
                        if ac == 39 { break }
                    }
                    continue
                }
                if c == 34 || c == 39 {
                    quote = c
                } else if c == 40 {
                    depth += 1
                } else if c == 41 {
                    depth -= 1
                    if depth == 0 {
                        return String(decoding: bytes[start ..< (index - 1)], as: UTF8.self)
                    }
                }
            }
            return nil
        }
    }
}
