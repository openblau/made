#if os(macOS)
import Foundation

// MARK: - Terminal Lifecycle Events, Multi-Format Capture & Atomic Local Send

struct DroneTerminalLifecycleEvent: Equatable, Sendable {
    enum Kind: String, Sendable {
        case created
        case attached
        case detached
        case exited
        case closed
        case updated
    }

    let kind: Kind
    let sessionID: DroneSessionID
    let pairingID: UUID
    let workspace: String
    let label: String?
    let state: DroneTerminalRuntimeState
    let exitCode: Int32?
}

enum DroneCaptureFormat: String, Codable, Equatable, Sendable {
    case text
    case vt
    case html
}

struct DroneCaptureOptions: Equatable, Sendable {
    var format: DroneCaptureFormat = .text
    var trim = false
    var unwrap = false
    var viewport = false
    var lines: Int?
    var fromOffset: UInt64?

    init(
        format: DroneCaptureFormat = .text,
        trim: Bool = false,
        unwrap: Bool = false,
        viewport: Bool = false,
        lines: Int? = nil,
        fromOffset: UInt64? = nil
    ) {
        self.format = format
        self.trim = trim
        self.unwrap = unwrap
        self.viewport = viewport
        self.lines = lines
        self.fromOffset = fromOffset
    }
}

struct DroneCaptureResult: Equatable, Sendable {
    let content: String
    let format: DroneCaptureFormat
    let altScreen: Bool
    let columns: Int
    let rows: Int
    let offset: UInt64
    let truncated: Bool
}

enum DroneTerminalSendPart: Equatable, Sendable {
    case paste(String)
    case text(String)
    case key(bytes: Data, tmuxKeyName: String)
}

struct DroneTerminalLocalSummary: Equatable, Sendable {
    let sessionID: DroneSessionID
    let pairingID: UUID
    let workspaceID: UUID
    let workspace: String
    let label: String?
    let state: DroneTerminalRuntimeState
    let columns: UInt16
    let rows: UInt16
    let createdAt: Date
    let exitCode: Int32?
    let altScreen: Bool
    let bracketedPaste: Bool
    let cursorOffset: UInt64
    let keepOpenOnExit: Bool
}

// MARK: - Multi-Format VT Screen Capture (`text` | `vt` | `html`)

extension DroneVTScreenTracker {
    mutating func capture(options: DroneCaptureOptions) -> DroneCaptureResult {
        let snap = captureSnapshot()
        let sourceRows: [ScrollbackRow]
        if snap.altScreen || options.viewport {
            sourceRows = snap.viewport
        } else if options.lines != nil {
            sourceRows = snap.scrollback + snap.viewport
        } else {
            sourceRows = snap.viewport
        }

        let logicalRows = options.unwrap ? Self.rejoinWrappedRows(sourceRows) : sourceRows.map(\.cells)
        var renderedLines = logicalRows.map { cells -> String in
            switch options.format {
            case .text: Self.renderPlainRow(cells, trimTrailingSpaces: options.trim)
            case .vt: Self.renderVTRow(cells, trimTrailingSpaces: options.trim)
            case .html: Self.renderHTMLRow(cells, trimTrailingSpaces: options.trim)
            }
        }

        if options.trim {
            while renderedLines.last?.isEmpty == true {
                renderedLines.removeLast()
            }
        }

        if let maxLines = options.lines, maxLines > 0, renderedLines.count > maxLines {
            renderedLines = Array(renderedLines.suffix(maxLines))
        }

        let content: String
        if options.format == .html {
            content = "<pre class=\"drone-capture\">" + renderedLines.joined(separator: "\n") + "</pre>"
        } else {
            content = renderedLines.joined(separator: "\n")
        }

        return DroneCaptureResult(
            content: content,
            format: options.format,
            altScreen: snap.altScreen,
            columns: snap.columns,
            rows: snap.rows,
            offset: 0,
            truncated: false
        )
    }

    private static func rejoinWrappedRows(_ rows: [ScrollbackRow]) -> [[Cell]] {
        var result: [[Cell]] = []
        var current: [Cell] = []
        for row in rows {
            current.append(contentsOf: row.cells)
            if !row.softWrapped {
                result.append(current)
                current = []
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func lastContentIndex(in cells: [Cell], includeStyledBlanks: Bool) -> Int {
        for idx in stride(from: cells.count - 1, through: 0, by: -1) {
            let cell = cells[idx]
            if cell.width == 0 { return idx }
            if cell.scalar != 0x20 { return idx }
            if includeStyledBlanks && cell.style != .default { return idx }
        }
        return -1
    }

    private static func renderPlainRow(_ cells: [Cell], trimTrailingSpaces: Bool) -> String {
        let limit = trimTrailingSpaces ? lastContentIndex(in: cells, includeStyledBlanks: false) : (cells.count - 1)
        guard limit >= 0 else { return "" }
        var line = ""
        line.reserveCapacity(limit + 1)
        for idx in 0 ... limit {
            let cell = cells[idx]
            if cell.width == 0 { continue }
            if let scalar = UnicodeScalar(cell.scalar) {
                line.unicodeScalars.append(scalar)
            }
        }
        if trimTrailingSpaces {
            while line.last == " " { line.removeLast() }
        }
        return line
    }

    private static func renderVTRow(_ cells: [Cell], trimTrailingSpaces: Bool) -> String {
        let limit = trimTrailingSpaces ? lastContentIndex(in: cells, includeStyledBlanks: true) : (cells.count - 1)
        guard limit >= 0 else { return "" }
        var line = ""
        var activeStyle: Style = .default
        for idx in 0 ... limit {
            let cell = cells[idx]
            if cell.width == 0 { continue }
            if cell.style != activeStyle {
                line += sgrCode(for: cell.style)
                activeStyle = cell.style
            }
            if let scalar = UnicodeScalar(cell.scalar) {
                line.unicodeScalars.append(scalar)
            }
        }
        if activeStyle != .default {
            line += "\u{1B}[0m"
        }
        return line
    }

    private static func renderHTMLRow(_ cells: [Cell], trimTrailingSpaces: Bool) -> String {
        let limit = trimTrailingSpaces ? lastContentIndex(in: cells, includeStyledBlanks: true) : (cells.count - 1)
        guard limit >= 0 else { return "" }
        var out = ""
        var openSpan = false
        var activeStyle: Style = .default
        for idx in 0 ... limit {
            let cell = cells[idx]
            if cell.width == 0 { continue }
            if cell.style != activeStyle {
                if openSpan {
                    out += "</span>"
                    openSpan = false
                }
                activeStyle = cell.style
                if let css = cssInlineStyle(for: activeStyle) {
                    out += "<span style=\"\(css)\">"
                    openSpan = true
                }
            }
            if let scalar = UnicodeScalar(cell.scalar) {
                appendEscapedHTML(scalar, to: &out)
            }
        }
        if openSpan { out += "</span>" }
        return out
    }

    private static func appendEscapedHTML(_ scalar: UnicodeScalar, to out: inout String) {
        switch scalar.value {
        case 0x26: out += "&amp;"
        case 0x3C: out += "&lt;"
        case 0x3E: out += "&gt;"
        case 0x22: out += "&quot;"
        case 0x27: out += "&#39;"
        default: out.unicodeScalars.append(scalar)
        }
    }

    private static func sgrCode(for style: Style) -> String {
        if style == .default { return "\u{1B}[0m" }
        var parts = ["0"]
        if style.attributes & (1 << 0) != 0 { parts.append("1") }
        if style.attributes & (1 << 1) != 0 { parts.append("2") }
        if style.attributes & (1 << 2) != 0 { parts.append("3") }
        if style.attributes & (1 << 3) != 0 { parts.append("4") }
        if style.attributes & (1 << 4) != 0 { parts.append("5") }
        if style.attributes & (1 << 5) != 0 { parts.append("7") }
        if style.attributes & (1 << 6) != 0 { parts.append("8") }
        if style.attributes & (1 << 7) != 0 { parts.append("9") }
        appendColorSGR(style.foreground, foreground: true, to: &parts)
        appendColorSGR(style.background, foreground: false, to: &parts)
        return "\u{1B}[\(parts.joined(separator: ";"))m"
    }

    private static func appendColorSGR(_ color: Color, foreground: Bool, to parts: inout [String]) {
        switch color {
        case .default: break
        case .indexed(let idx) where idx < 8: parts.append(String((foreground ? 30 : 40) + Int(idx)))
        case .indexed(let idx) where idx < 16: parts.append(String((foreground ? 90 : 100) + Int(idx) - 8))
        case .indexed(let idx): parts.append("\(foreground ? 38 : 48);5;\(idx)")
        case .rgb(let red, let green, let blue): parts.append("\(foreground ? 38 : 48);2;\(red);\(green);\(blue)")
        }
    }

    private static func cssInlineStyle(for style: Style) -> String? {
        if style == .default { return nil }
        var rules: [String] = []
        if style.attributes & (1 << 0) != 0 { rules.append("font-weight:bold") }
        if style.attributes & (1 << 1) != 0 { rules.append("opacity:0.7") }
        if style.attributes & (1 << 2) != 0 { rules.append("font-style:italic") }
        if style.attributes & (1 << 3) != 0 { rules.append("text-decoration:underline") }
        if style.attributes & (1 << 7) != 0 { rules.append("text-decoration:line-through") }
        if let fg = cssColor(style.foreground) { rules.append("color:\(fg)") }
        if let bg = cssColor(style.background) { rules.append("background-color:\(bg)") }
        return rules.isEmpty ? nil : rules.joined(separator: ";")
    }

    private static func cssColor(_ color: Color) -> String? {
        switch color {
        case .default: return nil
        case .rgb(let red, let green, let blue): return String(format: "#%02x%02x%02x", red, green, blue)
        case .indexed(let idx):
            let ansi16 = [
                "#000000", "#cc0000", "#00aa00", "#aa5500", "#0000aa", "#aa00aa", "#00aaaa", "#aaaaaa",
                "#555555", "#ff5555", "#55ff55", "#ffff55", "#5555ff", "#ff55ff", "#55ffff", "#ffffff",
            ]
            if idx < 16 { return ansi16[Int(idx)] }
            if idx < 232 {
                let offset = Int(idx) - 16
                let r = (offset / 36) * 51
                let g = ((offset / 6) % 6) * 51
                let b = (offset % 6) * 51
                return String(format: "#%02x%02x%02x", r, g, b)
            }
            let gray = 8 + (Int(idx) - 232) * 10
            return String(format: "#%02x%02x%02x", gray, gray, gray)
        }
    }
}

// MARK: - Local Control API v2 Terminal Engine Extensions

extension DroneTerminalEngine {
    /// Lists all known terminals (live or optionally including finished) for local `sessions.list`.
    func listLocalSummaries(includeFinished: Bool = false) -> [DroneTerminalLocalSummary] {
        sessions.values
            .filter { includeFinished || ($0.record.closedAt == nil && (!$0.record.exited || $0.keepOpenOnExit)) }
            .sorted { $0.record.createdAt < $1.record.createdAt }
            .map(makeLocalSummary)
    }

    func localSummary(for sessionID: DroneSessionID) -> DroneTerminalLocalSummary? {
        sessions[sessionID].map(makeLocalSummary)
    }

    func setLabel(_ label: String, for sessionID: DroneSessionID) throws -> DroneTerminalLocalSummary {
        guard let session = sessions[sessionID] else { throw DroneTerminalError.invalidSession }
        session.record.label = label
        scheduleDebouncedPersistInternal()
        emitLifecycle(.updated, for: session)
        return makeLocalSummary(session)
    }

    /// Creates a local-socket-only raw-PTY session executing `argv` directly without `/bin/sh -c`
    /// (`drone run --pty [--keep-open] -- <argv...>`).
    func createLocalPTYSession(
        workspaceID: UUID,
        workspaceKey: String?,
        workingDirectory: URL,
        executable: String,
        arguments: [String],
        localEnvironment: [String: String],
        label: String?,
        columns: UInt16 = 80,
        rows: UInt16 = 24,
        keepOpenOnExit: Bool = false,
        pairingID: UUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    ) async throws -> DroneTerminalLocalSummary {
        guard !isShutDown else { throw DroneTerminalError.invalidState }
        guard columns > 0, rows > 0,
              columns <= DroneLimits.maxTerminalColumns,
              rows <= DroneLimits.maxTerminalRows
        else { throw DroneTerminalError.malformedInput }
        let sessionID = DroneSessionID()
        let workspaceIdentifier = workspaceKey ?? workspaceID.uuidString.lowercased()
        let environment = terminalEnvironment(
            requested: [:],
            sessionID: sessionID,
            workspace: workspaceIdentifier,
            localOverrides: localEnvironment
        )
        let name = Self.tmuxNameInternal(for: sessionID)
        let now = Date()
        let record = Record(
            sessionID: sessionID,
            pairingID: pairingID,
            workspaceID: workspaceID,
            tmuxName: name,
            environment: [:],
            columns: columns,
            rows: rows,
            cursor: .zero,
            createdAt: now,
            closedAt: nil,
            exited: false,
            lastOutputTimestamp: nil,
            backendMode: backendMode,
            workspaceKey: workspaceKey,
            label: label,
            exitCode: nil
        )
        let session = Session(
            record: record,
            configuration: configuration,
            recovered: false,
            outputTap: outputTapFactory?(sessionID)
        )
        session.keepOpenOnExit = keepOpenOnExit
        sessions[sessionID] = session

        let spec = DroneTerminalSessionLaunchSpec(
            sessionID: sessionID,
            tmuxName: name,
            workingDirectory: workingDirectory.path,
            environment: environment,
            columns: columns,
            rows: rows,
            executableOverride: executable,
            argumentsOverride: arguments
        )
        do {
            try await persistImmediateInternal()
            let pty = try await backend.startSession(spec, isRecovery: false)
            guard sessions[sessionID] === session, session.record.closedAt == nil, !isShutDown else {
                await backend.terminateSession(pty: pty, sessionName: name, environment: environment, waitForExit: false)
                throw DroneTerminalError.invalidState
            }
            attachPTY(pty, to: session)
            scheduleIdleCompactionInternal(for: session)
            emitLifecycle(.created, for: session)
        } catch {
            stopPTYStream(for: session)
            let pty = session.pty
            session.pty = nil
            sessions.removeValue(forKey: sessionID)
            await backend.terminateSession(pty: pty, sessionName: name, environment: environment, waitForExit: false)
            throw error
        }
        return makeLocalSummary(session)
    }

    func closeLocal(_ sessionID: DroneSessionID) async throws {
        guard let session = sessions[sessionID] else { throw DroneTerminalError.invalidSession }
        try await close(sessionID, pairingID: session.record.pairingID, connectionID: nil)
    }

    /// Captures viewport, scrollback lines, or raw bytes from offset using `DroneVTScreenTracker`
    /// with opt-in legacy `DroneTmux` fallback. Caller applies `DroneStreamingSecretScrubber`
    /// before emission so secrets are always stripped.
    func captureLocal(
        _ sessionID: DroneSessionID,
        options: DroneCaptureOptions
    ) async throws -> DroneCaptureResult {
        guard let session = sessions[sessionID] else { throw DroneTerminalError.invalidSession }
        let currentOffset = session.buffer.endCursor.offset

        if let fromOffset = options.fromOffset {
            let chunks = session.buffer.chunks
            var raw = Data()
            var truncated = false
            if fromOffset < session.buffer.baseCursor.offset {
                truncated = true
            }
            for chunk in chunks {
                let chunkEnd = chunk.offset + UInt64(chunk.data.count)
                guard chunkEnd > fromOffset else { continue }
                if chunk.offset >= fromOffset {
                    raw.append(chunk.data)
                } else {
                    let skip = Int(fromOffset - chunk.offset)
                    if skip < chunk.data.count {
                        raw.append(chunk.data.dropFirst(skip))
                    }
                }
            }
            let rendered = Self.formatCapturedData(raw, options: options, columns: Int(session.record.columns), rows: Int(session.record.rows))
            return DroneCaptureResult(
                content: rendered,
                format: options.format,
                altScreen: session.vtTracker.modes.alternateScreen,
                columns: Int(session.record.columns),
                rows: Int(session.record.rows),
                offset: currentOffset,
                truncated: truncated
            )
        }

        if backendMode == .legacyTmux,
           session.record.closedAt == nil, !session.record.exited,
           let external = try? await backend.captureExternalPane(
               sessionName: session.record.tmuxName,
               preserveEscapeSequences: options.format != .text,
               joinWrappedLines: options.unwrap,
               lines: options.viewport ? nil : options.lines,
               environment: terminalEnvironment(for: session.record)
           ) {
            let rendered = Self.formatExternalPaneData(external, options: options, columns: Int(session.record.columns), rows: Int(session.record.rows))
            return DroneCaptureResult(
                content: rendered,
                format: options.format,
                altScreen: session.vtTracker.modes.alternateScreen,
                columns: Int(session.record.columns),
                rows: Int(session.record.rows),
                offset: currentOffset,
                truncated: false
            )
        }

        // If the session was idle-compacted and caller asks for `--lines`, rebuild scrollback
        // from the session's retained raw output ring if scrollback rows were cleared.
        if let requestedLines = options.lines, requestedLines > Int(session.record.rows),
           session.vtTracker.scrollbackRows.isEmpty, !session.buffer.chunks.isEmpty {
            var rebuilt = DroneVTScreenTracker(columns: session.record.columns, rows: session.record.rows)
            for chunk in session.buffer.chunks where !chunk.data.isEmpty {
                rebuilt.feed(chunk.data, collectQueryResponses: false)
            }
            var result = rebuilt.capture(options: options)
            result = DroneCaptureResult(
                content: result.content,
                format: result.format,
                altScreen: result.altScreen,
                columns: result.columns,
                rows: result.rows,
                offset: currentOffset,
                truncated: result.truncated
            )
            return result
        }

        let captured = session.vtTracker.capture(options: options)
        return DroneCaptureResult(
            content: captured.content,
            format: captured.format,
            altScreen: captured.altScreen,
            columns: captured.columns,
            rows: captured.rows,
            offset: currentOffset,
            truncated: captured.truncated
        )
    }

    /// Reads any scrollback bytes produced strictly after `byteOffset` for `capture --follow`.
    func readLocalFollowBytes(
        _ sessionID: DroneSessionID,
        afterOffset byteOffset: UInt64
    ) throws -> (data: Data, nextOffset: UInt64, isFinal: Bool) {
        guard let session = sessions[sessionID] else { throw DroneTerminalError.invalidSession }
        let chunks = session.buffer.chunks
        var out = Data()
        var nextOffset = byteOffset
        for chunk in chunks {
            let chunkEnd = chunk.offset + UInt64(chunk.data.count)
            guard chunkEnd > nextOffset else { continue }
            if chunk.offset >= nextOffset {
                out.append(chunk.data)
            } else {
                let skip = Int(nextOffset - chunk.offset)
                if skip < chunk.data.count {
                    out.append(chunk.data.dropFirst(skip))
                }
            }
            nextOffset = chunkEnd
        }
        let isFinal = session.record.exited || session.record.closedAt != nil
        return (out, max(nextOffset, session.buffer.endCursor.offset), isFinal)
    }

    /// Waits without polling until new output arrives or the session exits/closes.
    func waitForLocalOutput(_ sessionID: DroneSessionID, afterOffset: UInt64) async throws {
        guard let session = sessions[sessionID] else { throw DroneTerminalError.invalidSession }
        if session.buffer.endCursor.offset > afterOffset || session.record.exited || session.record.closedAt != nil {
            return
        }
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled,
                      let current = sessions[sessionID],
                      current.buffer.endCursor.offset <= afterOffset,
                      !current.record.exited,
                      current.record.closedAt == nil
                else {
                    continuation.resume()
                    return
                }
                outputWaiters[sessionID, default: [:]][token] = continuation
            }
        } onCancel: {
            Task { await self.cancelOutputWaiterPublic(sessionID: sessionID, token: token) }
        }
    }

    /// Delivers multi-part paste/text/key payloads atomically in a SINGLE server-side PTY write,
    /// respecting bracketed-paste mode without submit races.
    func sendLocalParts(
        _ parts: [DroneTerminalSendPart],
        to sessionID: DroneSessionID,
        encodePaste: (String, Bool) -> Data
    ) throws -> (bytesWritten: Int, bracketedPaste: Bool) {
        guard let session = sessions[sessionID],
              session.record.closedAt == nil,
              !session.record.exited
        else { throw DroneTerminalError.invalidState }
        guard let pty = session.pty else { throw DroneTerminalError.invalidState }
        let bracketed = session.vtTracker.modes.bracketedPaste
        var payload = Data()
        for part in parts {
            switch part {
            case .paste(let text):
                payload.append(encodePaste(text, bracketed))
            case .text(let text):
                payload.append(contentsOf: text.utf8)
            case .key(let bytes, _):
                payload.append(bytes)
            }
        }
        guard !payload.isEmpty, payload.count <= DroneLimits.maxInputBytes * 2 else {
            throw DroneTerminalError.malformedInput
        }
        try pty.write(payload)
        return (payload.count, bracketed)
    }

    func localModes(for sessionID: DroneSessionID) throws -> DroneVTModes {
        guard let session = sessions[sessionID] else { throw DroneTerminalError.invalidSession }
        return session.vtTracker.modes
    }

    private func makeLocalSummary(_ session: Session) -> DroneTerminalLocalSummary {
        let snap = snapshotInternal(session)
        return DroneTerminalLocalSummary(
            sessionID: session.record.sessionID,
            pairingID: session.record.pairingID,
            workspaceID: session.record.workspaceID,
            workspace: session.record.workspaceKey ?? session.record.workspaceID.uuidString.lowercased(),
            label: session.record.label,
            state: snap.state,
            columns: session.record.columns,
            rows: session.record.rows,
            createdAt: session.record.createdAt,
            exitCode: session.record.exitCode,
            altScreen: session.vtTracker.modes.alternateScreen,
            bracketedPaste: session.vtTracker.modes.bracketedPaste,
            cursorOffset: session.buffer.endCursor.offset,
            keepOpenOnExit: session.keepOpenOnExit
        )
    }

    private static func formatCapturedData(
        _ data: Data,
        options: DroneCaptureOptions,
        columns: Int,
        rows: Int
    ) -> String {
        if options.format == .vt && !options.trim && !options.unwrap {
            return String(decoding: data, as: UTF8.self)
        }
        var tracker = DroneVTScreenTracker(
            columns: UInt16(clamping: max(1, columns)),
            rows: UInt16(clamping: max(1, rows))
        )
        tracker.feed(data, collectQueryResponses: false)
        var effective = options
        effective.viewport = false
        if effective.lines == nil { effective.lines = DroneVTScreenTracker.maxScrollbackRows }
        return tracker.capture(options: effective).content
    }

    private static func formatExternalPaneData(
        _ data: Data,
        options: DroneCaptureOptions,
        columns: Int,
        rows: Int
    ) -> String {
        if options.format == .html {
            var tracker = DroneVTScreenTracker(
                columns: UInt16(clamping: max(1, columns)),
                rows: UInt16(clamping: max(1, rows))
            )
            tracker.feed(data, collectQueryResponses: false)
            return tracker.capture(options: options).content
        }
        var lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        if options.trim {
            lines = lines.map { line in
                var trimmed = line
                while trimmed.last == " " || trimmed.last == "\r" { trimmed.removeLast() }
                return trimmed
            }
            while lines.last?.isEmpty == true { lines.removeLast() }
        }
        if let limit = options.lines, limit > 0, lines.count > limit {
            lines = Array(lines.suffix(limit))
        }
        return lines.joined(separator: "\n")
    }
}
#endif
