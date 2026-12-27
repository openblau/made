import AppKit

enum TerminalDropResolution: Equatable, Sendable {
    case pasteText(String)
    case uploadFiles([URL])
    case reject
}

/// Converts a drop on a terminal into the text pasted at the prompt. On local
/// surfaces, files become shell-escaped paths so agents such as Claude Code
/// attach dropped images. On remote Drone surfaces (`rendersRemote`), local Mac
/// file paths are NEVER pasted verbatim into remote shells; drops either invoke
/// the `DRONE-REX-19` upload seam or are rejected cleanly.
enum TerminalDropText {
    /// Drag pasteboards are untrusted input; bound what one drop can paste.
    static let maxFileURLs = 64
    static let maxTextBytes = 1_024 * 1_024

    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        return Array(urls.lazy.filter(\.isFileURL).prefix(maxFileURLs))
    }

    static func plainText(from pasteboard: NSPasteboard) -> String? {
        guard let string = pasteboard.string(forType: .string),
              !string.isEmpty,
              string.utf8.count <= maxTextBytes else { return nil }
        return string
    }

    static func text(from pasteboard: NSPasteboard) -> String? {
        let urls = fileURLs(from: pasteboard)
        if let text = text(forFileURLs: urls) { return text }
        return plainText(from: pasteboard)
    }

    static func resolveDrop(
        from pasteboard: NSPasteboard,
        rendersRemote: Bool,
        hasUploadHandler: Bool
    ) -> TerminalDropResolution {
        let urls = fileURLs(from: pasteboard)
        if !urls.isEmpty {
            if rendersRemote {
                return hasUploadHandler ? .uploadFiles(urls) : .reject
            }
            if let escaped = text(forFileURLs: urls) {
                return .pasteText(escaped)
            }
            return .reject
        }
        if let text = plainText(from: pasteboard) {
            return .pasteText(text)
        }
        return .reject
    }

    static func text(forFileURLs urls: [URL]) -> String? {
        let paths = urls.lazy
            .filter(\.isFileURL)
            .prefix(maxFileURLs)
            .map { shellEscaped($0.path) }
        return paths.isEmpty ? nil : paths.joined(separator: " ")
    }

    /// Backslash-escapes characters a POSIX shell would otherwise interpret.
    static func shellEscaped(_ path: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(path.count)
        for character in path {
            if shellSpecialCharacters.contains(character) {
                escaped.append("\\")
            }
            escaped.append(character)
        }
        return escaped
    }

    private static let shellSpecialCharacters: Set<Character> = [
        "\\", " ", "\t", "(", ")", "[", "]", "{", "}", "<", ">",
        "\"", "'", "`", "!", "#", "$", "&", ";", "|", "*", "?", "~",
    ]
}

// Lives here rather than in GhosttyTerminal.swift, which sits near the
// file-length ceiling.
extension GhosttyMetalView {
    /// Registering is idempotent, so re-hosting the view is harmless.
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        registerForDraggedTypes([.fileURL, .string])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let resolution = TerminalDropText.resolveDrop(
            from: sender.draggingPasteboard,
            rendersRemote: rendersRemote,
            hasUploadHandler: renderState.onRemoteFileDropUpload != nil
        )
        switch resolution {
        case .pasteText, .uploadFiles: return .copy
        case .reject: return []
        }
    }

    /// Local panes paste dropped files as shell-escaped paths (or text as-is).
    /// Remote Drone panes (`rendersRemote`) never paste local Mac paths; file
    /// drops route to `renderState.onRemoteFileDropUpload` (`DRONE-REX-19`) or
    /// are rejected fail-closed.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let resolution = TerminalDropText.resolveDrop(
            from: sender.draggingPasteboard,
            rendersRemote: rendersRemote,
            hasUploadHandler: renderState.onRemoteFileDropUpload != nil
        )
        switch resolution {
        case .pasteText(let text):
            window?.makeFirstResponder(self)
            pasteText(text)
            return true
        case .uploadFiles(let urls):
            guard let uploadHandler = renderState.onRemoteFileDropUpload else { return false }
            window?.makeFirstResponder(self)
            return uploadHandler(urls, pane)
        case .reject:
            return false
        }
    }
}
