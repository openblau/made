import Darwin
import Foundation

/// A JSON document exchanged with a coding agent.
///
/// ACP messages are open-ended — agents add `_meta` fields and new update kinds
/// freely — so the client parses into this tree and reads only the fields it
/// understands instead of failing on shapes it has never seen.
enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

enum JSONValueError: Error, Equatable {
    case nestingTooDeep(limit: Int)
    case unsupportedValue
    case invalidJSON
}

extension JSONValue {
    /// Bounds recursion on untrusted input before any value is materialized.
    static let maximumDepth = 64

    /// Direct bounded UTF-8 recursive-descent JSON parser: avoids ObjC
    /// `JSONSerialization` intermediate `NSDictionary`/`NSArray`/`NSNumber`
    /// allocations while preserving strict RFC 8259 & depth bounds.
    static func parse(_ data: Data) throws -> JSONValue {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), !raw.isEmpty else {
                throw JSONValueError.invalidJSON
            }
            var parser = DirectJSONParser(base: base, count: raw.count, maxDepth: Self.maximumDepth)
            let value = try parser.parseValue(depth: 0)
            parser.skipWhitespace()
            guard parser.pos == raw.count else { throw JSONValueError.invalidJSON }
            return value
        }
    }

    func serialized() throws -> Data {
        try JSONSerialization.data(
            withJSONObject: foundationObject,
            options: [.fragmentsAllowed, .withoutEscapingSlashes]
        )
    }

    /// Pretty-printed sorted-key JSON in a single serialization pass.
    func prettySerialized() throws -> Data {
        try JSONSerialization.data(
            withJSONObject: foundationObject,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        )
    }

    private var foundationObject: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): NSNumber(value: value)
        case .number(let value):
            if value.rounded() == value, abs(value) < 9_007_199_254_740_992 {
                NSNumber(value: Int64(value))
            } else {
                NSNumber(value: value)
            }
        case .string(let value): value
        case .array(let values): values.map(\.foundationObject)
        case .object(let values): values.mapValues(\.foundationObject)
        }
    }
}

private struct DirectJSONParser {
    let base: UnsafePointer<UInt8>
    let count: Int
    let maxDepth: Int
    var pos: Int = 0

    @inline(__always)
    mutating func skipWhitespace() {
        while pos < count {
            let b = base[pos]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { pos &+= 1 } else { break }
        }
    }

    mutating func parseValue(depth: Int) throws -> JSONValue {
        guard depth <= maxDepth else { throw JSONValueError.nestingTooDeep(limit: maxDepth) }
        skipWhitespace()
        guard pos < count else { throw JSONValueError.invalidJSON }
        switch base[pos] {
        case 0x7B: return try parseObject(depth: depth)
        case 0x5B: return try parseArray(depth: depth)
        case 0x22: return .string(try parseString())
        case 0x74: // true
            guard pos + 4 <= count,
                  base[pos + 1] == 0x72, base[pos + 2] == 0x75, base[pos + 3] == 0x65 else {
                throw JSONValueError.invalidJSON
            }
            pos &+= 4
            return .bool(true)
        case 0x66: // false
            guard pos + 5 <= count,
                  base[pos + 1] == 0x61, base[pos + 2] == 0x6C, base[pos + 3] == 0x73, base[pos + 4] == 0x65 else {
                throw JSONValueError.invalidJSON
            }
            pos &+= 5
            return .bool(false)
        case 0x6E: // null
            guard pos + 4 <= count,
                  base[pos + 1] == 0x75, base[pos + 2] == 0x6C, base[pos + 3] == 0x6C else {
                throw JSONValueError.invalidJSON
            }
            pos &+= 4
            return .null
        case 0x2D, 0x30...0x39:
            return .number(try parseNumber())
        default:
            throw JSONValueError.invalidJSON
        }
    }

    private mutating func parseObject(depth: Int) throws -> JSONValue {
        guard depth < maxDepth else { throw JSONValueError.nestingTooDeep(limit: maxDepth) }
        pos &+= 1 // '{'
        skipWhitespace()
        guard pos < count else { throw JSONValueError.invalidJSON }
        if base[pos] == 0x7D { pos &+= 1; return .object([:]) }
        var dict: [String: JSONValue] = [:]
        dict.reserveCapacity(6)
        let nextDepth = depth + 1
        while true {
            skipWhitespace()
            guard pos < count, base[pos] == 0x22 else { throw JSONValueError.invalidJSON }
            let key = try parseString()
            skipWhitespace()
            guard pos < count, base[pos] == 0x3A else { throw JSONValueError.invalidJSON }
            pos &+= 1
            let value = try parseValue(depth: nextDepth)
            dict[key] = value
            skipWhitespace()
            guard pos < count else { throw JSONValueError.invalidJSON }
            let sep = base[pos]
            if sep == 0x2C {
                pos &+= 1
            } else if sep == 0x7D {
                pos &+= 1
                return .object(dict)
            } else {
                throw JSONValueError.invalidJSON
            }
        }
    }

    private mutating func parseArray(depth: Int) throws -> JSONValue {
        guard depth < maxDepth else { throw JSONValueError.nestingTooDeep(limit: maxDepth) }
        pos &+= 1 // '['
        skipWhitespace()
        guard pos < count else { throw JSONValueError.invalidJSON }
        if base[pos] == 0x5D { pos &+= 1; return .array([]) }
        var values: [JSONValue] = []
        values.reserveCapacity(4)
        let nextDepth = depth + 1
        while true {
            let value = try parseValue(depth: nextDepth)
            values.append(value)
            skipWhitespace()
            guard pos < count else { throw JSONValueError.invalidJSON }
            let sep = base[pos]
            if sep == 0x2C {
                pos &+= 1
            } else if sep == 0x5D {
                pos &+= 1
                return .array(values)
            } else {
                throw JSONValueError.invalidJSON
            }
        }
    }

    private mutating func parseString() throws -> String {
        pos &+= 1 // '"'
        let start = pos
        // Fast path: scan unescaped string bytes directly into a single Swift String.
        while pos < count {
            let b = base[pos]
            if b == 0x22 {
                let s = String(decoding: UnsafeBufferPointer(start: base + start, count: pos - start), as: UTF8.self)
                pos &+= 1
                return s
            }
            if b == 0x5C {
                return try parseEscapedString(from: start)
            }
            if b < 0x20 { throw JSONValueError.invalidJSON }
            pos &+= 1
        }
        throw JSONValueError.invalidJSON
    }

    private mutating func parseEscapedString(from start: Int) throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(max(32, (pos - start) + 16))
        if pos > start {
            bytes.append(contentsOf: UnsafeBufferPointer(start: base + start, count: pos - start))
        }
        while pos < count {
            let b = base[pos]
            if b == 0x22 {
                pos &+= 1
                return String(decoding: bytes, as: UTF8.self)
            }
            if b == 0x5C {
                pos &+= 1
                guard pos < count else { throw JSONValueError.invalidJSON }
                let esc = base[pos]
                pos &+= 1
                switch esc {
                case 0x22: bytes.append(0x22)
                case 0x5C: bytes.append(0x5C)
                case 0x2F: bytes.append(0x2F)
                case 0x62: bytes.append(0x08)
                case 0x66: bytes.append(0x0C)
                case 0x6E: bytes.append(0x0A)
                case 0x72: bytes.append(0x0D)
                case 0x74: bytes.append(0x09)
                case 0x75:
                    let unit = try readHex4()
                    let scalarValue: UInt32
                    if unit >= 0xD800 && unit <= 0xDBFF {
                        guard pos + 2 <= count, base[pos] == 0x5C, base[pos + 1] == 0x75 else {
                            throw JSONValueError.invalidJSON
                        }
                        pos &+= 2
                        let low = try readHex4()
                        guard low >= 0xDC00 && low <= 0xDFFF else { throw JSONValueError.invalidJSON }
                        scalarValue = 0x10000 + ((UInt32(unit - 0xD800) << 10) | UInt32(low - 0xDC00))
                    } else if unit >= 0xDC00 && unit <= 0xDFFF {
                        throw JSONValueError.invalidJSON
                    } else {
                        scalarValue = UInt32(unit)
                    }
                    guard let scalar = Unicode.Scalar(scalarValue) else { throw JSONValueError.invalidJSON }
                    for u in scalar.utf8 { bytes.append(u) }
                default:
                    throw JSONValueError.invalidJSON
                }
                continue
            }
            if b < 0x20 { throw JSONValueError.invalidJSON }
            let runStart = pos
            pos &+= 1
            while pos < count {
                let c = base[pos]
                if c == 0x22 || c == 0x5C || c < 0x20 { break }
                pos &+= 1
            }
            bytes.append(contentsOf: UnsafeBufferPointer(start: base + runStart, count: pos - runStart))
        }
        throw JSONValueError.invalidJSON
    }

    @inline(__always)
    private mutating func readHex4() throws -> UInt16 {
        guard pos + 4 <= count else { throw JSONValueError.invalidJSON }
        var val: UInt16 = 0
        for _ in 0..<4 {
            let b = base[pos]
            pos &+= 1
            let nibble: UInt16
            if b >= 0x30 && b <= 0x39 {
                nibble = UInt16(b - 0x30)
            } else if b >= 0x61 && b <= 0x66 {
                nibble = UInt16(b - 0x61 + 10)
            } else if b >= 0x41 && b <= 0x46 {
                nibble = UInt16(b - 0x41 + 10)
            } else {
                throw JSONValueError.invalidJSON
            }
            val = (val << 4) | nibble
        }
        return val
    }

    private mutating func parseNumber() throws -> Double {
        let start = pos
        var negative = false
        if base[pos] == 0x2D {
            negative = true
            pos &+= 1
            guard pos < count else { throw JSONValueError.invalidJSON }
        }
        let first = base[pos]
        guard first >= 0x30 && first <= 0x39 else { throw JSONValueError.invalidJSON }
        var intAcc: UInt64 = 0
        var intOverflow = false
        if first == 0x30 {
            pos &+= 1
            if pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 {
                throw JSONValueError.invalidJSON // leading zero forbidden by RFC 8259
            }
        } else {
            while pos < count {
                let b = base[pos]
                guard b >= 0x30 && b <= 0x39 else { break }
                if !intOverflow {
                    let (m, ov1) = intAcc.multipliedReportingOverflow(by: 10)
                    let (a, ov2) = m.addingReportingOverflow(UInt64(b - 0x30))
                    if ov1 || ov2 { intOverflow = true } else { intAcc = a }
                }
                pos &+= 1
            }
        }
        var isFloat = false
        if pos < count, base[pos] == 0x2E {
            isFloat = true
            pos &+= 1
            guard pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 else { throw JSONValueError.invalidJSON }
            while pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 { pos &+= 1 }
        }
        if pos < count, base[pos] == 0x65 || base[pos] == 0x45 {
            isFloat = true
            pos &+= 1
            if pos < count, base[pos] == 0x2B || base[pos] == 0x2D { pos &+= 1 }
            guard pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 else { throw JSONValueError.invalidJSON }
            while pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 { pos &+= 1 }
        }
        if !isFloat && !intOverflow && intAcc <= 9_007_199_254_740_992 {
            return negative ? -Double(intAcc) : Double(intAcc)
        }
        let len = pos - start
        if len < 128 {
            let parsed = withUnsafeTemporaryAllocation(of: CChar.self, capacity: len + 1) { dst -> Double in
                guard let dstBase = dst.baseAddress else { return .nan }
                memcpy(dstBase, base + start, len)
                dstBase[len] = 0
                return strtod(dstBase, nil)
            }
            guard parsed.isFinite else { throw JSONValueError.invalidJSON }
            return parsed
        }
        let text = String(decoding: UnsafeBufferPointer(start: base + start, count: len), as: UTF8.self)
        guard let parsed = Double(text), parsed.isFinite else { throw JSONValueError.invalidJSON }
        return parsed
    }
}

// MARK: - Accessors

extension JSONValue {
    subscript(key: String) -> JSONValue? {
        guard case .object(let object) = self else { return nil }
        return object[key]
    }

    var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var doubleValue: Double? {
        guard case .number(let value) = self else { return nil }
        return value
    }

    /// Integral numbers only; fractional or out-of-range values return nil.
    var intValue: Int? {
        guard case .number(let value) = self, value.rounded() == value,
              value >= Double(Int.min), value <= Double(Int.max) else { return nil }
        return Int(value)
    }

    var boolValue: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    var arrayValue: [JSONValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    var objectValue: [String: JSONValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }

    /// The first integral value among `keys`, so callers can accept both the
    /// camelCase and snake_case spellings agents use for the same field.
    func int(_ keys: String...) -> Int? {
        for key in keys {
            if let value = self[key]?.intValue { return value }
        }
        return nil
    }
}

// MARK: - Literals

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral {
    init(nilLiteral: ()) { self = .null }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(integerLiteral value: Int) { self = .number(Double(value)) }
    init(floatLiteral value: Double) { self = .number(value) }
    init(stringLiteral value: String) { self = .string(value) }
    init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

// MARK: - Bounds

extension JSONValue {
    /// Approximate compact-JSON size in bytes, measured by a tree walk with no
    /// serialization. The walk stops as soon as the running total passes
    /// `limit`, so the result is exact only up to `limit`: anything larger
    /// means "over".
    func estimatedByteCount(limit: Int = .max) -> Int {
        var total = 0
        accumulateByteCount(into: &total, limit: limit)
        return total
    }

    private func accumulateByteCount(into total: inout Int, limit: Int) {
        switch self {
        case .null: total += 4
        case .bool(let value): total += value ? 4 : 5
        case .number(let value): total += Self.estimatedDigits(value)
        case .string(let value): total += value.utf8.count + 2
        case .array(let values):
            total += 2
            for (index, value) in values.enumerated() {
                total += index > 0 ? 1 : 0
                guard total <= limit else { return }
                value.accumulateByteCount(into: &total, limit: limit)
            }
        case .object(let values):
            total += 2
            for (index, (key, value)) in values.enumerated() {
                total += key.utf8.count + (index > 0 ? 4 : 3)
                guard total <= limit else { return }
                value.accumulateByteCount(into: &total, limit: limit)
            }
        }
    }

    private static func estimatedDigits(_ value: Double) -> Int {
        guard value.rounded() == value, abs(value) < 1e15 else { return 24 }
        var magnitude = abs(value)
        var digits = value < 0 ? 2 : 1
        while magnitude >= 10 {
            magnitude /= 10
            digits += 1
        }
        return digits
    }

    /// Compact JSON text with sorted keys, cut at `maximumBytes` UTF-8 bytes.
    /// Stops walking once the budget is spent, so a huge value costs no more
    /// than the prefix it keeps.
    func boundedRendering(maximumBytes: Int) -> String {
        var renderer = BoundedJSONRenderer(remaining: max(maximumBytes, 0))
        renderer.write(self)
        return renderer.output
    }
}

private struct BoundedJSONRenderer {
    var remaining: Int
    var output = ""

    mutating func write(_ value: JSONValue) {
        guard remaining > 0 else { return }
        switch value {
        case .null: append("null")
        case .bool(let flag): append(flag ? "true" : "false")
        case .number(let number):
            if number.rounded() == number, abs(number) < 9_007_199_254_740_992 {
                append(String(Int64(number)))
            } else {
                append(String(number))
            }
        case .string(let text): writeString(text)
        case .array(let values):
            append("[")
            for (index, element) in values.enumerated() {
                guard remaining > 0 else { return }
                if index > 0 { append(",") }
                write(element)
            }
            append("]")
        case .object(let values):
            append("{")
            for (index, key) in values.keys.sorted().enumerated() {
                guard remaining > 0, let element = values[key] else { return }
                if index > 0 { append(",") }
                writeString(key)
                append(":")
                write(element)
            }
            append("}")
        }
    }

    /// Escaping only grows text, so the raw prefix that fits is escaped, never the whole string.
    private mutating func writeString(_ text: String) {
        let raw = text.utf8Prefix(remaining)
        var escaped = "\""
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\"": escaped += "\\\""
            case "\\": escaped += "\\\\"
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            case _ where scalar.value < 0x20:
                escaped += String(format: "\\u%04x", scalar.value)
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        append(escaped + "\"")
    }

    private mutating func append(_ text: String) {
        let count = text.utf8.count
        if count <= remaining {
            output += text
            remaining -= count
        } else {
            output += text.utf8Prefix(remaining)
            remaining = 0
        }
    }
}

extension String {
    /// The longest prefix whose UTF-8 encoding fits in `maximumBytes`, cut at
    /// a character boundary.
    func utf8Prefix(_ maximumBytes: Int) -> String {
        guard utf8.count > maximumBytes else { return self }
        guard maximumBytes > 0 else { return "" }
        var end = utf8.index(utf8.startIndex, offsetBy: maximumBytes)
        while end > startIndex, end.samePosition(in: self) == nil {
            end = utf8.index(before: end)
        }
        return String(self[..<end])
    }

    /// The longest suffix whose UTF-8 encoding fits in `maximumBytes`, cut at
    /// a character boundary.
    func utf8Suffix(_ maximumBytes: Int) -> String {
        guard utf8.count > maximumBytes else { return self }
        guard maximumBytes > 0 else { return "" }
        var start = utf8.index(utf8.endIndex, offsetBy: -maximumBytes)
        while start < endIndex, start.samePosition(in: self) == nil {
            start = utf8.index(after: start)
        }
        return String(self[start...])
    }

    /// `utf8Suffix`, and when that cut text, without the partial first line
    /// (or, in one long line, the partial first word): a secret cut in half
    /// loses the key, prefix, or armor its redaction rule needs, so its
    /// remainder is dropped rather than shown.
    func utf8SuffixAtLineBoundary(_ maximumBytes: Int) -> String {
        let tail = utf8Suffix(maximumBytes)
        guard tail.utf8.count < utf8.count else { return tail }
        var line = tail[...]
        if let newline = tail.firstIndex(where: \.isNewline) {
            let rest = tail[tail.index(after: newline)...]
            if rest.contains(where: { !$0.isWhitespace }) { return String(rest) }
            // One long newline-terminated line: keep its tail from a word boundary.
            line = tail[..<newline]
        }
        if let space = line.firstIndex(where: \.isWhitespace) { return String(tail[tail.index(after: space)...]) }
        return tail
    }

    /// Nil when empty; otherwise at most `maximumBytes` UTF-8 bytes.
    func boundedNonEmpty(_ maximumBytes: Int) -> String? {
        isEmpty ? nil : utf8Prefix(maximumBytes)
    }
}

// MARK: - Step payload sizing and diff counting

extension AgentTranscript {
    /// Per-file edit counts from diff blocks, merged by path in first-seen
    /// order. A diff cut to fit the block budget gets no counts.
    static func edits(blocks: [ACPToolContent], truncatedPaths: Set<String>) -> [AgentEditSummary] {
        var order: [String] = []
        var byPath: [String: AgentEditSummary] = [:]
        for case .diff(let path, let oldText, let newText) in blocks {
            let counts = truncatedPaths.contains(path) ? nil : lineChanges(old: oldText ?? "", new: newText)
            if var summary = byPath[path] {
                summary.added = summary.added.flatMap { added in counts.map { added + $0.added } }
                summary.removed = summary.removed.flatMap { removed in counts.map { removed + $0.removed } }
                byPath[path] = summary
            } else {
                order.append(path)
                byPath[path] = AgentEditSummary(
                    path: path, added: counts?.added, removed: counts?.removed, created: oldText == nil
                )
            }
        }
        return order.compactMap { byPath[$0] }
    }

    /// Lines added and removed as multiset differences (added = new − old,
    /// removed = old − new): O(n), order-insensitive. Nil past 20k lines on a side.
    static func lineChanges(old: String, new: String) -> (added: Int, removed: Int)? {
        guard let oldLines = lines(old), let newLines = lines(new) else { return nil }
        var remaining: [Substring: Int] = [:]
        remaining.reserveCapacity(oldLines.count)
        for line in oldLines { remaining[line, default: 0] += 1 }
        var added = 0
        for line in newLines {
            if let left = remaining[line], left > 0 {
                remaining[line] = left - 1
            } else {
                added += 1
            }
        }
        return (added, remaining.values.reduce(0, +))
    }

    private static func lines(_ text: String) -> [Substring]? {
        guard !text.isEmpty else { return [] }
        var count = 1
        for byte in text.utf8 where byte == UInt8(ascii: "\n") {
            count += 1
            if count > maximumDiffLines + 1 { return nil }
        }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if text.hasSuffix("\n") { lines.removeLast() }
        return lines.count > maximumDiffLines ? nil : lines
    }

    /// Keeps the newest ≤ 256 KiB; past the cap it trims to three quarters so
    /// streaming does not rebuild the buffer on every chunk.
    static func appendTerminal(_ delta: String, to output: inout String) {
        let cap = ACPBounds.terminalOutputBytes
        guard output.utf8.count + delta.utf8.count > cap else {
            output += delta
            return
        }
        let marker = terminalTruncationMarker
        let tail = (output + delta).utf8SuffixAtLineBoundary(cap * 3 / 4 - marker.utf8.count)
        output = marker + tail
    }

    static func retainedBytes(_ detail: AgentStepDetail) -> Int {
        var bytes = (detail.rawInput?.retainedBytes ?? 0) + (detail.rawOutput?.retainedBytes ?? 0)
        bytes += detail.terminalOutput.utf8.count
        for block in detail.blocks {
            switch block {
            case .text(let text): bytes += text.utf8.count
            case .diff(let path, let oldText, let newText):
                bytes += path.utf8.count + (oldText?.utf8.count ?? 0) + newText.utf8.count
            case .terminal(let id): bytes += id.utf8.count
            case .other(let type): bytes += type.utf8.count
            }
        }
        return bytes
    }
}
