import Foundation

// MARK: - Portable O(N) Aho-Corasick Secret Scrubber (Linux + macOS SwiftPM)

/// Compact, immutable, `Sendable` Aho-Corasick automaton using a 256-entry root
/// transition table and compressed sparse row (CSR) transitions for non-root states.
/// Guarantees single-pass O(N) scanning independent of secret count M, and tracks
/// UTF-8 continuation bytes so valid multi-byte UTF-8 characters (`✓`, `🚀`, CJK)
/// never trigger false VT500 canonicalization.
public struct DroneLinuxAhoCorasickAutomaton: Sendable {
    public static let empty = DroneLinuxAhoCorasickAutomaton(patterns: [])

    public let isEmpty: Bool
    private let rootTransitions: [Int32]
    private let edgeOffsets: [Int32]
    private let edgeBytes: [UInt8]
    private let edgeTargets: [Int32]
    private let failure: [Int32]
    private let isMatch: [Bool]

    private struct BuilderNode {
        var edges: [(byte: UInt8, target: Int32)] = []
        var isMatch = false
    }

    public init(patterns: [[UInt8]]) {
        let nonEmpty = patterns.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else {
            isEmpty = true
            rootTransitions = []
            edgeOffsets = []
            edgeBytes = []
            edgeTargets = []
            failure = []
            isMatch = []
            return
        }

        var nodes: [BuilderNode] = [BuilderNode()]
        var rootMap = [Int32](repeating: 0, count: 256)
        var totalEdges = 0

        for pattern in nonEmpty {
            var state = 0
            for byte in pattern {
                if state == 0 {
                    let existing = rootMap[Int(byte)]
                    if existing != 0 {
                        state = Int(existing)
                    } else {
                        let next = Int32(nodes.count)
                        nodes.append(BuilderNode())
                        rootMap[Int(byte)] = next
                        nodes[0].edges.append((byte, next))
                        totalEdges += 1
                        state = Int(next)
                    }
                } else if let idx = nodes[state].edges.firstIndex(where: { $0.byte == byte }) {
                    state = Int(nodes[state].edges[idx].target)
                } else {
                    let next = Int32(nodes.count)
                    nodes.append(BuilderNode())
                    nodes[state].edges.append((byte, next))
                    totalEdges += 1
                    state = Int(next)
                }
            }
            nodes[state].isMatch = true
        }

        let stateCount = nodes.count
        var offsets = [Int32](repeating: 0, count: stateCount + 1)
        var bytes = [UInt8]()
        var targets = [Int32]()
        bytes.reserveCapacity(totalEdges)
        targets.reserveCapacity(totalEdges)
        var matchFlags = [Bool](repeating: false, count: stateCount)

        for state in 0 ..< stateCount {
            offsets[state] = Int32(bytes.count)
            matchFlags[state] = nodes[state].isMatch
            if nodes[state].edges.count > 1 {
                nodes[state].edges.sort { $0.byte < $1.byte }
            }
            for edge in nodes[state].edges {
                bytes.append(edge.byte)
                targets.append(edge.target)
            }
        }
        offsets[stateCount] = Int32(bytes.count)

        var failLinks = [Int32](repeating: 0, count: stateCount)
        var queue: [Int32] = []
        queue.reserveCapacity(stateCount)
        for child in rootMap where child != 0 {
            failLinks[Int(child)] = 0
            queue.append(child)
        }

        var head = 0
        while head < queue.count {
            let current = Int(queue[head])
            head += 1
            let start = Int(offsets[current])
            let end = Int(offsets[current + 1])
            for edgeIdx in start ..< end {
                let byte = bytes[edgeIdx]
                let child = Int(targets[edgeIdx])
                var fallback = Int(failLinks[current])
                var target: Int32 = 0
                while true {
                    if fallback == 0 {
                        target = rootMap[Int(byte)]
                        break
                    }
                    let found = Self.lookupEdge(
                        state: fallback,
                        byte: byte,
                        offsets: offsets,
                        bytes: bytes,
                        targets: targets
                    )
                    if found >= 0 {
                        target = found
                        break
                    }
                    fallback = Int(failLinks[fallback])
                }
                failLinks[child] = target
                if matchFlags[Int(target)] {
                    matchFlags[child] = true
                }
                queue.append(Int32(child))
            }
        }

        isEmpty = false
        rootTransitions = rootMap
        edgeOffsets = offsets
        edgeBytes = bytes
        edgeTargets = targets
        failure = failLinks
        isMatch = matchFlags
    }

    @inline(__always)
    public func step(from state: Int32, byte: UInt8) -> Int32 {
        if state == 0 {
            return rootTransitions[Int(byte)]
        }
        var current = Int(state)
        while true {
            let next = Self.lookupEdge(
                state: current,
                byte: byte,
                offsets: edgeOffsets,
                bytes: edgeBytes,
                targets: edgeTargets
            )
            if next >= 0 { return next }
            current = Int(failure[current])
            if current == 0 {
                return rootTransitions[Int(byte)]
            }
        }
    }

    @inline(__always)
    public func isMatchState(_ state: Int32) -> Bool {
        isMatch[Int(state)]
    }

    /// Scans raw bytes in a single O(N) pass while detecting whether ESC, BS,
    /// non-CRLF CR, bare 8-bit C1, or UTF-8 C1 (`0xC2 0x80...0x9F`) controls are
    /// present. Properly tracks UTF-8 continuation bytes so multi-byte characters
    /// containing `0x80...0x9F` (e.g., `✓`, `🚀`) never trigger false VT500 fallback.
    public func scanRawAndDetectControls(
        _ raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int
    ) -> (matched: Bool, needsCanonicalization: Bool) {
        guard !isEmpty, length > 0 else { return (false, false) }
        var state: Int32 = 0
        var needsCanonicalization = false
        var utf8Remaining: UInt8 = 0
        var pendingC2 = false
        let end = start + length
        let lastIndex = end - 1
        let endsWithLF = raw[lastIndex] == 0x0A
        var index = start
        while index < end {
            let byte = raw[index]
            state = step(from: state, byte: byte)
            if isMatch[Int(state)] {
                return (true, needsCanonicalization)
            }
            if !needsCanonicalization {
                if pendingC2 {
                    pendingC2 = false
                    if (0x80 ... 0x9F).contains(byte) {
                        needsCanonicalization = true
                    } else if !(0xA0 ... 0xBF).contains(byte) {
                        if byte == 0x1B || byte == 0x08 || (byte == 0x0D && !(endsWithLF && index + 1 == lastIndex)) {
                            needsCanonicalization = true
                        } else if byte == 0xC2 {
                            pendingC2 = true
                        } else if (0xC3 ... 0xDF).contains(byte) {
                            utf8Remaining = 1
                        } else if (0xE0 ... 0xEF).contains(byte) {
                            utf8Remaining = 2
                        } else if (0xF0 ... 0xF4).contains(byte) {
                            utf8Remaining = 3
                        }
                    }
                } else if utf8Remaining > 0 {
                    if (0x80 ... 0xBF).contains(byte) {
                        utf8Remaining -= 1
                    } else {
                        utf8Remaining = 0
                        if byte == 0x1B || byte == 0x08 || (byte == 0x0D && !(endsWithLF && index + 1 == lastIndex)) {
                            needsCanonicalization = true
                        } else if byte == 0xC2 {
                            pendingC2 = true
                        } else if (0xC3 ... 0xDF).contains(byte) {
                            utf8Remaining = 1
                        } else if (0xE0 ... 0xEF).contains(byte) {
                            utf8Remaining = 2
                        } else if (0xF0 ... 0xF4).contains(byte) {
                            utf8Remaining = 3
                        }
                    }
                } else {
                    if byte == 0x1B || byte == 0x08 {
                        needsCanonicalization = true
                    } else if byte == 0x0D && !(endsWithLF && index + 1 == lastIndex) {
                        needsCanonicalization = true
                    } else if byte == 0xC2 {
                        pendingC2 = true
                    } else if (0xC3 ... 0xDF).contains(byte) {
                        utf8Remaining = 1
                    } else if (0xE0 ... 0xEF).contains(byte) {
                        utf8Remaining = 2
                    } else if (0xF0 ... 0xF4).contains(byte) {
                        utf8Remaining = 3
                    } else if (0x80 ... 0x9F).contains(byte) {
                        needsCanonicalization = true
                    }
                }
            }
            index += 1
        }
        return (false, needsCanonicalization)
    }

    public func matches(_ bytes: [UInt8], range: Range<Int>? = nil) -> Bool {
        guard !isEmpty else { return false }
        let sliceRange = range ?? (0 ..< bytes.count)
        guard !sliceRange.isEmpty else { return false }
        var state: Int32 = 0
        for index in sliceRange {
            state = step(from: state, byte: bytes[index])
            if isMatch[Int(state)] { return true }
        }
        return false
    }

    @inline(__always)
    private static func lookupEdge(
        state: Int,
        byte: UInt8,
        offsets: [Int32],
        bytes: [UInt8],
        targets: [Int32]
    ) -> Int32 {
        var lo = Int(offsets[state])
        var hi = Int(offsets[state + 1])
        let count = hi - lo
        if count == 0 { return -1 }
        if count <= 8 {
            var idx = lo
            while idx < hi {
                let candidate = bytes[idx]
                if candidate == byte { return targets[idx] }
                if candidate > byte { return -1 }
                idx += 1
            }
            return -1
        }
        hi -= 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let candidate = bytes[mid]
            if candidate == byte {
                return targets[mid]
            } else if candidate < byte {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return -1
    }
}

/// Full ECMA-48 / VT500 escape parser state, UTF-8 continuation aware so valid
/// multi-byte UTF-8 sequences containing `0x80...0x9F` (e.g. `✓`, `🚀`) are never
/// misclassified as 8-bit C1 controls.
public enum DroneLinuxVT500EscapeState: Equatable, Sendable {
    case ground
    case pendingC2
    case utf8Continuation(UInt8)
    case escape
    case escapeIntermediate
    case csi
    case controlString
    case controlStringEsc
    case controlStringPendingC2

    public var isGround: Bool {
        if case .ground = self { return true }
        return false
    }
}

public struct DroneLinuxVT500Parser: Sendable {
    public var state: DroneLinuxVT500EscapeState

    public init(state: DroneLinuxVT500EscapeState = .ground) {
        self.state = state
    }

    @inline(__always)
    public mutating func feed(_ byte: UInt8, emit: (UInt8) -> Void) {
        switch state {
        case .ground:
            feedGround(byte, emit: emit)
        case .pendingC2:
            if (0x80 ... 0x9F).contains(byte) {
                enterC1(byte)
            } else if (0xA0 ... 0xBF).contains(byte) {
                state = .ground
                emit(0xC2)
                emit(byte)
            } else {
                state = .ground
                emit(0xC2)
                feedGround(byte, emit: emit)
            }
        case .utf8Continuation(let remaining):
            if (0x80 ... 0xBF).contains(byte) {
                state = remaining > 1 ? .utf8Continuation(remaining - 1) : .ground
                emit(byte)
            } else {
                state = .ground
                feedGround(byte, emit: emit)
            }
        case .escape:
            feedEscape(byte)
        case .escapeIntermediate:
            if (0x20 ... 0x2F).contains(byte) {
                return
            } else if (0x30 ... 0x7E).contains(byte) || byte == 0x18 || byte == 0x1A {
                state = .ground
            } else if byte == 0x1B {
                state = .escape
            } else if (0x80 ... 0x9F).contains(byte) {
                enterC1(byte)
            } else {
                state = .ground
            }
        case .csi:
            if (0x40 ... 0x7E).contains(byte) || byte == 0x18 || byte == 0x1A {
                state = .ground
            } else if byte == 0x1B {
                state = .escape
            } else if (0x80 ... 0x9F).contains(byte) {
                enterC1(byte)
            }
        case .controlString:
            if byte == 0x07 || byte == 0x9C || byte == 0x18 || byte == 0x1A {
                state = .ground
            } else if byte == 0x1B {
                state = .controlStringEsc
            } else if byte == 0xC2 {
                state = .controlStringPendingC2
            }
        case .controlStringEsc:
            if byte == 0x5C {
                state = .ground
            } else if byte == 0x1B {
                state = .controlStringEsc
            } else {
                state = .escape
                feedEscape(byte)
            }
        case .controlStringPendingC2:
            if byte == 0x9C {
                state = .ground
            } else {
                state = .controlString
                if byte == 0x07 || byte == 0x18 || byte == 0x1A {
                    state = .ground
                } else if byte == 0x1B {
                    state = .controlStringEsc
                } else if byte == 0xC2 {
                    state = .controlStringPendingC2
                }
            }
        }
    }

    @inline(__always)
    private mutating func feedGround(_ byte: UInt8, emit: (UInt8) -> Void) {
        if byte == 0x1B {
            state = .escape
        } else if byte == 0xC2 {
            state = .pendingC2
        } else if (0xC3 ... 0xDF).contains(byte) {
            state = .utf8Continuation(1)
            emit(byte)
        } else if (0xE0 ... 0xEF).contains(byte) {
            state = .utf8Continuation(2)
            emit(byte)
        } else if (0xF0 ... 0xF4).contains(byte) {
            state = .utf8Continuation(3)
            emit(byte)
        } else if (0x80 ... 0x9F).contains(byte) {
            enterC1(byte)
        } else {
            emit(byte)
        }
    }

    @inline(__always)
    private mutating func feedEscape(_ byte: UInt8) {
        switch byte {
        case 0x5B:
            state = .csi
        case 0x50, 0x58, 0x5D, 0x5E, 0x5F:
            state = .controlString
        case 0x20 ... 0x2F:
            state = .escapeIntermediate
        case 0x30 ... 0x7E, 0x18, 0x1A:
            state = .ground
        case 0x1B:
            state = .escape
        case 0x80 ... 0x9F:
            enterC1(byte)
        default:
            state = .ground
        }
    }

    @inline(__always)
    private mutating func enterC1(_ byte: UInt8) {
        switch byte {
        case 0x9B:
            state = .csi
        case 0x90, 0x98, 0x9D, 0x9E, 0x9F:
            state = .controlString
        default:
            state = .ground
        }
    }
}

/// Portable single-pass O(N) Aho-Corasick multi-pattern line scrubber replacing
/// O(N x M) `String.replacingOccurrences` in `DroneLinuxJobs`. Handles ASCII,
/// multi-byte UTF-8 (without false VT500 triggers), ANSI/VT500 escape-split
/// secrets, BS/CR overwrites, and encoded secret variants.
public struct DroneLinuxSecretScrubber: Sendable {
    public enum Mode: Equatable, Hashable, Sendable {
        case stripLine
        case replaceLine(placeholder: String = "[REDACTED]")
    }

    public static let empty = DroneLinuxSecretScrubber(secretValues: [])

    private static let uppercaseHexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)
    private static let lowercaseHexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    public let mode: Mode
    public let patternCount: Int
    public let minPatternLength: Int
    public let maxPatternLength: Int
    public var hasPatterns: Bool { patternCount > 0 }

    private let automaton: DroneLinuxAhoCorasickAutomaton

    public init(
        secretValues: [String],
        mode: Mode = .replaceLine(placeholder: "[REDACTED]"),
        minimumSecretLength: Int = 1,
        includeEncodedVariants: Bool = true
    ) {
        self.mode = mode
        let effectiveMinimum = max(1, minimumSecretLength)
        let compiled = Self.compilePatterns(
            from: secretValues,
            minimumLength: effectiveMinimum,
            includeEncodedVariants: includeEncodedVariants
        )
        patternCount = compiled.count
        automaton = DroneLinuxAhoCorasickAutomaton(patterns: compiled)
        var minimum = Int.max
        var maximum = 0
        for pattern in compiled where !pattern.isEmpty {
            if pattern.count < minimum { minimum = pattern.count }
            if pattern.count > maximum { maximum = pattern.count }
        }
        minPatternLength = compiled.isEmpty ? 0 : minimum
        maxPatternLength = maximum
    }

    /// Returns whether the raw fast-path scan classifies `line` as needing
    /// ECMA-48/VT500 canonicalization. Exposed so tests can verify valid UTF-8
    /// continuation bytes never trigger false VT500 fallback.
    public func requiresVT500Canonicalization(for line: Data) -> Bool {
        guard hasPatterns, !line.isEmpty else { return false }
        return line.withUnsafeBytes { raw in
            automaton.scanRawAndDetectControls(raw, start: 0, length: raw.count).needsCanonicalization
        }
    }

    public func scrubText(_ input: String) -> String {
        guard hasPatterns, !input.isEmpty else { return input }
        return String(decoding: scrubData(Data(input.utf8)), as: UTF8.self)
    }

    public func scrubData(_ data: Data) -> Data {
        guard hasPatterns, !data.isEmpty else { return data }
        var output = Data()
        output.reserveCapacity(data.count)

        data.withUnsafeBytes { raw in
            let count = raw.count
            var lineStart = 0
            while lineStart < count {
                var lineEnd = lineStart
                while lineEnd < count && raw[lineEnd] != 0x0A {
                    lineEnd += 1
                }
                let hasNewline = lineEnd < count
                let sliceEnd = hasNewline ? lineEnd + 1 : count
                let lineLength = sliceEnd - lineStart

                if matchesLineBytes(raw, start: lineStart, length: lineLength) {
                    appendReplacement(forMatchedLine: raw, start: lineStart, length: lineLength, to: &output)
                } else {
                    output.append(contentsOf: raw[lineStart ..< sliceEnd])
                }
                lineStart = sliceEnd
            }
        }
        return output
    }

    public func containsSecret(in data: Data) -> Bool {
        guard hasPatterns, data.count >= minPatternLength else { return false }
        return data.withUnsafeBytes { raw in
            matchesLineBytes(raw, start: 0, length: raw.count)
        }
    }

    private func appendReplacement(
        forMatchedLine raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int,
        to output: inout Data
    ) {
        switch mode {
        case .stripLine:
            return
        case .replaceLine(let placeholder):
            let hasLF = length >= 1 && raw[start + length - 1] == 0x0A
            let hasCRLF = hasLF && length >= 2 && raw[start + length - 2] == 0x0D
            output.append(contentsOf: placeholder.utf8)
            if hasCRLF {
                output.append(contentsOf: [0x0D, 0x0A])
            } else if hasLF {
                output.append(0x0A)
            }
        }
    }

    private func matchesLineBytes(
        _ raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int
    ) -> Bool {
        guard length >= minPatternLength else { return false }
        let rawScan = automaton.scanRawAndDetectControls(raw, start: start, length: length)
        if rawScan.matched { return true }
        guard rawScan.needsCanonicalization else { return false }
        return matchesCanonicalizedVT500(raw, start: start, length: length)
    }

    private func matchesCanonicalizedVT500(
        _ raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int
    ) -> Bool {
        var parser = DroneLinuxVT500Parser(state: .ground)
        var directState: Int32 = 0
        var lineBuffer: [UInt8] = []
        lineBuffer.reserveCapacity(length)

        var cursor = 0
        var dirtyLow = Int.max
        var dirtyHigh = 0
        var sawOverwriteControl = false
        var matched = false
        let end = start + length
        let margin = max(0, maxPatternLength - 1)

        var index = start
        while index < end && !matched {
            parser.feed(raw[index]) { emitted in
                guard !matched else { return }
                directState = automaton.step(from: directState, byte: emitted)
                if automaton.isMatchState(directState) {
                    matched = true
                    return
                }
                if emitted == 0x08 {
                    sawOverwriteControl = true
                    if cursor > 0 {
                        cursor -= 1
                        while cursor > 0 && (lineBuffer[cursor] & 0xC0) == 0x80 {
                            cursor -= 1
                        }
                    }
                    return
                }
                if emitted == 0x0D {
                    sawOverwriteControl = true
                    cursor = 0
                    return
                }
                if emitted == 0x0A {
                    if sawOverwriteControl && dirtyLow < dirtyHigh {
                        let scanStart = max(0, dirtyLow - margin)
                        let scanEnd = min(lineBuffer.count, dirtyHigh + margin)
                        if automaton.matches(lineBuffer, range: scanStart ..< scanEnd) {
                            matched = true
                            return
                        }
                    }
                    lineBuffer.removeAll(keepingCapacity: true)
                    cursor = 0
                    dirtyLow = Int.max
                    dirtyHigh = 0
                    return
                }

                if cursor < lineBuffer.count {
                    if lineBuffer[cursor] != emitted && cursor >= dirtyLow && cursor < dirtyHigh {
                        let scanStart = max(0, dirtyLow - margin)
                        let scanEnd = min(lineBuffer.count, dirtyHigh + margin)
                        if automaton.matches(lineBuffer, range: scanStart ..< scanEnd) {
                            matched = true
                            return
                        }
                        dirtyLow = Int.max
                        dirtyHigh = 0
                    }
                    if (lineBuffer[cursor] & 0xC0) == 0xC0 {
                        while cursor + 1 < lineBuffer.count && (lineBuffer[cursor + 1] & 0xC0) == 0x80 {
                            lineBuffer.remove(at: cursor + 1)
                        }
                    }
                    lineBuffer[cursor] = emitted
                } else {
                    lineBuffer.append(emitted)
                }
                if cursor < dirtyLow { dirtyLow = cursor }
                cursor += 1
                if cursor > dirtyHigh { dirtyHigh = cursor }
            }
            index += 1
        }

        if matched { return true }
        if sawOverwriteControl && dirtyLow < dirtyHigh && lineBuffer.count >= minPatternLength {
            let scanStart = max(0, dirtyLow - margin)
            let scanEnd = min(lineBuffer.count, dirtyHigh + margin)
            return automaton.matches(lineBuffer, range: scanStart ..< scanEnd)
        }
        return false
    }

    private static func compilePatterns(
        from secretValues: [String],
        minimumLength: Int,
        includeEncodedVariants: Bool
    ) -> [[UInt8]] {
        var unique = Set<[UInt8]>()
        for secret in secretValues {
            addSecretAndVariants(
                secret,
                minimumLength: minimumLength,
                includeEncodedVariants: includeEncodedVariants,
                into: &unique
            )
            if secret.contains("\n") || secret.contains("\r") {
                for component in splitLines(secret) {
                    addSecretAndVariants(
                        component,
                        minimumLength: minimumLength,
                        includeEncodedVariants: includeEncodedVariants,
                        into: &unique
                    )
                }
            }
        }
        return unique.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.lexicographicallyPrecedes(rhs)
        }
    }

    private static func addSecretAndVariants(
        _ secret: String,
        minimumLength: Int,
        includeEncodedVariants: Bool,
        into unique: inout Set<[UInt8]>
    ) {
        let rawBytes = Array(secret.utf8)
        guard rawBytes.count >= minimumLength, !isWhitespaceOnly(rawBytes) else { return }
        unique.insert(rawBytes)

        guard includeEncodedVariants, rawBytes.count >= 4 else { return }
        let derivedMinimum = max(minimumLength, 4)

        let b64 = Data(rawBytes).base64EncodedString()
        insertIfValid(Array(b64.utf8), minimumLength: derivedMinimum, into: &unique)
        let unpadded = trimTrailingPadding(b64)
        insertIfValid(Array(unpadded.utf8), minimumLength: derivedMinimum, into: &unique)
        let urlSafe = toBase64URL(b64)
        insertIfValid(Array(urlSafe.utf8), minimumLength: derivedMinimum, into: &unique)
        insertIfValid(Array(trimTrailingPadding(urlSafe).utf8), minimumLength: derivedMinimum, into: &unique)

        insertIfValid(percentEncodeRFC3986(rawBytes, hexDigits: uppercaseHexDigits), minimumLength: derivedMinimum, into: &unique)
        insertIfValid(percentEncodeRFC3986(rawBytes, hexDigits: lowercaseHexDigits), minimumLength: derivedMinimum, into: &unique)

        let jsonLower = jsonEscape(rawBytes, hexDigits: lowercaseHexDigits)
        if jsonLower != rawBytes { insertIfValid(jsonLower, minimumLength: derivedMinimum, into: &unique) }

        if rawBytes.count <= 2_048 {
            var lower: [UInt8] = []
            var upper: [UInt8] = []
            lower.reserveCapacity(rawBytes.count * 2)
            upper.reserveCapacity(rawBytes.count * 2)
            for byte in rawBytes {
                lower.append(lowercaseHexDigits[Int(byte >> 4)])
                lower.append(lowercaseHexDigits[Int(byte & 0x0F)])
                upper.append(uppercaseHexDigits[Int(byte >> 4)])
                upper.append(uppercaseHexDigits[Int(byte & 0x0F)])
            }
            unique.insert(lower)
            unique.insert(upper)
        }
    }

    private static func percentEncodeRFC3986(_ bytes: [UInt8], hexDigits: [UInt8]) -> [UInt8] {
        var encoded: [UInt8] = []
        encoded.reserveCapacity(bytes.count)
        for byte in bytes {
            if (0x30 ... 0x39).contains(byte)
                || (0x41 ... 0x5A).contains(byte)
                || (0x61 ... 0x7A).contains(byte)
                || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E {
                encoded.append(byte)
            } else {
                encoded.append(0x25)
                encoded.append(hexDigits[Int(byte >> 4)])
                encoded.append(hexDigits[Int(byte & 0x0F)])
            }
        }
        return encoded
    }

    private static func jsonEscape(_ bytes: [UInt8], hexDigits: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        for byte in bytes {
            switch byte {
            case 0x22: output.append(contentsOf: [0x5C, 0x22])
            case 0x5C: output.append(contentsOf: [0x5C, 0x5C])
            case 0x08: output.append(contentsOf: [0x5C, 0x62])
            case 0x0C: output.append(contentsOf: [0x5C, 0x66])
            case 0x0A: output.append(contentsOf: [0x5C, 0x6E])
            case 0x0D: output.append(contentsOf: [0x5C, 0x72])
            case 0x09: output.append(contentsOf: [0x5C, 0x74])
            case 0x00 ..< 0x20:
                output.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0x0F)]])
            default:
                output.append(byte)
            }
        }
        return output
    }

    private static func toBase64URL(_ standard: String) -> String {
        var output = String()
        output.reserveCapacity(standard.utf8.count)
        for byte in standard.utf8 {
            switch byte {
            case 0x2B: output.append("-")
            case 0x2F: output.append("_")
            default: output.append(Character(UnicodeScalar(byte)))
            }
        }
        return output
    }

    private static func trimTrailingPadding(_ value: String) -> String {
        var end = value.endIndex
        while end > value.startIndex {
            let prev = value.index(before: end)
            if value[prev] == "=" { end = prev } else { break }
        }
        return String(value[..<end])
    }

    private static func splitLines(_ value: String) -> [String] {
        var lines: [String] = []
        var current: [UInt8] = []
        let bytes = Array(value.utf8)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x0A || byte == 0x0D {
                if !current.isEmpty {
                    lines.append(String(decoding: current, as: UTF8.self))
                    current.removeAll(keepingCapacity: true)
                }
                index += (byte == 0x0D && index + 1 < bytes.count && bytes[index + 1] == 0x0A) ? 2 : 1
                continue
            }
            current.append(byte)
            index += 1
        }
        if !current.isEmpty { lines.append(String(decoding: current, as: UTF8.self)) }
        return lines
    }

    private static func insertIfValid(_ bytes: [UInt8], minimumLength: Int, into unique: inout Set<[UInt8]>) {
        guard bytes.count >= minimumLength, !isWhitespaceOnly(bytes) else { return }
        unique.insert(bytes)
    }

    private static func isWhitespaceOnly(_ bytes: [UInt8]) -> Bool {
        bytes.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
    }
}

#if os(Linux)
import Dispatch
import DronePOSIX
import Glibc

/// Runs as a separate process inside the per-job `systemd --user` cgroup v2 scope.
/// When a build exceeds `MemoryMax`, `OOMPolicy=kill` kills only this job's scope
/// while `droned` and sibling jobs survive with their own budgets.
public enum DroneLinuxJobSupervisor {
    public static func run() throws -> Int32 {
        let arguments = CommandLine.arguments
        guard getuid() != 0, getuid() == geteuid(), arguments.count >= 6,
              arguments[1] == "--job-supervisor", let limit = Int32(arguments[2]), (1 ... 3_600_000).contains(limit),
              arguments[4] == "--", arguments[5].hasPrefix("/") else { throw DroneWorkerError.invalidArguments }
        var usage = drone_job_usage()
        guard drone_run_job(CommandLine.unsafeArgv.advanced(by: 5), limit, &usage) == 0 else {
            throw DroneWorkerError.operationFailed
        }
        let receipt = URL(fileURLWithPath: arguments[3])
        let owner = receipt.deletingPathExtension().lastPathComponent
        let baseUsage = DronePortableResourceUsage(
            userCpuMicros: usage.user_cpu_microseconds,
            sysCpuMicros: usage.system_cpu_microseconds,
            peakRssBytes: usage.peak_bytes
        )
        // A cgroup remains present until this supervisor returns. Only report
        // scope-wide counters if this process belongs to the requested job.
        let effective = DroneLinuxCgroupScope.readScopeResourceUsage(unitID: owner, fallback: baseUsage)
        try DroneFileSystem.writeAtomically(JSONEncoder().encode(effective), to: receipt, mode: 0o600)
        return Int32(usage.exit_code)
    }
}

/// Runs bounded Linux jobs inside a per-job `systemd --user` cgroup v2 scope when
/// delegated (enforcing `max_agent_memory_bytes` / `maxMemoryBytes` via `MemoryMax`
/// and `OOMPolicy=kill`), degrading cleanly inside unprivileged containers without
/// cgroup delegation, resolving secret `env_ref` via `DroneLinuxSecretStore` in memory,
/// zeroing child `envp` with `explicit_bzero`, and capturing bounded stdout/stderr.
public final class DroneLinuxJobs: @unchecked Sendable {
    public struct JobOutcome: Sendable {
        public let id: String
        public let exitCode: Int32
        public let stdout: Data
        public let stderr: Data
        public let memoryScope: String
        public let rusage: DronePortableResourceUsage?
    }

    private struct Job {
        let id: String
        let request: [String: DroneJSON]
        let process: Process
        let receipt: URL
        let stdoutURL: URL
        let stderrURL: URL
        let scoped: Bool
        let scrubber: DroneLinuxSecretScrubber
    }

    private static let maxCapturedStreamBytes = 1_048_576

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var operations: [String: String] = [:]
    private var order: [String] = []
    private let paths: DronePaths
    private let secretStore: DroneLinuxSecretStore

    public init(paths: DronePaths, secretStore: DroneLinuxSecretStore? = nil) {
        self.paths = paths
        self.secretStore = secretStore ?? DroneLinuxSecretStore(paths: paths)
    }

    public func run(_ fields: [String: DroneJSON], operation: String) throws -> DroneJSON {
        guard let root = paths.workspace, let grants = paths.permissionsPolicy,
              grants == "all" || grants.split(separator: ",").contains("jobs") else {
            throw DroneControlErrorEnvelope(code: "execution_disabled", message: "Configure a worker workspace with jobs permission")
        }
        let supported: Set<String> = ["argv", "cwd", "timeout_ms", "pty", "keep_open", "env", "env_ref", "max_memory_bytes"]
        guard Set(fields.keys).isSubset(of: supported),
              case .array(let values) = fields["argv"], (1 ... 256).contains(values.count),
              values.allSatisfy({ $0.text.map { !$0.utf8.contains(0) && $0.utf8.count <= 32_768 } == true }),
              let program = values.first?.text, !program.isEmpty,
              case .integer(let timeout) = fields["timeout_ms"] ?? .integer(30_000), (1 ... 3_600_000).contains(timeout),
              case .string(let relative) = fields["cwd"] ?? .string("."), !relative.hasPrefix("/"), !relative.utf8.contains(0),
              fields["pty"] ?? .bool(false) == .bool(false), fields["keep_open"] ?? .bool(false) == .bool(false) else {
            throw DroneWorkerError.invalidArguments
        }

        let requestedMemory: Int64?
        if let rawMem = fields["max_memory_bytes"] {
            guard case .integer(let memVal) = rawMem else { throw DroneWorkerError.invalidArguments }
            requestedMemory = memVal
        } else {
            requestedMemory = nil
        }
        let memoryLimit = try DroneLinuxCgroupScope.resolveMemoryLimitBytes(
            requestedBytes: requestedMemory,
            configDirectory: paths.configuration
        )

        var requestedEnv: [String: String] = [:]
        if let rawEnv = fields["env"] {
            guard case .object(let envObj) = rawEnv, envObj.count <= 32 else { throw DroneWorkerError.invalidArguments }
            for (key, value) in envObj {
                guard let text = value.text,
                      DroneEnvironmentPolicy.allowedStandardEnvironmentNames.contains(key),
                      !text.utf8.contains(0), text.utf8.count <= 4_096
                else { throw DroneWorkerError.invalidArguments }
                requestedEnv[key] = text
            }
        }

        var secretReferences: [String: String] = [:]
        if let rawRefs = fields["env_ref"] {
            guard case .object(let refObj) = rawRefs else { throw DroneWorkerError.invalidArguments }
            for (key, value) in refObj {
                guard let secretName = value.text else { throw DroneWorkerError.invalidArguments }
                secretReferences[key] = secretName
            }
        }
        let resolvedSecrets: [String: String]
        if !secretReferences.isEmpty {
            guard grants == "all" || grants.split(separator: ",").contains("agent") else {
                throw DroneControlErrorEnvelope(code: "execution_disabled", message: "Secret references require agent permission")
            }
            resolvedSecrets = try secretStore.resolveEnvironment(references: secretReferences)
        } else {
            resolvedSecrets = [:]
        }

        let cwd = root.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        var rootStat = stat()
        guard stat(root.path, &rootStat) == 0, rootStat.st_uid == getuid(),
              cwd.path == root.path || cwd.path.hasPrefix(root.path + "/"),
              FileManager.default.fileExists(atPath: cwd.path, isDirectory: &directory), directory.boolValue else {
            throw DroneWorkerError.unsafeFile
        }
        let locations = program.hasPrefix("/") ? [program] : ["/usr/local/bin/", "/usr/bin/", "/bin/"].map { $0 + program }
        guard program.hasPrefix("/") || !program.contains("/"),
              let executable = locations.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw DroneControlErrorEnvelope(code: "executable_not_found", message: "The executable is unavailable")
        }

        lock.lock()
        defer { lock.unlock() }
        if let existing = operations[operation], let job = jobs[existing] {
            guard job.request == fields else { throw DroneWorkerError.invalidArguments }
            return .object(["id": .string(job.id)])
        }
        guard jobs.values.filter({ $0.process.isRunning }).count < 4 else { throw DroneWorkerError.operationFailed }
        if order.count >= 128, let retired = order.first(where: { jobs[$0]?.process.isRunning == false }) {
            if let old = jobs.removeValue(forKey: retired) {
                try? FileManager.default.removeItem(at: old.receipt)
                try? FileManager.default.removeItem(at: old.stdoutURL)
                try? FileManager.default.removeItem(at: old.stderrURL)
            }
            order.removeAll { $0 == retired }
            operations = operations.filter { $0.value != retired }
        }

        let uuid = UUID().uuidString.lowercased()
        let id = "job:" + uuid
        let receipt = paths.state.appendingPathComponent(uuid + ".usage")
        let stdoutURL = paths.state.appendingPathComponent(uuid + ".stdout")
        let stderrURL = paths.state.appendingPathComponent(uuid + ".stderr")
        let supervisor = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
        let childArgs = ["--job-supervisor", String(timeout), receipt.path, "--", executable] + values.dropFirst().compactMap(\.text)

        let hostEnv = ProcessInfo.processInfo.environment
        var childEnv = DroneEnvironmentPolicy.sanitizedBaseEnvironment(requested: requestedEnv, includeTemporaryDirectory: true)
        for key in ["USER", "LOGNAME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"] {
            if let value = hostEnv[key] { childEnv[key] = value }
        }
        for (key, value) in resolvedSecrets {
            childEnv[key] = value
        }

        let (process, scoped) = try launchSupervised(
            unitID: uuid,
            memoryMaxBytes: memoryLimit,
            supervisor: supervisor,
            childArgs: childArgs,
            cwd: cwd,
            environment: childEnv,
            stdoutURL: stdoutURL,
            stderrURL: stderrURL
        )

        jobs[id] = Job(
            id: id,
            request: fields,
            process: process,
            receipt: receipt,
            stdoutURL: stdoutURL,
            stderrURL: stderrURL,
            scoped: scoped,
            scrubber: DroneLinuxSecretScrubber(
                secretValues: Array(resolvedSecrets.values),
                mode: .replaceLine(placeholder: "[REDACTED]")
            )
        )
        operations[operation] = id
        order.append(id)
        return .object(["id": .string(id), "state": .string("running")])
    }

    public func wait(_ target: String, peer: Int32) throws -> DroneJSON {
        let outcome = try waitOutcome(target, peer: peer)
        var result: [String: DroneJSON] = [
            "id": .string(outcome.id),
            "state": .string(outcome.exitCode == 0 ? "succeeded" : "failed"),
            "exit_code": .integer(Int64(outcome.exitCode)),
            "memory_scope": .string(outcome.memoryScope),
            "rusage": try outcome.rusage.map { try .from($0) } ?? .null,
        ]
        if !outcome.stdout.isEmpty {
            result["stdout"] = .string(String(decoding: outcome.stdout, as: UTF8.self))
        }
        if !outcome.stderr.isEmpty {
            result["stderr"] = .string(String(decoding: outcome.stderr, as: UTF8.self))
        }
        return .object(result)
    }

    public func waitOutcome(_ target: String, peer: Int32? = nil) throws -> JobOutcome {
        let job = lock.withLock { jobs[target] }
        guard let job else { throw DroneControlErrorEnvelope(code: "not_found", message: "Unknown job") }
        if let peer, peer >= 0 {
            var connection = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            while job.process.isRunning {
                let count = poll(&connection, 1, 100)
                if count < 0 && errno == EINTR { continue }
                guard count == 0 else { throw DroneWorkerError.invalidResponse }
            }
        }
        job.process.waitUntilExit()
        let status = job.process.terminationStatus + (job.process.terminationReason == .uncaughtSignal ? 128 : 0)
        let usageData = try? DroneFileSystem.readPrivateRegularFile(at: job.receipt, maxBytes: 2048)
        let rusage = usageData.flatMap { try? JSONDecoder().decode(DronePortableResourceUsage.self, from: $0) }
        let rawStdout = (try? DroneFileSystem.readPrivateRegularFile(at: job.stdoutURL, maxBytes: Self.maxCapturedStreamBytes)) ?? Data()
        let rawStderr = (try? DroneFileSystem.readPrivateRegularFile(at: job.stderrURL, maxBytes: Self.maxCapturedStreamBytes)) ?? Data()
        return JobOutcome(
            id: job.id,
            exitCode: status,
            stdout: job.scrubber.scrubData(rawStdout),
            stderr: job.scrubber.scrubData(rawStderr),
            memoryScope: job.scoped ? "systemd" : "unavailable",
            rusage: rusage
        )
    }

    private func launchSupervised(
        unitID: String,
        memoryMaxBytes: Int64,
        supervisor: String,
        childArgs: [String],
        cwd: URL,
        environment: [String: String],
        stdoutURL: URL,
        stderrURL: URL
    ) throws -> (Process, Bool) {
        let canScope = DroneLinuxCgroupScope.isDelegatedScopeAvailable()
        if canScope {
            if let scopedProcess = try? startProcess(
                executable: "/usr/bin/systemd-run",
                arguments: DroneLinuxCgroupScope.systemdRunArguments(
                    unitID: unitID,
                    memoryMaxBytes: memoryMaxBytes,
                    command: [supervisor] + childArgs
                ),
                cwd: cwd,
                environment: environment,
                stdoutURL: stdoutURL,
                stderrURL: stderrURL
            ) {
                return (scopedProcess, true)
            }
        }
        // Clean degradation inside unprivileged containers without cgroup delegation.
        let direct = try startProcess(
            executable: supervisor,
            arguments: childArgs,
            cwd: cwd,
            environment: environment,
            stdoutURL: stdoutURL,
            stderrURL: stderrURL
        )
        return (direct, false)
    }

    private func startProcess(
        executable: String,
        arguments: [String],
        cwd: URL,
        environment: [String: String],
        stdoutURL: URL,
        stderrURL: URL
    ) throws -> Process {
        let outFD = open(stdoutURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outFD >= 0 else { throw DroneWorkerError.operationFailed }
        let errFD = open(stderrURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard errFD >= 0 else { _ = close(outFD); throw DroneWorkerError.operationFailed }
        let outHandle = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
        let errHandle = FileHandle(fileDescriptor: errFD, closeOnDealloc: true)

        let process = Process()
        process.currentDirectoryURL = cwd
        process.environment = environment
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outHandle
        process.standardError = errHandle
        try process.run()
        return process
    }
}
#endif
