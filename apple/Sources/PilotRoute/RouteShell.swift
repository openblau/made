import Foundation

/// Classifies command positions without expanding variables or executing shell input.
struct RouteShell {
    typealias Token = ShellTokenizer.Token

    static var desktopPrograms: Set<String> { ShellTokenizer.localPrograms }

    static func requiresMac(_ input: String, depth: Int = 0) -> Bool {
        ShellTokenizer.requiresMac(input, depth: depth)
    }

    static func tokenize(_ text: String) -> [Token]? {
        ShellTokenizer.tokenize(text)
    }
}
