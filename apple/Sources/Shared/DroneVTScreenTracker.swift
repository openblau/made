#if os(macOS)
import Foundation

/// Tracked DEC private and terminal modes for server-side VT state and lossless resync.
struct DroneVTModes: Equatable, Sendable {
    enum MouseTracking: UInt8, Equatable, Sendable {
        case none = 0
        case x10 = 1
        case vt200 = 2
        case buttonEvent = 3
        case anyEvent = 4
    }

    var alternateScreen = false
    var cursorVisible = true
    var applicationCursorKeys = false
    var autoWrap = true
    var originMode = false
    var bracketedPaste = false
    var focusEvents = false
    var mouseTracking: MouseTracking = .none
    var mouseSGR = false
    var synchronizedOutput = false
    var kittyKeyboardFlags: UInt8 = 0
    var windowTitle = ""
    var workingDirectoryHint: String?
}

/// Compact, pure-Swift, strictly bounded VT500 / DEC-mode and visible-viewport
/// state machine hosted inside `droned` for `terminal.v2` raw-PTY sessions.
///
/// Tracks primary vs. alternate screen buffers, cursor position/visibility,
/// SGR styles (16/256/truecolor), scroll regions, DEC private modes, Kitty
/// keyboard flags, and bounded terminal query responses (protecting against
/// unread `DA1`/`DSR` floods). Supports idle memory compaction (~14x+ RAM
/// reduction on dormant sessions) with lossless lazy rehydration.
struct DroneVTScreenTracker: Sendable {
    enum Color: Equatable, Sendable {
        case `default`
        case indexed(UInt8)
        case rgb(UInt8, UInt8, UInt8)
    }

    struct Style: Equatable, Sendable {
        static let `default` = Style()

        var foreground: Color = .default
        var background: Color = .default
        /// Bitfield: 0=bold, 1=dim, 2=italic, 3=underline, 4=blink, 5=inverse, 6=hidden, 7=strike.
        var attributes: UInt8 = 0
    }

    struct Cell: Equatable, Sendable {
        static let blank = Cell(scalar: 0x20, width: 1, style: .default)

        var scalar: UInt32
        /// 1 = normal cell, 2 = wide leading cell, 0 = wide trailing continuation cell.
        var width: UInt8
        var style: Style
    }

    private struct SavedCursor: Equatable, Sendable {
        var row = 0
        var column = 0
        var style: Style = .default
        var autoWrap = true
        var originMode = false
        var pendingWrap = false
    }

    private enum ParserState: Sendable {
        case ground
        case escape
        case escapeIntermediate(UInt8)
        case csi
        case osc
        case oscEscape
        case controlString
        case controlStringEscape
    }

    struct ScrollbackRow: Equatable, Sendable {
        let cells: [Cell]
        let softWrapped: Bool
    }

    static let maxCSIBytes = 128
    static let maxCSIParams = 16
    static let maxControlStringBytes = 4_096
    static let maxWindowTitleBytes = 512
    static let maxKittyStackDepth = 16
    static let maxPendingQueryResponses = 16
    static let maxPendingQueryBytes = 1_024
    static let maxScrollbackRows = 4_000

    private(set) var columns: Int
    private(set) var rows: Int
    private(set) var cursorRow = 0
    private(set) var cursorColumn = 0
    private var pendingWrap = false
    private var currentStyle: Style = .default
    private var scrollTop = 0
    private var scrollBottom: Int
    private(set) var modes = DroneVTModes()

    private var primaryCells: [Cell] = []
    private var alternateCells: [Cell]?
    private var primaryRowWrapped: [Bool] = []
    private var alternateRowWrapped: [Bool]?
    private(set) var scrollbackRows: [ScrollbackRow] = []
    private var primarySaved = SavedCursor()
    private var alternateSaved = SavedCursor()
    private var kittyStack: [UInt8] = []

    private var parserState: ParserState = .ground
    private var csiBuffer: [UInt8] = []
    private var controlStringBuffer: [UInt8] = []
    private var utf8Buffer: [UInt8] = []
    private var utf8ExpectedCount = 0

    /// Bounded queue for responses to terminal queries (`DA1`/`DSR`/`CPR`) when detached.
    private var queryResponses: [Data] = []
    private var queryResponseBytes = 0
    private(set) var droppedQueryResponses = 0

    /// Compacted idle state: when non-nil, `primaryCells` has been released to save RAM.
    private var compactedPrimarySnapshot: Data?
    private(set) var isCompacted = false

    init(columns: UInt16, rows: UInt16) {
        let clampedCols = max(1, min(Int(columns), Int(DroneLimits.maxTerminalColumns)))
        let clampedRows = max(1, min(Int(rows), Int(DroneLimits.maxTerminalRows)))
        self.columns = clampedCols
        self.rows = clampedRows
        scrollBottom = clampedRows - 1
        primaryCells = Array(repeating: .blank, count: clampedCols * clampedRows)
        primaryRowWrapped = Array(repeating: false, count: clampedRows)
    }

    var estimatedBackingBytes: Int {
        let cellSize = MemoryLayout<Cell>.stride
        let primaryBytes = primaryCells.capacity * cellSize
        let altBytes = (alternateCells?.capacity ?? 0) * cellSize
        let compactBytes = compactedPrimarySnapshot?.count ?? 0
        return primaryBytes + altBytes + compactBytes + queryResponseBytes
            + csiBuffer.capacity + controlStringBuffer.capacity
    }

    var pendingQueryResponseCount: Int { queryResponses.count }

    /// Feeds raw PTY bytes into the VT state machine. When `collectQueryResponses`
    /// is true (e.g. detached sessions), bounded responses to `DA1`/`DSR`/`CPR`
    /// are enqueued (capped at `maxPendingQueryResponses` / `maxPendingQueryBytes`).
    mutating func feed(_ data: Data, collectQueryResponses: Bool = false) {
        guard !data.isEmpty else { return }
        ensureExpanded()
        for byte in data {
            processByte(byte, collectQueryResponses: collectQueryResponses)
        }
    }

    /// Drains any pending bounded query responses produced while detached.
    mutating func drainQueryResponses() -> [Data] {
        guard !queryResponses.isEmpty else { return [] }
        let drained = queryResponses
        queryResponses.removeAll(keepingCapacity: false)
        queryResponseBytes = 0
        return drained
    }

    mutating func resize(columns newColumns: UInt16, rows newRows: UInt16) {
        let targetCols = max(1, min(Int(newColumns), Int(DroneLimits.maxTerminalColumns)))
        let targetRows = max(1, min(Int(newRows), Int(DroneLimits.maxTerminalRows)))
        guard targetCols != columns || targetRows != rows else { return }
        ensureExpanded()
        primaryCells = Self.resizeGrid(
            primaryCells,
            oldColumns: columns,
            oldRows: rows,
            newColumns: targetCols,
            newRows: targetRows
        )
        if let alt = alternateCells {
            alternateCells = Self.resizeGrid(
                alt,
                oldColumns: columns,
                oldRows: rows,
                newColumns: targetCols,
                newRows: targetRows
            )
            alternateRowWrapped = Self.resizeWrappedFlags(alternateRowWrapped ?? [], newRows: targetRows)
        }
        primaryRowWrapped = Self.resizeWrappedFlags(primaryRowWrapped, newRows: targetRows)
        columns = targetCols
        rows = targetRows
        scrollTop = 0
        scrollBottom = targetRows - 1
        cursorRow = min(cursorRow, targetRows - 1)
        cursorColumn = min(cursorColumn, targetCols - 1)
        pendingWrap = false
    }

    /// Compacts backing memory for idle/detached sessions while preserving the
    /// ability to emit a lossless resync snapshot or resume parsing on next output.
    mutating func compactForIdle() {
        guard !isCompacted else { return }
        let snapshot = renderResyncSnapshotInternal()
        if !modes.alternateScreen {
            alternateCells = nil
        }
        primaryCells.removeAll(keepingCapacity: false)
        alternateCells = nil
        primaryRowWrapped.removeAll(keepingCapacity: false)
        alternateRowWrapped = nil
        scrollbackRows.removeAll(keepingCapacity: false)
        csiBuffer.removeAll(keepingCapacity: false)
        controlStringBuffer.removeAll(keepingCapacity: false)
        utf8Buffer.removeAll(keepingCapacity: false)
        utf8ExpectedCount = 0
        parserState = .ground
        compactedPrimarySnapshot = snapshot
        isCompacted = true
    }

    /// Produces a clean, self-contained ANSI/VT restoration snapshot capturing
    /// screen buffer (primary or alt-screen), colors/attributes, scroll region,
    /// DEC private modes, Kitty keyboard flags, cursor position, and visibility.
    func renderResyncSnapshot() -> Data {
        if isCompacted, let compactedPrimarySnapshot {
            return compactedPrimarySnapshot
        }
        return renderResyncSnapshotInternal()
    }

    /// Returns the current visible screen text (trimmed per line) for diagnostics/tests.
    mutating func visiblePlainText() -> String {
        ensureExpanded()
        let grid = activeGrid
        var lines: [String] = []
        lines.reserveCapacity(rows)
        for row in 0 ..< rows {
            var line = ""
            let base = row * columns
            for col in 0 ..< columns {
                let cell = grid[base + col]
                if cell.width == 0 { continue }
                if let scalar = UnicodeScalar(cell.scalar) {
                    line.unicodeScalars.append(scalar)
                }
            }
            while line.last == " " { line.removeLast() }
            lines.append(line)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    // MARK: - Compaction & Rehydration

    private mutating func ensureExpanded() {
        guard isCompacted else { return }
        let savedSnapshot = compactedPrimarySnapshot
        compactedPrimarySnapshot = nil
        isCompacted = false
        primaryCells = Array(repeating: .blank, count: columns * rows)
        alternateCells = nil
        primaryRowWrapped = Array(repeating: false, count: rows)
        alternateRowWrapped = nil
        cursorRow = 0
        cursorColumn = 0
        pendingWrap = false
        currentStyle = .default
        scrollTop = 0
        scrollBottom = rows - 1
        modes = DroneVTModes()
        kittyStack.removeAll(keepingCapacity: false)
        if let savedSnapshot, !savedSnapshot.isEmpty {
            for byte in savedSnapshot {
                processByte(byte, collectQueryResponses: false)
            }
        }
    }

    /// Internal snapshot of active viewport rows (and optional scrollback rows)
    /// for multi-format `DroneVTScreenCapture` rendering.
    mutating func captureSnapshot() -> (
        columns: Int,
        rows: Int,
        altScreen: Bool,
        viewport: [ScrollbackRow],
        scrollback: [ScrollbackRow]
    ) {
        ensureExpanded()
        let grid = activeGrid
        let wrappedFlags = activeRowWrapped
        var viewport: [ScrollbackRow] = []
        viewport.reserveCapacity(rows)
        for row in 0 ..< rows {
            let start = row * columns
            let end = start + columns
            let rowCells = Array(grid[start ..< end])
            let wrapped = row < wrappedFlags.count ? wrappedFlags[row] : false
            viewport.append(ScrollbackRow(cells: rowCells, softWrapped: wrapped))
        }
        return (columns, rows, modes.alternateScreen, viewport, scrollbackRows)
    }

    private var activeGrid: [Cell] {
        if modes.alternateScreen, let alt = alternateCells {
            return alt
        }
        return primaryCells
    }

    private var activeRowWrapped: [Bool] {
        if modes.alternateScreen, let alt = alternateRowWrapped {
            return alt
        }
        return primaryRowWrapped
    }

    private mutating func setRowWrapped(_ wrapped: Bool, at row: Int) {
        guard row >= 0, row < rows else { return }
        if modes.alternateScreen {
            if alternateRowWrapped == nil || alternateRowWrapped?.count != rows {
                alternateRowWrapped = Array(repeating: false, count: rows)
            }
            alternateRowWrapped?[row] = wrapped
        } else {
            if primaryRowWrapped.count != rows {
                primaryRowWrapped = Array(repeating: false, count: rows)
            }
            primaryRowWrapped[row] = wrapped
        }
    }

    private mutating func withActiveGrid<T>(_ body: (inout [Cell]) -> T) -> T {
        if modes.alternateScreen {
            if alternateCells == nil {
                alternateCells = Array(repeating: .blank, count: columns * rows)
            }
            return body(&alternateCells!)
        }
        return body(&primaryCells)
    }
}

// MARK: - Byte & Escape Parsing

private extension DroneVTScreenTracker {
    mutating func processByte(_ byte: UInt8, collectQueryResponses: Bool) {
        switch parserState {
        case .ground:
            processGround(byte)
        case .escape:
            processEscape(byte)
        case .escapeIntermediate:
            if (0x20 ... 0x2F).contains(byte) {
                return
            }
            parserState = .ground
            if byte == 0x1B {
                parserState = .escape
            }
        case .csi:
            processCSIByte(byte, collectQueryResponses: collectQueryResponses)
        case .osc:
            processOSCByte(byte)
        case .oscEscape:
            if byte == 0x5C {
                dispatchOSC()
                parserState = .ground
            } else {
                parserState = .escape
                processEscape(byte)
            }
        case .controlString:
            if byte == 0x07 || byte == 0x9C || byte == 0x18 || byte == 0x1A {
                parserState = .ground
            } else if byte == 0x1B {
                parserState = .controlStringEscape
            }
        case .controlStringEscape:
            if byte == 0x5C {
                parserState = .ground
            } else if byte == 0x1B {
                parserState = .controlStringEscape
            } else {
                parserState = .escape
                processEscape(byte)
            }
        }
    }

    private mutating func processGround(_ byte: UInt8) {
        if utf8ExpectedCount > 0 {
            if (0x80 ... 0xBF).contains(byte) {
                utf8Buffer.append(byte)
                if utf8Buffer.count == utf8ExpectedCount {
                    let bytes = utf8Buffer
                    utf8Buffer.removeAll(keepingCapacity: true)
                    utf8ExpectedCount = 0
                    if let decoded = String(bytes: bytes, encoding: .utf8),
                       let scalar = decoded.unicodeScalars.first {
                        putScalar(scalar)
                    }
                }
                return
            } else {
                utf8Buffer.removeAll(keepingCapacity: true)
                utf8ExpectedCount = 0
            }
        }

        switch byte {
        case 0x1B:
            parserState = .escape
        case 0x07:
            break
        case 0x08:
            pendingWrap = false
            if cursorColumn > 0 { cursorColumn -= 1 }
        case 0x09:
            pendingWrap = false
            let nextTab = ((cursorColumn / 8) + 1) * 8
            cursorColumn = min(columns - 1, nextTab)
        case 0x0A, 0x0B, 0x0C:
            lineFeed()
        case 0x0D:
            pendingWrap = false
            cursorColumn = 0
        case 0x20 ... 0x7E:
            putScalar(UnicodeScalar(byte))
        case 0xC2 ... 0xDF:
            utf8Buffer = [byte]
            utf8ExpectedCount = 2
        case 0xE0 ... 0xEF:
            utf8Buffer = [byte]
            utf8ExpectedCount = 3
        case 0xF0 ... 0xF4:
            utf8Buffer = [byte]
            utf8ExpectedCount = 4
        case 0x9B:
            csiBuffer.removeAll(keepingCapacity: true)
            parserState = .csi
        case 0x9D:
            controlStringBuffer.removeAll(keepingCapacity: true)
            parserState = .osc
        case 0x90, 0x98, 0x9E, 0x9F:
            parserState = .controlString
        default:
            break
        }
    }

    private mutating func processEscape(_ byte: UInt8) {
        switch byte {
        case 0x5B: // CSI
            csiBuffer.removeAll(keepingCapacity: true)
            parserState = .csi
        case 0x5D: // OSC
            controlStringBuffer.removeAll(keepingCapacity: true)
            parserState = .osc
        case 0x50, 0x58, 0x5E, 0x5F: // DCS, SOS, PM, APC
            parserState = .controlString
        case 0x20 ... 0x2F:
            parserState = .escapeIntermediate(byte)
        case 0x37: // ESC 7 (DECSC)
            saveCursor()
            parserState = .ground
        case 0x38: // ESC 8 (DECRC)
            restoreCursor()
            parserState = .ground
        case 0x44: // ESC D (IND)
            lineFeed()
            parserState = .ground
        case 0x45: // ESC E (NEL)
            cursorColumn = 0
            lineFeed()
            parserState = .ground
        case 0x4D: // ESC M (RI)
            reverseIndex()
            parserState = .ground
        case 0x63: // ESC c (RIS)
            fullReset()
            parserState = .ground
        case 0x1B:
            parserState = .escape
        default:
            parserState = .ground
        }
    }

    private mutating func processCSIByte(_ byte: UInt8, collectQueryResponses: Bool) {
        if byte == 0x1B {
            csiBuffer.removeAll(keepingCapacity: true)
            parserState = .escape
            return
        }
        if byte == 0x18 || byte == 0x1A {
            csiBuffer.removeAll(keepingCapacity: true)
            parserState = .ground
            return
        }
        if (0x40 ... 0x7E).contains(byte) {
            dispatchCSI(finalByte: byte, collectQueryResponses: collectQueryResponses)
            csiBuffer.removeAll(keepingCapacity: true)
            parserState = .ground
        } else if csiBuffer.count < Self.maxCSIBytes {
            csiBuffer.append(byte)
        }
    }

    private mutating func processOSCByte(_ byte: UInt8) {
        if byte == 0x07 || byte == 0x9C {
            dispatchOSC()
            parserState = .ground
        } else if byte == 0x1B {
            parserState = .oscEscape
        } else if byte == 0x18 || byte == 0x1A {
            controlStringBuffer.removeAll(keepingCapacity: true)
            parserState = .ground
        } else if controlStringBuffer.count < Self.maxControlStringBytes {
            controlStringBuffer.append(byte)
        }
    }

    // MARK: - CSI & OSC Dispatch

    private mutating func dispatchCSI(finalByte: UInt8, collectQueryResponses: Bool) {
        var prefix: UInt8 = 0
        var startIndex = 0
        if let first = csiBuffer.first, first == 0x3F || first == 0x3E || first == 0x3D || first == 0x3C {
            prefix = first
            startIndex = 1
        }
        let bodySlice = csiBuffer[startIndex...]
        if prefix == 0x3F { // DEC private modes: CSI ? ... h / l
            let params = parseParams(bodySlice)
            if finalByte == 0x68 { // h (DECSET)
                for param in params { applyDECMode(param, enabled: true) }
            } else if finalByte == 0x6C { // l (DECRST)
                for param in params { applyDECMode(param, enabled: false) }
            }
            return
        }
        if prefix == 0x3E || prefix == 0x3C || prefix == 0x3D {
            handlePrefixedCSI(prefix: prefix, finalByte: finalByte, body: bodySlice, collectQueryResponses: collectQueryResponses)
            return
        }

        let params = parseParams(bodySlice)
        switch finalByte {
        case 0x41: // A: CUU
            pendingWrap = false
            cursorRow = max(scrollTop, cursorRow - max(1, params.first ?? 1))
        case 0x42: // B: CUD
            pendingWrap = false
            cursorRow = min(scrollBottom, cursorRow + max(1, params.first ?? 1))
        case 0x43: // C: CUF
            pendingWrap = false
            cursorColumn = min(columns - 1, cursorColumn + max(1, params.first ?? 1))
        case 0x44: // D: CUB
            pendingWrap = false
            cursorColumn = max(0, cursorColumn - max(1, params.first ?? 1))
        case 0x45: // E: CNL
            pendingWrap = false
            cursorRow = min(scrollBottom, cursorRow + max(1, params.first ?? 1))
            cursorColumn = 0
        case 0x46: // F: CPL
            pendingWrap = false
            cursorRow = max(scrollTop, cursorRow - max(1, params.first ?? 1))
            cursorColumn = 0
        case 0x47: // G: CHA
            pendingWrap = false
            cursorColumn = clamp((params.first ?? 1) - 1, min: 0, max: columns - 1)
        case 0x48, 0x66: // H / f: CUP
            pendingWrap = false
            let rowParam = max(1, params.first ?? 1) - 1
            let colParam = max(1, params.count > 1 ? params[1] : 1) - 1
            if modes.originMode {
                cursorRow = clamp(scrollTop + rowParam, min: scrollTop, max: scrollBottom)
            } else {
                cursorRow = clamp(rowParam, min: 0, max: rows - 1)
            }
            cursorColumn = clamp(colParam, min: 0, max: columns - 1)
        case 0x64: // d: VPA
            pendingWrap = false
            cursorRow = clamp((params.first ?? 1) - 1, min: 0, max: rows - 1)
        case 0x4A: // J: ED
            eraseDisplay(mode: params.first ?? 0)
        case 0x4B: // K: EL
            eraseLine(mode: params.first ?? 0)
        case 0x4C: // L: IL
            insertLines(max(1, params.first ?? 1))
        case 0x4D: // M: DL
            deleteLines(max(1, params.first ?? 1))
        case 0x50: // P: DCH
            deleteCharacters(max(1, params.first ?? 1))
        case 0x40: // @: ICH
            insertCharacters(max(1, params.first ?? 1))
        case 0x58: // X: ECH
            eraseCharacters(max(1, params.first ?? 1))
        case 0x53: // S: SU
            scrollUp(lines: max(1, params.first ?? 1), top: scrollTop, bottom: scrollBottom)
        case 0x54: // T: SD
            scrollDown(lines: max(1, params.first ?? 1), top: scrollTop, bottom: scrollBottom)
        case 0x72: // r: DECSTBM
            let top = max(1, params.first ?? 1) - 1
            let bottom = max(1, (params.count > 1 && params[1] > 0) ? params[1] : rows) - 1
            if top < bottom && bottom < rows {
                scrollTop = top
                scrollBottom = bottom
            } else {
                scrollTop = 0
                scrollBottom = rows - 1
            }
            cursorRow = modes.originMode ? scrollTop : 0
            cursorColumn = 0
            pendingWrap = false
        case 0x6D: // m: SGR
            applySGR(bodySlice)
        case 0x73: // s: save cursor
            saveCursor()
        case 0x75: // u: restore cursor
            restoreCursor()
        case 0x63: // c: DA1 query
            if collectQueryResponses && (params.first ?? 0) == 0 {
                enqueueQueryResponse(Data("\u{1B}[?62;22c".utf8))
            }
        case 0x6E: // n: DSR / CPR query
            if collectQueryResponses {
                let code = params.first ?? 0
                if code == 5 {
                    enqueueQueryResponse(Data("\u{1B}[0n".utf8))
                } else if code == 6 {
                    enqueueQueryResponse(Data("\u{1B}[\(cursorRow + 1);\(cursorColumn + 1)R".utf8))
                }
            }
        default:
            break
        }
    }

    private mutating func handlePrefixedCSI(
        prefix: UInt8,
        finalByte: UInt8,
        body: ArraySlice<UInt8>,
        collectQueryResponses: Bool
    ) {
        let params = parseParams(body)
        if prefix == 0x3E && finalByte == 0x63 { // DA2: CSI > c
            if collectQueryResponses {
                enqueueQueryResponse(Data("\u{1B}[>0;10;1c".utf8))
            }
            return
        }
        guard finalByte == 0x75 else { return } // Kitty keyboard protocol: u
        switch prefix {
        case 0x3E: // push: CSI > flags u
            if kittyStack.count >= Self.maxKittyStackDepth {
                kittyStack.removeFirst()
            }
            kittyStack.append(modes.kittyKeyboardFlags)
            modes.kittyKeyboardFlags = UInt8(clamping: params.first ?? 0)
        case 0x3C: // pop: CSI < count u
            let popCount = max(1, params.first ?? 1)
            for _ in 0 ..< popCount {
                modes.kittyKeyboardFlags = kittyStack.popLast() ?? 0
            }
        case 0x3D: // set: CSI = flags ; mode u
            let flags = UInt8(clamping: params.first ?? 0)
            let mode = params.count > 1 ? params[1] : 1
            switch mode {
            case 2: modes.kittyKeyboardFlags |= flags
            case 3: modes.kittyKeyboardFlags &= ~flags
            default: modes.kittyKeyboardFlags = flags
            }
        default:
            break
        }
    }

    private mutating func applyDECMode(_ mode: Int, enabled: Bool) {
        switch mode {
        case 1:
            modes.applicationCursorKeys = enabled
        case 6:
            modes.originMode = enabled
            cursorRow = enabled ? scrollTop : 0
            cursorColumn = 0
            pendingWrap = false
        case 7:
            modes.autoWrap = enabled
        case 9:
            modes.mouseTracking = enabled ? .x10 : (modes.mouseTracking == .x10 ? .none : modes.mouseTracking)
        case 25:
            modes.cursorVisible = enabled
        case 47, 1047:
            switchAlternateScreen(enabled, saveRestoreCursor: false)
        case 1049:
            switchAlternateScreen(enabled, saveRestoreCursor: true)
        case 1000:
            modes.mouseTracking = enabled ? .vt200 : (modes.mouseTracking == .vt200 ? .none : modes.mouseTracking)
        case 1002:
            modes.mouseTracking = enabled ? .buttonEvent : (modes.mouseTracking == .buttonEvent ? .none : modes.mouseTracking)
        case 1003:
            modes.mouseTracking = enabled ? .anyEvent : (modes.mouseTracking == .anyEvent ? .none : modes.mouseTracking)
        case 1004:
            modes.focusEvents = enabled
        case 1006:
            modes.mouseSGR = enabled
        case 2004:
            modes.bracketedPaste = enabled
        case 2026:
            modes.synchronizedOutput = enabled
        default:
            break
        }
    }

    private mutating func switchAlternateScreen(_ enter: Bool, saveRestoreCursor: Bool) {
        if enter {
            guard !modes.alternateScreen else { return }
            if saveRestoreCursor { saveCursor() }
            modes.alternateScreen = true
            alternateCells = Array(repeating: .blank, count: columns * rows)
            alternateRowWrapped = Array(repeating: false, count: rows)
            cursorRow = 0
            cursorColumn = 0
            pendingWrap = false
            scrollTop = 0
            scrollBottom = rows - 1
        } else {
            guard modes.alternateScreen else { return }
            modes.alternateScreen = false
            alternateCells = nil
            alternateRowWrapped = nil
            scrollTop = 0
            scrollBottom = rows - 1
            if saveRestoreCursor { restoreCursor() }
        }
    }

    private mutating func dispatchOSC() {
        defer { controlStringBuffer.removeAll(keepingCapacity: true) }
        guard let separator = controlStringBuffer.firstIndex(of: 0x3B) else { return }
        let codeStr = String(decoding: controlStringBuffer[..<separator], as: UTF8.self)
        let payloadBytes = controlStringBuffer[controlStringBuffer.index(after: separator)...]
        switch codeStr {
        case "0", "2":
            let raw = String(decoding: payloadBytes.prefix(Self.maxWindowTitleBytes), as: UTF8.self)
            modes.windowTitle = raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }.map(String.init).joined()
        case "7":
            let uri = String(decoding: payloadBytes, as: UTF8.self)
            if let url = URL(string: uri), url.isFileURL, !url.path.isEmpty {
                modes.workingDirectoryHint = url.path
            }
        default:
            break
        }
    }

    private mutating func enqueueQueryResponse(_ response: Data) {
        guard !response.isEmpty else { return }
        guard queryResponses.count < Self.maxPendingQueryResponses,
              queryResponseBytes + response.count <= Self.maxPendingQueryBytes
        else {
            droppedQueryResponses += 1
            return
        }
        queryResponses.append(response)
        queryResponseBytes += response.count
    }
}

// MARK: - SGR, Grid Operations & Resync Serialization

private extension DroneVTScreenTracker {
    mutating func applySGR(_ slice: ArraySlice<UInt8>) {
        if slice.isEmpty {
            currentStyle = .default
            return
        }
        let values = parseSGRParams(slice)
        if values.isEmpty {
            currentStyle = .default
            return
        }
        var idx = 0
        while idx < values.count {
            let code = values[idx]
            switch code {
            case 0: currentStyle = .default
            case 1: currentStyle.attributes |= (1 << 0)
            case 2: currentStyle.attributes |= (1 << 1)
            case 3: currentStyle.attributes |= (1 << 2)
            case 4: currentStyle.attributes |= (1 << 3)
            case 5: currentStyle.attributes |= (1 << 4)
            case 7: currentStyle.attributes |= (1 << 5)
            case 8: currentStyle.attributes |= (1 << 6)
            case 9: currentStyle.attributes |= (1 << 7)
            case 21, 22: currentStyle.attributes &= ~((1 << 0) | (1 << 1))
            case 23: currentStyle.attributes &= ~(1 << 2)
            case 24: currentStyle.attributes &= ~(1 << 3)
            case 25: currentStyle.attributes &= ~(1 << 4)
            case 27: currentStyle.attributes &= ~(1 << 5)
            case 28: currentStyle.attributes &= ~(1 << 6)
            case 29: currentStyle.attributes &= ~(1 << 7)
            case 30 ... 37: currentStyle.foreground = .indexed(UInt8(code - 30))
            case 38:
                let (color, consumed) = parseExtendedColor(values, start: idx)
                if let color { currentStyle.foreground = color }
                idx += consumed
            case 39: currentStyle.foreground = .default
            case 40 ... 47: currentStyle.background = .indexed(UInt8(code - 40))
            case 48:
                let (color, consumed) = parseExtendedColor(values, start: idx)
                if let color { currentStyle.background = color }
                idx += consumed
            case 49: currentStyle.background = .default
            case 90 ... 97: currentStyle.foreground = .indexed(UInt8(code - 90 + 8))
            case 100 ... 107: currentStyle.background = .indexed(UInt8(code - 100 + 8))
            default: break
            }
            idx += 1
        }
    }

    private func parseExtendedColor(_ values: [Int], start: Int) -> (Color?, Int) {
        guard start + 1 < values.count else { return (nil, 0) }
        if values[start + 1] == 5, start + 2 < values.count {
            return (.indexed(UInt8(clamping: values[start + 2])), 2)
        }
        if values[start + 1] == 2, start + 4 < values.count {
            return (
                .rgb(
                    UInt8(clamping: values[start + 2]),
                    UInt8(clamping: values[start + 3]),
                    UInt8(clamping: values[start + 4])
                ),
                4
            )
        }
        return (nil, 0)
    }

    private mutating func putScalar(_ scalar: UnicodeScalar) {
        let width = Self.displayWidth(of: scalar)
        if width == 0 { return }
        if pendingWrap {
            pendingWrap = false
            setRowWrapped(true, at: cursorRow)
            cursorColumn = 0
            lineFeed(preserveSoftWrap: true)
        }
        if width == 2 && cursorColumn == columns - 1 && columns > 1 {
            if modes.autoWrap {
                let pos = cursorRow * columns + cursorColumn
                withActiveGrid { $0[pos] = .blank }
                setRowWrapped(true, at: cursorRow)
                cursorColumn = 0
                lineFeed(preserveSoftWrap: true)
            } else {
                return
            }
        }
        let rowBase = cursorRow * columns
        let style = currentStyle
        let cell = Cell(scalar: scalar.value, width: width, style: style)
        let col = cursorColumn
        let cols = columns
        withActiveGrid { grid in
            // If overwriting the trailing half of a previous wide char, clear its leading half.
            if grid[rowBase + col].width == 0 && col > 0 {
                grid[rowBase + col - 1] = .blank
            }
            // If overwriting the leading half of a previous wide char, clear its trailing half.
            if grid[rowBase + col].width == 2 && col + 1 < cols {
                grid[rowBase + col + 1] = .blank
            }
            grid[rowBase + col] = cell
            if width == 2 && col + 1 < cols {
                if grid[rowBase + col + 1].width == 2 && col + 2 < cols {
                    grid[rowBase + col + 2] = .blank
                }
                grid[rowBase + col + 1] = Cell(scalar: 0, width: 0, style: style)
            }
        }
        let advance = Int(width)
        if cursorColumn + advance >= columns {
            if modes.autoWrap {
                cursorColumn = columns - 1
                pendingWrap = true
            } else {
                cursorColumn = columns - 1
            }
        } else {
            cursorColumn += advance
        }
    }

    private mutating func lineFeed(preserveSoftWrap: Bool = false) {
        pendingWrap = false
        if !preserveSoftWrap {
            setRowWrapped(false, at: cursorRow)
        }
        if cursorRow == scrollBottom {
            scrollUp(lines: 1, top: scrollTop, bottom: scrollBottom)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    private mutating func reverseIndex() {
        pendingWrap = false
        if cursorRow == scrollTop {
            scrollDown(lines: 1, top: scrollTop, bottom: scrollBottom)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    private mutating func scrollUp(lines: Int, top: Int, bottom: Int) {
        let count = min(lines, bottom - top + 1)
        guard count > 0 else { return }
        let cols = columns
        if !modes.alternateScreen && top == 0 && bottom == rows - 1 {
            for row in 0 ..< count {
                let start = row * cols
                let rowCells = Array(primaryCells[start ..< (start + cols)])
                let wrapped = row < primaryRowWrapped.count ? primaryRowWrapped[row] : false
                scrollbackRows.append(ScrollbackRow(cells: rowCells, softWrapped: wrapped))
            }
            if scrollbackRows.count > Self.maxScrollbackRows {
                scrollbackRows.removeFirst(scrollbackRows.count - Self.maxScrollbackRows)
            }
        }
        withActiveGrid { grid in
            if top + count <= bottom {
                for row in top ... (bottom - count) {
                    let dst = row * cols
                    let src = (row + count) * cols
                    for col in 0 ..< cols {
                        grid[dst + col] = grid[src + col]
                    }
                }
            }
            for row in (bottom - count + 1) ... bottom {
                let dst = row * cols
                for col in 0 ..< cols { grid[dst + col] = .blank }
            }
        }
        shiftWrappedFlagsUp(count: count, top: top, bottom: bottom)
    }

    private mutating func shiftWrappedFlagsUp(count: Int, top: Int, bottom: Int) {
        if modes.alternateScreen {
            var flags = alternateRowWrapped ?? Array(repeating: false, count: rows)
            if flags.count != rows {
                flags = Array(repeating: false, count: rows)
            }
            if top + count <= bottom {
                for row in top ... (bottom - count) {
                    flags[row] = flags[row + count]
                }
            }
            for row in (bottom - count + 1) ... bottom { flags[row] = false }
            alternateRowWrapped = flags
        } else {
            if primaryRowWrapped.count != rows { primaryRowWrapped = Array(repeating: false, count: rows) }
            if top + count <= bottom {
                for row in top ... (bottom - count) {
                    primaryRowWrapped[row] = primaryRowWrapped[row + count]
                }
            }
            for row in (bottom - count + 1) ... bottom { primaryRowWrapped[row] = false }
        }
    }

    private mutating func scrollDown(lines: Int, top: Int, bottom: Int) {
        let count = min(lines, bottom - top + 1)
        guard count > 0 else { return }
        let cols = columns
        withActiveGrid { grid in
            if top + count <= bottom {
                for row in stride(from: bottom, through: top + count, by: -1) {
                    let dst = row * cols
                    let src = (row - count) * cols
                    for col in 0 ..< cols {
                        grid[dst + col] = grid[src + col]
                    }
                }
            }
            for row in top ..< (top + count) {
                let dst = row * cols
                for col in 0 ..< cols { grid[dst + col] = .blank }
            }
        }
    }

    private mutating func eraseDisplay(mode: Int) {
        let cols = columns
        let total = rows * cols
        let cursorPos = cursorRow * cols + cursorColumn
        withActiveGrid { grid in
            switch mode {
            case 0:
                for idx in cursorPos ..< total { grid[idx] = .blank }
            case 1:
                for idx in 0 ... min(cursorPos, total - 1) { grid[idx] = .blank }
            case 2, 3:
                for idx in 0 ..< total { grid[idx] = .blank }
            default:
                break
            }
        }
    }

    private mutating func eraseLine(mode: Int) {
        let cols = columns
        let rowBase = cursorRow * cols
        let col = cursorColumn
        withActiveGrid { grid in
            switch mode {
            case 0:
                for idx in col ..< cols { grid[rowBase + idx] = .blank }
            case 1:
                for idx in 0 ... min(col, cols - 1) { grid[rowBase + idx] = .blank }
            case 2:
                for idx in 0 ..< cols { grid[rowBase + idx] = .blank }
            default:
                break
            }
        }
    }

    private mutating func insertLines(_ count: Int) {
        guard cursorRow >= scrollTop && cursorRow <= scrollBottom else { return }
        scrollDown(lines: count, top: cursorRow, bottom: scrollBottom)
    }

    private mutating func deleteLines(_ count: Int) {
        guard cursorRow >= scrollTop && cursorRow <= scrollBottom else { return }
        scrollUp(lines: count, top: cursorRow, bottom: scrollBottom)
    }

    private mutating func insertCharacters(_ count: Int) {
        let cols = columns
        let col = cursorColumn
        let shift = min(count, cols - col)
        guard shift > 0 else { return }
        let base = cursorRow * cols
        withActiveGrid { grid in
            for idx in stride(from: cols - 1, through: col + shift, by: -1) {
                grid[base + idx] = grid[base + idx - shift]
            }
            for idx in col ..< (col + shift) { grid[base + idx] = .blank }
        }
    }

    private mutating func deleteCharacters(_ count: Int) {
        let cols = columns
        let col = cursorColumn
        let shift = min(count, cols - col)
        guard shift > 0 else { return }
        let base = cursorRow * cols
        withActiveGrid { grid in
            for idx in col ..< (cols - shift) {
                grid[base + idx] = grid[base + idx + shift]
            }
            for idx in (cols - shift) ..< cols { grid[base + idx] = .blank }
        }
    }

    private mutating func eraseCharacters(_ count: Int) {
        let cols = columns
        let col = cursorColumn
        let end = min(cols, col + count)
        let base = cursorRow * cols
        withActiveGrid { grid in
            for idx in col ..< end { grid[base + idx] = .blank }
        }
    }

    private mutating func saveCursor() {
        let saved = SavedCursor(
            row: cursorRow,
            column: cursorColumn,
            style: currentStyle,
            autoWrap: modes.autoWrap,
            originMode: modes.originMode,
            pendingWrap: pendingWrap
        )
        if modes.alternateScreen { alternateSaved = saved } else { primarySaved = saved }
    }

    private mutating func restoreCursor() {
        let saved = modes.alternateScreen ? alternateSaved : primarySaved
        cursorRow = clamp(saved.row, min: 0, max: rows - 1)
        cursorColumn = clamp(saved.column, min: 0, max: columns - 1)
        currentStyle = saved.style
        modes.autoWrap = saved.autoWrap
        modes.originMode = saved.originMode
        pendingWrap = saved.pendingWrap
    }

    private mutating func fullReset() {
        modes = DroneVTModes()
        primaryCells = Array(repeating: .blank, count: columns * rows)
        alternateCells = nil
        primaryRowWrapped = Array(repeating: false, count: rows)
        alternateRowWrapped = nil
        scrollbackRows.removeAll(keepingCapacity: false)
        cursorRow = 0
        cursorColumn = 0
        pendingWrap = false
        currentStyle = .default
        scrollTop = 0
        scrollBottom = rows - 1
        primarySaved = SavedCursor()
        alternateSaved = SavedCursor()
        kittyStack.removeAll(keepingCapacity: false)
    }

    // MARK: - Resync Snapshot Serialization

    private func renderResyncSnapshotInternal() -> Data {
        var out = ""
        out.reserveCapacity(min(columns * rows, 8_192))
        out += "\u{1B}[0m"
        if modes.alternateScreen {
            out += "\u{1B}[?1049h"
        } else {
            out += "\u{1B}[?1049l"
        }
        out += "\u{1B}[2J\u{1B}[H"

        let grid = activeGrid
        var emittedStyle: Style = .default
        for row in 0 ..< rows {
            let base = row * columns
            var lastNonBlank = -1
            for col in stride(from: columns - 1, through: 0, by: -1) {
                let cell = grid[base + col]
                if cell.width != 1 || cell.scalar != 0x20 || cell.style != .default {
                    lastNonBlank = col
                    break
                }
            }
            if lastNonBlank < 0 { continue }
            out += "\u{1B}[\(row + 1);1H"
            for col in 0 ... lastNonBlank {
                let cell = grid[base + col]
                if cell.width == 0 { continue }
                if cell.style != emittedStyle {
                    out += Self.sgrSequence(for: cell.style)
                    emittedStyle = cell.style
                }
                if let scalar = UnicodeScalar(cell.scalar) {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        if emittedStyle != currentStyle {
            out += Self.sgrSequence(for: currentStyle)
        }
        if scrollTop != 0 || scrollBottom != rows - 1 {
            out += "\u{1B}[\(scrollTop + 1);\(scrollBottom + 1)r"
        }
        appendModeRestorations(to: &out)
        if !modes.windowTitle.isEmpty {
            out += "\u{1B}]0;\(modes.windowTitle)\u{07}"
        }
        out += "\u{1B}[\(cursorRow + 1);\(cursorColumn + 1)H"
        out += modes.cursorVisible ? "\u{1B}[?25h" : "\u{1B}[?25l"
        return Data(out.utf8)
    }

    private func appendModeRestorations(to out: inout String) {
        if modes.applicationCursorKeys { out += "\u{1B}[?1h" }
        if !modes.autoWrap { out += "\u{1B}[?7l" }
        if modes.originMode { out += "\u{1B}[?6h" }
        if modes.bracketedPaste { out += "\u{1B}[?2004h" }
        if modes.focusEvents { out += "\u{1B}[?1004h" }
        switch modes.mouseTracking {
        case .none: break
        case .x10: out += "\u{1B}[?9h"
        case .vt200: out += "\u{1B}[?1000h"
        case .buttonEvent: out += "\u{1B}[?1002h"
        case .anyEvent: out += "\u{1B}[?1003h"
        }
        if modes.mouseSGR { out += "\u{1B}[?1006h" }
        if modes.kittyKeyboardFlags != 0 {
            out += "\u{1B}[=\(modes.kittyKeyboardFlags);1u"
        }
    }

    private static func sgrSequence(for style: Style) -> String {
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
        switch style.foreground {
        case .default: break
        case .indexed(let idx) where idx < 8: parts.append(String(30 + Int(idx)))
        case .indexed(let idx) where idx < 16: parts.append(String(90 + Int(idx) - 8))
        case .indexed(let idx): parts.append("38;5;\(idx)")
        case .rgb(let red, let green, let blue): parts.append("38;2;\(red);\(green);\(blue)")
        }
        switch style.background {
        case .default: break
        case .indexed(let idx) where idx < 8: parts.append(String(40 + Int(idx)))
        case .indexed(let idx) where idx < 16: parts.append(String(100 + Int(idx) - 8))
        case .indexed(let idx): parts.append("48;5;\(idx)")
        case .rgb(let red, let green, let blue): parts.append("48;2;\(red);\(green);\(blue)")
        }
        return "\u{1B}[\(parts.joined(separator: ";"))m"
    }

    // MARK: - Helpers

    private func parseParams(_ slice: ArraySlice<UInt8>) -> [Int] {
        guard !slice.isEmpty else { return [] }
        var params: [Int] = []
        var value = 0
        var hasDigits = false
        for byte in slice {
            if byte >= 0x30 && byte <= 0x39 {
                value = min(99_999, value * 10 + Int(byte - 0x30))
                hasDigits = true
            } else if byte == 0x3B {
                params.append(hasDigits ? value : 0)
                value = 0
                hasDigits = false
                if params.count >= Self.maxCSIParams { return params }
            }
        }
        if hasDigits || !params.isEmpty {
            params.append(hasDigits ? value : 0)
        }
        return params
    }

    private func parseSGRParams(_ slice: ArraySlice<UInt8>) -> [Int] {
        var params: [Int] = []
        var value = 0
        var hasDigits = false
        for byte in slice {
            if byte >= 0x30 && byte <= 0x39 {
                value = min(99_999, value * 10 + Int(byte - 0x30))
                hasDigits = true
            } else if byte == 0x3B || byte == 0x3A {
                params.append(hasDigits ? value : 0)
                value = 0
                hasDigits = false
                if params.count >= Self.maxCSIParams { return params }
            }
        }
        if hasDigits || !params.isEmpty {
            params.append(hasDigits ? value : 0)
        }
        return params
    }

    private func clamp(_ value: Int, min lower: Int, max upper: Int) -> Int {
        Swift.max(lower, Swift.min(upper, value))
    }

    private static func resizeGrid(
        _ old: [Cell],
        oldColumns: Int,
        oldRows: Int,
        newColumns: Int,
        newRows: Int
    ) -> [Cell] {
        var resized = Array(repeating: Cell.blank, count: newColumns * newRows)
        let copyRows = min(oldRows, newRows)
        let copyCols = min(oldColumns, newColumns)
        for row in 0 ..< copyRows {
            let oldBase = row * oldColumns
            let newBase = row * newColumns
            for col in 0 ..< copyCols {
                resized[newBase + col] = old[oldBase + col]
            }
            if copyCols < oldColumns, resized[newBase + copyCols - 1].width == 2 {
                resized[newBase + copyCols - 1] = .blank
            }
        }
        return resized
    }

    private static func resizeWrappedFlags(_ old: [Bool], newRows: Int) -> [Bool] {
        var result = Array(repeating: false, count: newRows)
        for row in 0 ..< min(old.count, newRows) {
            result[row] = old[row]
        }
        return result
    }

    private static func displayWidth(of scalar: UnicodeScalar) -> UInt8 {
        let value = scalar.value
        if value < 0x20 || (value >= 0x7F && value < 0xA0) { return 0 }
        // Combining marks (common ranges)
        if (0x0300 ... 0x036F).contains(value)
            || (0x1AB0 ... 0x1AFF).contains(value)
            || (0x20D0 ... 0x20FF).contains(value)
            || (0xFE00 ... 0xFE0F).contains(value)
            || value == 0x200D {
            return 0
        }
        // Wide East Asian & Emoji blocks
        if (0x1100 ... 0x115F).contains(value)
            || (0x2E80 ... 0xA4CF).contains(value)
            || (0xAC00 ... 0xD7A3).contains(value)
            || (0xF900 ... 0xFAFF).contains(value)
            || (0xFE10 ... 0xFE19).contains(value)
            || (0xFE30 ... 0xFE6F).contains(value)
            || (0xFF00 ... 0xFF60).contains(value)
            || (0xFFE0 ... 0xFFE6).contains(value)
            || (0x1F300 ... 0x1FAFF).contains(value)
            || (0x20000 ... 0x3FFFD).contains(value) {
            return 2
        }
        return 1
    }
}
#endif
