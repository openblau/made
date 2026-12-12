import Foundation

/// Immutable, concurrency-safe output scrubber that detects and strips lines
/// matching decrypted secret values (including encoded variants) before any
/// bytes reach the wire, logs, or persisted job history.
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
    private let bucketsByFirstByte: [[[UInt8]]]
    private let firstByteMask: (UInt64, UInt64, UInt64, UInt64)

    var patternCount: Int { patterns.count }
    var hasPatterns: Bool { !patterns.isEmpty }
    var isEmpty: Bool { patterns.isEmpty }

    init(
        secretValues: [String],
        mode: Mode = .stripLine,
        minimumSecretLength: Int = DroneSecretScrubber.defaultMinimumSecretLength,
        includeEncodedVariants: Bool = true
    ) {
        self.mode = mode
        let effectiveMinimum = max(1, minimumSecretLength)
        self.minimumSecretLength = effectiveMinimum
        self.includeEncodedVariants = includeEncodedVariants

        let compiled = Self.compilePatterns(
            from: secretValues,
            minimumLength: effectiveMinimum,
            includeEncodedVariants: includeEncodedVariants
        )
        patterns = compiled

        var buckets = Array(repeating: [[UInt8]](), count: 256)
        var mask0: UInt64 = 0
        var mask1: UInt64 = 0
        var mask2: UInt64 = 0
        var mask3: UInt64 = 0
        var minimum = Int.max
        var maximum = 0

        for pattern in compiled {
            guard let first = pattern.first else { continue }
            buckets[Int(first)].append(pattern)
            let bit = UInt64(1) << (UInt64(first) & 63)
            switch first >> 6 {
            case 0: mask0 |= bit
            case 1: mask1 |= bit
            case 2: mask2 |= bit
            default: mask3 |= bit
            }
            if pattern.count < minimum { minimum = pattern.count }
            if pattern.count > maximum { maximum = pattern.count }
        }

        bucketsByFirstByte = buckets
        firstByteMask = (mask0, mask1, mask2, mask3)
        minPatternLength = compiled.isEmpty ? 0 : minimum
        maxPatternLength = maximum
    }

    var description: String {
        "DroneSecretScrubber(patternCount: \(patterns.count), mode: \(modeSummary))"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "patternCount": patterns.count,
                "mode": modeSummary,
            ],
            displayStyle: .struct
        )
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

    /// Returns `true` if `text` contains any tracked secret pattern (raw or ANSI-split).
    func containsSecret(in text: String) -> Bool {
        guard hasPatterns, !text.isEmpty else { return false }
        return containsSecret(in: Data(text.utf8))
    }

    /// Returns `true` if `data` contains any tracked secret pattern (raw or ANSI-split).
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

    func matchesLine(_ data: Data) -> Bool {
        guard hasPatterns, data.count >= minPatternLength else { return false }
        return data.withUnsafeBytes { raw in
            matchesLineBytes(raw, start: 0, length: raw.count)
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

    private func matchesLineBytes(
        _ raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int
    ) -> Bool {
        guard length >= minPatternLength else { return false }
        if containsRawPattern(raw, start: start, length: length) {
            return true
        }
        if containsEscapeByte(raw, start: start, length: length) {
            let stripped = Self.stripANSIEscapes(raw, start: start, length: length)
            if stripped.count >= minPatternLength {
                return stripped.withUnsafeBytes { strippedRaw in
                    containsRawPattern(strippedRaw, start: 0, length: strippedRaw.count)
                }
            }
        }
        return false
    }

    private func containsRawPattern(
        _ raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int
    ) -> Bool {
        guard length >= minPatternLength else { return false }
        let lastPossibleStart = start + length - minPatternLength
        let end = start + length
        var index = start
        while index <= lastPossibleStart {
            let byte = raw[index]
            if firstByteMatches(byte) {
                for pattern in bucketsByFirstByte[Int(byte)] {
                    let patternLength = pattern.count
                    guard index + patternLength <= end else { continue }
                    if raw[index + patternLength - 1] != pattern[patternLength - 1] {
                        continue
                    }
                    var offset = 1
                    var matched = true
                    while offset < patternLength - 1 {
                        if raw[index + offset] != pattern[offset] {
                            matched = false
                            break
                        }
                        offset += 1
                    }
                    if matched { return true }
                }
            }
            index += 1
        }
        return false
    }

    private func firstByteMatches(_ byte: UInt8) -> Bool {
        let bit = UInt64(1) << (UInt64(byte) & 63)
        return switch byte >> 6 {
        case 0: (firstByteMask.0 & bit) != 0
        case 1: (firstByteMask.1 & bit) != 0
        case 2: (firstByteMask.2 & bit) != 0
        default: (firstByteMask.3 & bit) != 0
        }
    }

    private func containsEscapeByte(
        _ raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int
    ) -> Bool {
        var index = start
        let end = start + length
        while index < end {
            if raw[index] == 0x1B { return true }
            index += 1
        }
        return false
    }

    /// Strips ANSI CSI (`ESC [ ...`), OSC (`ESC ] ... BEL/ST`), and 2-byte ESC
    /// sequences from a slice into a temporary check buffer so secrets broken up
    /// by terminal color codes are still caught without mutating safe lines.
    private static func stripANSIEscapes(
        _ raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int
    ) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(length)
        var index = start
        let end = start + length
        while index < end {
            let byte = raw[index]
            if byte == 0x1B, index + 1 < end {
                let next = raw[index + 1]
                if next == 0x5B { // CSI: ESC [
                    index += 2
                    while index < end && !(0x40 ... 0x7E).contains(raw[index]) {
                        index += 1
                    }
                    if index < end { index += 1 }
                    continue
                }
                if next == 0x5D { // OSC: ESC ]
                    index += 2
                    while index < end {
                        if raw[index] == 0x07 {
                            index += 1
                            break
                        }
                        if raw[index] == 0x1B, index + 1 < end, raw[index + 1] == 0x5C {
                            index += 2
                            break
                        }
                        index += 1
                    }
                    continue
                }
                if (0x40 ... 0x7E).contains(next) {
                    index += 2
                    continue
                }
            }
            result.append(byte)
            index += 1
        }
        return result
    }

    // MARK: - JSON Deep Inspection

    private static func looksLikeJSON(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            for index in 0 ..< raw.count {
                let byte = raw[index]
                if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                    continue
                }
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
                for element in array {
                    stack.append(element)
                }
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
        guard count >= 4, count <= maxBase64CandidateBytes else {
            return nil
        }
        var needsNormalization = false
        var base64CharCount = 0
        for byte in utf8 {
            let isAlphaNum = (0x30 ... 0x39).contains(byte)
                || (0x41 ... 0x5A).contains(byte)
                || (0x61 ... 0x7A).contains(byte)
            if isAlphaNum || byte == 0x2B || byte == 0x2F || byte == 0x3D {
                base64CharCount += 1
                continue
            }
            if byte == 0x2D || byte == 0x5F {
                needsNormalization = true
                base64CharCount += 1
                continue
            }
            if byte == 0x0A || byte == 0x0D {
                needsNormalization = true
                continue
            }
            return nil
        }
        guard base64CharCount >= 4, base64CharCount % 4 != 1 else {
            return nil
        }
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
        let lowerDigits: [UInt8] = Array("0123456789abcdef".utf8)
        let upperDigits: [UInt8] = Array("0123456789ABCDEF".utf8)
        var lower: [UInt8] = []
        var upper: [UInt8] = []
        lower.reserveCapacity(rawBytes.count * 2)
        upper.reserveCapacity(rawBytes.count * 2)
        for byte in rawBytes {
            lower.append(lowerDigits[Int(byte >> 4)])
            lower.append(lowerDigits[Int(byte & 0x0F)])
            upper.append(upperDigits[Int(byte >> 4)])
            upper.append(upperDigits[Int(byte & 0x0F)])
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

        // Add alignment-invariant Base64 cores for offsets 0, 1, and 2 mod 3 so secrets
        // embedded inside arbitrary Base64 blobs (e.g. HTTP Basic auth or JSON Data fields)
        // are detected regardless of prefix length.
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
        let strictUpper = percentEncodeRFC3986(rawBytes, hexDigits: uppercaseHexDigits, spaceAsPlus: false)
        let strictLower = percentEncodeRFC3986(rawBytes, hexDigits: lowercaseHexDigits, spaceAsPlus: false)
        insertIfValid(strictUpper, minimumLength: derivedMinimum, into: &unique)
        insertIfValid(strictLower, minimumLength: derivedMinimum, into: &unique)

        if rawBytes.contains(0x20) {
            let formUpper = percentEncodeRFC3986(rawBytes, hexDigits: uppercaseHexDigits, spaceAsPlus: true)
            let formLower = percentEncodeRFC3986(rawBytes, hexDigits: lowercaseHexDigits, spaceAsPlus: true)
            insertIfValid(formUpper, minimumLength: derivedMinimum, into: &unique)
            insertIfValid(formLower, minimumLength: derivedMinimum, into: &unique)
        }

        if let queryEncoded = source.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           queryEncoded != source {
            insertIfValid(queryEncoded, minimumLength: derivedMinimum, into: &unique)
            let lowerQuery = lowercasePercentEscapes(queryEncoded)
            insertIfValid(lowerQuery, minimumLength: derivedMinimum, into: &unique)
        }
    }

    private static func addJSONEscapedVariants(
        of rawBytes: [UInt8],
        derivedMinimum: Int,
        into unique: inout Set<[UInt8]>
    ) {
        let escaped = jsonEscape(rawBytes, escapeForwardSlash: false, hexDigits: lowercaseHexDigits)
        if escaped != rawBytes {
            insertIfValid(escaped, minimumLength: derivedMinimum, into: &unique)
        }
        let escapedUpper = jsonEscape(rawBytes, escapeForwardSlash: false, hexDigits: uppercaseHexDigits)
        if escapedUpper != rawBytes {
            insertIfValid(escapedUpper, minimumLength: derivedMinimum, into: &unique)
        }
        if rawBytes.contains(0x2F) {
            let slashEscaped = jsonEscape(rawBytes, escapeForwardSlash: true, hexDigits: lowercaseHexDigits)
            insertIfValid(slashEscaped, minimumLength: derivedMinimum, into: &unique)
        }
    }

    private static func percentEncodeRFC3986(
        _ bytes: [UInt8],
        hexDigits: [UInt8],
        spaceAsPlus: Bool
    ) -> [UInt8] {
        var encoded: [UInt8] = []
        encoded.reserveCapacity(bytes.count)
        for byte in bytes {
            if isRFC3986Unreserved(byte) {
                encoded.append(byte)
            } else if spaceAsPlus && byte == 0x20 {
                encoded.append(0x2B)
            } else {
                encoded.append(0x25) // %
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
                bytes[index + 1] = lowercaseASCIIHex(bytes[index + 1])
                bytes[index + 2] = lowercaseASCIIHex(bytes[index + 2])
                index += 3
                continue
            }
            index += 1
        }
        return bytes
    }

    private static func lowercaseASCIIHex(_ byte: UInt8) -> UInt8 {
        (0x41 ... 0x46).contains(byte) ? byte + 32 : byte
    }

    private static func jsonEscape(
        _ bytes: [UInt8],
        escapeForwardSlash: Bool,
        hexDigits: [UInt8]
    ) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        for byte in bytes {
            switch byte {
            case 0x22: output.append(contentsOf: [0x5C, 0x22]) // \"
            case 0x5C: output.append(contentsOf: [0x5C, 0x5C]) // \\
            case 0x2F where escapeForwardSlash: output.append(contentsOf: [0x5C, 0x2F]) // \/
            case 0x08: output.append(contentsOf: [0x5C, 0x62]) // \b
            case 0x0C: output.append(contentsOf: [0x5C, 0x66]) // \f
            case 0x0A: output.append(contentsOf: [0x5C, 0x6E]) // \n
            case 0x0D: output.append(contentsOf: [0x5C, 0x72]) // \r
            case 0x09: output.append(contentsOf: [0x5C, 0x74]) // \t
            case 0x00 ..< 0x20:
                output.append(contentsOf: [
                    0x5C, 0x75, 0x30, 0x30,
                    hexDigits[Int(byte >> 4)],
                    hexDigits[Int(byte & 0x0F)],
                ])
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
            if value[prev] == "=" {
                end = prev
            } else {
                break
            }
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
                if byte == 0x0D, index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    index += 2
                } else {
                    index += 1
                }
                continue
            }
            current.append(byte)
            index += 1
        }
        if !current.isEmpty {
            lines.append(String(decoding: current, as: UTF8.self))
        }
        return lines
    }

    private static func insertIfValid(
        _ value: String,
        minimumLength: Int,
        into unique: inout Set<[UInt8]>
    ) {
        insertIfValid(Array(value.utf8), minimumLength: minimumLength, into: &unique)
    }

    private static func insertIfValid(
        _ bytes: [UInt8],
        minimumLength: Int,
        into unique: inout Set<[UInt8]>
    ) {
        guard bytes.count >= minimumLength, !isWhitespaceOnly(bytes) else { return }
        unique.insert(bytes)
    }

    private static func isWhitespaceOnly(_ bytes: [UInt8]) -> Bool {
        bytes.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
    }
}

/// Stateful, bounded-memory streaming line scrubber that handles secrets or lines
/// split across arbitrary PTY/pipe chunk boundaries.
struct DroneStreamingSecretScrubber: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    static let defaultMaxLineBufferBytes = 64 * 1_024

    let scrubber: DroneSecretScrubber
    let maxLineBufferBytes: Int

    private var buffer = Data()
    private var suppressingCurrentLine = false
    private var lastSuppressedByteWasCR = false
    private(set) var strippedLineCount = 0

    var bufferedByteCount: Int { buffer.count }
    var hasPendingData: Bool { !buffer.isEmpty || suppressingCurrentLine }

    init(
        scrubber: DroneSecretScrubber,
        maxLineBufferBytes: Int = DroneStreamingSecretScrubber.defaultMaxLineBufferBytes
    ) {
        self.scrubber = scrubber
        let minimumSafeBuffer = scrubber.hasPatterns ? (scrubber.maxPatternLength + 6) : 1
        self.maxLineBufferBytes = max(minimumSafeBuffer, maxLineBufferBytes)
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
        Mirror(
            self,
            children: [
                "bufferedByteCount": buffer.count,
                "maxLineBufferBytes": maxLineBufferBytes,
                "strippedLineCount": strippedLineCount,
                "suppressingCurrentLine": suppressingCurrentLine,
            ],
            displayStyle: .struct
        )
    }

    /// Processes an incoming output chunk, immediately emitting all complete scrubbed
    /// lines while buffering any incomplete trailing line up to `maxLineBufferBytes`.
    mutating func scrub(_ chunk: Data) -> Data {
        guard !chunk.isEmpty else { return Data() }
        guard scrubber.hasPatterns else { return chunk }

        var output = Data()
        output.reserveCapacity(chunk.count)

        var cursor = chunk.startIndex
        let end = chunk.endIndex

        while cursor < end {
            let newlineIndex = findNewline(in: chunk, from: cursor)

            if suppressingCurrentLine {
                if let nlIndex = newlineIndex {
                    let hasCRLF = nlIndex > cursor
                        ? (chunk[nlIndex - 1] == 0x0D)
                        : lastSuppressedByteWasCR
                    scrubber.appendReplacementForMatchedLine(
                        hasCRLF: hasCRLF,
                        hasLF: true,
                        to: &output
                    )
                    suppressingCurrentLine = false
                    lastSuppressedByteWasCR = false
                    cursor = nlIndex + 1
                } else {
                    lastSuppressedByteWasCR = chunk[end - 1] == 0x0D
                    cursor = end
                }
                continue
            }

            if let nlIndex = newlineIndex {
                if buffer.isEmpty {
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
                        scrubber.appendReplacementForMatchedLine(
                            hasCRLF: hasCRLF,
                            hasLF: true,
                            to: &output
                        )
                        suppressingCurrentLine = false
                        lastSuppressedByteWasCR = false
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
        guard scrubber.hasPatterns else { return chunk }
        return String(decoding: scrub(Data(chunk.utf8)), as: UTF8.self)
    }

    /// Flushes and scrubs any remaining unterminated trailing line at EOF.
    mutating func finish() -> Data {
        guard scrubber.hasPatterns else { return Data() }
        var output = Data()
        if suppressingCurrentLine {
            scrubber.appendReplacementForMatchedLine(hasCRLF: false, hasLF: false, to: &output)
            suppressingCurrentLine = false
            lastSuppressedByteWasCR = false
            buffer.removeAll(keepingCapacity: false)
            return output
        }
        guard !buffer.isEmpty else { return output }
        if scrubber.matchesLine(buffer) {
            strippedLineCount += 1
            scrubber.appendReplacementForMatchedLine(hasCRLF: false, hasLF: false, to: &output)
        } else {
            output.append(buffer)
        }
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
        suppressingCurrentLine = false
        lastSuppressedByteWasCR = false
        strippedLineCount = 0
    }

    private mutating func flushCompleteBufferLine(to output: inout Data) {
        if scrubber.matchesLine(buffer) {
            strippedLineCount += 1
            let count = buffer.count
            let hasLF = count >= 1 && buffer[buffer.endIndex - 1] == 0x0A
            let hasCRLF = hasLF && count >= 2 && buffer[buffer.endIndex - 2] == 0x0D
            scrubber.appendReplacementForMatchedLine(hasCRLF: hasCRLF, hasLF: hasLF, to: &output)
        } else {
            output.append(buffer)
        }
        buffer.removeAll(keepingCapacity: true)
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
                if scrubber.matchesLine(buffer) {
                    strippedLineCount += 1
                    suppressingCurrentLine = true
                    lastSuppressedByteWasCR = buffer.last == 0x0D
                    buffer.removeAll(keepingCapacity: true)
                    if offset < end {
                        lastSuppressedByteWasCR = fragment[end - 1] == 0x0D
                    }
                    return
                }
                evictSafePrefix(to: &output)
            }
        }
    }

    private mutating func evictSafePrefix(to output: inout Data) {
        var overlap = max(0, scrubber.maxPatternLength - 1)
        let ansiExtraWindow = 64
        if buffer.count > overlap + 6 {
            let scanStart = buffer.startIndex + max(0, buffer.count - (overlap + ansiExtraWindow))
            if buffer[scanStart ..< buffer.endIndex].contains(0x1B) {
                overlap = min(buffer.count - 6, overlap + ansiExtraWindow)
            }
        }
        var flushCount = buffer.count - overlap
        guard flushCount > 0 else { return }

        // Avoid splitting a trailing CR before an incoming LF.
        if flushCount > 1 && buffer[buffer.startIndex + flushCount - 1] == 0x0D {
            flushCount -= 1
        }

        // Avoid splitting a multi-byte UTF-8 sequence across the flush boundary.
        var backtrack = 0
        while flushCount > 1 && backtrack < 3 {
            let boundaryByte = buffer[buffer.startIndex + flushCount]
            if (boundaryByte & 0xC0) == 0x80 {
                flushCount -= 1
                backtrack += 1
            } else {
                break
            }
        }

        let splitIndex = buffer.startIndex + flushCount
        output.append(buffer[buffer.startIndex ..< splitIndex])
        buffer = Data(buffer[splitIndex ..< buffer.endIndex])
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
/// time and pairs it with a matching `DroneSecretScrubber`, enforcing strict
/// variable-name hygiene and loader-injection protections.
struct DroneSpawnEnvironmentBuilder: Sendable {
    static let defaultMaxEnvironmentReferences = 16
    static let defaultMaxEnvironmentNameBytes = 64
    static let defaultMaxSecretReferenceNameBytes = 128
    static let defaultMaxSecretValueBytes = 64 * 1_024

    static let alwaysForbiddenPrefixes: [String] = [
        "DYLD_",
        "LD_",
        "BASH_FUNC_",
        "MALLOC_",
    ]

    static let alwaysForbiddenNames: Set<String> = [
        "HOME",
        "USER",
        "LOGNAME",
        "TMPDIR",
        "SHELL",
        "SHELLOPTS",
        "PS4",
        "IFS",
        "ENV",
        "BASH_ENV",
        "ZDOTDIR",
        "CDPATH",
        "GIT_SSH",
        "GIT_SSH_COMMAND",
        "GIT_ASKPASS",
        "SSH_ASKPASS",
        "GIT_EXEC_PATH",
        "GIT_TEMPLATE_DIR",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_GLOBAL",
        "GIT_CONFIG_SYSTEM",
        "GIT_EXTERNAL_DIFF",
        "NODE_OPTIONS",
        "PYTHONSTARTUP",
        "PYTHONPATH",
        "PYTHONHOME",
        "RUBYOPT",
        "RUBYLIB",
        "PERL5OPT",
        "PERL5LIB",
        "JAVA_TOOL_OPTIONS",
        "_JAVA_OPTIONS",
        "OPENSSL_CONF",
        "GCONV_PATH",
    ]

    static let protectedBaseOverrideNames: Set<String> = [
        "PATH",
        "LANG",
        "LC_ALL",
        "TERM",
        "COLORTERM",
    ]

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

    /// Validates `^[A-Za-z_][A-Za-z0-9_]*$` within `maxBytes`.
    static func isValidEnvironmentVariableName(
        _ name: String,
        maxBytes: Int = defaultMaxEnvironmentNameBytes
    ) -> Bool {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty,
              bytes.count <= maxBytes,
              let first = bytes.first,
              isASCIIAlpha(first) || first == 0x5F
        else { return false }
        return bytes.allSatisfy { isASCIIAlphaNum($0) || $0 == 0x5F }
    }

    /// Returns `true` for loader, shell, git, and runtime code-injection variables
    /// that may never be bound from secret references even if listed in overrides.
    static func isAlwaysForbiddenEnvironmentVariableName(_ name: String) -> Bool {
        let normalized = name.uppercased()
        if alwaysForbiddenNames.contains(normalized) { return true }
        return alwaysForbiddenPrefixes.contains { normalized.hasPrefix($0) }
    }

    /// Validates a Keychain secret reference identifier (`^[A-Za-z0-9][A-Za-z0-9._-]*$`, no `..`).
    static func isValidSecretReferenceName(
        _ reference: String,
        maxBytes: Int = defaultMaxSecretReferenceNameBytes
    ) -> Bool {
        let bytes = Array(reference.utf8)
        guard !bytes.isEmpty,
              bytes.count <= maxBytes,
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !reference.contains("..")
        else { return false }
        return bytes.allSatisfy {
            isASCIIAlphaNum($0) || $0 == 0x2E || $0 == 0x2D || $0 == 0x5F
        }
    }

    /// Validates a single target environment variable name against syntax, forbidden
    /// loader/injection lists, and base-environment override policy.
    func validateEnvironmentVariableName(
        _ name: String,
        baseEnvironment: [String: String] = [:]
    ) throws {
        guard Self.isValidEnvironmentVariableName(name, maxBytes: maxEnvironmentNameBytes) else {
            throw DroneSpawnEnvironmentError.invalidEnvironmentVariableName(name)
        }
        guard !Self.isAlwaysForbiddenEnvironmentVariableName(name) else {
            throw DroneSpawnEnvironmentError.forbiddenEnvironmentVariableName(name)
        }
        let normalized = name.uppercased()
        let collidesWithBase = Self.protectedBaseOverrideNames.contains(normalized)
            || baseEnvironment[name] != nil
            || baseEnvironment.keys.contains { $0.uppercased() == normalized }
        if collidesWithBase && !permittedOverrides.contains(name) {
            throw DroneSpawnEnvironmentError.baseEnvironmentOverrideNotPermitted(name)
        }
    }

    /// Validates all `[envVarName: secretRefName]` mappings prior to any Keychain lookup.
    func validateReferences(
        _ environmentReferences: [String: String],
        baseEnvironment: [String: String] = [:]
    ) throws {
        guard environmentReferences.count <= maxEnvironmentReferences else {
            throw DroneSpawnEnvironmentError.tooManyReferences(
                count: environmentReferences.count,
                maximum: maxEnvironmentReferences
            )
        }
        for envVarName in environmentReferences.keys.sorted() {
            try validateEnvironmentVariableName(envVarName, baseEnvironment: baseEnvironment)
            guard let secretReference = environmentReferences[envVarName],
                  Self.isValidSecretReferenceName(secretReference, maxBytes: maxSecretReferenceNameBytes)
            else {
                throw DroneSpawnEnvironmentError.invalidSecretReferenceName(
                    environmentReferences[envVarName] ?? ""
                )
            }
        }
    }

    /// Builds an in-memory spawn environment and paired secret scrubber using a
    /// synchronous secret resolver (e.g. `DroneKeychainSecretStore.readSecret`).
    func build(
        baseEnvironment: [String: String],
        environmentReferences: [String: String]?,
        secretLookup: (String) throws -> String
    ) throws -> DroneSpawnEnvironment {
        try validateBaseEnvironment(baseEnvironment)
        guard let references = environmentReferences, !references.isEmpty else {
            return DroneSpawnEnvironment(
                environment: baseEnvironment,
                scrubber: makeScrubber(secretValues: []),
                injectedVariableNames: []
            )
        }
        try validateReferences(references, baseEnvironment: baseEnvironment)

        var merged = baseEnvironment
        var resolvedSecrets: [String] = []
        let sortedNames = references.keys.sorted()
        resolvedSecrets.reserveCapacity(sortedNames.count)

        for envVarName in sortedNames {
            guard let secretRef = references[envVarName] else { continue }
            let secretValue: String
            do {
                secretValue = try secretLookup(secretRef)
            } catch {
                throw DroneSpawnEnvironmentError.secretLookupFailed(reference: secretRef)
            }
            try validateSecretValue(secretValue, reference: secretRef)
            merged[envVarName] = secretValue
            resolvedSecrets.append(secretValue)
        }

        return DroneSpawnEnvironment(
            environment: merged,
            scrubber: makeScrubber(secretValues: resolvedSecrets),
            injectedVariableNames: sortedNames
        )
    }

    /// Builds an in-memory spawn environment and paired secret scrubber using an
    /// asynchronous secret resolver.
    func build(
        baseEnvironment: [String: String],
        environmentReferences: [String: String]?,
        secretLookup: (String) async throws -> String
    ) async throws -> DroneSpawnEnvironment {
        try validateBaseEnvironment(baseEnvironment)
        guard let references = environmentReferences, !references.isEmpty else {
            return DroneSpawnEnvironment(
                environment: baseEnvironment,
                scrubber: makeScrubber(secretValues: []),
                injectedVariableNames: []
            )
        }
        try validateReferences(references, baseEnvironment: baseEnvironment)

        var merged = baseEnvironment
        var resolvedSecrets: [String] = []
        let sortedNames = references.keys.sorted()
        resolvedSecrets.reserveCapacity(sortedNames.count)

        for envVarName in sortedNames {
            guard let secretRef = references[envVarName] else { continue }
            let secretValue: String
            do {
                secretValue = try await secretLookup(secretRef)
            } catch {
                throw DroneSpawnEnvironmentError.secretLookupFailed(reference: secretRef)
            }
            try validateSecretValue(secretValue, reference: secretRef)
            merged[envVarName] = secretValue
            resolvedSecrets.append(secretValue)
        }

        return DroneSpawnEnvironment(
            environment: merged,
            scrubber: makeScrubber(secretValues: resolvedSecrets),
            injectedVariableNames: sortedNames
        )
    }

    private func validateBaseEnvironment(_ baseEnvironment: [String: String]) throws {
        for (name, value) in baseEnvironment {
            guard !name.isEmpty,
                  !name.utf8.contains(0),
                  !name.contains("="),
                  !value.utf8.contains(0)
            else {
                throw DroneSpawnEnvironmentError.invalidBaseEnvironmentVariable(name)
            }
        }
    }

    private func validateSecretValue(_ value: String, reference: String) throws {
        guard !value.isEmpty,
              value.utf8.count <= maxSecretValueBytes,
              !value.utf8.contains(0)
        else {
            throw DroneSpawnEnvironmentError.invalidSecretValue(reference: reference)
        }
    }

    private func makeScrubber(secretValues: [String]) -> DroneSecretScrubber {
        DroneSecretScrubber(
            secretValues: secretValues,
            mode: scrubberMode,
            minimumSecretLength: minimumSecretLength,
            includeEncodedVariants: includeEncodedVariants
        )
    }

    private static func isASCIIAlpha(_ byte: UInt8) -> Bool {
        (0x41 ... 0x5A).contains(byte) || (0x61 ... 0x7A).contains(byte)
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (0x30 ... 0x39).contains(byte) || isASCIIAlpha(byte)
    }
}
