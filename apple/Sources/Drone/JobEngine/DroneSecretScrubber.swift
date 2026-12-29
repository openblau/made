import Foundation

// MARK: - DroneSecretScrubber

/// Immutable, concurrency-safe output scrubber that detects and strips lines
/// matching decrypted secret values (including encoded variants, ECMA-48/VT500
/// split escapes, and BS/CR overwrites) in a single O(N) Aho-Corasick pass
/// before any bytes reach the wire, logs, or persisted job history.
struct DroneSecretScrubber: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    enum Mode: Equatable, Hashable, Sendable {
        /// Completely omits lines matching any tracked secret pattern (zero bytes emitted).
        case stripLine
        /// Replaces matching lines with `placeholder`, preserving the original line ending.
        case replaceLine(placeholder: String = DroneSecretScrubber.defaultRedactedPlaceholder)
    }

    static let defaultMinimumSecretLength = 4
    static let defaultRedactedPlaceholder = "[redacted: secret pattern stripped]"
    static let maxDeepInspectionBytes = 16 * 1_024 * 1_024
    static let empty = DroneSecretScrubber(secretValues: [])

    private static let minimumShiftedBase64CoreBytes = 8
    private static let maxBase64CandidateBytes = 4 * 1_024 * 1_024
    private static let uppercaseHexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)
    private static let lowercaseHexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    let mode: Mode
    let minimumSecretLength: Int
    let includeEncodedVariants: Bool
    let minPatternLength: Int
    let maxPatternLength: Int

    private let patterns: [[UInt8]]
    private let automaton: DroneAhoCorasickAutomaton

    var patternCount: Int { patterns.count }
    var hasPatterns: Bool { !patterns.isEmpty }
    var isEmpty: Bool { patterns.isEmpty }

    init(
        secretValues: [String],
        mode: Mode = .stripLine,
        minimumSecretLength: Int = DroneSecretScrubber.defaultMinimumSecretLength,
        includeEncodedVariants: Bool = true
    ) {
        let effectiveMinimum = max(1, minimumSecretLength)
        let compiled = Self.compilePatterns(
            from: secretValues,
            minimumLength: effectiveMinimum,
            includeEncodedVariants: includeEncodedVariants
        )
        self.init(
            compiledPatterns: compiled,
            mode: mode,
            minimumSecretLength: effectiveMinimum,
            includeEncodedVariants: includeEncodedVariants
        )
    }

    private init(
        compiledPatterns: [[UInt8]],
        mode: Mode,
        minimumSecretLength: Int,
        includeEncodedVariants: Bool
    ) {
        self.mode = mode
        self.minimumSecretLength = minimumSecretLength
        self.includeEncodedVariants = includeEncodedVariants
        patterns = compiledPatterns
        automaton = DroneAhoCorasickAutomaton(patterns: compiledPatterns)

        var minimum = Int.max
        var maximum = 0
        for pattern in compiledPatterns where !pattern.isEmpty {
            if pattern.count < minimum { minimum = pattern.count }
            if pattern.count > maximum { maximum = pattern.count }
        }
        minPatternLength = compiledPatterns.isEmpty ? 0 : minimum
        maxPatternLength = maximum
    }

    /// Merges multiple scrubbers into a single immutable Aho-Corasick scrubber so
    /// concurrent sessions scan all active secret patterns in one O(N) pass.
    static func combining(_ scrubbers: [DroneSecretScrubber]) -> DroneSecretScrubber {
        let active = scrubbers.filter(\.hasPatterns)
        guard !active.isEmpty else { return .empty }
        if active.count == 1 { return active[0] }
        var unique = Set<[UInt8]>()
        for item in active {
            for pattern in item.patterns { unique.insert(pattern) }
        }
        let sorted = unique.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.lexicographicallyPrecedes(rhs)
        }
        let mode: Mode = active.contains(where: { $0.mode == .stripLine }) ? .stripLine : active[0].mode
        let minSecretLen = active.map(\.minimumSecretLength).min() ?? defaultMinimumSecretLength
        let encoded = active.contains(where: \.includeEncodedVariants)
        return DroneSecretScrubber(
            compiledPatterns: sorted,
            mode: mode,
            minimumSecretLength: minSecretLen,
            includeEncodedVariants: encoded
        )
    }

    var description: String {
        "DroneSecretScrubber(patternCount: \(patterns.count), mode: \(modeSummary))"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: ["patternCount": patterns.count, "mode": modeSummary], displayStyle: .struct)
    }

    private var modeSummary: String {
        switch mode {
        case .stripLine: "stripLine"
        case .replaceLine: "replaceLine"
        }
    }

    /// Creates a streaming chunk-boundary scrubber backed by this pattern set.
    func makeStreamingScrubber(
        maxLineBufferBytes: Int = DroneStreamingSecretScrubber.defaultMaxLineBufferBytes
    ) -> DroneStreamingSecretScrubber {
        DroneStreamingSecretScrubber(scrubber: self, maxLineBufferBytes: maxLineBufferBytes)
    }

    /// Scrubs complete UTF-8 text line-by-line, preserving line endings of kept lines.
    func scrubText(_ input: String) -> String {
        guard hasPatterns, !input.isEmpty else { return input }
        let scrubbed = scrubData(Data(input.utf8))
        return String(decoding: scrubbed, as: UTF8.self)
    }

    /// Scrubs arbitrary raw output bytes line-by-line (UTF-8 and binary safe),
    /// preserving original line endings (`\r\n`, `\n`, or none) on non-matching lines.
    func scrubData(_ data: Data) -> Data {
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
                    appendReplacement(
                        forMatchedLine: raw,
                        start: lineStart,
                        length: lineLength,
                        to: &output
                    )
                } else {
                    output.append(contentsOf: raw[lineStart ..< sliceEnd])
                }
                lineStart = sliceEnd
            }
        }
        return output
    }

    /// Returns `true` if `text` contains any tracked secret pattern (raw or escape/control-split).
    func containsSecret(in text: String) -> Bool {
        guard hasPatterns, !text.isEmpty else { return false }
        return containsSecret(in: Data(text.utf8))
    }

    /// Returns `true` if `data` contains any tracked secret pattern (raw or escape/control-split).
    func containsSecret(in data: Data) -> Bool {
        guard hasPatterns, data.count >= minPatternLength else { return false }
        return data.withUnsafeBytes { raw in
            matchesLineBytes(raw, start: 0, length: raw.count)
        }
    }

    /// Verifies that an outbound wire frame, log payload, or persisted JSON blob
    /// contains zero tracked secret substrings (including JSON unicode escapes and
    /// Base64-encoded JSON fields). Returns `true` when clean, `false` if any secret matches.
    func assertNoSecretsInSerializedPayload(_ data: Data) -> Bool {
        guard hasPatterns, !data.isEmpty else { return true }
        if containsSecret(in: data) { return false }
        if data.count <= Self.maxDeepInspectionBytes,
           Self.looksLikeJSON(data),
           let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            if jsonContainsSecret(root) { return false }
        }
        return true
    }

    /// Verifies that a log string contains zero tracked secret substrings.
    func assertNoSecretsInLog(_ message: String) -> Bool {
        assertNoSecretsInSerializedPayload(Data(message.utf8))
    }

    /// One-shot helper for verifying a serialized payload against raw secret values.
    static func assertNoSecretsInSerializedPayload(
        _ data: Data,
        secretValues: [String],
        minimumSecretLength: Int = DroneSecretScrubber.defaultMinimumSecretLength,
        includeEncodedVariants: Bool = true
    ) -> Bool {
        let scrubber = DroneSecretScrubber(
            secretValues: secretValues,
            minimumSecretLength: minimumSecretLength,
            includeEncodedVariants: includeEncodedVariants
        )
        return scrubber.assertNoSecretsInSerializedPayload(data)
    }

    // MARK: - Internal Line Matching Helpers

    func matchesLine(
        _ data: Data,
        initialEscapeState: DroneVT500EscapeState = .ground,
        carriedVisiblePrefix: [UInt8] = []
    ) -> Bool {
        guard hasPatterns, data.count + carriedVisiblePrefix.count >= minPatternLength else {
            return false
        }
        return data.withUnsafeBytes { raw in
            matchesLineBytes(
                raw,
                start: 0,
                length: raw.count,
                initialEscapeState: initialEscapeState,
                carriedVisiblePrefix: carriedVisiblePrefix
            )
        }
    }

    func matchesLineSlice(_ slice: Data.SubSequence) -> Bool {
        guard hasPatterns, slice.count >= minPatternLength else { return false }
        return slice.withUnsafeBytes { raw in
            matchesLineBytes(raw, start: 0, length: raw.count)
        }
    }

    func appendReplacementForMatchedLine(
        hasCRLF: Bool,
        hasLF: Bool,
        to output: inout Data
    ) {
        switch mode {
        case .stripLine:
            return
        case .replaceLine(let placeholder):
            output.append(contentsOf: placeholder.utf8)
            if hasCRLF {
                output.append(contentsOf: [0x0D, 0x0A])
            } else if hasLF {
                output.append(0x0A)
            }
        }
    }

    private func appendReplacement(
        forMatchedLine raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int,
        to output: inout Data
    ) {
        let hasLF = length >= 1 && raw[start + length - 1] == 0x0A
        let hasCRLF = hasLF && length >= 2 && raw[start + length - 2] == 0x0D
        appendReplacementForMatchedLine(hasCRLF: hasCRLF, hasLF: hasLF, to: &output)
    }

    func inspectIdlePrefixSafety(
        _ data: Data, initialEscapeState: DroneVT500EscapeState, carriedVisiblePrefix: [UInt8]
    ) -> DroneAhoCorasickAutomaton.IdlePrefixSafety {
        guard hasPatterns, !data.isEmpty else { return .hold }
        if matchesLine(data, initialEscapeState: initialEscapeState, carriedVisiblePrefix: carriedVisiblePrefix) { return .matched }
        return data.withUnsafeBytes {
            automaton.inspectIdlePrefixSafety(
                $0, initialEscapeState: initialEscapeState,
                carriedVisiblePrefix: carriedVisiblePrefix, maxRetainedVisible: max(0, maxPatternLength - 1)
            )
        }
    }

    private func matchesLineBytes(
        _ raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int,
        initialEscapeState: DroneVT500EscapeState = .ground,
        carriedVisiblePrefix: [UInt8] = []
    ) -> Bool {
        guard length + carriedVisiblePrefix.count >= minPatternLength else { return false }
        let rawScan = automaton.scanRawAndDetectControls(raw, start: start, length: length)
        if rawScan.matched { return true }
        guard rawScan.needsCanonicalization || !initialEscapeState.isGround || !carriedVisiblePrefix.isEmpty else {
            return false
        }
        return matchesCanonicalizedVT500(
            raw,
            start: start,
            length: length,
            initialEscapeState: initialEscapeState,
            carriedVisiblePrefix: carriedVisiblePrefix
        )
    }

    /// Runs full ECMA-48/VT500 escape stripping AND BS (`0x08`)/CR (`0x0D`) virtual
    /// line-buffer canonicalization in a single O(N) pass through the Aho-Corasick automaton.
    private func matchesCanonicalizedVT500(
        _ raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int,
        initialEscapeState: DroneVT500EscapeState,
        carriedVisiblePrefix: [UInt8]
    ) -> Bool {
        var parser = DroneVT500Parser(state: initialEscapeState)
        var directState: Int32 = 0
        var lineBuffer: [UInt8] = carriedVisiblePrefix
        lineBuffer.reserveCapacity(carriedVisiblePrefix.count + length)
        for byte in carriedVisiblePrefix {
            directState = automaton.step(from: directState, byte: byte)
            if automaton.isMatchState(directState) { return true }
        }

        var cursor = lineBuffer.count
        var dirtyLow = carriedVisiblePrefix.isEmpty ? Int.max : 0
        var dirtyHigh = carriedVisiblePrefix.count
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

    // MARK: - JSON Deep Inspection

    private static func looksLikeJSON(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            for index in 0 ..< raw.count {
                let byte = raw[index]
                if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { continue }
                return byte == 0x7B || byte == 0x5B || byte == 0x22
            }
            return false
        }
    }

    private func jsonContainsSecret(_ root: Any) -> Bool {
        var stack: [Any] = [root]
        while let current = stack.popLast() {
            if let dictionary = current as? [String: Any] {
                for (key, value) in dictionary {
                    if inspectJSONString(key) { return true }
                    stack.append(value)
                }
            } else if let array = current as? [Any] {
                for element in array { stack.append(element) }
            } else if let string = current as? String {
                if inspectJSONString(string) { return true }
            }
        }
        return false
    }

    private func inspectJSONString(_ string: String) -> Bool {
        if containsSecret(in: string) { return true }
        if let decoded = Self.decodeBase64Candidate(string), containsSecret(in: decoded) {
            return true
        }
        return false
    }

    private static func decodeBase64Candidate(_ string: String) -> Data? {
        let utf8 = string.utf8
        let count = utf8.count
        guard count >= 4, count <= maxBase64CandidateBytes else { return nil }
        var needsNormalization = false
        var base64CharCount = 0
        for byte in utf8 {
            let isAlphaNum = (0x30 ... 0x39).contains(byte)
                || (0x41 ... 0x5A).contains(byte)
                || (0x61 ... 0x7A).contains(byte)
            if isAlphaNum || byte == 0x2B || byte == 0x2F || byte == 0x3D {
                base64CharCount += 1
            } else if byte == 0x2D || byte == 0x5F {
                needsNormalization = true
                base64CharCount += 1
            } else if byte == 0x0A || byte == 0x0D {
                needsNormalization = true
            } else {
                return nil
            }
        }
        guard base64CharCount >= 4, base64CharCount % 4 != 1 else { return nil }
        if !needsNormalization, base64CharCount % 4 == 0 {
            guard let decoded = Data(base64Encoded: string), !decoded.isEmpty else { return nil }
            return decoded
        }
        var normalized = String()
        normalized.reserveCapacity(base64CharCount + 2)
        for byte in utf8 {
            switch byte {
            case 0x0A, 0x0D: continue
            case 0x2D: normalized.append("+")
            case 0x5F: normalized.append("/")
            default: normalized.append(Character(UnicodeScalar(byte)))
            }
        }
        let remainder = normalized.utf8.count % 4
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let decoded = Data(base64Encoded: normalized), !decoded.isEmpty else { return nil }
        return decoded
    }

    // MARK: - Pattern Compilation & Encoding Variants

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

        guard includeEncodedVariants else { return }
        let derivedMinimum = max(minimumLength, 4)

        addBase64Variants(of: rawBytes, minimumLength: minimumLength, derivedMinimum: derivedMinimum, into: &unique)
        addPercentEncodedVariants(of: rawBytes, source: secret, derivedMinimum: derivedMinimum, into: &unique)
        addJSONEscapedVariants(of: rawBytes, derivedMinimum: derivedMinimum, into: &unique)
        addHexEncodedVariants(of: rawBytes, derivedMinimum: derivedMinimum, into: &unique)
    }

    private static func addHexEncodedVariants(
        of rawBytes: [UInt8],
        derivedMinimum: Int,
        into unique: inout Set<[UInt8]>
    ) {
        guard rawBytes.count >= derivedMinimum, rawBytes.count <= 2_048 else { return }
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

    private static func addBase64Variants(
        of rawBytes: [UInt8],
        minimumLength: Int,
        derivedMinimum: Int,
        into unique: inout Set<[UInt8]>
    ) {
        let standard = Data(rawBytes).base64EncodedString()
        insertIfValid(standard, minimumLength: minimumLength, into: &unique)

        let unpadded = trimTrailingPadding(standard)
        insertIfValid(unpadded, minimumLength: derivedMinimum, into: &unique)

        let urlSafe = toBase64URL(standard)
        insertIfValid(urlSafe, minimumLength: minimumLength, into: &unique)

        let urlSafeUnpadded = trimTrailingPadding(urlSafe)
        insertIfValid(urlSafeUnpadded, minimumLength: derivedMinimum, into: &unique)

        for prefixLength in 0 ..< 3 {
            let core = invariantBase64Core(for: rawBytes, prefixByteCount: prefixLength)
            if core.utf8.count >= max(minimumShiftedBase64CoreBytes, derivedMinimum) {
                insertIfValid(core, minimumLength: derivedMinimum, into: &unique)
                insertIfValid(toBase64URL(core), minimumLength: derivedMinimum, into: &unique)
            }
        }
    }

    private static func invariantBase64Core(for rawBytes: [UInt8], prefixByteCount: Int) -> String {
        var padded = [UInt8](repeating: 0, count: prefixByteCount)
        padded.append(contentsOf: rawBytes)
        let encoded = trimTrailingPadding(Data(padded).base64EncodedString())
        let startDrop = switch prefixByteCount {
        case 0: 0
        case 1: 2
        default: 3
        }
        let endDrop = (padded.count % 3 == 0) ? 0 : 1
        let chars = Array(encoded.utf8)
        guard startDrop + endDrop < chars.count else { return "" }
        return String(decoding: chars[startDrop ..< (chars.count - endDrop)], as: UTF8.self)
    }

    private static func addPercentEncodedVariants(
        of rawBytes: [UInt8],
        source: String,
        derivedMinimum: Int,
        into unique: inout Set<[UInt8]>
    ) {
        insertIfValid(percentEncodeRFC3986(rawBytes, hexDigits: uppercaseHexDigits, spaceAsPlus: false), minimumLength: derivedMinimum, into: &unique)
        insertIfValid(percentEncodeRFC3986(rawBytes, hexDigits: lowercaseHexDigits, spaceAsPlus: false), minimumLength: derivedMinimum, into: &unique)

        if rawBytes.contains(0x20) {
            insertIfValid(percentEncodeRFC3986(rawBytes, hexDigits: uppercaseHexDigits, spaceAsPlus: true), minimumLength: derivedMinimum, into: &unique)
            insertIfValid(percentEncodeRFC3986(rawBytes, hexDigits: lowercaseHexDigits, spaceAsPlus: true), minimumLength: derivedMinimum, into: &unique)
        }

        if let queryEncoded = source.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           queryEncoded != source {
            insertIfValid(queryEncoded, minimumLength: derivedMinimum, into: &unique)
            insertIfValid(lowercasePercentEscapes(queryEncoded), minimumLength: derivedMinimum, into: &unique)
        }
    }

    private static func addJSONEscapedVariants(
        of rawBytes: [UInt8],
        derivedMinimum: Int,
        into unique: inout Set<[UInt8]>
    ) {
        let escaped = jsonEscape(rawBytes, escapeForwardSlash: false, hexDigits: lowercaseHexDigits)
        if escaped != rawBytes { insertIfValid(escaped, minimumLength: derivedMinimum, into: &unique) }
        let escapedUpper = jsonEscape(rawBytes, escapeForwardSlash: false, hexDigits: uppercaseHexDigits)
        if escapedUpper != rawBytes { insertIfValid(escapedUpper, minimumLength: derivedMinimum, into: &unique) }
        if rawBytes.contains(0x2F) {
            insertIfValid(jsonEscape(rawBytes, escapeForwardSlash: true, hexDigits: lowercaseHexDigits), minimumLength: derivedMinimum, into: &unique)
        }
    }

    private static func percentEncodeRFC3986(_ bytes: [UInt8], hexDigits: [UInt8], spaceAsPlus: Bool) -> [UInt8] {
        var encoded: [UInt8] = []
        encoded.reserveCapacity(bytes.count)
        for byte in bytes {
            if isRFC3986Unreserved(byte) {
                encoded.append(byte)
            } else if spaceAsPlus && byte == 0x20 {
                encoded.append(0x2B)
            } else {
                encoded.append(0x25)
                encoded.append(hexDigits[Int(byte >> 4)])
                encoded.append(hexDigits[Int(byte & 0x0F)])
            }
        }
        return encoded
    }

    private static func isRFC3986Unreserved(_ byte: UInt8) -> Bool {
        (0x30 ... 0x39).contains(byte)
            || (0x41 ... 0x5A).contains(byte)
            || (0x61 ... 0x7A).contains(byte)
            || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
    }

    private static func lowercasePercentEscapes(_ value: String) -> [UInt8] {
        var bytes = Array(value.utf8)
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0x25 {
                bytes[index + 1] = (0x41 ... 0x46).contains(bytes[index + 1]) ? bytes[index + 1] + 32 : bytes[index + 1]
                bytes[index + 2] = (0x41 ... 0x46).contains(bytes[index + 2]) ? bytes[index + 2] + 32 : bytes[index + 2]
                index += 3
                continue
            }
            index += 1
        }
        return bytes
    }

    private static func jsonEscape(_ bytes: [UInt8], escapeForwardSlash: Bool, hexDigits: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        for byte in bytes {
            switch byte {
            case 0x22: output.append(contentsOf: [0x5C, 0x22])
            case 0x5C: output.append(contentsOf: [0x5C, 0x5C])
            case 0x2F where escapeForwardSlash: output.append(contentsOf: [0x5C, 0x2F])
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

    private static func insertIfValid(_ value: String, minimumLength: Int, into unique: inout Set<[UInt8]>) {
        insertIfValid(Array(value.utf8), minimumLength: minimumLength, into: &unique)
    }

    private static func insertIfValid(_ bytes: [UInt8], minimumLength: Int, into unique: inout Set<[UInt8]>) {
        guard bytes.count >= minimumLength, !isWhitespaceOnly(bytes) else { return }
        unique.insert(bytes)
    }

    private static func isWhitespaceOnly(_ bytes: [UInt8]) -> Bool {
        bytes.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
    }
}

// MARK: - Streaming Line Scrubber

/// Stateful, bounded-memory streaming line scrubber that handles secrets,
/// arbitrarily long ECMA-48/VT500 escape sequences, and pattern-set generation swaps
/// across arbitrary PTY/pipe chunk boundaries with zero silent partial-line loss.
struct DroneStreamingSecretScrubber: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    static let defaultMaxLineBufferBytes = 64 * 1_024

    private(set) var scrubber: DroneSecretScrubber
    private(set) var maxLineBufferBytes: Int
    private let configuredMaxLineBufferBytes: Int

    private var buffer = Data()
    private var carriedEscapeState: DroneVT500EscapeState = .ground
    private var carriedVisiblePrefix: [UInt8] = []
    private var suppressingCurrentLine = false
    private var suppressingScrubber: DroneSecretScrubber?
    private var lastSuppressedByteWasCR = false
    private(set) var strippedLineCount = 0

    var bufferedByteCount: Int { buffer.count }
    var hasPendingData: Bool { !buffer.isEmpty || suppressingCurrentLine }

    init(
        scrubber: DroneSecretScrubber,
        maxLineBufferBytes: Int = DroneStreamingSecretScrubber.defaultMaxLineBufferBytes
    ) {
        self.scrubber = scrubber
        configuredMaxLineBufferBytes = max(1, maxLineBufferBytes)
        let minimumSafeBuffer = scrubber.hasPatterns ? (scrubber.maxPatternLength + 6) : 1
        self.maxLineBufferBytes = max(minimumSafeBuffer, configuredMaxLineBufferBytes)
    }

    init(
        secretValues: [String],
        mode: DroneSecretScrubber.Mode = .stripLine,
        minimumSecretLength: Int = DroneSecretScrubber.defaultMinimumSecretLength,
        includeEncodedVariants: Bool = true,
        maxLineBufferBytes: Int = DroneStreamingSecretScrubber.defaultMaxLineBufferBytes
    ) {
        self.init(
            scrubber: DroneSecretScrubber(
                secretValues: secretValues,
                mode: mode,
                minimumSecretLength: minimumSecretLength,
                includeEncodedVariants: includeEncodedVariants
            ),
            maxLineBufferBytes: maxLineBufferBytes
        )
    }

    var description: String {
        "DroneStreamingSecretScrubber(bufferedBytes: \(buffer.count), maxLineBufferBytes: \(maxLineBufferBytes), "
            + "strippedLines: \(strippedLineCount))"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [
            "bufferedByteCount": buffer.count, "maxLineBufferBytes": maxLineBufferBytes,
            "strippedLineCount": strippedLineCount, "suppressingCurrentLine": suppressingCurrentLine,
        ], displayStyle: .struct)
    }

    /// Rebinds this streaming scrubber to an updated combined `DroneSecretScrubber`,
    /// draining any buffered partial line through the new pattern set with zero silent
    /// partial-line loss (and flushing safe partial text immediately when the new set is empty).
    mutating func updateScrubber(_ newScrubber: DroneSecretScrubber) -> Data {
        let oldScrubber = scrubber
        let minimumSafeBuffer = newScrubber.hasPatterns ? (newScrubber.maxPatternLength + 6) : 1
        let updatedMaxBytes = max(minimumSafeBuffer, configuredMaxLineBufferBytes)

        if suppressingCurrentLine {
            if suppressingScrubber == nil { suppressingScrubber = oldScrubber }
            scrubber = newScrubber
            maxLineBufferBytes = updatedMaxBytes
            buffer.removeAll(keepingCapacity: false)
            carriedEscapeState = .ground
            carriedVisiblePrefix.removeAll(keepingCapacity: false)
            return Data()
        }

        guard !buffer.isEmpty else {
            scrubber = newScrubber
            maxLineBufferBytes = updatedMaxBytes
            carriedEscapeState = .ground
            carriedVisiblePrefix.removeAll(keepingCapacity: false)
            return Data()
        }

        let pending = buffer
        let priorEscapeState = carriedEscapeState
        let priorVisiblePrefix = carriedVisiblePrefix

        // Fail closed if buffered bytes already match the outgoing pattern set.
        if oldScrubber.hasPatterns,
           oldScrubber.matchesLine(
               pending,
               initialEscapeState: priorEscapeState,
               carriedVisiblePrefix: priorVisiblePrefix
           ) {
            strippedLineCount += 1
            suppressingCurrentLine = true
            suppressingScrubber = oldScrubber
            lastSuppressedByteWasCR = pending.last == 0x0D
            scrubber = newScrubber
            maxLineBufferBytes = updatedMaxBytes
            buffer.removeAll(keepingCapacity: false)
            carriedEscapeState = .ground
            carriedVisiblePrefix.removeAll(keepingCapacity: false)
            return Data()
        }

        scrubber = newScrubber
        maxLineBufferBytes = updatedMaxBytes
        buffer.removeAll(keepingCapacity: true)
        carriedEscapeState = priorEscapeState
        carriedVisiblePrefix = priorVisiblePrefix

        guard newScrubber.hasPatterns else {
            carriedEscapeState = .ground
            carriedVisiblePrefix.removeAll(keepingCapacity: false)
            return pending
        }

        var output = Data()
        appendFragment(pending[pending.startIndex ..< pending.endIndex], to: &output)
        return output
    }

    /// Processes an incoming output chunk, immediately emitting all complete scrubbed
    /// lines while buffering any incomplete trailing line up to `maxLineBufferBytes`.
    mutating func scrub(_ chunk: Data) -> Data {
        guard !chunk.isEmpty else { return Data() }
        guard scrubber.hasPatterns || suppressingCurrentLine else { return chunk }

        var output = Data()
        output.reserveCapacity(chunk.count)

        var cursor = chunk.startIndex
        let end = chunk.endIndex

        while cursor < end {
            if !scrubber.hasPatterns && !suppressingCurrentLine {
                output.append(chunk[cursor ..< end])
                break
            }

            let newlineIndex = findNewline(in: chunk, from: cursor)

            if suppressingCurrentLine {
                if let nlIndex = newlineIndex {
                    let hasCRLF = nlIndex > cursor
                        ? (chunk[nlIndex - 1] == 0x0D)
                        : lastSuppressedByteWasCR
                    (suppressingScrubber ?? scrubber).appendReplacementForMatchedLine(
                        hasCRLF: hasCRLF,
                        hasLF: true,
                        to: &output
                    )
                    suppressingCurrentLine = false
                    suppressingScrubber = nil
                    lastSuppressedByteWasCR = false
                    carriedEscapeState = .ground
                    carriedVisiblePrefix.removeAll(keepingCapacity: true)
                    cursor = nlIndex + 1
                } else {
                    lastSuppressedByteWasCR = chunk[end - 1] == 0x0D
                    cursor = end
                }
                continue
            }

            if let nlIndex = newlineIndex {
                if buffer.isEmpty && carriedEscapeState.isGround && carriedVisiblePrefix.isEmpty {
                    let lineSlice = chunk[cursor ... nlIndex]
                    if scrubber.matchesLineSlice(lineSlice) {
                        strippedLineCount += 1
                        let hasCRLF = nlIndex > cursor && chunk[nlIndex - 1] == 0x0D
                        scrubber.appendReplacementForMatchedLine(
                            hasCRLF: hasCRLF,
                            hasLF: true,
                            to: &output
                        )
                    } else {
                        output.append(lineSlice)
                    }
                } else {
                    if cursor < nlIndex {
                        appendFragment(chunk[cursor ..< nlIndex], to: &output)
                    }
                    if suppressingCurrentLine {
                        let hasCRLF = nlIndex > cursor
                            ? (chunk[nlIndex - 1] == 0x0D)
                            : lastSuppressedByteWasCR
                        (suppressingScrubber ?? scrubber).appendReplacementForMatchedLine(
                            hasCRLF: hasCRLF,
                            hasLF: true,
                            to: &output
                        )
                        suppressingCurrentLine = false
                        suppressingScrubber = nil
                        lastSuppressedByteWasCR = false
                        carriedEscapeState = .ground
                        carriedVisiblePrefix.removeAll(keepingCapacity: true)
                    } else {
                        buffer.append(0x0A)
                        flushCompleteBufferLine(to: &output)
                    }
                }
                cursor = nlIndex + 1
            } else {
                appendFragment(chunk[cursor ..< end], to: &output)
                cursor = end
            }
        }

        return output
    }

    /// String convenience for streaming UTF-8 text chunks.
    mutating func scrubText(_ chunk: String) -> String {
        guard !chunk.isEmpty else { return "" }
        guard scrubber.hasPatterns || suppressingCurrentLine else { return chunk }
        return String(decoding: scrub(Data(chunk.utf8)), as: UTF8.self)
    }

    /// Flushes a buffered partial line when idle ONLY if VT500 state is `.ground`
    /// and the Aho-Corasick automaton has no active prefix match at the trailing bytes.
    mutating func flushIdleSafePartial() -> Data {
        guard scrubber.hasPatterns, !suppressingCurrentLine, !buffer.isEmpty else { return Data() }
        switch scrubber.inspectIdlePrefixSafety(buffer, initialEscapeState: carriedEscapeState, carriedVisiblePrefix: carriedVisiblePrefix) {
        case .matched:
            strippedLineCount += 1; suppressingCurrentLine = true; suppressingScrubber = scrubber
            lastSuppressedByteWasCR = buffer.last == 0x0D
            buffer.removeAll(keepingCapacity: true); carriedEscapeState = .ground; carriedVisiblePrefix.removeAll(keepingCapacity: true)
            return Data()
        case .hold: return Data()
        case .safeToFlush(let retained):
            let flushed = buffer; buffer.removeAll(keepingCapacity: true)
            carriedEscapeState = .ground; carriedVisiblePrefix = retained
            return flushed
        }
    }

    /// Flushes and scrubs any remaining unterminated trailing line at EOF.
    mutating func finish() -> Data {
        var output = Data()
        if suppressingCurrentLine {
            (suppressingScrubber ?? scrubber).appendReplacementForMatchedLine(hasCRLF: false, hasLF: false, to: &output)
            suppressingCurrentLine = false
            suppressingScrubber = nil
            lastSuppressedByteWasCR = false
            carriedEscapeState = .ground
            carriedVisiblePrefix.removeAll(keepingCapacity: false)
            buffer.removeAll(keepingCapacity: false)
            return output
        }
        guard !buffer.isEmpty else {
            carriedEscapeState = .ground
            carriedVisiblePrefix.removeAll(keepingCapacity: false)
            return output
        }
        if scrubber.hasPatterns,
           scrubber.matchesLine(
               buffer,
               initialEscapeState: carriedEscapeState,
               carriedVisiblePrefix: carriedVisiblePrefix
           ) {
            strippedLineCount += 1
            scrubber.appendReplacementForMatchedLine(hasCRLF: false, hasLF: false, to: &output)
        } else {
            output.append(buffer)
        }
        carriedEscapeState = .ground
        carriedVisiblePrefix.removeAll(keepingCapacity: false)
        buffer.removeAll(keepingCapacity: false)
        return output
    }

    /// String convenience for flushing any trailing buffered text at EOF.
    mutating func finishText() -> String {
        String(decoding: finish(), as: UTF8.self)
    }

    /// Discards any buffered partial state and resets line counters.
    mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        carriedEscapeState = .ground
        carriedVisiblePrefix.removeAll(keepingCapacity: false)
        suppressingCurrentLine = false
        suppressingScrubber = nil
        lastSuppressedByteWasCR = false
        strippedLineCount = 0
    }

    private mutating func flushCompleteBufferLine(to output: inout Data) {
        if scrubber.matchesLine(
            buffer,
            initialEscapeState: carriedEscapeState,
            carriedVisiblePrefix: carriedVisiblePrefix
        ) {
            strippedLineCount += 1
            let count = buffer.count
            let hasLF = count >= 1 && buffer[buffer.endIndex - 1] == 0x0A
            let hasCRLF = hasLF && count >= 2 && buffer[buffer.endIndex - 2] == 0x0D
            scrubber.appendReplacementForMatchedLine(hasCRLF: hasCRLF, hasLF: hasLF, to: &output)
        } else {
            output.append(buffer)
        }
        buffer.removeAll(keepingCapacity: true)
        carriedEscapeState = .ground
        carriedVisiblePrefix.removeAll(keepingCapacity: true)
    }

    private mutating func appendFragment(_ fragment: Data.SubSequence, to output: inout Data) {
        var offset = fragment.startIndex
        let end = fragment.endIndex

        while offset < end {
            if suppressingCurrentLine {
                lastSuppressedByteWasCR = fragment[end - 1] == 0x0D
                return
            }
            let available = max(1, maxLineBufferBytes - buffer.count)
            let takeEnd = min(end, offset + available)
            buffer.append(fragment[offset ..< takeEnd])
            offset = takeEnd

            if buffer.count >= maxLineBufferBytes {
                if scrubber.matchesLine(
                    buffer,
                    initialEscapeState: carriedEscapeState,
                    carriedVisiblePrefix: carriedVisiblePrefix
                ) {
                    strippedLineCount += 1
                    suppressingCurrentLine = true
                    suppressingScrubber = scrubber
                    lastSuppressedByteWasCR = buffer.last == 0x0D
                    buffer.removeAll(keepingCapacity: true)
                    carriedEscapeState = .ground
                    carriedVisiblePrefix.removeAll(keepingCapacity: true)
                    if offset < end { lastSuppressedByteWasCR = fragment[end - 1] == 0x0D }
                    return
                }
                evictSafePrefix(to: &output)
            }
        }
    }

    /// Evicts a safe prefix of `buffer` when an unbroken line exceeds `maxLineBufferBytes`.
    /// Tracks active ECMA-48/VT500 escape state and visible character offsets so arbitrarily
    /// long SGR/CSI/OSC/DCS/nF/C1 sequences straddling the 64 KiB boundary can never split
    /// a secret across the eviction cut.
    private mutating func evictSafePrefix(to output: inout Data) {
        guard !buffer.isEmpty else { return }
        let neededVisible = max(1, scrubber.maxPatternLength)
        let groundBoundary = findSafeGroundEvictionIndex(neededVisible: neededVisible)

        if groundBoundary > 0 {
            let flushCount = adjustBoundaryForCRLFAndUTF8(groundBoundary)
            if flushCount > 0 {
                let splitIndex = buffer.startIndex + flushCount
                output.append(buffer[buffer.startIndex ..< splitIndex])
                buffer = Data(buffer[splitIndex ..< buffer.endIndex])
                carriedEscapeState = .ground
                carriedVisiblePrefix.removeAll(keepingCapacity: true)
                return
            }
        }

        // Fallback for pathological lines containing a single >maxLineBufferBytes escape
        // sequence: evict half the buffer while carrying forward the exact VT500 parser
        // state and the last `maxPatternLength - 1` visible bytes from before the cut.
        let fallbackFlush = adjustBoundaryForCRLFAndUTF8(max(1, buffer.count / 2))
        let splitIndex = buffer.startIndex + fallbackFlush
        let evictedSlice = buffer[buffer.startIndex ..< splitIndex]
        advanceCarriedState(over: evictedSlice, retainVisibleBytes: max(0, scrubber.maxPatternLength - 1))
        output.append(evictedSlice)
        buffer = Data(buffer[splitIndex ..< buffer.endIndex])
    }

    /// Scans `buffer` with the VT500 parser to find the latest raw index strictly in
    /// `.ground` state (never inside an open escape sequence or multi-byte UTF-8 char)
    /// that leaves at least `neededVisible` visible characters in the retained suffix,
    /// accounting for BS (`0x08`) and CR (`0x0D`) cursor rewinds.
    private func findSafeGroundEvictionIndex(neededVisible: Int) -> Int {
        var parser = DroneVT500Parser(state: carriedEscapeState)
        var visibleStarts: [Int32] = []
        visibleStarts.reserveCapacity(min(buffer.count, 1_024))
        var cursor = 0
        var sawCarriageReturn = false

        buffer.withUnsafeBytes { raw in
            for idx in 0 ..< raw.count {
                let prevState = parser.state
                let byte = raw[idx]
                var emittedFirst: UInt8?
                var emittedCount = 0
                parser.feed(byte) { emitted in
                    if emittedFirst == nil { emittedFirst = emitted }
                    emittedCount += 1
                }
                guard emittedCount > 0, let first = emittedFirst else { continue }
                if first == 0x08 {
                    if cursor > 0 { cursor -= 1 }
                    continue
                }
                if first == 0x0D {
                    sawCarriageReturn = true
                    cursor = 0
                    continue
                }
                if prevState.isGround && (byte & 0xC0) != 0x80 {
                    let pos = Int32(idx)
                    if cursor < visibleStarts.count {
                        visibleStarts[cursor] = pos
                    } else {
                        visibleStarts.append(pos)
                    }
                    cursor += 1
                } else if case .pendingC2 = prevState, idx > 0 {
                    let pos = Int32(idx - 1)
                    if cursor < visibleStarts.count {
                        visibleStarts[cursor] = pos
                    } else {
                        visibleStarts.append(pos)
                    }
                    cursor += 1
                }
            }
        }

        // If CR reset cursor to column 0, keeping from index 0 preserves column-0 overwrite context
        // (falling back to carried-state eviction only if buffer exceeds limit).
        guard !sawCarriageReturn, cursor >= neededVisible else { return 0 }
        return Int(visibleStarts[cursor - neededVisible])
    }

    private func adjustBoundaryForCRLFAndUTF8(_ proposedCount: Int) -> Int {
        var flushCount = min(proposedCount, buffer.count)
        guard flushCount > 0 else { return 0 }
        if flushCount > 1 && buffer[buffer.startIndex + flushCount - 1] == 0x0D {
            flushCount -= 1
        }
        var backtrack = 0
        while flushCount > 1 && flushCount < buffer.count && backtrack < 3 {
            let boundaryByte = buffer[buffer.startIndex + flushCount]
            if (boundaryByte & 0xC0) == 0x80 {
                flushCount -= 1
                backtrack += 1
            } else {
                break
            }
        }
        return flushCount
    }

    private mutating func advanceCarriedState(over slice: Data.SubSequence, retainVisibleBytes: Int) {
        var parser = DroneVT500Parser(state: carriedEscapeState)
        var visible = carriedVisiblePrefix
        slice.withUnsafeBytes { raw in
            for idx in 0 ..< raw.count {
                parser.feed(raw[idx]) { emitted in
                    if emitted == 0x08 {
                        if !visible.isEmpty { visible.removeLast() }
                    } else if emitted == 0x0D {
                        // Preserve pre-CR tail if CR is followed by overwrite in next chunk.
                        visible.append(emitted)
                    } else {
                        visible.append(emitted)
                    }
                }
            }
        }
        carriedEscapeState = parser.state
        if retainVisibleBytes == 0 {
            carriedVisiblePrefix.removeAll(keepingCapacity: true)
        } else if visible.count > retainVisibleBytes {
            carriedVisiblePrefix = Array(visible.suffix(retainVisibleBytes))
        } else {
            carriedVisiblePrefix = visible
        }
    }

    private func findNewline(in data: Data, from start: Data.Index) -> Data.Index? {
        var index = start
        let end = data.endIndex
        while index < end {
            if data[index] == 0x0A { return index }
            index += 1
        }
        return nil
    }
}

// MARK: - Spawn Environment Builder

/// Errors produced when validating or resolving spawn-time secret environment bindings.
/// Error descriptions never include decrypted secret values.
enum DroneSpawnEnvironmentError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidBaseEnvironmentVariable(String)
    case tooManyReferences(count: Int, maximum: Int)
    case invalidEnvironmentVariableName(String)
    case forbiddenEnvironmentVariableName(String)
    case baseEnvironmentOverrideNotPermitted(String)
    case invalidSecretReferenceName(String)
    case secretLookupFailed(reference: String)
    case invalidSecretValue(reference: String)

    var description: String {
        switch self {
        case .invalidBaseEnvironmentVariable(let name):
            "Invalid base process environment variable '\(name)'."
        case .tooManyReferences(let count, let maximum):
            "Requested \(count) secret environment references, exceeding limit \(maximum)."
        case .invalidEnvironmentVariableName(let name):
            "Invalid secret environment variable name '\(name)'."
        case .forbiddenEnvironmentVariableName(let name):
            "Forbidden secret environment variable name '\(name)'."
        case .baseEnvironmentOverrideNotPermitted(let name):
            "Overriding protected base environment variable '\(name)' is not permitted."
        case .invalidSecretReferenceName(let reference):
            "Invalid secret reference name '\(reference)'."
        case .secretLookupFailed(let reference):
            "Failed to resolve secret reference '\(reference)'."
        case .invalidSecretValue(let reference):
            "Resolved secret for reference '\(reference)' failed validation."
        }
    }
}

/// Ephemeral in-memory child process environment paired with a scrubber populated
/// with all resolved secret values. Never serialized or logged.
struct DroneSpawnEnvironment: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let environment: [String: String]
    let scrubber: DroneSecretScrubber
    let injectedVariableNames: [String]

    var description: String {
        "DroneSpawnEnvironment(variableCount: \(environment.count), "
            + "injectedSecrets: \(injectedVariableNames.count))"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "variableCount": environment.count,
                "injectedVariableNames": injectedVariableNames,
                "scrubberPatternCount": scrubber.patternCount,
            ],
            displayStyle: .struct
        )
    }
}

/// Resolves secret references into an in-memory child process environment at spawn
/// time and pairs it with a matching `DroneSecretScrubber`, delegating all variable-name
/// hygiene and loader-injection protections to `DroneEnvironmentPolicy`.
struct DroneSpawnEnvironmentBuilder: Sendable {
    static let defaultMaxEnvironmentReferences = DroneEnvironmentPolicy.maxEnvironmentReferences
    static let defaultMaxEnvironmentNameBytes = DroneEnvironmentPolicy.maxEnvironmentNameBytes
    static let defaultMaxSecretReferenceNameBytes = DroneEnvironmentPolicy.maxSecretReferenceNameBytes
    static let defaultMaxSecretValueBytes = 64 * 1_024

    static var alwaysForbiddenPrefixes: [String] { DroneEnvironmentPolicy.alwaysForbiddenPrefixes }
    static var alwaysForbiddenNames: Set<String> { DroneEnvironmentPolicy.alwaysForbiddenNames }
    static var protectedBaseOverrideNames: Set<String> { DroneEnvironmentPolicy.protectedBaseOverrideNames }

    let permittedOverrides: Set<String>
    let maxEnvironmentReferences: Int
    let maxEnvironmentNameBytes: Int
    let maxSecretReferenceNameBytes: Int
    let maxSecretValueBytes: Int
    let scrubberMode: DroneSecretScrubber.Mode
    let minimumSecretLength: Int
    let includeEncodedVariants: Bool

    init(
        permittedOverrides: Set<String> = [],
        maxEnvironmentReferences: Int = DroneSpawnEnvironmentBuilder.defaultMaxEnvironmentReferences,
        maxEnvironmentNameBytes: Int = DroneSpawnEnvironmentBuilder.defaultMaxEnvironmentNameBytes,
        maxSecretReferenceNameBytes: Int = DroneSpawnEnvironmentBuilder.defaultMaxSecretReferenceNameBytes,
        maxSecretValueBytes: Int = DroneSpawnEnvironmentBuilder.defaultMaxSecretValueBytes,
        scrubberMode: DroneSecretScrubber.Mode = .stripLine,
        minimumSecretLength: Int = DroneSecretScrubber.defaultMinimumSecretLength,
        includeEncodedVariants: Bool = true
    ) {
        self.permittedOverrides = permittedOverrides
        self.maxEnvironmentReferences = max(0, maxEnvironmentReferences)
        self.maxEnvironmentNameBytes = max(1, maxEnvironmentNameBytes)
        self.maxSecretReferenceNameBytes = max(1, maxSecretReferenceNameBytes)
        self.maxSecretValueBytes = max(1, maxSecretValueBytes)
        self.scrubberMode = scrubberMode
        self.minimumSecretLength = minimumSecretLength
        self.includeEncodedVariants = includeEncodedVariants
    }

    static func isValidEnvironmentVariableName(_ name: String, maxBytes: Int = defaultMaxEnvironmentNameBytes) -> Bool {
        DroneEnvironmentPolicy.isValidEnvironmentVariableIdentifier(name, maxBytes: maxBytes, allowLowercase: true)
    }

    static func isAlwaysForbiddenEnvironmentVariableName(_ name: String) -> Bool {
        DroneEnvironmentPolicy.isAlwaysForbiddenEnvironmentVariableName(name)
    }

    static func isValidSecretReferenceName(_ reference: String, maxBytes: Int = defaultMaxSecretReferenceNameBytes) -> Bool {
        DroneEnvironmentPolicy.isValidSecretReferenceName(reference, maxBytes: maxBytes)
    }

    func validateEnvironmentVariableName(_ name: String, baseEnvironment: [String: String] = [:]) throws {
        guard Self.isValidEnvironmentVariableName(name, maxBytes: maxEnvironmentNameBytes) else {
            throw DroneSpawnEnvironmentError.invalidEnvironmentVariableName(name)
        }
        guard !Self.isAlwaysForbiddenEnvironmentVariableName(name) else {
            throw DroneSpawnEnvironmentError.forbiddenEnvironmentVariableName(name)
        }
        let normalized = name.uppercased()
        let collidesWithBase = DroneEnvironmentPolicy.isProtectedBaseEnvironmentVariableName(name)
            || baseEnvironment[name] != nil
            || baseEnvironment.keys.contains { $0.uppercased() == normalized }
        if collidesWithBase && !permittedOverrides.contains(name) {
            throw DroneSpawnEnvironmentError.baseEnvironmentOverrideNotPermitted(name)
        }
    }

    func validateReferences(_ environmentReferences: [String: String], baseEnvironment: [String: String] = [:]) throws {
        guard environmentReferences.count <= maxEnvironmentReferences else {
            throw DroneSpawnEnvironmentError.tooManyReferences(count: environmentReferences.count, maximum: maxEnvironmentReferences)
        }
        for envVarName in environmentReferences.keys.sorted() {
            try validateEnvironmentVariableName(envVarName, baseEnvironment: baseEnvironment)
            guard let secretReference = environmentReferences[envVarName],
                  Self.isValidSecretReferenceName(secretReference, maxBytes: maxSecretReferenceNameBytes)
            else {
                throw DroneSpawnEnvironmentError.invalidSecretReferenceName(environmentReferences[envVarName] ?? "")
            }
        }
    }

    func build(
        baseEnvironment: [String: String],
        environmentReferences: [String: String]?,
        secretLookup: (String) throws -> String
    ) throws -> DroneSpawnEnvironment {
        try validateBaseEnvironment(baseEnvironment)
        guard let references = environmentReferences, !references.isEmpty else {
            return DroneSpawnEnvironment(environment: baseEnvironment, scrubber: makeScrubber(secretValues: []), injectedVariableNames: [])
        }
        try validateReferences(references, baseEnvironment: baseEnvironment)
        var merged = baseEnvironment
        var resolvedSecrets: [String] = []
        let sortedNames = references.keys.sorted()
        resolvedSecrets.reserveCapacity(sortedNames.count)
        for envVarName in sortedNames {
            guard let secretRef = references[envVarName] else { continue }
            let secretValue: String
            do { secretValue = try secretLookup(secretRef) } catch {
                throw DroneSpawnEnvironmentError.secretLookupFailed(reference: secretRef)
            }
            try validateSecretValue(secretValue, reference: secretRef)
            merged[envVarName] = secretValue
            resolvedSecrets.append(secretValue)
        }
        return DroneSpawnEnvironment(environment: merged, scrubber: makeScrubber(secretValues: resolvedSecrets), injectedVariableNames: sortedNames)
    }

    func build(
        baseEnvironment: [String: String],
        environmentReferences: [String: String]?,
        secretLookup: @Sendable (String) async throws -> String
    ) async throws -> DroneSpawnEnvironment {
        try validateBaseEnvironment(baseEnvironment)
        guard let references = environmentReferences, !references.isEmpty else {
            return DroneSpawnEnvironment(environment: baseEnvironment, scrubber: makeScrubber(secretValues: []), injectedVariableNames: [])
        }
        try validateReferences(references, baseEnvironment: baseEnvironment)
        var merged = baseEnvironment
        var resolvedSecrets: [String] = []
        let sortedNames = references.keys.sorted()
        resolvedSecrets.reserveCapacity(sortedNames.count)
        for envVarName in sortedNames {
            guard let secretRef = references[envVarName] else { continue }
            let secretValue: String
            do { secretValue = try await secretLookup(secretRef) } catch {
                throw DroneSpawnEnvironmentError.secretLookupFailed(reference: secretRef)
            }
            try validateSecretValue(secretValue, reference: secretRef)
            merged[envVarName] = secretValue
            resolvedSecrets.append(secretValue)
        }
        return DroneSpawnEnvironment(environment: merged, scrubber: makeScrubber(secretValues: resolvedSecrets), injectedVariableNames: sortedNames)
    }

    private func validateBaseEnvironment(_ baseEnvironment: [String: String]) throws {
        for (name, value) in baseEnvironment {
            guard !name.isEmpty, !name.utf8.contains(0), !name.contains("="), !value.utf8.contains(0) else {
                throw DroneSpawnEnvironmentError.invalidBaseEnvironmentVariable(name)
            }
        }
    }

    private func validateSecretValue(_ value: String, reference: String) throws {
        guard !value.isEmpty, value.utf8.count <= maxSecretValueBytes, !value.utf8.contains(0) else {
            throw DroneSpawnEnvironmentError.invalidSecretValue(reference: reference)
        }
    }

    private func makeScrubber(secretValues: [String]) -> DroneSecretScrubber {
        DroneSecretScrubber(
            secretValues: secretValues, mode: scrubberMode,
            minimumSecretLength: minimumSecretLength, includeEncodedVariants: includeEncodedVariants
        )
    }
}
