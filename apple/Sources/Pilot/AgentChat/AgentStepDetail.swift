import Darwin

/// Raw, bounded per-step payloads kept beside the transcript, keyed
/// "<session>/<item>". Evicted (LRU, oldest settled first) over the pane budget.
struct AgentStepDetail: Equatable, Sendable {
    var rawInput: ACPBoundedJSON?
    var rawOutput: ACPBoundedJSON?
    var blocks: [ACPToolContent] = []
    var terminalOutput = ""
    var evicted = false
}

/// Typed lifecycle events the transcript emits as it applies updates. Keys
/// are namespaced "<session>/<item>".
enum AgentActivityEvent: Equatable, Sendable {
    case stepStart(key: String)
    case stepEnd(key: String)
    case stepFail(key: String, summary: String?)
    case agentSpawn(childSessionID: String, parentKey: String?)
    case agentEnd(childSessionID: String, lifecycle: String)
    case reasoningDelta(key: String)
    case reasoningEnd(key: String)
}

// MARK: - Zero-Allocation UTF-8 Rule Scanners

enum AgentRedactionUTF8 {
    private enum TokenBodySet { case alnum, alnumUnderscore, alnumDashUnderscore }
    private struct ValueEdit { var replaceStart: Int; var replaceEnd: Int; var cursorEnd: Int }

    static func apply(_ kind: AgentRedactionPolicy.Rule.FastKind, to bytes: [UInt8]) -> [UInt8]? {
        bytes.withUnsafeBufferPointer { apply(kind, base: $0.baseAddress, byteCount: $0.count) }
    }

    static func apply(_ kind: AgentRedactionPolicy.Rule.FastKind, base: UnsafePointer<UInt8>?, byteCount: Int) -> [UInt8]? {
        guard let base, byteCount > 0 else { return nil }
        let len = byteCount
        switch kind {
        case .authorizationHeader: return scanAuthorizationHeader(base, count: len)
        case .cookieHeader: return scanCookieHeader(base, count: len)
        case .bearerToken: return scanBearerToken(base, count: len)
        case .urlCredentials: return scanURLCredentials(base, count: len)
        case .puttyPrivateLines: return scanPuttyPrivateLines(base, count: len)
        case .anthropic: return scanPrefixedLiteral(base, count: len, prefix: [115, 107, 45, 97, 110, 116, 45], minBody: 20, maxBody: 512, bodySet: .alnumDashUnderscore, trailingWordBoundary: false)
        case .openai: return scanPrefixedOpenAI(base, count: len)
        case .github: return scanPrefixedGitHub(base, count: len)
        case .githubPat: return scanPrefixedLiteral(base, count: len, prefix: [103, 105, 116, 104, 117, 98, 95, 112, 97, 116, 95], minBody: 20, maxBody: 255, bodySet: .alnumUnderscore, trailingWordBoundary: false)
        case .slack: return scanPrefixedSlack(base, count: len)
        case .aws: return scanPrefixedAWS(base, count: len)
        case .google: return scanPrefixedLiteral(base, count: len, prefix: [65, 73, 122, 97], minBody: 35, maxBody: 35, bodySet: .alnumDashUnderscore, trailingWordBoundary: false)
        case .gitlab: return scanPrefixedLiteral(base, count: len, prefix: [103, 108, 112, 97, 116, 45], minBody: 20, maxBody: 255, bodySet: .alnumDashUnderscore, trailingWordBoundary: false)
        case .npm: return scanPrefixedLiteral(base, count: len, prefix: [110, 112, 109, 95], minBody: 36, maxBody: 36, bodySet: .alnum, trailingWordBoundary: true)
        case .stripe: return scanPrefixedStripe(base, count: len)
        case .jwt: return scanPrefixedJWT(base, count: len)
        case .keyedValue: return scanKeyedValue(base, count: len)
        case .cliFlagValue: return scanCLIFlagValue(base, count: len)
        }
    }

    @inline(__always)
    static func findByte(_ base: UnsafePointer<UInt8>, byte: Int32, from start: Int, count: Int) -> Int? {
        guard start < count, let found = memchr(base + start, byte, count - start) else { return nil }
        return UnsafeRawPointer(base).distance(to: found)
    }

    @inline(__always)
    private static func emit(into out: inout [UInt8], hasOut: inout Bool, cursor: inout Int,
                             base: UnsafePointer<UInt8>, count: Int, start: Int, end: Int) {
        if !hasOut {
            out.reserveCapacity(count)
            hasOut = true
        }
        if start > cursor { out.append(contentsOf: UnsafeBufferPointer(start: base + cursor, count: start - cursor)) }
        out.append(contentsOf: AgentRedactionPolicy.maskUTF8)
        cursor = end
    }

    @inline(__always)
    private static func finish(_ out: inout [UInt8], hasOut: Bool, cursor: Int, base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        guard hasOut else { return nil }
        if count > cursor { out.append(contentsOf: UnsafeBufferPointer(start: base + cursor, count: count - cursor)) }
        return out
    }

    @inline(__always)
    private static func hasSWARByte(_ word: UInt64, _ repeatedByte: UInt64) -> Bool {
        let v = word ^ repeatedByte
        return ((v &- 0x0101_0101_0101_0101) & ~v & 0x8080_8080_8080_8080) != 0
    }

    @inline(__always)
    private static func findCaseInsensitiveByte(_ base: UnsafePointer<UInt8>, lower: UInt8, from start: Int, count: Int) -> Int? {
        let mask = UInt64(lower) &* 0x0101_0101_0101_0101
        var i = start
        let raw = UnsafeRawPointer(base)
        while i + 8 <= count {
            let word = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self) | 0x2020_2020_2020_2020
            if hasSWARByte(word, mask) {
                for j in i..<(i + 8) where (base[j] | 0x20) == lower { return j }
            }
            i &+= 8
        }
        while i < count {
            if (base[i] | 0x20) == lower { return i }
            i &+= 1
        }
        return nil
    }

    @inline(__always)
    private static func findColonOrEquals(_ base: UnsafePointer<UInt8>, from start: Int, count: Int) -> Int? {
        var i = start
        let raw = UnsafeRawPointer(base)
        while i + 8 <= count {
            let word = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
            if hasSWARByte(word, 0x3A3A_3A3A_3A3A_3A3A) || hasSWARByte(word, 0x3D3D_3D3D_3D3D_3D3D) {
                for j in i..<(i + 8) {
                    let b = base[j]
                    if b == 0x3A || b == 0x3D { return j }
                }
            }
            i &+= 8
        }
        while i < count {
            let b = base[i]
            if b == 0x3A || b == 0x3D { return i }
            i &+= 1
        }
        return nil
    }

    // MARK: Headers, URLs, PuTTY

    private static func scanAuthorizationHeader(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 7
        // Anchor on 'z'/'Z' (index 7 of "authorization") — ultra-rare in logs!
        while search + 7 <= count, let zPos = findCaseInsensitiveByte(base, lower: 122, from: search, count: count) {
            search = zPos + 1
            let authStart = zPos - 7
            guard authStart >= 0, authStart + 14 <= count,
                  matchesASCIIFolded(base, at: authStart, literal: authWord) else { continue }
            var matchStart = authStart
            if authStart >= 6, matchesASCIIFolded(base, at: authStart - 6, literal: proxyDashWord),
               authStart - 6 >= cursor, isWordBoundaryBefore(base, at: authStart - 6) {
                matchStart = authStart - 6
            } else if authStart >= cursor, isWordBoundaryBefore(base, at: authStart) {
                matchStart = authStart
            } else { continue }

            var pos = authStart + 13
            if pos < count, base[pos] == 0x5C { pos += 1 }
            if pos < count, base[pos] == 0x22 || base[pos] == 0x27 { pos += 1 }
            pos = skipHorizontalSpaces(base, from: pos, count: count, max: 8)
            guard pos < count, base[pos] == 0x3A || base[pos] == 0x3D else { continue }
            pos = skipHorizontalSpaces(base, from: pos + 1, count: count, max: 8)
            if pos < count, base[pos] == 0x5C { pos += 1 }
            if pos < count, base[pos] == 0x22 || base[pos] == 0x27 { pos += 1 }

            var valStart = pos
            if let schemeLen = matchAuthScheme(base, at: pos, count: count) {
                let afterScheme = pos + schemeLen
                let afterSpaces = skipHorizontalSpaces(base, from: afterScheme, count: count, max: 8)
                if afterSpaces > afterScheme, afterSpaces < count, isAuthValueStart(base, at: afterSpaces, count: count) {
                    valStart = afterSpaces
                }
            }
            let valEnd = scanBounded(base, from: valStart, count: count, maxUTF16: 8_192, stopOnUnicodeSpace: true) {
                isASCIIWhitespace($0) || $0 == 0x22 || $0 == 0x27 || $0 == 0x5C || $0 == 0x2C || $0 == 0x3B || $0 == 0x7D
            }
            guard valEnd > valStart, !containsBullet(base, start: matchStart, end: valEnd) else { continue }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: valStart, end: valEnd)
            search = max(search, valEnd + 7)
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanCookieHeader(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 3
        // Anchor on 'k'/'K' (index 3 of "cookie") — rare in logs!
        while search + 4 <= count, let kPos = findCaseInsensitiveByte(base, lower: 107, from: search, count: count) {
            search = kPos + 1
            let cookieStart = kPos - 3
            guard cookieStart >= 0, cookieStart + 7 <= count,
                  matchesASCIIFolded(base, at: cookieStart, literal: cookieWord) else { continue }
            var matchStart = cookieStart
            if cookieStart >= 4, matchesASCIIFolded(base, at: cookieStart - 4, literal: setDashWord),
               cookieStart - 4 >= cursor, isWordBoundaryBefore(base, at: cookieStart - 4) {
                matchStart = cookieStart - 4
            } else if cookieStart >= cursor, isWordBoundaryBefore(base, at: cookieStart) {
                matchStart = cookieStart
            } else { continue }

            var pos = cookieStart + 6
            if pos < count, base[pos] == 0x5C { pos += 1 }
            if pos < count, base[pos] == 0x22 || base[pos] == 0x27 { pos += 1 }
            pos = skipHorizontalSpaces(base, from: pos, count: count, max: 8)
            guard pos < count, base[pos] == 0x3A else { continue }
            pos = skipHorizontalSpaces(base, from: pos + 1, count: count, max: 8)
            if pos < count {
                if base[pos] == 0x5C, pos + 1 < count, base[pos + 1] == 0x22 || base[pos + 1] == 0x27 {
                    pos += 2
                } else if base[pos] == 0x22 || base[pos] == 0x27 {
                    pos += 1
                }
            }
            let valStart = pos
            let valEnd = scanBounded(base, from: valStart, count: count, maxUTF16: 8_192, stopOnUnicodeSpace: false) {
                $0 == 0x0D || $0 == 0x0A || $0 == 0x22 || $0 == 0x27 || $0 == 0x5C
            }
            guard valEnd > valStart, !containsBullet(base, start: matchStart, end: valEnd) else { continue }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: valStart, end: valEnd)
            search = max(search, valEnd + 3)
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanBearerToken(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 0
        while search + 23 <= count, let idx = findCaseInsensitiveByte(base, lower: 98, from: search, count: count) {
            search = idx + 1
            guard idx + 23 <= count, idx >= cursor,
                  matchesASCIIFolded(base, at: idx, literal: bearerWord),
                  isWordBoundaryBefore(base, at: idx) else { continue }
            let afterBearer = idx + 6
            let valStart = skipHorizontalSpaces(base, from: afterBearer, count: count, max: 8)
            guard valStart > afterBearer else { search = afterBearer; continue }
            var valEnd = valStart
            let limit = min(count, valStart + 4_096)
            while valEnd < limit, isBearerTokenByte(base[valEnd]) { valEnd &+= 1 }
            guard valEnd - valStart >= 16 else { search = afterBearer; continue }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: valStart, end: valEnd)
            search = valEnd
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanURLCredentials(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        guard memchr(base, 0x40, count) != nil else { return nil }
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 0
        while search + 4 < count, let colon = findByte(base, byte: 0x3A, from: search, count: count) {
            search = colon + 1
            guard colon + 2 < count, base[colon + 1] == 0x2F, base[colon + 2] == 0x2F else { continue }
            let minStart = max(cursor, colon - 33)
            var walk = colon
            while walk > minStart, isURLSchemeRestByte(base[walk - 1]) { walk -= 1 }
            var matchStart: Int?
            var candidate = walk
            while candidate <= colon - 2 {
                let c = base[candidate]
                let isLetter = (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
                if isLetter, isWordBoundaryBefore(base, at: candidate) {
                    matchStart = candidate; break
                }
                candidate += 1
            }
            guard let matchStart else { continue }
            let userEnd = scanBounded(base, from: colon + 3, count: count, maxUTF16: 256, stopOnUnicodeSpace: true) {
                isASCIIWhitespace($0) || $0 == 0x3A || $0 == 0x2F || $0 == 0x40 || $0 == 0x22 || $0 == 0x27 || $0 == 0x3C || $0 == 0x3E
            }
            guard userEnd < count, base[userEnd] == 0x3A else { continue }
            let passStart = userEnd + 1
            let passEnd = scanBounded(base, from: passStart, count: count, maxUTF16: 1_024, stopOnUnicodeSpace: true) {
                isASCIIWhitespace($0) || $0 == 0x40 || $0 == 0x2F || $0 == 0x22 || $0 == 0x27 || $0 == 0x3C || $0 == 0x3E
            }
            guard passEnd > passStart, passEnd < count, base[passEnd] == 0x40,
                  !containsBullet(base, start: matchStart, end: passEnd) else { continue }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: passStart, end: passEnd)
            search = passEnd
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanPuttyPrivateLines(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 0
        while search + 16 < count, let pos = findByte(base, byte: 0x50, from: search, count: count) {
            search = pos + 1
            guard pos >= cursor, pos + 14 < count, matchesExact(base, at: pos, literal: puttyHeaderBytes) else { continue }
            var p = skipHorizontalSpaces(base, from: pos + 14, count: count, max: 8)
            let digitsStart = p
            while p < count, p - digitsStart < 4, base[p] >= 48 && base[p] <= 57 { p += 1 }
            guard p > digitsStart else { continue }
            if p < count, base[p] == 0x0D { p += 1 }
            guard p < count, base[p] == 0x0A else { continue }
            let bodyStart = p + 1
            guard let firstLineEnd = scanBase64Line(base, from: bodyStart, count: count) else { continue }
            var bodyEnd = firstLineEnd
            var extraLines = 0
            while extraLines < 511 {
                var nextStart = bodyEnd
                if nextStart < count, base[nextStart] == 0x0D { nextStart += 1 }
                guard nextStart < count, base[nextStart] == 0x0A,
                      let nextEnd = scanBase64Line(base, from: nextStart + 1, count: count) else { break }
                bodyEnd = nextEnd
                extraLines += 1
            }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: bodyStart, end: bodyEnd)
            search = bodyEnd
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanBase64Line(_ base: UnsafePointer<UInt8>, from start: Int, count: Int) -> Int? {
        var p = start
        let limit = min(count, start + 128)
        while p < limit {
            let b = base[p]
            if isASCIIAlnum(b) || b == 43 || b == 47 || b == 61 { p += 1 } else { break }
        }
        guard p > start else { return nil }
        if p == count || base[p] == 0x0A || (base[p] == 0x0D && p + 1 < count && base[p + 1] == 0x0A) { return p }
        return nil
    }

    // MARK: Prefixed Tokens

    private static func scanPrefixedOpenAI(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 0
        while search + 23 <= count, let pos = findByte(base, byte: 0x73, from: search, count: count) {
            search = pos + 1
            guard pos >= cursor, pos + 23 <= count, base[pos + 1] == 0x6B, base[pos + 2] == 0x2D,
                  isWordBoundaryBefore(base, at: pos) else { continue }
            var end = pos + 3
            let lookLimit = min(count, pos + 3 + 513)
            var hasDigit = false
            while end < lookLimit, matchesBodySet(base[end], .alnumDashUnderscore) {
                if base[end] >= 48 && base[end] <= 57 { hasDigit = true }
                end &+= 1
            }
            let bodyLen = min(end - (pos + 3), 512)
            guard bodyLen >= 20, hasDigit else {
                if !hasDigit, end - (pos + 3) < 513 { search = end }
                continue
            }
            let matchEnd = pos + 3 + bodyLen
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: pos + 4, end: matchEnd)
            search = matchEnd
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanPrefixedGitHub(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 0
        while search + 24 <= count, let pos = findByte(base, byte: 0x67, from: search, count: count) {
            search = pos + 1
            guard pos >= cursor, pos + 24 <= count, base[pos + 1] == 0x68, base[pos + 3] == 0x5F else { continue }
            let kind = base[pos + 2]
            guard kind == 112 || kind == 111 || kind == 115 || kind == 117 || kind == 114,
                  isWordBoundaryBefore(base, at: pos) else { continue }
            var end = pos + 4
            let limit = min(count, pos + 4 + 255)
            while end < limit, isASCIIAlnum(base[end]) { end &+= 1 }
            guard end - (pos + 4) >= 20 else { continue }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: pos + 4, end: end)
            search = end
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanPrefixedSlack(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 0
        while search + 15 <= count, let pos = findByte(base, byte: 0x78, from: search, count: count) {
            search = pos + 1
            guard pos >= cursor, pos + 15 <= count, base[pos + 1] == 0x6F, base[pos + 2] == 0x78, base[pos + 4] == 0x2D else { continue }
            let kind = base[pos + 3]
            guard kind == 97 || kind == 98 || kind == 112 || kind == 114 || kind == 115,
                  isWordBoundaryBefore(base, at: pos) else { continue }
            var end = pos + 5
            let limit = min(count, pos + 5 + 255)
            while end < limit, isASCIIAlnum(base[end]) || base[end] == 45 { end &+= 1 }
            guard end - (pos + 5) >= 10 else { continue }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: end - pos >= 16 ? pos + 4 : pos, end: end)
            search = end
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanPrefixedAWS(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 0
        while search + 20 <= count, let pos = findByte(base, byte: 0x41, from: search, count: count) {
            search = pos + 1
            guard pos >= cursor, pos + 20 <= count, base[pos + 2] == 0x49, base[pos + 3] == 0x41,
                  base[pos + 1] == 0x4B || base[pos + 1] == 0x53,
                  isWordBoundaryBefore(base, at: pos), isWordBoundaryAfter(base, at: pos + 20, count: count) else { continue }
            var ok = true
            for i in (pos + 4)..<(pos + 20) {
                let b = base[i]
                if !((b >= 48 && b <= 57) || (b >= 65 && b <= 90)) { ok = false; break }
            }
            guard ok else { continue }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: pos + 4, end: pos + 20)
            search = pos + 20
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanPrefixedStripe(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 0
        while search + 24 <= count, let under = findByte(base, byte: 0x5F, from: search, count: count) {
            search = under + 1
            guard under >= 2 else { continue }
            let pos = under - 2
            guard pos >= cursor, pos + 24 <= count, base[pos + 1] == 0x6B,
                  base[pos] == 0x73 || base[pos] == 0x72, base[pos + 7] == 0x5F else { continue }
            let isLive = base[pos + 3] == 108 && base[pos + 4] == 105 && base[pos + 5] == 118 && base[pos + 6] == 101
            let isTest = base[pos + 3] == 116 && base[pos + 4] == 101 && base[pos + 5] == 115 && base[pos + 6] == 116
            guard isLive || isTest, isWordBoundaryBefore(base, at: pos) else { continue }
            var end = pos + 8
            let limit = min(count, pos + 8 + 255)
            while end < limit, isASCIIAlnum(base[end]) { end &+= 1 }
            guard end - (pos + 8) >= 16 else { continue }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: pos + 4, end: end)
            search = end
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanPrefixedJWT(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 0
        while search + 32 <= count, let pos = findByte(base, byte: 0x65, from: search, count: count) {
            search = pos + 1
            guard pos >= cursor, pos + 32 <= count, base[pos + 1] == 0x79, base[pos + 2] == 0x4A,
                  isWordBoundaryBefore(base, at: pos) else { continue }
            var p = pos + 3
            let lim1 = min(count, p + 4_096)
            while p < lim1, matchesBodySet(base[p], .alnumDashUnderscore) { p &+= 1 }
            let seg1Len = p - (pos + 3)
            guard seg1Len >= 7, p < count, base[p] == 0x2E else {
                let endedNonDot = p == count || base[p] != 0x2E
                if seg1Len < 4_096, endedNonDot { search = p }
                continue
            }
            p += 1
            let s2Start = p
            let lim2 = min(count, p + 4_096)
            while p < lim2, matchesBodySet(base[p], .alnumDashUnderscore) { p &+= 1 }
            guard p - s2Start >= 10, p < count, base[p] == 0x2E else { continue }
            p += 1
            let s3Start = p
            let lim3 = min(count, p + 4_096)
            while p < lim3, matchesBodySet(base[p], .alnumDashUnderscore) { p &+= 1 }
            guard p - s3Start >= 10 else { continue }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: pos + 4, end: p)
            search = p
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    private static func scanPrefixedLiteral(
        _ base: UnsafePointer<UInt8>, count: Int, prefix: [UInt8], minBody: Int, maxBody: Int,
        bodySet: TokenBodySet, trailingWordBoundary: Bool
    ) -> [UInt8]? {
        let pLen = prefix.count
        let minTotal = pLen + minBody
        let lead = Int32(prefix[0])
        var out: [UInt8] = []; var hasOut = false; var cursor = 0; var search = 0
        while search + minTotal <= count, let pos = findByte(base, byte: lead, from: search, count: count) {
            search = pos + 1
            guard pos >= cursor, pos + minTotal <= count,
                  matchesExact(base, at: pos, literal: prefix), isWordBoundaryBefore(base, at: pos) else { continue }
            var end = pos + pLen
            let limit = min(count, end + maxBody)
            while end < limit, matchesBodySet(base[end], bodySet) { end &+= 1 }
            guard end - (pos + pLen) >= minBody else { continue }
            if trailingWordBoundary, !isWordBoundaryAfter(base, at: end, count: count) { continue }
            emit(into: &out, hasOut: &hasOut, cursor: &cursor, base: base, count: count, start: end - pos >= 16 ? pos + 4 : pos, end: end)
            search = end
        }
        return finish(&out, hasOut: hasOut, cursor: cursor, base: base, count: count)
    }

    // MARK: Keyed Values & CLI Flags

    private static func scanKeyedValue(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var copyCursor = 0; var minMatchStart = 0; var search = 1
        while let sepPos = findColonOrEquals(base, from: search, count: count) {
            search = sepPos + 1
            var p = sepPos
            var spaces = 0
            while p > 0, spaces < 8, base[p - 1] == 0x20 || base[p - 1] == 0x09 { p -= 1; spaces += 1 }
            if p > 0, base[p - 1] == 0x22 || base[p - 1] == 0x27 { p -= 1 }
            if p > 0, base[p - 1] == 0x5C { p -= 1 }
            let tokenEnd = p
            var tokenStart = tokenEnd
            while tokenStart > 0, isKeyTokenByte(base[tokenStart - 1]) { tokenStart -= 1 }
            let tokenLen = tokenEnd - tokenStart
            guard tokenLen >= 4, tokenLen <= 4_096, tokenStart >= minMatchStart,
                  secretKeyEndsBytes(base, start: tokenStart, end: tokenEnd, flag: false) else { continue }
            let valStart = skipHorizontalSpaces(base, from: sepPos + 1, count: count, max: 8)
            guard valStart < count else { continue }
            if let edit = matchKeyedValueSpan(base, count: count, tokenStart: tokenStart, valStart: valStart, isFlag: false) {
                emit(into: &out, hasOut: &hasOut, cursor: &copyCursor, base: base, count: count, start: edit.replaceStart, end: edit.replaceEnd)
                minMatchStart = edit.cursorEnd
                search = edit.cursorEnd
            }
        }
        return finish(&out, hasOut: hasOut, cursor: copyCursor, base: base, count: count)
    }

    private static func scanCLIFlagValue(_ base: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        var out: [UInt8] = []; var hasOut = false; var copyCursor = 0; var minMatchStart = 0; var search = 0
        while search + 6 < count, let dashPos = findByte(base, byte: 0x2D, from: search, count: count) {
            if dashPos < minMatchStart { search = minMatchStart; continue }
            if dashPos > 0, isKeyTokenByte(base[dashPos - 1]) {
                var end = dashPos + 1
                while end < count, isKeyTokenByte(base[end]) { end &+= 1 }
                search = end
                continue
            }
            var tokenEnd = dashPos + 1
            while tokenEnd < count, isKeyTokenByte(base[tokenEnd]) { tokenEnd &+= 1 }
            let runLen = tokenEnd - (dashPos + 1)
            guard runLen >= 4, runLen <= 4_096,
                  tokenEnd < count, base[tokenEnd] == 0x20 || base[tokenEnd] == 0x09,
                  secretKeyEndsBytes(base, start: dashPos, end: tokenEnd, flag: true) else { search = tokenEnd; continue }
            let valStart = skipHorizontalSpaces(base, from: tokenEnd, count: count, max: 8)
            guard valStart < count else { search = tokenEnd; continue }
            if let edit = matchKeyedValueSpan(base, count: count, tokenStart: dashPos, valStart: valStart, isFlag: true) {
                emit(into: &out, hasOut: &hasOut, cursor: &copyCursor, base: base, count: count, start: edit.replaceStart, end: edit.replaceEnd)
                minMatchStart = edit.cursorEnd
                search = edit.cursorEnd
                continue
            }
            search = tokenEnd
        }
        return finish(&out, hasOut: hasOut, cursor: copyCursor, base: base, count: count)
    }

    private static func matchKeyedValueSpan(
        _ base: UnsafePointer<UInt8>, count: Int, tokenStart: Int, valStart: Int, isFlag: Bool
    ) -> ValueEdit? {
        let lead = base[valStart]
        if isFlag {
            if lead == 0x22 {
                let contentStart = valStart + 1
                let contentEnd = scanBounded(base, from: contentStart, count: count, maxUTF16: 4_096, stopOnUnicodeSpace: false) {
                    $0 == 0x22 || $0 == 0x0D || $0 == 0x0A
                }
                if contentEnd > contentStart, contentEnd < count, base[contentEnd] == 0x22,
                   !containsBullet(base, start: tokenStart, end: contentEnd + 1) {
                    return ValueEdit(replaceStart: contentStart, replaceEnd: contentEnd, cursorEnd: contentEnd + 1)
                }
                return nil
            }
        } else if lead == 0x22 || (lead == 0x5C && valStart + 1 < count && base[valStart + 1] == 0x22) {
            let contentStart = lead == 0x5C ? valStart + 2 : valStart + 1
            let contentEnd = scanBounded(base, from: contentStart, count: count, maxUTF16: 4_096, stopOnUnicodeSpace: false) {
                $0 == 0x22 || $0 == 0x5C || $0 == 0x0D || $0 == 0x0A
            }
            if contentEnd > contentStart, !containsBullet(base, start: tokenStart, end: contentEnd) {
                return ValueEdit(replaceStart: contentStart, replaceEnd: contentEnd, cursorEnd: contentEnd)
            }
            return nil
        }
        if lead == 0x27 {
            let contentStart = valStart + 1
            let contentEnd = scanBounded(base, from: contentStart, count: count, maxUTF16: 4_096, stopOnUnicodeSpace: false) {
                $0 == 0x27 || $0 == 0x0D || $0 == 0x0A
            }
            if contentEnd > contentStart, contentEnd < count, base[contentEnd] == 0x27,
               !containsBullet(base, start: tokenStart, end: contentEnd + 1) {
                return ValueEdit(replaceStart: contentStart, replaceEnd: contentEnd, cursorEnd: contentEnd + 1)
            }
            return nil
        }
        if isFlag, lead == 0x2D { return nil }
        let contentEnd = scanBounded(base, from: valStart, count: count, maxUTF16: 4_096, stopOnUnicodeSpace: true) {
            isASCIIWhitespace($0) || $0 == 0x22 || $0 == 0x27 || $0 == 0x5C || $0 == 0x2C
                || $0 == 0x3B || $0 == 0x26 || $0 == 0x7D || $0 == 0x5D || $0 == 0x29 || $0 == 0x5B || $0 == 0x7B
        }
        guard contentEnd > valStart, !containsBullet(base, start: tokenStart, end: contentEnd),
              !isLiteralBytes(base, start: valStart, end: contentEnd) else { return nil }
        return ValueEdit(replaceStart: valStart, replaceEnd: contentEnd, cursorEnd: contentEnd)
    }

    // MARK: Zero-Alloc Secret Key Classifier

    static func secretKeyEndsBytes(_ base: UnsafePointer<UInt8>, start: Int, end: Int, flag: Bool) -> Bool {
        // Fast reject: unless the final byte can terminate one of the secret suffixes
        // (d/t/n/e/y/s/h), only Branch 2 (...secret[_.-]...) can match.
        let last = foldASCII(base[end - 1])
        if last != 100 && last != 116 && last != 110 && last != 101 && last != 121 && last != 115 && last != 104 {
            var hasSecretSep = false
            var p = end - 2
            var seps = 0
            while p >= start + 6 {
                let b = base[p]
                if b == 0x5F || b == 0x2E || b == 0x2D {
                    seps += 1
                    if foldASCII(base[p - 1]) == 116, endsWithASCIIFolded(base, start: start, end: p, literal: secretWord) {
                        hasSecretSep = true
                        break
                    }
                    if seps >= 4 { break }
                }
                p -= 1
            }
            if !hasSecretSep { return false }
        }
        var separators = 0
        var pos = end - 1
        while pos >= start {
            let prev: UInt8 = pos > start ? base[pos - 1] : 0
            let opens = flag ? base[pos] == 0x2D && (pos == start || prev == 0x2E) : pos == start || prev == 0x2D || prev == 0x2E
            if opens {
                if flag ? isSecretFlagBytes(base, start: pos, end: end) : isSecretKeyBytes(base, start: pos, end: end) { return true }
            }
            let b = base[pos]
            if b == 0x5F || b == 0x2E || b == 0x2D {
                separators += 1
                if separators > 14 { return false }
            }
            pos -= 1
        }
        return false
    }

    static func isSecretFlagBytes(_ base: UnsafePointer<UInt8>, start: Int, end: Int) -> Bool {
        let len = end - start
        guard len >= 5, len <= 600, base[start] == 0x2D else { return false }
        let afterDashes = (start + 1 < end && base[start + 1] == 0x2D) ? start + 2 : start + 1
        return isSecretKeyBytes(base, start: afterDashes, end: end)
    }

    static func isSecretKeyBytes(_ base: UnsafePointer<UInt8>, start: Int, end: Int) -> Bool {
        let len = end - start
        guard len >= 4, len <= 860 else { return false }
        var segIndex = 0; var segStart = start; var allPriorWithin64 = true; var validBranch2 = false; var secretIdx = -1
        var i = start
        while i <= end {
            let isEnd = i == end
            let b: UInt8 = isEnd ? 0 : base[i]
            let isSep = !isEnd && (b == 0x5F || b == 0x2E || b == 0x2D)
            if !isEnd && !isSep && !isASCIIAlnum(b) { return false }
            if isEnd || isSep {
                let segLen = i - segStart
                guard segLen > 0, segIndex <= 12 else { return false }
                if isEnd {
                    if validBranch2, segLen <= 64, (1...4).contains(segIndex - secretIdx) { return true }
                    guard allPriorWithin64, segIndex <= 8 else { return false }
                    return matchesFinalSecretSegment(base, start: segStart, end: i, segIndex: segIndex)
                }
                if validBranch2 && segLen > 64 { validBranch2 = false }
                if allPriorWithin64 && segIndex <= 8 && segLen <= 70
                    && endsWithASCIIFolded(base, start: segStart, end: i, literal: secretWord) {
                    validBranch2 = true; secretIdx = segIndex
                }
                if segLen > 64 { allPriorWithin64 = false }
                if !allPriorWithin64 && !validBranch2 { return false }
                segIndex += 1; segStart = i + 1
            }
            i &+= 1
        }
        return false
    }

    private static func matchesFinalSecretSegment(_ base: UnsafePointer<UInt8>, start: Int, end: Int, segIndex: Int) -> Bool {
        let segLen = end - start
        if segIndex == 0 && segLen == 4 && matchesASCIIFolded(base, at: start, literal: authPrefixWord) { return true }
        if segIndex >= 1 {
            if segLen == 3 && (matchesASCIIFolded(base, at: start, literal: keyWord) || matchesASCIIFolded(base, at: start, literal: pwdWord)) { return true }
            if segLen == 4 && matchesASCIIFolded(base, at: start, literal: passWord) { return true }
        }
        switch foldASCII(base[end - 1]) {
        case 100: // 'd'
            return (segLen <= 72 && endsWithASCIIFolded(base, start: start, end: end, literal: passwordWord))
                || (segLen <= 70 && endsWithASCIIFolded(base, start: start, end: end, literal: passwdWord))
        case 116: // 't'
            return segLen <= 70 && endsWithASCIIFolded(base, start: start, end: end, literal: secretWord)
        case 110: // 'n'
            return (segLen <= 69 && endsWithASCIIFolded(base, start: start, end: end, literal: tokenWord))
                || (segLen <= 77 && endsWithASCIIFolded(base, start: start, end: end, literal: authWord))
        case 101: // 'e'
            return segLen <= 70 && endsWithASCIIFolded(base, start: start, end: end, literal: cookieWord)
        case 121: // 'y'
            guard segLen >= 6, endsWithASCIIFolded(base, start: start, end: end, literal: keyWord) else { return false }
            let before = end - 3
            return (segLen <= 70 && endsWithASCIIFolded(base, start: start, end: before, literal: apiWord))
                || (segLen <= 74 && endsWithASCIIFolded(base, start: start, end: before, literal: privateWord))
                || (segLen <= 73 && endsWithASCIIFolded(base, start: start, end: before, literal: accessWord))
                || (segLen <= 73 && endsWithASCIIFolded(base, start: start, end: before, literal: secretWord))
                || (segLen <= 74 && endsWithASCIIFolded(base, start: start, end: before, literal: signingWord))
                || (segLen <= 77 && endsWithASCIIFolded(base, start: start, end: before, literal: encryptionWord))
                || (segLen <= 73 && endsWithASCIIFolded(base, start: start, end: before, literal: masterWord))
                || (segLen <= 73 && endsWithASCIIFolded(base, start: start, end: before, literal: clientWord))
        default: return false
        }
    }

    private static func isLiteralBytes(_ base: UnsafePointer<UInt8>, start: Int, end: Int) -> Bool {
        let len = end - start
        guard len > 0 else { return false }
        let lead = base[start]
        if lead == 0x24 || lead == 0x25 { return true }
        switch len {
        case 2: if matchesASCIIFolded(base, at: start, literal: noWord) { return true }
        case 3: if matchesASCIIFolded(base, at: start, literal: nilWord) || matchesASCIIFolded(base, at: start, literal: yesWord) { return true }
        case 4: if matchesASCIIFolded(base, at: start, literal: trueWord) || matchesASCIIFolded(base, at: start, literal: nullWord) || matchesASCIIFolded(base, at: start, literal: noneWord) { return true }
        case 5: if matchesASCIIFolded(base, at: start, literal: falseWord) || matchesASCIIFolded(base, at: start, literal: basicWord) || matchesASCIIFolded(base, at: start, literal: tokenWord) { return true }
        case 6: if matchesASCIIFolded(base, at: start, literal: bearerWord) || matchesASCIIFolded(base, at: start, literal: digestWord) { return true }
        case 9: if matchesASCIIFolded(base, at: start, literal: negotiateWord) { return true }
        default: break
        }
        let folded = foldASCII(lead)
        if (lead >= 48 && lead <= 57) || lead == 43 || lead == 45 || lead == 46 || folded == 105 || folded == 110 {
            return Double(String(decoding: UnsafeBufferPointer(start: base + start, count: len), as: UTF8.self)) != nil
        }
        return false
    }

    // MARK: Byte Predicates & Literals

    private static let authWord = Array("authorization".utf8)
    private static let proxyDashWord = Array("proxy-".utf8)
    private static let cookieWord = Array("cookie".utf8)
    private static let setDashWord = Array("set-".utf8)
    private static let bearerWord = Array("bearer".utf8)
    private static let basicWord = Array("basic".utf8)
    private static let tokenWord = Array("token".utf8)
    private static let digestWord = Array("digest".utf8)
    private static let negotiateWord = Array("negotiate".utf8)
    private static let puttyHeaderBytes = Array("Private-Lines:".utf8)
    private static let authPrefixWord = Array("auth".utf8)
    private static let keyWord = Array("key".utf8)
    private static let pwdWord = Array("pwd".utf8)
    private static let passWord = Array("pass".utf8)
    private static let passwordWord = Array("password".utf8)
    private static let passwdWord = Array("passwd".utf8)
    private static let secretWord = Array("secret".utf8)
    private static let apiWord = Array("api".utf8)
    private static let privateWord = Array("private".utf8)
    private static let accessWord = Array("access".utf8)
    private static let signingWord = Array("signing".utf8)
    private static let encryptionWord = Array("encryption".utf8)
    private static let masterWord = Array("master".utf8)
    private static let clientWord = Array("client".utf8)
    private static let trueWord = Array("true".utf8)
    private static let falseWord = Array("false".utf8)
    private static let nullWord = Array("null".utf8)
    private static let nilWord = Array("nil".utf8)
    private static let noneWord = Array("none".utf8)
    private static let yesWord = Array("yes".utf8)
    private static let noWord = Array("no".utf8)

    @inline(__always) private static func foldASCII(_ b: UInt8) -> UInt8 { b >= 65 && b <= 90 ? b &+ 32 : b }
    @inline(__always) private static func isASCIIAlnum(_ b: UInt8) -> Bool { (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) }
    @inline(__always) private static func isKeyTokenByte(_ b: UInt8) -> Bool { isASCIIAlnum(b) || b == 95 || b == 46 || b == 45 }
    @inline(__always) private static func isBearerTokenByte(_ b: UInt8) -> Bool { isASCIIAlnum(b) || b == 46 || b == 95 || b == 126 || b == 43 || b == 47 || b == 61 || b == 45 }
    @inline(__always) private static func isURLSchemeRestByte(_ b: UInt8) -> Bool { isASCIIAlnum(b) || b == 43 || b == 46 || b == 45 }
    @inline(__always) private static func isASCIIWhitespace(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }

    @inline(__always)
    private static func matchesBodySet(_ b: UInt8, _ set: TokenBodySet) -> Bool {
        if isASCIIAlnum(b) { return true }
        switch set {
        case .alnum: return false
        case .alnumUnderscore: return b == 95
        case .alnumDashUnderscore: return b == 95 || b == 45
        }
    }

    @inline(__always)
    private static func matchesASCIIFolded(_ base: UnsafePointer<UInt8>, at pos: Int, literal: [UInt8]) -> Bool {
        for i in 0..<literal.count where foldASCII(base[pos &+ i]) != literal[i] { return false }
        return true
    }

    @inline(__always)
    private static func endsWithASCIIFolded(_ base: UnsafePointer<UInt8>, start: Int, end: Int, literal: [UInt8]) -> Bool {
        guard end - start >= literal.count else { return false }
        return matchesASCIIFolded(base, at: end - literal.count, literal: literal)
    }

    @inline(__always)
    private static func matchesExact(_ base: UnsafePointer<UInt8>, at pos: Int, literal: [UInt8]) -> Bool {
        for i in 0..<literal.count where base[pos &+ i] != literal[i] { return false }
        return true
    }

    @inline(__always)
    private static func skipHorizontalSpaces(_ base: UnsafePointer<UInt8>, from start: Int, count: Int, max maxCount: Int) -> Int {
        var pos = start
        let limit = min(count, start + maxCount)
        while pos < limit, base[pos] == 0x20 || base[pos] == 0x09 { pos &+= 1 }
        return pos
    }

    private static func matchAuthScheme(_ base: UnsafePointer<UInt8>, at pos: Int, count: Int) -> Int? {
        let rem = count - pos
        if rem >= 6, matchesASCIIFolded(base, at: pos, literal: bearerWord) { return 6 }
        if rem >= 5, matchesASCIIFolded(base, at: pos, literal: basicWord) { return 5 }
        if rem >= 5, matchesASCIIFolded(base, at: pos, literal: tokenWord) { return 5 }
        if rem >= 6, matchesASCIIFolded(base, at: pos, literal: digestWord) { return 6 }
        if rem >= 9, matchesASCIIFolded(base, at: pos, literal: negotiateWord) { return 9 }
        return nil
    }

    @inline(__always)
    private static func containsBullet(_ base: UnsafePointer<UInt8>, start: Int, end: Int) -> Bool {
        var i = start
        while i + 2 < end {
            if base[i] == 0xE2 && base[i + 1] == 0x80 && base[i + 2] == 0xA2 { return true }
            i &+= 1
        }
        return false
    }

    private static func isWordBoundaryBefore(_ base: UnsafePointer<UInt8>, at pos: Int) -> Bool {
        guard pos > 0 else { return true }
        let prev = base[pos - 1]
        if prev < 0x80 { return !(isASCIIAlnum(prev) || prev == 95) }
        return !isUnicodeWordScalar(decodeUTF8Backward(base, endingAt: pos))
    }

    private static func isWordBoundaryAfter(_ base: UnsafePointer<UInt8>, at pos: Int, count: Int) -> Bool {
        guard pos < count else { return true }
        let next = base[pos]
        if next < 0x80 { return !(isASCIIAlnum(next) || next == 95) }
        return !isUnicodeWordScalar(decodeUTF8Forward(base, at: pos, count: count).0)
    }

    private static func isUnicodeWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isAlphabetic { return true }
        switch scalar.properties.generalCategory {
        case .decimalNumber, .nonspacingMark, .spacingMark, .enclosingMark, .connectorPunctuation: return true
        default: return scalar.value == 0x200C || scalar.value == 0x200D
        }
    }

    private static func isUnicodeWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || scalar.value == 0x0085 || scalar.value == 0x2028 || scalar.value == 0x2029
    }

    private static func decodeUTF8Forward(_ base: UnsafePointer<UInt8>, at pos: Int, count: Int) -> (Unicode.Scalar, Int) {
        let b0 = base[pos]
        if b0 < 0x80 { return (Unicode.Scalar(b0), 1) }
        if b0 >= 0xC2 && b0 <= 0xDF, pos + 1 < count {
            return (Unicode.Scalar((UInt32(b0 & 0x1F) << 6) | UInt32(base[pos + 1] & 0x3F)) ?? "\u{FFFD}", 2)
        }
        if b0 >= 0xE0 && b0 <= 0xEF, pos + 2 < count {
            let v = (UInt32(b0 & 0x0F) << 12) | (UInt32(base[pos + 1] & 0x3F) << 6) | UInt32(base[pos + 2] & 0x3F)
            return (Unicode.Scalar(v) ?? "\u{FFFD}", 3)
        }
        if b0 >= 0xF0 && b0 <= 0xF4, pos + 3 < count {
            let v = (UInt32(b0 & 0x07) << 18) | (UInt32(base[pos + 1] & 0x3F) << 12)
                | (UInt32(base[pos + 2] & 0x3F) << 6) | UInt32(base[pos + 3] & 0x3F)
            return (Unicode.Scalar(v) ?? "\u{FFFD}", 4)
        }
        return ("\u{FFFD}", 1)
    }

    private static func decodeUTF8Backward(_ base: UnsafePointer<UInt8>, endingAt end: Int) -> Unicode.Scalar {
        var start = end - 1
        var steps = 0
        while start > 0 && steps < 3 && (base[start] & 0xC0) == 0x80 { start -= 1; steps += 1 }
        return decodeUTF8Forward(base, at: start, count: end).0
    }

    private static func isAuthValueStart(_ base: UnsafePointer<UInt8>, at pos: Int, count: Int) -> Bool {
        let b = base[pos]
        if b < 0x80 { return !isASCIIWhitespace(b) && b != 0x22 && b != 0x27 && b != 0x5C && b != 0x2C && b != 0x3B && b != 0x7D }
        return !isUnicodeWhitespace(decodeUTF8Forward(base, at: pos, count: count).0)
    }

    @inline(__always)
    private static func scanBounded(
        _ base: UnsafePointer<UInt8>, from start: Int, count: Int, maxUTF16: Int,
        stopOnUnicodeSpace: Bool, isASCIIStop: (UInt8) -> Bool
    ) -> Int {
        var pos = start
        var units = 0
        while pos < count && units < maxUTF16 {
            let b = base[pos]
            if b < 0x80 {
                if isASCIIStop(b) { break }
                pos &+= 1; units &+= 1
            } else {
                let (scalar, len) = decodeUTF8Forward(base, at: pos, count: count)
                if stopOnUnicodeSpace, isUnicodeWhitespace(scalar) { break }
                let u = len == 4 ? 2 : 1
                if units + u > maxUTF16 { break }
                pos &+= len; units &+= u
            }
        }
        return pos
    }
}
