import Foundation

/// Streaming, chunk-boundary-safe ECMA-48 / VT500 PTY output sanitizer for remote
/// untrusted Drone terminal surfaces.
///
/// Strips host-side queries and mutations (`DCS`, `APC`, `PM`, `SOS`, `DECRQSS`,
/// `XTGETTCAP`, `DA1`/`DA2`/`DA3`, `DSR`, `XTWINOPS`, `DECRQM`, `OSC 7`, `OSC 50`,
/// `OSC 52` read queries and oversized/disallowed writes, `ENQ`, `DECID`, etc.)
/// while preserving safe interactive TUI rendering (UTF-8, SGR, cursor movement,
/// alt-screen, SGR mouse 1006, bracketed paste 2004, synchronized output 2026,
/// OSC 8 hyperlinks) within a hard 128 KiB scratch bound.
struct DroneTerminalOutputSanitizer: Sendable {
    static let defaultMaxEscapeBufferBytes = 128 * 1_024
    static let defaultMaxOSC52DecodedBytes = 48 * 1_024
    private static let reusableScratchCapacityLimit = 4_096

    enum Mode: Equatable, Sendable {
        /// Preserves safe interactive terminal rendering sequences while stripping
        /// dangerous host-side queries and mutations.
        case terminalPassthrough
        /// Strips all ECMA-48 control sequences, leaving plain UTF-8 text plus
        /// layout whitespace (`\t`, `\n`, `\r`).
        case plainText
    }

    struct Configuration: Equatable, Sendable {
        var mode: Mode
        var maxEscapeBufferBytes: Int
        var maxOSC52DecodedBytes: Int
        var allowOSC52Writes: Bool

        init(
            mode: Mode = .terminalPassthrough,
            maxEscapeBufferBytes: Int = DroneTerminalOutputSanitizer.defaultMaxEscapeBufferBytes,
            maxOSC52DecodedBytes: Int = DroneTerminalOutputSanitizer.defaultMaxOSC52DecodedBytes,
            allowOSC52Writes: Bool = true
        ) {
            self.mode = mode
            self.maxEscapeBufferBytes = max(16, maxEscapeBufferBytes)
            self.maxOSC52DecodedBytes = max(0, maxOSC52DecodedBytes)
            self.allowOSC52Writes = allowOSC52Writes
        }
    }

    private enum ParserState: Equatable, Sendable {
        case ground
        case groundPendingC2
        case escape
        case escapeIntermediate
        case escapeDiscard
        case csi
        case csiDiscard
        case osc
        case oscEscape
        case oscPendingC2
        case oscDiscard
        case oscDiscardEscape
        case oscDiscardPendingC2
        case stringDiscard
        case stringDiscardEscape
        case stringDiscardPendingC2
    }

    let configuration: Configuration

    private var state: ParserState = .ground
    private var scratch: [UInt8] = []
    private var csiSawIntermediate = false
    private var oscCodeChecked = false
    private var utf8Remaining: UInt8 = 0
    private var utf8MinNext: UInt8 = 0x80
    private var utf8MaxNext: UInt8 = 0xBF

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    var bufferedByteCount: Int { scratch.count }

    var isInEscapeSequence: Bool {
        state != .ground && state != .groundPendingC2
    }

    mutating func reset() {
        state = .ground
        scratch.removeAll(keepingCapacity: false)
        csiSawIntermediate = false
        oscCodeChecked = false
        resetUTF8()
    }

    /// Processes an incoming chunk of PTY bytes, returning only safe bytes.
    /// Any incomplete escape sequence at the end of `chunk` is retained across
    /// subsequent calls up to `configuration.maxEscapeBufferBytes`.
    mutating func sanitize(_ chunk: Data) -> Data {
        guard !chunk.isEmpty else { return Data() }

        if state == .ground, utf8Remaining == 0, isFastPathSafeASCII(chunk) {
            return chunk
        }

        var output: [UInt8] = []
        output.reserveCapacity(chunk.count)
        chunk.withUnsafeBytes { raw in
            for byte in raw {
                processByte(byte, into: &output)
            }
        }
        return Data(output)
    }

    /// Ends the stream, flushing a trailing lone `0xC2` byte if present and
    /// dropping any unterminated escape sequence.
    mutating func finish() -> Data {
        var output: [UInt8] = []
        if state == .groundPendingC2 {
            output.append(0xC2)
        }
        reset()
        return Data(output)
    }

    // MARK: - Shared Plain-Text & BiDi Sanitization

    /// Returns `true` for Unicode bidirectional override, embedding, isolate,
    /// and directional mark formatting scalars capable of visual spoofing.
    static func isBiDiFormattingScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x061C, // ALM
             0x200E, // LRM
             0x200F, // RLM
             0x202A...0x202E, // LRE, RLE, PDF, LRO, RLO
             0x2066...0x2069: // LRI, RLI, FSI, PDI
            true
        default:
            false
        }
    }

    static func containsBiDiFormattingScalar(in text: String) -> Bool {
        text.unicodeScalars.contains(where: isBiDiFormattingScalar)
    }

    static func stripBiDiFormattingScalars(_ text: String) -> String {
        guard containsBiDiFormattingScalar(in: text) else { return text }
        var output = String()
        output.reserveCapacity(text.count)
        for scalar in text.unicodeScalars where !isBiDiFormattingScalar(scalar) {
            output.unicodeScalars.append(scalar)
        }
        return output
    }

    /// Strips all ECMA-48 control sequences (7-bit ESC, CSI, OSC, DCS, APC, PM,
    /// SOS, nF sequences, 8-bit/UTF-8 C1 controls, non-whitespace C0/DEL) and
    /// Unicode BiDi override/isolate formatting scalars for plain-text surfaces
    /// such as Walkie snapshots.
    static func stripANSIEscapesAndBiDi(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        if isFastPathSafePlainASCII(text) {
            return text
        }
        var sanitizer = DroneTerminalOutputSanitizer(
            configuration: Configuration(mode: .plainText)
        )
        var cleaned = sanitizer.sanitize(Data(text.utf8))
        let tail = sanitizer.finish()
        if !tail.isEmpty {
            cleaned.append(tail)
        }
        let decoded = String(decoding: cleaned, as: UTF8.self)
        return stripBiDiFormattingScalars(decoded)
    }

    // MARK: - Fast-Path Checks

    private func isFastPathSafeASCII(_ data: Data) -> Bool {
        switch configuration.mode {
        case .terminalPassthrough:
            data.withUnsafeBytes { raw in
                for byte in raw {
                    if byte >= 0x80 || byte == 0x1B || byte == 0x05 || byte == 0x18 || byte == 0x1A {
                        return false
                    }
                }
                return true
            }
        case .plainText:
            data.withUnsafeBytes { raw in
                for byte in raw {
                    if !Self.isSafePlainTextASCIIByte(byte) {
                        return false
                    }
                }
                return true
            }
        }
    }

    private static func isFastPathSafePlainASCII(_ text: String) -> Bool {
        for byte in text.utf8 where !isSafePlainTextASCIIByte(byte) {
            return false
        }
        return true
    }

    private static func isSafePlainTextASCIIByte(_ byte: UInt8) -> Bool {
        (byte >= 0x20 && byte <= 0x7E) || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    // MARK: - State Machine Dispatch

    private mutating func processByte(_ byte: UInt8, into output: inout [UInt8]) {
        switch state {
        case .ground:
            processGround(byte, into: &output)
        case .groundPendingC2:
            processGroundPendingC2(byte, into: &output)
        case .escape:
            processEscape(byte, into: &output)
        case .escapeIntermediate:
            processEscapeIntermediate(byte, into: &output)
        case .escapeDiscard:
            processEscapeDiscard(byte, into: &output)
        case .csi:
            processCSI(byte, into: &output)
        case .csiDiscard:
            processCSIDiscard(byte, into: &output)
        case .osc:
            processOSC(byte, into: &output)
        case .oscEscape:
            processOSCEscape(byte, into: &output)
        case .oscPendingC2:
            processOSCPendingC2(byte, into: &output)
        case .oscDiscard:
            processOSCDiscard(byte, into: &output)
        case .oscDiscardEscape:
            processOSCDiscardEscape(byte, into: &output)
        case .oscDiscardPendingC2:
            processOSCDiscardPendingC2(byte, into: &output)
        case .stringDiscard:
            processStringDiscard(byte, into: &output)
        case .stringDiscardEscape:
            processStringDiscardEscape(byte, into: &output)
        case .stringDiscardPendingC2:
            processStringDiscardPendingC2(byte, into: &output)
        }
    }

    private mutating func processGround(_ byte: UInt8, into output: inout [UInt8]) {
        if utf8Remaining > 0 {
            if byte >= utf8MinNext && byte <= utf8MaxNext {
                output.append(byte)
                utf8Remaining -= 1
                utf8MinNext = 0x80
                utf8MaxNext = 0xBF
                return
            }
            resetUTF8()
        }

        switch byte {
        case 0x1B:
            enterEscape()
        case 0x05, 0x18, 0x1A:
            break
        case 0xC2:
            state = .groundPendingC2
        case 0xC3...0xDF:
            output.append(byte)
            expectUTF8Continuation(count: 1, minNext: 0x80, maxNext: 0xBF)
        case 0xE0:
            output.append(byte)
            expectUTF8Continuation(count: 2, minNext: 0xA0, maxNext: 0xBF)
        case 0xE1...0xEC, 0xEE...0xEF:
            output.append(byte)
            expectUTF8Continuation(count: 2, minNext: 0x80, maxNext: 0xBF)
        case 0xED:
            output.append(byte)
            expectUTF8Continuation(count: 2, minNext: 0x80, maxNext: 0x9F)
        case 0xF0:
            output.append(byte)
            expectUTF8Continuation(count: 3, minNext: 0x90, maxNext: 0xBF)
        case 0xF1...0xF3:
            output.append(byte)
            expectUTF8Continuation(count: 3, minNext: 0x80, maxNext: 0xBF)
        case 0xF4:
            output.append(byte)
            expectUTF8Continuation(count: 3, minNext: 0x80, maxNext: 0x8F)
        case 0x80...0x9F:
            handleC1Control(byte, into: &output)
        default:
            if configuration.mode == .plainText {
                if Self.isSafePlainTextASCIIByte(byte) || byte >= 0xA0 {
                    output.append(byte)
                }
            } else {
                output.append(byte)
            }
        }
    }

    private mutating func processGroundPendingC2(_ byte: UInt8, into output: inout [UInt8]) {
        state = .ground
        if byte >= 0x80 && byte <= 0x9F {
            handleC1Control(byte, into: &output)
        } else if byte >= 0xA0 && byte <= 0xBF {
            output.append(0xC2)
            output.append(byte)
        } else {
            output.append(0xC2)
            processGround(byte, into: &output)
        }
    }

    private mutating func handleC1Control(_ byte: UInt8, into output: inout [UInt8]) {
        resetUTF8()
        switch byte {
        case 0x90, 0x98, 0x9E, 0x9F: // DCS, SOS, PM, APC
            enterStringDiscard()
        case 0x9B: // CSI
            enterCSI()
        case 0x9D: // OSC
            enterOSC()
        case 0x84: // IND
            if configuration.mode == .terminalPassthrough {
                output.append(contentsOf: [0x1B, 0x44])
            }
        case 0x85: // NEL
            if configuration.mode == .terminalPassthrough {
                output.append(contentsOf: [0x1B, 0x45])
            }
        case 0x88: // HTS
            if configuration.mode == .terminalPassthrough {
                output.append(contentsOf: [0x1B, 0x48])
            }
        case 0x8D: // RI
            if configuration.mode == .terminalPassthrough {
                output.append(contentsOf: [0x1B, 0x4D])
            }
        default:
            // Drop ST (0x9C), DECID (0x9A), and all other C1 controls.
            break
        }
    }

    // MARK: - Escape States

    private mutating func enterEscape() {
        clearScratch()
        resetUTF8()
        state = .escape
    }

    private mutating func processEscape(_ byte: UInt8, into output: inout [UInt8]) {
        switch byte {
        case 0x1B:
            state = .escape
        case 0x18, 0x1A:
            state = .ground
        case 0x5B: // '[' CSI
            enterCSI()
        case 0x5D: // ']' OSC
            enterOSC()
        case 0x50, 0x58, 0x5E, 0x5F: // 'P' DCS, 'X' SOS, '^' PM, '_' APC
            enterStringDiscard()
        case 0x20...0x2F: // nF intermediate byte
            if configuration.mode == .plainText {
                state = .escapeDiscard
            } else {
                clearScratch()
                scratch.append(byte)
                state = .escapeIntermediate
            }
        case 0x30...0x7E:
            if configuration.mode == .terminalPassthrough, Self.isAllowedTwoByteEscape(byte) {
                output.append(0x1B)
                output.append(byte)
            }
            state = .ground
        case 0x07...0x0F:
            if configuration.mode == .terminalPassthrough {
                output.append(byte)
            }
        case 0x00...0x06, 0x10...0x17, 0x19, 0x1C...0x1F, 0x7F:
            break
        case 0x80...0x9F:
            state = .ground
            handleC1Control(byte, into: &output)
        default:
            state = .ground
            processGround(byte, into: &output)
        }
    }

    private mutating func processEscapeIntermediate(_ byte: UInt8, into output: inout [UInt8]) {
        switch byte {
        case 0x1B:
            enterEscape()
        case 0x18, 0x1A:
            clearScratch()
            state = .ground
        case 0x20...0x2F:
            if scratch.count < configuration.maxEscapeBufferBytes {
                scratch.append(byte)
            } else {
                clearScratch(freeingCapacity: true)
                state = .escapeDiscard
            }
        case 0x30...0x7E:
            if configuration.mode == .terminalPassthrough,
               Self.isAllowedNFSequence(intermediates: scratch, final: byte) {
                output.append(0x1B)
                output.append(contentsOf: scratch)
                output.append(byte)
            }
            clearScratch()
            state = .ground
        case 0x07...0x0F:
            if configuration.mode == .terminalPassthrough {
                output.append(byte)
            }
        case 0x00...0x06, 0x10...0x17, 0x19, 0x1C...0x1F, 0x7F:
            break
        case 0x80...0x9F:
            clearScratch()
            state = .ground
            handleC1Control(byte, into: &output)
        default:
            clearScratch()
            state = .ground
        }
    }

    private mutating func processEscapeDiscard(_ byte: UInt8, into output: inout [UInt8]) {
        switch byte {
        case 0x1B:
            enterEscape()
        case 0x18, 0x1A, 0x30...0x7E:
            state = .ground
        case 0x80...0x9F:
            state = .ground
            handleC1Control(byte, into: &output)
        default:
            break
        }
    }

    // MARK: - CSI States

    private mutating func enterCSI() {
        clearScratch()
        csiSawIntermediate = false
        resetUTF8()
        state = configuration.mode == .plainText ? .csiDiscard : .csi
    }

    private mutating func processCSI(_ byte: UInt8, into output: inout [UInt8]) {
        switch byte {
        case 0x1B:
            enterEscape()
        case 0x18, 0x1A:
            clearScratch()
            state = .ground
        case 0x30...0x3F:
            if csiSawIntermediate {
                clearScratch(freeingCapacity: true)
                state = .csiDiscard
                return
            }
            appendToScratchOrDiscard(byte, discardState: .csiDiscard)
        case 0x20...0x2F:
            csiSawIntermediate = true
            appendToScratchOrDiscard(byte, discardState: .csiDiscard)
        case 0x40...0x7E:
            if Self.isAllowedCSI(body: scratch, final: byte) {
                output.append(contentsOf: [0x1B, 0x5B])
                output.append(contentsOf: scratch)
                output.append(byte)
            }
            clearScratch()
            state = .ground
        case 0x07...0x0F:
            output.append(byte)
        case 0x00...0x06, 0x10...0x17, 0x19, 0x1C...0x1F, 0x7F:
            break
        case 0x80...0x9F:
            clearScratch()
            state = .ground
            handleC1Control(byte, into: &output)
        default:
            clearScratch()
            state = .ground
        }
    }

    private mutating func processCSIDiscard(_ byte: UInt8, into output: inout [UInt8]) {
        switch byte {
        case 0x1B:
            enterEscape()
        case 0x18, 0x1A, 0x40...0x7E:
            state = .ground
        case 0x80...0x9F:
            state = .ground
            handleC1Control(byte, into: &output)
        default:
            break
        }
    }

    // MARK: - OSC States

    private mutating func enterOSC() {
        clearScratch()
        oscCodeChecked = false
        resetUTF8()
        state = configuration.mode == .plainText ? .oscDiscard : .osc
    }

    private mutating func processOSC(_ byte: UInt8, into output: inout [UInt8]) {
        if utf8Remaining > 0 {
            if byte >= utf8MinNext && byte <= utf8MaxNext {
                utf8Remaining -= 1
                utf8MinNext = 0x80
                utf8MaxNext = 0xBF
                appendToScratchOrDiscard(byte, discardState: .oscDiscard)
                return
            }
            resetUTF8()
        }

        switch byte {
        case 0x07: // BEL terminator
            finishOSC(terminatedByBEL: true, into: &output)
        case 0x1B:
            state = .oscEscape
        case 0x18, 0x1A:
            clearScratch()
            state = .ground
        case 0x9C: // 8-bit ST
            finishOSC(terminatedByBEL: false, into: &output)
        case 0x80...0x9B, 0x9D...0x9F:
            clearScratch()
            state = .ground
            handleC1Control(byte, into: &output)
        case 0xC2:
            state = .oscPendingC2
        default:
            updateUTF8ExpectationForStringByte(byte)
            appendOSCByte(byte)
        }
    }

    private mutating func appendOSCByte(_ byte: UInt8) {
        if !oscCodeChecked {
            if byte == 0x3B { // ';'
                oscCodeChecked = true
                guard let code = Self.parseOSCCode(scratch),
                      isCandidateOSCCodeAllowed(code) else {
                    clearScratch(freeingCapacity: true)
                    state = .oscDiscard
                    return
                }
            } else if byte < 0x30 || byte > 0x39 || scratch.count >= 6 {
                clearScratch(freeingCapacity: true)
                state = .oscDiscard
                return
            }
        }
        appendToScratchOrDiscard(byte, discardState: .oscDiscard)
    }

    private mutating func processOSCEscape(_ byte: UInt8, into output: inout [UInt8]) {
        switch byte {
        case 0x5C: // '\' -> ST
            finishOSC(terminatedByBEL: false, into: &output)
        case 0x1B:
            clearScratch()
            state = .escape
        case 0x18, 0x1A:
            clearScratch()
            state = .ground
        default:
            clearScratch()
            state = .escape
            processEscape(byte, into: &output)
        }
    }

    private mutating func processOSCPendingC2(_ byte: UInt8, into output: inout [UInt8]) {
        if byte == 0x9C { // UTF-8 ST
            finishOSC(terminatedByBEL: false, into: &output)
            return
        }
        if byte >= 0x80 && byte <= 0x9F {
            clearScratch()
            state = .ground
            handleC1Control(byte, into: &output)
            return
        }
        state = .osc
        if byte >= 0xA0 && byte <= 0xBF {
            appendOSCByte(0xC2)
            if state == .osc {
                appendOSCByte(byte)
            }
        } else {
            appendOSCByte(0xC2)
            if state == .osc {
                processOSC(byte, into: &output)
            } else {
                processOSCDiscard(byte, into: &output)
            }
        }
    }

    private mutating func finishOSC(terminatedByBEL: Bool, into output: inout [UInt8]) {
        if isAllowedOSC(scratch) {
            output.append(contentsOf: [0x1B, 0x5D])
            output.append(contentsOf: scratch)
            if terminatedByBEL {
                output.append(0x07)
            } else {
                output.append(contentsOf: [0x1B, 0x5C])
            }
        }
        clearScratch()
        resetUTF8()
        state = .ground
    }

    private mutating func processOSCDiscard(_ byte: UInt8, into output: inout [UInt8]) {
        if utf8Remaining > 0 {
            if byte >= utf8MinNext && byte <= utf8MaxNext {
                utf8Remaining -= 1
                utf8MinNext = 0x80
                utf8MaxNext = 0xBF
                return
            }
            resetUTF8()
        }

        switch byte {
        case 0x07, 0x18, 0x1A, 0x9C:
            resetUTF8()
            state = .ground
        case 0x1B:
            state = .oscDiscardEscape
        case 0x80...0x9B, 0x9D...0x9F:
            state = .ground
            handleC1Control(byte, into: &output)
        case 0xC2:
            state = .oscDiscardPendingC2
        default:
            updateUTF8ExpectationForStringByte(byte)
        }
    }

    private mutating func processOSCDiscardEscape(_ byte: UInt8, into output: inout [UInt8]) {
        switch byte {
        case 0x5C, 0x18, 0x1A:
            resetUTF8()
            state = .ground
        case 0x1B:
            state = .oscDiscardEscape
        default:
            state = .escape
            processEscape(byte, into: &output)
        }
    }

    private mutating func processOSCDiscardPendingC2(_ byte: UInt8, into output: inout [UInt8]) {
        if byte == 0x9C {
            resetUTF8()
            state = .ground
        } else if byte >= 0x80 && byte <= 0x9F {
            state = .ground
            handleC1Control(byte, into: &output)
        } else if byte >= 0xA0 && byte <= 0xBF {
            state = .oscDiscard
        } else {
            state = .oscDiscard
            processOSCDiscard(byte, into: &output)
        }
    }

    // MARK: - String Discard States (DCS / SOS / PM / APC)

    private mutating func enterStringDiscard() {
        clearScratch()
        resetUTF8()
        state = .stringDiscard
    }

    private mutating func processStringDiscard(_ byte: UInt8, into output: inout [UInt8]) {
        if utf8Remaining > 0 {
            if byte >= utf8MinNext && byte <= utf8MaxNext {
                utf8Remaining -= 1
                utf8MinNext = 0x80
                utf8MaxNext = 0xBF
                return
            }
            resetUTF8()
        }

        switch byte {
        case 0x18, 0x1A, 0x9C:
            resetUTF8()
            state = .ground
        case 0x1B:
            state = .stringDiscardEscape
        case 0x80...0x9B, 0x9D...0x9F:
            state = .ground
            handleC1Control(byte, into: &output)
        case 0xC2:
            state = .stringDiscardPendingC2
        default:
            updateUTF8ExpectationForStringByte(byte)
        }
    }

    private mutating func processStringDiscardEscape(_ byte: UInt8, into output: inout [UInt8]) {
        switch byte {
        case 0x5C, 0x18, 0x1A:
            resetUTF8()
            state = .ground
        case 0x1B:
            state = .stringDiscardEscape
        default:
            state = .escape
            processEscape(byte, into: &output)
        }
    }

    private mutating func processStringDiscardPendingC2(_ byte: UInt8, into output: inout [UInt8]) {
        if byte == 0x9C {
            resetUTF8()
            state = .ground
        } else if byte >= 0x80 && byte <= 0x9F {
            state = .ground
            handleC1Control(byte, into: &output)
        } else if byte >= 0xA0 && byte <= 0xBF {
            state = .stringDiscard
        } else {
            state = .stringDiscard
            processStringDiscard(byte, into: &output)
        }
    }

    // MARK: - Scratch & UTF-8 Helpers

    private mutating func appendToScratchOrDiscard(_ byte: UInt8, discardState: ParserState) {
        if scratch.count < configuration.maxEscapeBufferBytes {
            scratch.append(byte)
        } else {
            clearScratch(freeingCapacity: true)
            state = discardState
        }
    }

    private mutating func clearScratch(freeingCapacity: Bool = false) {
        let keep = !freeingCapacity && scratch.capacity <= Self.reusableScratchCapacityLimit
        scratch.removeAll(keepingCapacity: keep)
    }

    private mutating func resetUTF8() {
        utf8Remaining = 0
        utf8MinNext = 0x80
        utf8MaxNext = 0xBF
    }

    private mutating func expectUTF8Continuation(count: UInt8, minNext: UInt8, maxNext: UInt8) {
        utf8Remaining = count
        utf8MinNext = minNext
        utf8MaxNext = maxNext
    }

    private mutating func updateUTF8ExpectationForStringByte(_ byte: UInt8) {
        switch byte {
        case 0xC3...0xDF:
            expectUTF8Continuation(count: 1, minNext: 0x80, maxNext: 0xBF)
        case 0xE0:
            expectUTF8Continuation(count: 2, minNext: 0xA0, maxNext: 0xBF)
        case 0xE1...0xEC, 0xEE...0xEF:
            expectUTF8Continuation(count: 2, minNext: 0x80, maxNext: 0xBF)
        case 0xED:
            expectUTF8Continuation(count: 2, minNext: 0x80, maxNext: 0x9F)
        case 0xF0:
            expectUTF8Continuation(count: 3, minNext: 0x90, maxNext: 0xBF)
        case 0xF1...0xF3:
            expectUTF8Continuation(count: 3, minNext: 0x80, maxNext: 0xBF)
        case 0xF4:
            expectUTF8Continuation(count: 3, minNext: 0x80, maxNext: 0x8F)
        default:
            break
        }
    }

    // MARK: - Sequence Policy Predicates

    private static func isAllowedTwoByteEscape(_ final: UInt8) -> Bool {
        switch final {
        case 0x37, // '7' DECSC
             0x38, // '8' DECRC
             0x3D, // '=' DECKPAM
             0x3E, // '>' DECKPNM
             0x44, // 'D' IND
             0x45, // 'E' NEL
             0x48, // 'H' HTS
             0x4D, // 'M' RI
             0x63: // 'c' RIS
            true
        default:
            // Explicitly strips 'Z' (DECID), '\' (stray ST), and unknown ESC commands.
            false
        }
    }

    private static func isAllowedNFSequence(intermediates: [UInt8], final: UInt8) -> Bool {
        guard intermediates.count == 1 else { return false }
        switch intermediates[0] {
        case 0x28...0x2B: // '(', ')', '*', '+' G0-G3 character set designation
            return final >= 0x30 && final <= 0x7E
        case 0x23: // '#' DEC line size/alignment attributes
            return (final >= 0x33 && final <= 0x36) || final == 0x38
        default:
            // Strips ESC SP F/G (7/8-bit C1 announcements) and other nF sequences.
            return false
        }
    }

    private static func isAllowedCSI(body: [UInt8], final: UInt8) -> Bool {
        var intermediateStart = body.count
        for index in body.indices where body[index] >= 0x20 && body[index] <= 0x2F {
            intermediateStart = index
            break
        }
        let params = body[..<intermediateStart]
        let intermediates = body[intermediateStart...]

        let prefix: UInt8?
        let parameterBody: ArraySlice<UInt8>
        if let first = params.first, first >= 0x3C && first <= 0x3F {
            prefix = first
            parameterBody = params.dropFirst()
        } else {
            prefix = nil
            parameterBody = params
        }
        // Reject malformed private-prefix bytes appearing mid-parameter.
        for byte in parameterBody where byte < 0x30 || byte > 0x3B {
            return false
        }

        switch final {
        case 0x63, // 'c' DA1/DA2/DA3
             0x69, // 'i' MC media copy
             0x6E, // 'n' DSR / CPR / DECDSR
             0x74, // 't' XTWINOPS window manipulation / title queries
             0x78, // 'x' DECREQTPARM
             0x79: // 'y' DECRQCRA / DECTST
            return false
        case 0x70: // 'p' -> allow only DECSTR soft reset (`CSI ! p`), strip DECRQM (`$ p`)
            return params.isEmpty && intermediates.count == 1 && intermediates.first == 0x21
        case 0x71: // 'q' -> allow only DECSCUSR cursor style (`CSI Ps SP q`), strip XTVERSION (`> q`)
            return prefix == nil && intermediates.count == 1 && intermediates.first == 0x20
        case 0x6D: // 'm' -> SGR and XTMODKEYS set (`>`), strip XTQMODKEYS query (`?`)
            return intermediates.isEmpty && (prefix == nil || prefix == 0x3E)
        case 0x68, 0x6C: // 'h'/'l' -> SM/RM and DECSET/DECRST (?1049, ?1006, ?2004, ?2026, ?25, etc.)
            return intermediates.isEmpty && (prefix == nil || prefix == 0x3F)
        case 0x4A, 0x4B: // 'J'/'K' -> ED/EL and DECSED/DECSEL
            return intermediates.isEmpty && (prefix == nil || prefix == 0x3F)
        case 0x75: // 'u' -> SCORC and Kitty keyboard set/push/pop (`>`, `<`, `=`), strip Kitty query (`? u`)
            return intermediates.isEmpty && prefix != 0x3F
        case 0x40, // '@' ICH
             0x41...0x49, // 'A'..'I' CUU/CUD/CUF/CUB/CNL/CPL/CHA/CUP/CHT
             0x4C, 0x4D, // 'L'/'M' IL/DL
             0x50, // 'P' DCH
             0x53, 0x54, // 'S'/'T' SU/SD (plain only; strips `? S` XTSMGRAPHICS and `> T` XTRMTITLE)
             0x58, 0x5A, // 'X'/'Z' ECH/CBT
             0x60...0x62, // '`', 'a', 'b' HPA/HPR/REP
             0x64...0x67, // 'd'..'g' VPA/VPR/HVP/TBC
             0x72, 0x73: // 'r'/'s' DECSTBM/SCOSC/DECSLRM
            return intermediates.isEmpty && prefix == nil
        default:
            return false
        }
    }

    private func isCandidateOSCCodeAllowed(_ code: Int) -> Bool {
        switch code {
        case 0, 1, 2, 8:
            true
        case 52:
            configuration.allowOSC52Writes
        default:
            // Strips OSC 7 (CWD), OSC 50 (font), OSC 4/10/11/12 (color queries), etc.
            false
        }
    }

    private func isAllowedOSC(_ payload: [UInt8]) -> Bool {
        guard let firstSemicolon = payload.firstIndex(of: 0x3B),
              let code = Self.parseOSCCode(payload[..<firstSemicolon]) else {
            return false
        }
        let body = payload[payload.index(after: firstSemicolon)...]
        switch code {
        case 0, 1, 2:
            return !body.contains(where: { $0 < 0x20 || $0 == 0x7F })
        case 8:
            // OSC 8 requires `8 ; <params> ; <uri>`.
            return body.contains(0x3B)
        case 52:
            guard configuration.allowOSC52Writes else { return false }
            return Self.isAllowedOSC52Write(
                body: body,
                maxDecodedBytes: configuration.maxOSC52DecodedBytes
            )
        default:
            return false
        }
    }

    private static func parseOSCCode<S: Collection>(_ digits: S) -> Int? where S.Element == UInt8 {
        guard !digits.isEmpty, digits.count <= 6 else { return nil }
        var value = 0
        for byte in digits {
            guard byte >= 0x30 && byte <= 0x39 else { return nil }
            value = value * 10 + Int(byte - 0x30)
        }
        return value
    }

    /// Validates an OSC 52 body (`<selection> ; <base64>`).
    /// Always rejects `?` clipboard-read queries, malformed Base64, and payloads
    /// whose decoded length exceeds `maxDecodedBytes`.
    private static func isAllowedOSC52Write(
        body: ArraySlice<UInt8>,
        maxDecodedBytes: Int
    ) -> Bool {
        guard let separator = body.firstIndex(of: 0x3B) else { return false }
        let selection = body[..<separator]
        let encoded = body[body.index(after: separator)...]

        for byte in selection {
            let valid = byte == 0x63 || byte == 0x70 || byte == 0x71 || byte == 0x73 // c, p, q, s
                || (byte >= 0x30 && byte <= 0x37) // 0..7
            if !valid { return false }
        }

        // Reject '?' read queries and validate Base64 length/alphabet in O(N) without allocation.
        var dataCharCount = 0
        var paddingCount = 0
        for byte in encoded {
            if byte == 0x3D { // '='
                paddingCount += 1
                if paddingCount > 2 { return false }
                continue
            }
            if paddingCount > 0 { return false }
            let isBase64 = (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x2B || byte == 0x2F // '+', '/'
            if !isBase64 { return false }
            dataCharCount += 1
        }

        if dataCharCount == 0 {
            return paddingCount == 0
        }
        let totalChars = dataCharCount + paddingCount
        if paddingCount > 0 {
            guard totalChars % 4 == 0 else { return false }
        } else {
            guard dataCharCount % 4 != 1 else { return false }
        }

        let decodedBytes = (dataCharCount * 3) / 4
        return decodedBytes <= maxDecodedBytes
    }
}
