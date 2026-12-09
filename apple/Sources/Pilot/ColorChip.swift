import AppKit

/// Detects inline-code spans in a note whose *entire* content is a color in one
/// of the supported formats, so the editor can render a clickable swatch after
/// it. Supported: hex (`#RGB` / `#RGBA` / `#RRGGBB` / `#RRGGBBAA`),
/// `rgb()` / `rgba()`, `oklch()`, and `cmyk()`.
enum ColorChip {
    struct Match {
        /// Range of the whole inline-code span, including the backticks.
        let range: NSRange
        /// The color text, trimmed (e.g. `#00FF3F`) — what we copy on click.
        let value: String
        /// Resolved color for the swatch.
        let color: NSColor
    }

    /// Every inline-code span whose sole content is a recognized color.
    static func matches(in string: String, range: NSRange? = nil) -> [Match] {
        if range == nil,
           let result = string.utf8.withContiguousStorageIfAvailable({ bytes in
               scanUTF8(bytes)
           }) {
            return result
        }

        let ns = string as NSString
        let scanRange = range ?? NSRange(location: 0, length: ns.length)
        guard scanRange.length >= 3 else { return [] }
        if let ptr = CFStringGetCharactersPtr(ns as CFString) {
            return scanUTF16(
                UnsafeBufferPointer(start: ptr, count: ns.length),
                start: scanRange.location,
                end: NSMaxRange(scanRange),
                utf16BaseOffset: 0
            )
        }
        guard ns.range(of: "`", options: .literal, range: scanRange).location != NSNotFound else {
            return []
        }
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: scanRange.length) { buffer in
            guard let base = buffer.baseAddress else { return [] }
            ns.getCharacters(base, range: scanRange)
            return scanUTF16(
                UnsafeBufferPointer(buffer),
                start: 0,
                end: scanRange.length,
                utf16BaseOffset: scanRange.location
            )
        }
    }

    /// Parses a color string. Returns nil if it isn't one of the supported formats.
    static func parse(_ raw: String) -> NSColor? {
        if let result = raw.utf8.withContiguousStorageIfAvailable({ bytes -> NSColor? in
            parseUnits(bytes, start: 0, end: bytes.count)?.color
        }) {
            return result
        }
        let ns = raw as NSString
        let len = ns.length
        guard len > 0 else { return nil }
        if let ptr = CFStringGetCharactersPtr(ns as CFString) {
            return parseUnits(UnsafeBufferPointer(start: ptr, count: len), start: 0, end: len)?.color
        }
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: len) { buffer in
            guard let base = buffer.baseAddress else { return nil }
            ns.getCharacters(base, range: NSRange(location: 0, length: len))
            return parseUnits(UnsafeBufferPointer(buffer), start: 0, end: len)?.color
        }
    }

    // MARK: - Zero-allocation scanners

    private static func scanUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> [Match] {
        let count = bytes.count
        guard count >= 3 else { return [] }
        // Single-pass UTF-8 scanner that tracks UTF-16 delta on the fly so ASCII
        // inputs never re-scan bytes to compute UTF-16 NSRanges.
        var result: [Match] = []
        var i = 0
        var utf16Delta = 0
        @inline(__always)
        func stepUTF16Delta(_ b: UInt8) {
            if b >= 0x80 {
                if b < 0xC0 {
                    utf16Delta -= 1      // continuation byte: 0 UTF-16 units for 1 UTF-8 byte
                } else if b >= 0xF0 {
                    utf16Delta += 1      // 4-byte lead: 2 UTF-16 units for 1 lead (+ 3 cont = -3 -> net -2)
                }
            }
        }
        while i < count {
            let b = bytes[i]
            if b != 0x60 { // '`'
                stepUTF16Delta(b)
                i += 1
                continue
            }
            let open = i
            let openUTF16 = open + utf16Delta
            var j = i + 1
            while j < count {
                let c = bytes[j]
                if c == 0x60 || c == 0x0A { break }
                stepUTF16Delta(c)
                j += 1
            }
            if j >= count { break }
            if bytes[j] == 0x0A {
                i = j + 1
                continue
            }
            if j == open + 1 {
                i = j
                continue
            }
            if let parsed = parseUnits(bytes, start: open + 1, end: j) {
                let value = String(decoding: bytes[parsed.trimmedStart..<parsed.trimmedEnd], as: UTF8.self)
                let closeExclusiveUTF16 = (j + 1) + utf16Delta
                result.append(Match(
                    range: NSRange(location: openUTF16, length: closeExclusiveUTF16 - openUTF16),
                    value: value,
                    color: parsed.color
                ))
            }
            i = j + 1
        }
        return result
    }

    private static func scanUTF16(
        _ units: UnsafeBufferPointer<UInt16>,
        start: Int,
        end: Int,
        utf16BaseOffset: Int
    ) -> [Match] {
        scanUnits(
            units,
            start: start,
            end: end,
            utf16Range: { open, closeExclusive in
                NSRange(location: utf16BaseOffset + open, length: closeExclusive - open)
            },
            makeString: { s, e in
                String(decoding: units[s..<e], as: UTF16.self)
            }
        )
    }

    private static func scanUnits<Unit: FixedWidthInteger & UnsignedInteger>(
        _ units: UnsafeBufferPointer<Unit>,
        start: Int,
        end: Int,
        utf16Range: (Int, Int) -> NSRange,
        makeString: (Int, Int) -> String
    ) -> [Match] {
        var result: [Match] = []
        var i = start
        while i < end {
            guard units[i] == 0x60 else { // '`'
                i += 1
                continue
            }
            let open = i
            var j = i + 1
            while j < end && units[j] != 0x60 && units[j] != 0x0A {
                j += 1
            }
            if j >= end { break }
            if units[j] == 0x0A {
                i = j + 1
                continue
            }
            if j == open + 1 {
                // Empty ``: the second backtick may open the next span.
                i = j
                continue
            }
            if let parsed = parseUnits(units, start: open + 1, end: j) {
                let value = makeString(parsed.trimmedStart, parsed.trimmedEnd)
                result.append(Match(
                    range: utf16Range(open, j + 1),
                    value: value,
                    color: parsed.color
                ))
            }
            i = j + 1
        }
        return result
    }

    // MARK: - Parsers

    private struct ParsedColor {
        let trimmedStart: Int
        let trimmedEnd: Int
        let color: NSColor
    }

    private static func parseUnits<Unit: FixedWidthInteger & UnsignedInteger>(
        _ units: UnsafeBufferPointer<Unit>,
        start: Int,
        end: Int
    ) -> ParsedColor? {
        var s = start
        var e = end
        while s < e && (units[s] == 0x20 || units[s] == 0x09) { s += 1 }
        while e > s && (units[e - 1] == 0x20 || units[e - 1] == 0x09) { e -= 1 }
        guard s < e else { return nil }

        let first = units[s]
        let color: NSColor?
        switch first {
        case 0x23: // '#'
            color = parseHex(units, start: s + 1, end: e)
        case 0x72, 0x52: // 'r', 'R'
            guard hasASCIIPrefix("rgb", in: units, start: s, end: e) else { return nil }
            color = parseRGB(units, start: s, end: e)
        case 0x6F, 0x4F: // 'o', 'O'
            guard hasASCIIPrefix("oklch", in: units, start: s, end: e) else { return nil }
            color = parseOKLCH(units, start: s, end: e)
        case 0x63, 0x43: // 'c', 'C'
            guard hasASCIIPrefix("cmyk", in: units, start: s, end: e) else { return nil }
            color = parseCMYK(units, start: s, end: e)
        default:
            return nil
        }
        guard let color else { return nil }
        return ParsedColor(trimmedStart: s, trimmedEnd: e, color: color)
    }

    @inline(__always)
    private static func asciiLower<Unit: FixedWidthInteger & UnsignedInteger>(_ u: Unit) -> UInt8 {
        if u >= 0x41 && u <= 0x5A { return UInt8(u + 0x20) }
        return u < 0x80 ? UInt8(u) : 0
    }

    private static func hasASCIIPrefix<Unit: FixedWidthInteger & UnsignedInteger>(
        _ prefix: StaticString,
        in units: UnsafeBufferPointer<Unit>,
        start: Int,
        end: Int
    ) -> Bool {
        let len = prefix.utf8CodeUnitCount
        guard end - start >= len else { return false }
        return prefix.withUTF8Buffer { pref in
            for idx in 0..<len where asciiLower(units[start + idx]) != pref[idx] {
                return false
            }
            return true
        }
    }

    @inline(__always)
    private static func hexNibble<Unit: FixedWidthInteger & UnsignedInteger>(_ u: Unit) -> Int? {
        if u >= 0x30 && u <= 0x39 { return Int(u - 0x30) }        // '0'...'9'
        if u >= 0x41 && u <= 0x46 { return Int(u - 0x41 + 10) }   // 'A'...'F'
        if u >= 0x61 && u <= 0x66 { return Int(u - 0x61 + 10) }   // 'a'...'f'
        return nil
    }

    private static func parseHex<Unit: FixedWidthInteger & UnsignedInteger>(
        _ units: UnsafeBufferPointer<Unit>,
        start: Int,
        end: Int
    ) -> NSColor? {
        let len = end - start
        switch len {
        case 3:
            guard let r = hexNibble(units[start]),
                  let g = hexNibble(units[start + 1]),
                  let b = hexNibble(units[start + 2]) else { return nil }
            return NSColor(
                srgbRed: CGFloat(r * 17) / 255,
                green: CGFloat(g * 17) / 255,
                blue: CGFloat(b * 17) / 255,
                alpha: 1
            )
        case 4:
            guard let r = hexNibble(units[start]),
                  let g = hexNibble(units[start + 1]),
                  let b = hexNibble(units[start + 2]),
                  let a = hexNibble(units[start + 3]) else { return nil }
            return NSColor(
                srgbRed: CGFloat(r * 17) / 255,
                green: CGFloat(g * 17) / 255,
                blue: CGFloat(b * 17) / 255,
                alpha: CGFloat(a * 17) / 255
            )
        case 6:
            guard let r0 = hexNibble(units[start]), let r1 = hexNibble(units[start + 1]),
                  let g0 = hexNibble(units[start + 2]), let g1 = hexNibble(units[start + 3]),
                  let b0 = hexNibble(units[start + 4]), let b1 = hexNibble(units[start + 5]) else {
                return nil
            }
            return NSColor(
                srgbRed: CGFloat((r0 << 4) | r1) / 255,
                green: CGFloat((g0 << 4) | g1) / 255,
                blue: CGFloat((b0 << 4) | b1) / 255,
                alpha: 1
            )
        case 8:
            guard let r0 = hexNibble(units[start]), let r1 = hexNibble(units[start + 1]),
                  let g0 = hexNibble(units[start + 2]), let g1 = hexNibble(units[start + 3]),
                  let b0 = hexNibble(units[start + 4]), let b1 = hexNibble(units[start + 5]),
                  let a0 = hexNibble(units[start + 6]), let a1 = hexNibble(units[start + 7]) else {
                return nil
            }
            return NSColor(
                srgbRed: CGFloat((r0 << 4) | r1) / 255,
                green: CGFloat((g0 << 4) | g1) / 255,
                blue: CGFloat((b0 << 4) | b1) / 255,
                alpha: CGFloat((a0 << 4) | a1) / 255
            )
        default:
            return nil
        }
    }

    private struct ArgList {
        var count = 0
        var s0 = 0, e0 = 0
        var s1 = 0, e1 = 0
        var s2 = 0, e2 = 0
        var s3 = 0, e3 = 0

        mutating func append(_ start: Int, _ end: Int) {
            switch count {
            case 0: s0 = start; e0 = end
            case 1: s1 = start; e1 = end
            case 2: s2 = start; e2 = end
            case 3: s3 = start; e3 = end
            default: break
            }
            count += 1
        }
    }

    /// Extracts comma/space/slash-separated argument slices inside `name(...)`
    /// without heap allocations.
    private static func parseArgs<Unit: FixedWidthInteger & UnsignedInteger>(
        _ units: UnsafeBufferPointer<Unit>,
        start: Int,
        end: Int
    ) -> ArgList? {
        var open = -1
        for i in start..<end where units[i] == 0x28 { // '('
            open = i
            break
        }
        guard open >= 0 else { return nil }
        var close = -1
        var k = end - 1
        while k > open {
            if units[k] == 0x29 { // ')'
                close = k
                break
            }
            k -= 1
        }
        guard close > open else { return nil }

        var list = ArgList()
        var i = open + 1
        while i < close {
            while i < close {
                let u = units[i]
                if u == 0x2C || u == 0x20 || u == 0x2F || u == 0x09 { // ',', ' ', '/', '\t'
                    i += 1
                } else {
                    break
                }
            }
            guard i < close else { break }
            let tokenStart = i
            while i < close {
                let u = units[i]
                if u == 0x2C || u == 0x20 || u == 0x2F || u == 0x09 {
                    break
                }
                i += 1
            }
            if i > tokenStart {
                list.append(tokenStart, i)
            }
        }
        return list
    }

    /// Parses an ASCII floating-point number directly from code units with zero
    /// allocations (falling back to Foundation/stdlib only for exponent forms).
    private static func parseDouble<Unit: FixedWidthInteger & UnsignedInteger>(
        _ units: UnsafeBufferPointer<Unit>,
        start: Int,
        end: Int
    ) -> Double? {
        guard start < end else { return nil }
        var i = start
        var negative = false
        if units[i] == 0x2D { // '-'
            negative = true
            i += 1
        } else if units[i] == 0x2B { // '+'
            i += 1
        }
        guard i < end else { return nil }

        var intPart: Double = 0
        var hasDigits = false
        while i < end {
            let u = units[i]
            if u >= 0x30 && u <= 0x39 {
                intPart = intPart * 10 + Double(u - 0x30)
                hasDigits = true
                i += 1
            } else {
                break
            }
        }
        var fracPart: Double = 0
        var fracScale: Double = 1
        if i < end && units[i] == 0x2E { // '.'
            i += 1
            while i < end {
                let u = units[i]
                if u >= 0x30 && u <= 0x39 {
                    fracPart = fracPart * 10 + Double(u - 0x30)
                    fracScale *= 10
                    hasDigits = true
                    i += 1
                } else {
                    break
                }
            }
        }
        if i < end {
            if units[i] == 0x65 || units[i] == 0x45 { // 'e' / 'E' scientific notation
                var bytes: [UInt8] = []
                bytes.reserveCapacity(end - start)
                for j in start..<end {
                    let u = units[j]
                    guard u < 0x80 else { return nil }
                    bytes.append(UInt8(u))
                }
                return Double(String(decoding: bytes, as: UTF8.self))
            }
            return nil
        }
        guard hasDigits else { return nil }
        let value = intPart + (fracPart / fracScale)
        return negative ? -value : value
    }

    @inline(__always)
    private static func clamp(_ x: CGFloat) -> CGFloat { min(1, max(0, x)) }

    private static func parseRGB<Unit: FixedWidthInteger & UnsignedInteger>(
        _ units: UnsafeBufferPointer<Unit>,
        start: Int,
        end: Int
    ) -> NSColor? {
        guard let parts = parseArgs(units, start: start, end: end), parts.count >= 3 else { return nil }
        func chan(_ s: Int, _ e: Int) -> CGFloat? {
            if e > s && units[e - 1] == 0x25 { // '%'
                return parseDouble(units, start: s, end: e - 1).map { CGFloat($0 / 100) }
            }
            return parseDouble(units, start: s, end: e).map { CGFloat($0 / 255) }
        }
        guard let r = chan(parts.s0, parts.e0),
              let g = chan(parts.s1, parts.e1),
              let b = chan(parts.s2, parts.e2) else { return nil }
        var a: CGFloat = 1
        if parts.count >= 4 {
            if parts.e3 > parts.s3 && units[parts.e3 - 1] == 0x25 {
                a = CGFloat((parseDouble(units, start: parts.s3, end: parts.e3 - 1) ?? 100) / 100)
            } else {
                a = CGFloat(parseDouble(units, start: parts.s3, end: parts.e3) ?? 1)
            }
        }
        return NSColor(srgbRed: clamp(r), green: clamp(g), blue: clamp(b), alpha: clamp(a))
    }

    private static func parseCMYK<Unit: FixedWidthInteger & UnsignedInteger>(
        _ units: UnsafeBufferPointer<Unit>,
        start: Int,
        end: Int
    ) -> NSColor? {
        guard let parts = parseArgs(units, start: start, end: end), parts.count == 4 else { return nil }
        func pct(_ s: Int, _ e: Int) -> CGFloat? {
            let trimmedEnd = (e > s && units[e - 1] == 0x25) ? e - 1 : e
            return parseDouble(units, start: s, end: trimmedEnd).map { CGFloat($0 / 100) }
        }
        guard let c = pct(parts.s0, parts.e0),
              let m = pct(parts.s1, parts.e1),
              let y = pct(parts.s2, parts.e2),
              let k = pct(parts.s3, parts.e3) else { return nil }
        return NSColor(
            srgbRed: clamp((1 - c) * (1 - k)),
            green: clamp((1 - m) * (1 - k)),
            blue: clamp((1 - y) * (1 - k)),
            alpha: 1
        )
    }

    private static func parseOKLCH<Unit: FixedWidthInteger & UnsignedInteger>(
        _ units: UnsafeBufferPointer<Unit>,
        start: Int,
        end: Int
    ) -> NSColor? {
        guard let parts = parseArgs(units, start: start, end: end), parts.count >= 3 else { return nil }
        func num(_ s: Int, _ e: Int) -> Double? {
            var trimmedEnd = e
            if trimmedEnd - s >= 3,
               units[trimmedEnd - 3] == 0x64, // 'd'
               units[trimmedEnd - 2] == 0x65, // 'e'
               units[trimmedEnd - 1] == 0x67 { // 'g'
                trimmedEnd -= 3
            }
            if trimmedEnd > s && units[trimmedEnd - 1] == 0x25 { // '%'
                return parseDouble(units, start: s, end: trimmedEnd - 1).map { $0 / 100 }
            }
            return parseDouble(units, start: s, end: trimmedEnd)
        }
        guard var L = num(parts.s0, parts.e0),
              let C = num(parts.s1, parts.e1),
              let H = num(parts.s2, parts.e2) else { return nil }
        if L > 1 { L /= 100 }   // accept "86.8" as well as "86.8%"
        let alpha = parts.count >= 4 ? CGFloat(num(parts.s3, parts.e3) ?? 1) : 1

        // OKLCH -> OKLab -> linear sRGB -> gamma-encoded sRGB.
        let hr = H * .pi / 180
        let a = C * cos(hr), b = C * sin(hr)
        let l_ = L + 0.3963377774 * a + 0.2158037573 * b
        let m_ = L - 0.1055613458 * a - 0.0638541728 * b
        let s_ = L - 0.0894841775 * a - 1.2914855480 * b
        let l = l_ * l_ * l_, m = m_ * m_ * m_, sc = s_ * s_ * s_
        func gamma(_ c: Double) -> Double {
            let x = max(0, c)
            return x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
        }
        let r = gamma(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * sc)
        let g = gamma(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * sc)
        let bl = gamma(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * sc)
        return NSColor(
            srgbRed: clamp(CGFloat(r)),
            green: clamp(CGFloat(g)),
            blue: clamp(CGFloat(bl)),
            alpha: clamp(alpha)
        )
    }
}
