import Foundation

/// Both of Google's agent CLIs log under `~/.gemini`, in different shapes.
///
/// Antigravity (`agy`) appends one `PLANNER_RESPONSE` step per model
/// call. `input_tokens` is already the uncached portion, and a step is
/// identified by its index within the conversation, so the conversation
/// directory scopes the key.
///
/// Gemini CLI appends a `gemini` message per model call and appends the
/// same message id again once its usage arrives, so only the copy with
/// `tokens` is a record. `input` is the whole prompt including `cached`;
/// `thoughts` and `tool` are reported apart from `output` and `input`
/// but bill with them.
enum GeminiUsageLog {
    /// The only lines worth decoding: Antigravity model steps, and Gemini
    /// CLI messages that carry usage.
    static let lineNeedles: [[UInt8]] = [
        Array("\"PLANNER_RESPONSE\"".utf8),
        Array("\"tokens\"".utf8),
    ]

    /// Decodes one log line into a usage record, or `nil` when the line is
    /// not a model call. `scope` names the Antigravity conversation the line
    /// belongs to.
    static func record(
        from line: Data,
        decoder: JSONDecoder,
        scope: String
    ) -> AgenticUsageRecord? {
        var interner = FastUsageStringCache()
        let fast = line.withUnsafeBytes { raw -> FastUsageJSON.DecodeResult<AgenticUsageRecord> in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return .ignored }
            return decodeFast(base: base, count: raw.count, scope: scope, interner: &interner)
        }
        switch fast {
        case .parsed(let rec): return rec
        case .ignored: return nil
        case .fallback: return decodeFallback(from: line, decoder: decoder, scope: scope)
        }
    }

    static func record(
        base: UnsafePointer<UInt8>,
        count: Int,
        decoder: JSONDecoder,
        scope: String,
        interner: inout FastUsageStringCache
    ) -> AgenticUsageRecord? {
        switch decodeFast(base: base, count: count, scope: scope, interner: &interner) {
        case .parsed(let rec): return rec
        case .ignored: return nil
        case .fallback:
            let data = Data(bytes: base, count: count)
            return decodeFallback(from: data, decoder: decoder, scope: scope)
        }
    }

    private static func decodeFast(
        base: UnsafePointer<UInt8>,
        count: Int,
        scope: String,
        interner: inout FastUsageStringCache
    ) -> FastUsageJSON.DecodeResult<AgenticUsageRecord> {
        var reader = FastUsageJSON(base: base, count: count)
        var kind = 0 // 0=unknown, 1=PLANNER_RESPONSE, 2=gemini, 3=other
        var modelSlice: FastUsageJSON.ByteSlice?
        var stepIndex: Int?
        var createdAtSlice: FastUsageJSON.ByteSlice?
        var inputTokens: Int?
        var cacheReadTokens: Int?
        var outputTokens: Int?
        var idSlice: FastUsageJSON.ByteSlice?
        var timestampSlice: FastUsageJSON.ByteSlice?
        var hasTokens = false
        var tokInput: Int?
        var tokOutput: Int?
        var tokCached: Int?
        var tokThoughts: Int?
        var tokTool: Int?
        var needsFallback = false

        let ok = reader.forEachObjectField(depth: 0) { key, r in
            if key.equals(base, "type") {
                if let s = r.readStringSlice() {
                    if s.hasEscape { needsFallback = true; return false }
                    if s.equals(base, "PLANNER_RESPONSE") {
                        kind = 1
                    } else if s.equals(base, "gemini") {
                        kind = 2
                    } else {
                        kind = 3
                    }
                    return true
                }
                return r.skipNull()
            } else if key.equals(base, "model") {
                if let s = r.readStringSlice() {
                    if s.hasEscape { needsFallback = true; return false }
                    modelSlice = s
                    return true
                }
                return r.skipNull()
            } else if key.equals(base, "step_index") {
                if let v = r.readInt() { stepIndex = v; return true }
                return r.skipNull()
            } else if key.equals(base, "created_at") {
                if let s = r.readStringSlice() {
                    if s.hasEscape { needsFallback = true; return false }
                    createdAtSlice = s
                    return true
                }
                return r.skipNull()
            } else if key.equals(base, "input_tokens") {
                if let v = r.readInt() { inputTokens = v; return true }
                return r.skipNull()
            } else if key.equals(base, "cache_read_tokens") {
                if let v = r.readInt() { cacheReadTokens = v; return true }
                return r.skipNull()
            } else if key.equals(base, "output_tokens") {
                if let v = r.readInt() { outputTokens = v; return true }
                return r.skipNull()
            } else if key.equals(base, "id") {
                if let s = r.readStringSlice() {
                    if s.hasEscape { needsFallback = true; return false }
                    idSlice = s
                    return true
                }
                return r.skipNull()
            } else if key.equals(base, "timestamp") {
                if let s = r.readStringSlice() {
                    if s.hasEscape { needsFallback = true; return false }
                    timestampSlice = s
                    return true
                }
                return r.skipNull()
            } else if key.equals(base, "tokens") {
                if r.skipNull() { return true }
                hasTokens = true
                return r.forEachObjectField(depth: 1) { tk, tr in
                    if tk.equals(base, "input") {
                        if let v = tr.readInt() { tokInput = v; return true }
                        return tr.skipNull()
                    } else if tk.equals(base, "output") {
                        if let v = tr.readInt() { tokOutput = v; return true }
                        return tr.skipNull()
                    } else if tk.equals(base, "cached") {
                        if let v = tr.readInt() { tokCached = v; return true }
                        return tr.skipNull()
                    } else if tk.equals(base, "thoughts") {
                        if let v = tr.readInt() { tokThoughts = v; return true }
                        return tr.skipNull()
                    } else if tk.equals(base, "tool") {
                        if let v = tr.readInt() { tokTool = v; return true }
                        return tr.skipNull()
                    }
                    return tr.skipValue(depth: 2)
                }
            }
            return r.skipValue(depth: 1)
        }
        guard ok, !needsFallback, reader.atEnd() else { return .fallback }
        guard kind == 1 || kind == 2, let modelSlice, modelSlice.end > modelSlice.start else { return .ignored }

        if kind == 1 {
            guard let createdAtSlice, let step = stepIndex,
                  let timestamp = AgenticUsageLoader.parseISOTimestampUTF8(base, start: createdAtSlice.start, end: createdAtSlice.end)
            else { return .fallback }
            let input = max(0, inputTokens ?? 0)
            let cached = max(0, cacheReadTokens ?? 0)
            let output = max(0, outputTokens ?? 0)
            guard input > 0 || cached > 0 || output > 0 else { return .ignored }
            guard let model = interner.lookup(base: base, slice: modelSlice, transform: { AgenticModel.canonicalizeAntigravity($0) }),
                  let canonicalModel = model,
                  let createdAt = createdAtSlice.makeString(base) else { return .fallback }
            return .parsed(AgenticUsageRecord(
                provider: .gemini,
                dedupKey: "g\u{1F}\(scope)\u{1F}\(step)\u{1F}\(createdAt)",
                model: canonicalModel,
                timestamp: timestamp,
                inputTokens: input,
                cacheWriteTokens: 0,
                cacheWrite1hTokens: 0,
                cacheReadTokens: cached,
                outputTokens: output,
                thinkingTokens: nil,
                isFast: false,
                nativeCostUSD: nil
            ))
        }

        guard hasTokens, let idSlice, let timestampSlice else { return .ignored }
        guard let timestamp = AgenticUsageLoader.parseISOTimestampUTF8(base, start: timestampSlice.start, end: timestampSlice.end) else {
            return .fallback
        }
        let prompt = max(0, tokInput ?? 0)
        let cached = min(prompt, max(0, tokCached ?? 0))
        let thoughts = max(0, tokThoughts ?? 0)
        let input = prompt - cached + max(0, tokTool ?? 0)
        let output = max(0, tokOutput ?? 0) + thoughts
        guard input > 0 || cached > 0 || output > 0 else { return .ignored }
        guard let id = idSlice.makeString(base),
              let canonical = interner.lookup(base: base, slice: modelSlice, transform: { raw in
                  raw.hasPrefix("models/") ? String(raw.dropFirst("models/".count)) : raw
              }),
              let model = canonical else { return .fallback }
        return .parsed(AgenticUsageRecord(
            provider: .gemini,
            dedupKey: "g\u{1F}" + id,
            model: model,
            timestamp: timestamp,
            inputTokens: input,
            cacheWriteTokens: 0,
            cacheWrite1hTokens: 0,
            cacheReadTokens: cached,
            outputTokens: output,
            thinkingTokens: tokThoughts.map { max(0, $0) },
            isFast: false,
            nativeCostUSD: nil
        ))
    }

    private static func decodeFallback(
        from line: Data,
        decoder: JSONDecoder,
        scope: String
    ) -> AgenticUsageRecord? {
        guard let raw = try? decoder.decode(RawGeminiLine.self, from: line),
              let rawModel = raw.model, !rawModel.isEmpty else { return nil }
        if raw.type == "PLANNER_RESPONSE" {
            guard let createdAt = raw.createdAt,
                  let timestamp = AgenticUsageLoader.parseISOTimestamp(createdAt),
                  let step = raw.stepIndex else { return nil }
            let input = max(0, raw.inputTokens ?? 0)
            let cached = max(0, raw.cacheReadTokens ?? 0)
            let output = max(0, raw.outputTokens ?? 0)
            guard input > 0 || cached > 0 || output > 0 else { return nil }
            return AgenticUsageRecord(
                provider: .gemini,
                dedupKey: "g\u{1F}\(scope)\u{1F}\(step)\u{1F}\(createdAt)",
                model: AgenticModel.canonicalizeAntigravity(rawModel),
                timestamp: timestamp,
                inputTokens: input,
                cacheWriteTokens: 0,
                cacheWrite1hTokens: 0,
                cacheReadTokens: cached,
                outputTokens: output,
                thinkingTokens: nil,
                isFast: false,
                nativeCostUSD: nil
            )
        }
        guard raw.type == "gemini", let tokens = raw.tokens, let id = raw.id,
              let timestamp = raw.timestamp.flatMap(AgenticUsageLoader.parseISOTimestamp) else { return nil }
        let prompt = max(0, tokens.input ?? 0)
        let cached = min(prompt, max(0, tokens.cached ?? 0))
        let thoughts = max(0, tokens.thoughts ?? 0)
        let input = prompt - cached + max(0, tokens.tool ?? 0)
        let output = max(0, tokens.output ?? 0) + thoughts
        guard input > 0 || cached > 0 || output > 0 else { return nil }
        return AgenticUsageRecord(
            provider: .gemini,
            dedupKey: "g\u{1F}" + id,
            model: rawModel.hasPrefix("models/") ? String(rawModel.dropFirst("models/".count)) : rawModel,
            timestamp: timestamp,
            inputTokens: input,
            cacheWriteTokens: 0,
            cacheWrite1hTokens: 0,
            cacheReadTokens: cached,
            outputTokens: output,
            thinkingTokens: tokens.thoughts.map { max(0, $0) },
            isFast: false,
            nativeCostUSD: nil
        )
    }
}

/// Small per-file interner mapping repeated raw UTF-8 JSON string slices
/// (model names, tiers, geos) to already-canonicalized Swift Strings with
/// zero heap allocation on cache hits.
struct FastUsageStringCache {
    private struct Entry {
        var bytes: [UInt8]
        var value: String?
    }
    private var entries: [Entry] = []

    /// Outer `nil` means the slice had escapes and requires `JSONDecoder` fallback.
    mutating func lookup(
        base: UnsafePointer<UInt8>,
        slice: FastUsageJSON.ByteSlice,
        transform: (String) -> String?
    ) -> String?? {
        guard !slice.hasEscape else { return nil }
        let len = slice.end - slice.start
        for i in 0..<entries.count {
            if entries[i].bytes.count == len,
               len == 0 || memcmp(entries[i].bytes, base + slice.start, len) == 0 {
                return .some(entries[i].value)
            }
        }
        let raw = String(decoding: UnsafeBufferPointer(start: base + slice.start, count: len), as: UTF8.self)
        let value = transform(raw)
        if entries.count < 24 {
            entries.append(Entry(bytes: Array(UnsafeBufferPointer(start: base + slice.start, count: len)), value: value))
        }
        return .some(value)
    }
}

/// Bounded zero-copy UTF-8 JSON reader shared by all AgenticUsageLoader
/// provider parsers. Any escaped needed string or unusual shape signals
/// `.fallback` so `JSONDecoder` handles exotic JSON losslessly.
struct FastUsageJSON {
    enum DecodeResult<T> {
        case parsed(T)
        case ignored
        case fallback
    }

    struct ByteSlice {
        let start: Int
        let end: Int
        let hasEscape: Bool

        @inline(__always)
        func equals(_ base: UnsafePointer<UInt8>, _ literal: StaticString) -> Bool {
            !hasEscape && (end - start) == literal.utf8CodeUnitCount
                && memcmp(base + start, literal.utf8Start, literal.utf8CodeUnitCount) == 0
        }

        func makeString(_ base: UnsafePointer<UInt8>) -> String? {
            guard !hasEscape else { return nil }
            return String(decoding: UnsafeBufferPointer(start: base + start, count: end - start), as: UTF8.self)
        }
    }

    static let maxDepth = 16
    let base: UnsafePointer<UInt8>
    let count: Int
    var pos: Int = 0

    init(base: UnsafePointer<UInt8>, count: Int) {
        self.base = base
        self.count = count
    }

    @inline(__always)
    mutating func skipWhitespace() {
        while pos < count {
            let b = base[pos]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { pos &+= 1 } else { break }
        }
    }

    mutating func atEnd() -> Bool {
        skipWhitespace()
        return pos == count
    }

    @inline(__always)
    mutating func skipNull() -> Bool {
        skipWhitespace()
        guard pos + 4 <= count,
              base[pos] == 0x6E, base[pos + 1] == 0x75, base[pos + 2] == 0x6C, base[pos + 3] == 0x6C else {
            return false
        }
        pos &+= 4
        return true
    }

    @inline(__always)
    mutating func readUnescapedStringOrNull(into target: inout ByteSlice?, escape: inout Bool) -> Bool {
        if let s = readStringSlice() {
            if s.hasEscape { escape = true; return false }
            target = s
            return true
        }
        return skipNull()
    }

    @inline(__always)
    mutating func readIntOrNull(into target: inout Int?) -> Bool {
        if let v = readInt() { target = v; return true }
        return skipNull()
    }

    @inline(__always)
    mutating func readDoubleOrNull(into target: inout Double?) -> Bool {
        if let d = readDouble() { target = d; return true }
        return skipNull()
    }

    @inline(__always)
    mutating func readStringSlice() -> ByteSlice? {
        skipWhitespace()
        guard pos < count, base[pos] == 0x22 else { return nil }
        pos &+= 1
        let start = pos
        var hasEscape = false
        while pos < count {
            let b = base[pos]
            if b == 0x22 {
                let slice = ByteSlice(start: start, end: pos, hasEscape: hasEscape)
                pos &+= 1
                return slice
            }
            if b == 0x5C {
                hasEscape = true
                pos &+= 2
                if pos > count { return nil }
                continue
            }
            if b < 0x20 { return nil }
            pos &+= 1
        }
        return nil
    }

    @inline(__always)
    mutating func readInt() -> Int? {
        skipWhitespace()
        let saved = pos
        guard pos < count else { return nil }
        var negative = false
        if base[pos] == 0x2D {
            negative = true
            pos &+= 1
        }
        guard pos < count, base[pos] >= 48 && base[pos] <= 57 else { pos = saved; return nil }
        if base[pos] == 48, pos + 1 < count, base[pos + 1] >= 48 && base[pos + 1] <= 57 {
            pos = saved
            return nil
        }
        var value: Int = 0
        while pos < count {
            let b = base[pos]
            if b >= 48 && b <= 57 {
                let d = Int(b - 48)
                let (mul, ov1) = value.multipliedReportingOverflow(by: 10)
                if ov1 { pos = saved; return nil }
                let (acc, ov2) = negative ? mul.subtractingReportingOverflow(d) : mul.addingReportingOverflow(d)
                if ov2 { pos = saved; return nil }
                value = acc
                pos &+= 1
            } else if b == 0x2E || b == 0x65 || b == 0x45 {
                pos = saved
                return nil
            } else {
                break
            }
        }
        return value
    }

    mutating func readDouble() -> Double? {
        skipWhitespace()
        let saved = pos
        guard pos < count else { return nil }
        var negative = false
        if base[pos] == 0x2D {
            negative = true
            pos &+= 1
        }
        guard pos < count, base[pos] >= 48 && base[pos] <= 57 else { pos = saved; return nil }
        var intPart: UInt64 = 0
        var digits = 0
        var useFallback = false
        while pos < count {
            let b = base[pos]
            if b >= 48 && b <= 57 {
                if digits < 18 {
                    intPart = intPart &* 10 &+ UInt64(b - 48)
                } else {
                    useFallback = true
                }
                digits &+= 1
                pos &+= 1
            } else {
                break
            }
        }
        var fracPart: Double = 0
        var fracScale: Double = 1
        if pos < count, base[pos] == 0x2E {
            pos &+= 1
            guard pos < count, base[pos] >= 48 && base[pos] <= 57 else { pos = saved; return nil }
            var fracDigits = 0
            while pos < count {
                let b = base[pos]
                if b >= 48 && b <= 57 {
                    if fracDigits < 15 {
                        fracPart = fracPart * 10 + Double(b - 48)
                        fracScale *= 10
                    } else {
                        useFallback = true
                    }
                    fracDigits &+= 1
                    pos &+= 1
                } else {
                    break
                }
            }
        }
        if pos < count, base[pos] == 0x65 || base[pos] == 0x45 {
            useFallback = true
            pos &+= 1
            if pos < count, base[pos] == 0x2B || base[pos] == 0x2D { pos &+= 1 }
            guard pos < count, base[pos] >= 48 && base[pos] <= 57 else { pos = saved; return nil }
            while pos < count, base[pos] >= 48 && base[pos] <= 57 { pos &+= 1 }
        }
        if useFallback {
            let text = String(decoding: UnsafeBufferPointer(start: base + saved, count: pos - saved), as: UTF8.self)
            guard let parsed = Double(text), parsed.isFinite else { pos = saved; return nil }
            return parsed
        }
        let result = Double(intPart) + fracPart / fracScale
        return negative ? -result : result
    }

    mutating func forEachObjectField(depth: Int, _ body: (ByteSlice, inout FastUsageJSON) -> Bool) -> Bool {
        guard depth <= Self.maxDepth else { return false }
        skipWhitespace()
        guard pos < count, base[pos] == 0x7B else { return false } // '{'
        pos &+= 1
        skipWhitespace()
        if pos < count, base[pos] == 0x7D { pos &+= 1; return true } // '}'
        while true {
            guard let key = readStringSlice() else { return false }
            skipWhitespace()
            guard pos < count, base[pos] == 0x3A else { return false } // ':'
            pos &+= 1
            guard body(key, &self) else { return false }
            skipWhitespace()
            guard pos < count else { return false }
            let sep = base[pos]
            if sep == 0x2C { // ','
                pos &+= 1
                continue
            } else if sep == 0x7D { // '}'
                pos &+= 1
                return true
            }
            return false
        }
    }

    mutating func skipValue(depth: Int) -> Bool {
        guard depth <= Self.maxDepth else { return false }
        skipWhitespace()
        guard pos < count else { return false }
        switch base[pos] {
        case 0x22: // string
            return readStringSlice() != nil
        case 0x7B: // object
            return forEachObjectField(depth: depth) { _, r in r.skipValue(depth: depth + 1) }
        case 0x5B: // array
            pos &+= 1
            skipWhitespace()
            if pos < count, base[pos] == 0x5D { pos &+= 1; return true }
            while true {
                guard skipValue(depth: depth + 1) else { return false }
                skipWhitespace()
                guard pos < count else { return false }
                let sep = base[pos]
                if sep == 0x2C { pos &+= 1; continue }
                if sep == 0x5D { pos &+= 1; return true }
                return false
            }
        case 0x74: // true
            guard pos + 4 <= count,
                  base[pos + 1] == 0x72, base[pos + 2] == 0x75, base[pos + 3] == 0x65 else { return false }
            pos &+= 4
            return true
        case 0x66: // false
            guard pos + 5 <= count,
                  base[pos + 1] == 0x61, base[pos + 2] == 0x6C, base[pos + 3] == 0x73, base[pos + 4] == 0x65 else { return false }
            pos &+= 5
            return true
        case 0x6E: // null
            return skipNull()
        case 0x2D, 48...57: // number
            return readDouble() != nil
        default:
            return false
        }
    }
}

private struct RawGeminiLine: Decodable {
    let type: String?
    let model: String?
    // Antigravity
    let stepIndex: Int?
    let createdAt: String?
    let inputTokens: Int?
    let cacheReadTokens: Int?
    let outputTokens: Int?
    // Gemini CLI
    let id: String?
    let timestamp: String?
    let tokens: RawGeminiTokens?

    enum CodingKeys: String, CodingKey {
        case type, model, id, timestamp, tokens
        case stepIndex = "step_index"
        case createdAt = "created_at"
        case inputTokens = "input_tokens"
        case cacheReadTokens = "cache_read_tokens"
        case outputTokens = "output_tokens"
    }
}

private struct RawGeminiTokens: Decodable {
    let input: Int?
    let output: Int?
    let cached: Int?
    let thoughts: Int?
    let tool: Int?
}

// MARK: - Fast UTF-8 Provider Decoders

enum FastProviderDecoders {
    // MARK: Claude

    private struct ClaudeUsageFields {
        var input: Int?
        var cacheCreate: Int?
        var cacheRead: Int?
        var output: Int?
        var isFast = false
        var serviceTier: FastUsageJSON.ByteSlice?
        var inferenceGeo: FastUsageJSON.ByteSlice?
        var eph5m: Int?
        var eph1h: Int?
        var thinking: Int?
    }

    static func decodeClaude(
        base: UnsafePointer<UInt8>, count: Int, state: inout AgenticUsageLoader.ParseState
    ) -> AgenticUsageRecord? {
        switch decodeClaudeFast(base: base, count: count, state: &state) {
        case .parsed(let rec): return rec
        case .ignored: return nil
        case .fallback:
            return decodeClaudeFallback(from: Data(bytes: base, count: count), decoder: state.decoder)
        }
    }

    private static func readClaudeUsage(
        _ ur: inout FastUsageJSON, base: UnsafePointer<UInt8>, out: inout ClaudeUsageFields, escape: inout Bool
    ) -> Bool {
        ur.forEachObjectField(depth: 2) { uk, r in
            if uk.equals(base, "input_tokens") { return r.readIntOrNull(into: &out.input) }
            if uk.equals(base, "cache_creation_input_tokens") { return r.readIntOrNull(into: &out.cacheCreate) }
            if uk.equals(base, "cache_read_input_tokens") { return r.readIntOrNull(into: &out.cacheRead) }
            if uk.equals(base, "output_tokens") { return r.readIntOrNull(into: &out.output) }
            if uk.equals(base, "speed") {
                var speed: FastUsageJSON.ByteSlice?
                guard r.readUnescapedStringOrNull(into: &speed, escape: &escape) else { return false }
                if let speed { out.isFast = speed.equals(base, "fast") }
                return true
            }
            if uk.equals(base, "service_tier") { return r.readUnescapedStringOrNull(into: &out.serviceTier, escape: &escape) }
            if uk.equals(base, "inference_geo") { return r.readUnescapedStringOrNull(into: &out.inferenceGeo, escape: &escape) }
            if uk.equals(base, "cache_creation") {
                if r.skipNull() { return true }
                return r.forEachObjectField(depth: 3) { ck, cr in
                    if ck.equals(base, "ephemeral_5m_input_tokens") { return cr.readIntOrNull(into: &out.eph5m) }
                    if ck.equals(base, "ephemeral_1h_input_tokens") { return cr.readIntOrNull(into: &out.eph1h) }
                    return cr.skipValue(depth: 4)
                }
            }
            if uk.equals(base, "output_tokens_details") {
                if r.skipNull() { return true }
                return r.forEachObjectField(depth: 3) { dk, dr in
                    if dk.equals(base, "thinking_tokens") { return dr.readIntOrNull(into: &out.thinking) }
                    return dr.skipValue(depth: 4)
                }
            }
            return r.skipValue(depth: 3)
        }
    }

    private static func decodeClaudeFast(
        base: UnsafePointer<UInt8>, count: Int, state: inout AgenticUsageLoader.ParseState
    ) -> FastUsageJSON.DecodeResult<AgenticUsageRecord> {
        var reader = FastUsageJSON(base: base, count: count)
        var typeSlice: FastUsageJSON.ByteSlice?
        var reqIDSlice: FastUsageJSON.ByteSlice?
        var tsSlice: FastUsageJSON.ByteSlice?
        var msgIDSlice: FastUsageJSON.ByteSlice?
        var modelSlice: FastUsageJSON.ByteSlice?
        var hasUsage = false
        var u = ClaudeUsageFields()
        var needsFallback = false

        let ok = reader.forEachObjectField(depth: 0) { key, r in
            if key.equals(base, "type") { return r.readUnescapedStringOrNull(into: &typeSlice, escape: &needsFallback) }
            if key.equals(base, "requestId") { return r.readUnescapedStringOrNull(into: &reqIDSlice, escape: &needsFallback) }
            if key.equals(base, "timestamp") { return r.readUnescapedStringOrNull(into: &tsSlice, escape: &needsFallback) }
            if key.equals(base, "message") {
                if r.skipNull() { return true }
                return r.forEachObjectField(depth: 1) { mk, mr in
                    if mk.equals(base, "id") { return mr.readUnescapedStringOrNull(into: &msgIDSlice, escape: &needsFallback) }
                    if mk.equals(base, "model") { return mr.readUnescapedStringOrNull(into: &modelSlice, escape: &needsFallback) }
                    if mk.equals(base, "usage") {
                        if mr.skipNull() { return true }
                        hasUsage = true
                        return readClaudeUsage(&mr, base: base, out: &u, escape: &needsFallback)
                    }
                    return mr.skipValue(depth: 2)
                }
            }
            return r.skipValue(depth: 1)
        }
        guard ok, !needsFallback, reader.atEnd() else { return .fallback }
        guard typeSlice?.equals(base, "assistant") == true, hasUsage, let modelSlice, let tsSlice else { return .ignored }
        guard let canonicalOpt = state.modelCache.lookup(base: base, slice: modelSlice, transform: AgenticModel.canonicalize) else {
            return .fallback
        }
        guard let model = canonicalOpt else { return .ignored }
        guard let timestamp = AgenticUsageLoader.parseISOTimestampUTF8(base, start: tsSlice.start, end: tsSlice.end) else {
            return .fallback
        }

        let cacheWrite = max(0, u.cacheCreate ?? ((u.eph5m ?? 0) + (u.eph1h ?? 0)))
        let cache1h = min(cacheWrite, max(0, u.eph1h ?? 0))
        var dedupKey: String?
        if let m = msgIDSlice, let req = reqIDSlice {
            let mLen = m.end - m.start
            let rLen = req.end - req.start
            dedupKey = String(unsafeUninitializedCapacity: 3 + mLen + rLen) { buf in
                guard let dst = buf.baseAddress else { return 0 }
                dst[0] = 0x63 // 'c'
                dst[1] = 0x1F
                if mLen > 0 { memcpy(dst + 2, base + m.start, mLen) }
                dst[2 + mLen] = 0x1F
                if rLen > 0 { memcpy(dst + 3 + mLen, base + req.start, rLen) }
                return 3 + mLen + rLen
            }
        }
        var record = AgenticUsageRecord(
            provider: .claude, dedupKey: dedupKey, model: model, timestamp: timestamp,
            inputTokens: max(0, u.input ?? 0), cacheWriteTokens: cacheWrite, cacheWrite1hTokens: cache1h,
            cacheReadTokens: max(0, u.cacheRead ?? 0), outputTokens: max(0, u.output ?? 0),
            thinkingTokens: u.thinking, isFast: u.isFast, nativeCostUSD: nil
        )
        if let st = u.serviceTier {
            guard let interned = state.tierCache.lookup(base: base, slice: st, transform: { $0 }) else { return .fallback }
            record.serviceTier = interned
        }
        if let geo = u.inferenceGeo {
            guard let interned = state.geoCache.lookup(base: base, slice: geo, transform: { $0 }) else { return .fallback }
            record.inferenceGeo = interned
        }
        return .parsed(record)
    }

    private static func decodeClaudeFallback(from line: Data, decoder: JSONDecoder) -> AgenticUsageRecord? {
        guard let raw = try? decoder.decode(RawClaudeLine.self, from: line),
              raw.type == "assistant",
              let message = raw.message, let usage = message.usage,
              let rawModel = message.model, let model = AgenticModel.canonicalize(rawModel),
              let timestampString = raw.timestamp,
              let timestamp = AgenticUsageLoader.parseISOTimestamp(timestampString)
        else { return nil }

        let cacheWrite = max(0, usage.cacheCreationInputTokens
            ?? ((usage.cacheCreation?.ephemeral5mInputTokens ?? 0) + (usage.cacheCreation?.ephemeral1hInputTokens ?? 0)))
        let cache1h = min(cacheWrite, max(0, usage.cacheCreation?.ephemeral1hInputTokens ?? 0))
        var dedupKey: String?
        if let messageId = message.id, let requestId = raw.requestId {
            dedupKey = "c\u{1F}" + messageId + "\u{1F}" + requestId
        }
        var record = AgenticUsageRecord(
            provider: .claude, dedupKey: dedupKey, model: model, timestamp: timestamp,
            inputTokens: max(0, usage.inputTokens ?? 0), cacheWriteTokens: cacheWrite, cacheWrite1hTokens: cache1h,
            cacheReadTokens: max(0, usage.cacheReadInputTokens ?? 0), outputTokens: max(0, usage.outputTokens ?? 0),
            thinkingTokens: usage.outputTokensDetails?.thinkingTokens, isFast: usage.speed == "fast", nativeCostUSD: nil
        )
        record.serviceTier = usage.serviceTier
        record.inferenceGeo = usage.inferenceGeo
        return record
    }

    // MARK: Codex

    private struct CodexPayloadFields {
        var id: FastUsageJSON.ByteSlice?
        var threadID: FastUsageJSON.ByteSlice?
        var sessionID: FastUsageJSON.ByteSlice?
        var responseID: FastUsageJSON.ByteSlice?
        var serviceTier: FastUsageJSON.ByteSlice?
        var type: FastUsageJSON.ByteSlice?
        var model: FastUsageJSON.ByteSlice?
        var collabModel: FastUsageJSON.ByteSlice?
        var stateCollabModel: FastUsageJSON.ByteSlice?
        var usage: RawCodexTokenUsage?
        var threadUsage: RawCodexTokenUsage?
        var totalUsage: RawCodexTokenUsage?
        var lastUsage: RawCodexTokenUsage?
    }

    static func decodeCodex(
        base: UnsafePointer<UInt8>, count: Int, state: inout AgenticUsageLoader.ParseState
    ) {
        if decodeCodexFast(base: base, count: count, state: &state) { return }
        decodeCodexFallback(from: Data(bytes: base, count: count), decoder: state.decoder, state: &state.codex, into: &state.records)
    }

    private static func readCodexUsage(_ r: inout FastUsageJSON, base: UnsafePointer<UInt8>, depth: Int) -> RawCodexTokenUsage?? {
        if r.skipNull() { return .some(nil) }
        var inp: Int?; var cached: Int?; var write: Int?; var out: Int?; var reason: Int?
        let ok = r.forEachObjectField(depth: depth) { k, inner in
            if k.equals(base, "input_tokens") { return inner.readIntOrNull(into: &inp) }
            if k.equals(base, "cached_input_tokens") { return inner.readIntOrNull(into: &cached) }
            if k.equals(base, "cache_write_input_tokens") { return inner.readIntOrNull(into: &write) }
            if k.equals(base, "output_tokens") { return inner.readIntOrNull(into: &out) }
            if k.equals(base, "reasoning_output_tokens") { return inner.readIntOrNull(into: &reason) }
            return inner.skipValue(depth: depth + 1)
        }
        guard ok else { return nil }
        return .some(RawCodexTokenUsage(
            inputTokens: inp, cachedInputTokens: cached, cacheWriteInputTokens: write,
            outputTokens: out, reasoningOutputTokens: reason
        ))
    }

    private static func readCollabModel(_ r: inout FastUsageJSON, base: UnsafePointer<UInt8>, depth: Int) -> FastUsageJSON.ByteSlice?? {
        if r.skipNull() { return .some(nil) }
        var direct: FastUsageJSON.ByteSlice?
        var nested: FastUsageJSON.ByteSlice?
        var escape = false
        let ok = r.forEachObjectField(depth: depth) { k, inner in
            if k.equals(base, "model") { return inner.readUnescapedStringOrNull(into: &direct, escape: &escape) }
            if k.equals(base, "settings") {
                if inner.skipNull() { return true }
                return inner.forEachObjectField(depth: depth + 1) { sk, sr in
                    if sk.equals(base, "model") { return sr.readUnescapedStringOrNull(into: &nested, escape: &escape) }
                    return sr.skipValue(depth: depth + 2)
                }
            }
            return inner.skipValue(depth: depth + 1)
        }
        guard ok, !escape else { return nil }
        return .some(direct ?? nested)
    }

    private static func readCodexPayload(
        _ pr: inout FastUsageJSON, base: UnsafePointer<UInt8>, out: inout CodexPayloadFields, escape: inout Bool
    ) -> Bool {
        pr.forEachObjectField(depth: 1) { pk, r in
            if pk.equals(base, "id") { return r.readUnescapedStringOrNull(into: &out.id, escape: &escape) }
            if pk.equals(base, "thread_id") { return r.readUnescapedStringOrNull(into: &out.threadID, escape: &escape) }
            if pk.equals(base, "session_id") { return r.readUnescapedStringOrNull(into: &out.sessionID, escape: &escape) }
            if pk.equals(base, "response_id") { return r.readUnescapedStringOrNull(into: &out.responseID, escape: &escape) }
            if pk.equals(base, "service_tier") { return r.readUnescapedStringOrNull(into: &out.serviceTier, escape: &escape) }
            if pk.equals(base, "type") { return r.readUnescapedStringOrNull(into: &out.type, escape: &escape) }
            if pk.equals(base, "model") { return r.readUnescapedStringOrNull(into: &out.model, escape: &escape) }
            if pk.equals(base, "usage") {
                guard let u = readCodexUsage(&r, base: base, depth: 2) else { return false }
                out.usage = u; return true
            }
            if pk.equals(base, "thread_token_usage") {
                guard let u = readCodexUsage(&r, base: base, depth: 2) else { return false }
                out.threadUsage = u; return true
            }
            if pk.equals(base, "collaboration_mode") {
                guard let m = readCollabModel(&r, base: base, depth: 2) else { return false }
                out.collabModel = m; return true
            }
            if pk.equals(base, "state") {
                if r.skipNull() { return true }
                return r.forEachObjectField(depth: 2) { sk, sr in
                    if sk.equals(base, "collaboration_mode") {
                        guard let m = readCollabModel(&sr, base: base, depth: 3) else { return false }
                        out.stateCollabModel = m; return true
                    }
                    return sr.skipValue(depth: 3)
                }
            }
            if pk.equals(base, "info") {
                if r.skipNull() { return true }
                return r.forEachObjectField(depth: 2) { ik, ir in
                    if ik.equals(base, "total_token_usage") {
                        guard let u = readCodexUsage(&ir, base: base, depth: 3) else { return false }
                        out.totalUsage = u; return true
                    }
                    if ik.equals(base, "last_token_usage") {
                        guard let u = readCodexUsage(&ir, base: base, depth: 3) else { return false }
                        out.lastUsage = u; return true
                    }
                    return ir.skipValue(depth: 3)
                }
            }
            return r.skipValue(depth: 2)
        }
    }

    private static func decodeCodexFast(
        base: UnsafePointer<UInt8>, count: Int, state: inout AgenticUsageLoader.ParseState
    ) -> Bool {
        var reader = FastUsageJSON(base: base, count: count)
        var rawType: FastUsageJSON.ByteSlice?
        var tsSlice: FastUsageJSON.ByteSlice?
        var tsEpoch: Double?
        var ordinal: Int?
        var hasPayload = false
        var p = CodexPayloadFields()
        var escape = false

        let ok = reader.forEachObjectField(depth: 0) { key, r in
            if key.equals(base, "type") { return r.readUnescapedStringOrNull(into: &rawType, escape: &escape) }
            if key.equals(base, "timestamp") {
                if let s = r.readStringSlice() {
                    if s.hasEscape { escape = true; return false }
                    tsSlice = s; return true
                }
                return r.readDoubleOrNull(into: &tsEpoch)
            }
            if key.equals(base, "ordinal") { return r.readIntOrNull(into: &ordinal) }
            if key.equals(base, "payload") {
                if r.skipNull() { return true }
                hasPayload = true
                return readCodexPayload(&r, base: base, out: &p, escape: &escape)
            }
            return r.skipValue(depth: 1)
        }
        guard ok, !escape, reader.atEnd() else { return false }
        guard hasPayload else { return true }

        let isResponse = rawType?.equals(base, "token_usage_record") == true
        let isTokenCount = p.type?.equals(base, "token_count") == true
        var resolvedTimestamp: Date?
        if isResponse || isTokenCount {
            if let tsSlice {
                guard let parsed = AgenticUsageLoader.parseISOTimestampUTF8(base, start: tsSlice.start, end: tsSlice.end) else {
                    return false
                }
                resolvedTimestamp = parsed
            } else if let tsEpoch {
                let seconds = tsEpoch > 1e12 ? tsEpoch / 1000 : tsEpoch
                resolvedTimestamp = Date(timeIntervalSince1970: seconds)
            }
        }

        if rawType?.equals(base, "session_meta") == true {
            state.codex.sessionID = (p.id ?? p.sessionID)?.makeString(base)
        }
        if let idSlice = p.threadID ?? p.sessionID {
            state.codex.sessionID = idSlice.makeString(base)
        }
        if let modelSlice = p.model ?? p.collabModel ?? p.stateCollabModel, modelSlice.end > modelSlice.start,
           let interned = state.modelCache.lookup(base: base, slice: modelSlice, transform: { AgenticModel.canonicalize($0) ?? $0 }),
           let m = interned {
            state.codex.model = m
        }
        if rawType?.equals(base, "turn_context") == true {
            state.codex.serviceTier = p.serviceTier.flatMap {
                state.tierCache.lookup(base: base, slice: $0, transform: { $0 }) ?? nil
            }
        }
        if let st = p.serviceTier, let interned = state.tierCache.lookup(base: base, slice: st, transform: { $0 }) {
            state.codex.serviceTier = interned
        }

        guard isResponse || isTokenCount, let timestamp = resolvedTimestamp else { return true }
        appendCodexRecord(
            isResponse: isResponse, timestamp: timestamp, ordinal: ordinal,
            responseID: p.responseID?.makeString(base), responseUsage: p.usage,
            threadUsage: p.threadUsage, totalTokenUsage: p.totalUsage, lastTokenUsage: p.lastUsage,
            state: &state.codex, into: &state.records
        )
        return true
    }

    private static func decodeCodexFallback(
        from line: Data, decoder: JSONDecoder, state: inout AgenticUsageLoader.CodexState, into records: inout [AgenticUsageRecord]
    ) {
        guard let raw = try? decoder.decode(RawCodexLine.self, from: line), let payload = raw.payload else { return }
        if raw.type == "session_meta" { state.sessionID = payload.id ?? payload.sessionID }
        if let id = payload.threadID ?? payload.sessionID { state.sessionID = id }
        if let model = payload.model ?? payload.collaborationMode?.resolvedModel
            ?? payload.state?.collaborationMode?.resolvedModel, !model.isEmpty {
            state.model = AgenticModel.canonicalize(model) ?? model
        }
        if raw.type == "turn_context" { state.serviceTier = payload.serviceTier }
        if let tier = payload.serviceTier { state.serviceTier = tier }
        let isResponse = raw.type == "token_usage_record"
        guard isResponse || payload.type == "token_count",
              let timestamp = raw.timestamp.flatMap(AgenticUsageLoader.parseFlexibleTimestamp) else { return }
        appendCodexRecord(
            isResponse: isResponse, timestamp: timestamp, ordinal: raw.ordinal,
            responseID: payload.responseID, responseUsage: payload.usage,
            threadUsage: payload.threadTokenUsage, totalTokenUsage: payload.info?.totalTokenUsage,
            lastTokenUsage: payload.info?.lastTokenUsage, state: &state, into: &records
        )
    }

    private static func appendCodexRecord(
        isResponse: Bool, timestamp: Date, ordinal: Int?, responseID: String?,
        responseUsage: RawCodexTokenUsage?, threadUsage: RawCodexTokenUsage?,
        totalTokenUsage: RawCodexTokenUsage?, lastTokenUsage: RawCodexTokenUsage?,
        state: inout AgenticUsageLoader.CodexState, into records: inout [AgenticUsageRecord]
    ) {
        let total = isResponse ? threadUsage : totalTokenUsage
        let previous = state.totals
        if let total { state.totals = total }
        let usage: RawCodexTokenUsage
        if isResponse {
            guard let responseUsage else { return }
            usage = responseUsage
            state.lastResponseUsage = usage
        } else {
            if let total, total == previous { return }
            if let last = lastTokenUsage {
                if last == state.lastResponseUsage {
                    state.lastResponseUsage = nil
                    return
                }
                usage = last
            } else if let total {
                usage = total.subtracting(previous)
            } else { return }
            state.lastResponseUsage = nil
        }

        let input = max(0, usage.inputTokens ?? 0)
        let cached = min(input, max(0, usage.cachedInputTokens ?? 0))
        let cacheWrite = min(input - cached, max(0, usage.cacheWriteInputTokens ?? 0))
        let output = max(0, usage.outputTokens ?? 0)
        let reasoning = usage.reasoningOutputTokens.map { max(0, $0) }
        guard input > 0 || output > 0 else { return }

        let identity = responseID ?? (total == nil ? (ordinal.map(String.init) ?? timestamp.description) : "cumulative")
        let session = state.sessionID ?? "legacy"
        let dedupKey = makeCodexDedupKey(
            session: session, identity: identity,
            input: input, cached: cached, cacheWrite: cacheWrite, output: output,
            reasoning: reasoning ?? -1,
            tIn: total?.inputTokens ?? -1, tCached: total?.cachedInputTokens ?? -1,
            tWrite: total?.cacheWriteInputTokens ?? -1, tOut: total?.outputTokens ?? -1
        )
        var record = AgenticUsageRecord(
            provider: .codex, dedupKey: dedupKey, model: state.model ?? "gpt-unknown", timestamp: timestamp,
            inputTokens: input - cached - cacheWrite, cacheWriteTokens: cacheWrite, cacheWrite1hTokens: 0,
            cacheReadTokens: cached, outputTokens: output, thinkingTokens: reasoning,
            isFast: state.serviceTier == "fast" || state.serviceTier == "priority", nativeCostUSD: nil
        )
        record.serviceTier = state.serviceTier
        records.append(record)
    }

    private static func makeCodexDedupKey(
        session: String, identity: String,
        input: Int, cached: Int, cacheWrite: Int, output: Int, reasoning: Int,
        tIn: Int, tCached: Int, tWrite: Int, tOut: Int
    ) -> String {
        let sLen = session.utf8.count
        let iLen = identity.utf8.count
        return String(unsafeUninitializedCapacity: 3 + sLen + 1 + iLen + 9 * 22) { buf in
            guard let dst = buf.baseAddress else { return 0 }
            var pos = 0
            dst[pos] = 0x78; pos &+= 1 // 'x'
            dst[pos] = 0x1F; pos &+= 1
            for b in session.utf8 { dst[pos] = b; pos &+= 1 }
            dst[pos] = 0x1F; pos &+= 1
            for b in identity.utf8 { dst[pos] = b; pos &+= 1 }
            @inline(__always)
            func appendInt(_ v: Int) {
                dst[pos] = 0x1F; pos &+= 1
                var n = v
                if n < 0 {
                    dst[pos] = 0x2D; pos &+= 1
                    if n == Int.min {
                        let s = "9223372036854775808"
                        for b in s.utf8 { dst[pos] = b; pos &+= 1 }
                        return
                    }
                    n = -n
                }
                if n < 10 { dst[pos] = UInt8(48 + n); pos &+= 1; return }
                let start = pos
                while n > 0 {
                    dst[pos] = UInt8(48 + n % 10); pos &+= 1
                    n /= 10
                }
                var lo = start; var hi = pos - 1
                while lo < hi {
                    let t = dst[lo]; dst[lo] = dst[hi]; dst[hi] = t
                    lo &+= 1; hi &-= 1
                }
            }
            appendInt(input); appendInt(cached); appendInt(cacheWrite); appendInt(output); appendInt(reasoning)
            appendInt(tIn); appendInt(tCached); appendInt(tWrite); appendInt(tOut)
            return pos
        }
    }

    // MARK: Grok

    static func decodeGrok(
        base: UnsafePointer<UInt8>, count: Int, state: inout AgenticUsageLoader.ParseState
    ) {
        if decodeGrokFast(base: base, count: count, state: &state) { return }
        decodeGrokFallback(from: Data(bytes: base, count: count), decoder: state.decoder, into: &state.records)
    }

    private struct FastGrokUsage {
        var inputTokens: Int?
        var outputTokens: Int?
        var totalTokens: Int?
        var cachedReadTokens: Int?
        var reasoningTokens: Int?
        var costUsdTicks: Int?
        var perModel: [(String, FastGrokUsage)] = []
    }

    private static func readGrokUsage(
        _ r: inout FastUsageJSON, base: UnsafePointer<UInt8>, depth: Int, allowNested: Bool
    ) -> FastGrokUsage?? {
        if r.skipNull() { return .some(nil) }
        var u = FastGrokUsage()
        var escape = false
        let ok = r.forEachObjectField(depth: depth) { k, inner in
            if k.equals(base, "inputTokens") { return inner.readIntOrNull(into: &u.inputTokens) }
            if k.equals(base, "outputTokens") { return inner.readIntOrNull(into: &u.outputTokens) }
            if k.equals(base, "totalTokens") { return inner.readIntOrNull(into: &u.totalTokens) }
            if k.equals(base, "cachedReadTokens") { return inner.readIntOrNull(into: &u.cachedReadTokens) }
            if k.equals(base, "reasoningTokens") { return inner.readIntOrNull(into: &u.reasoningTokens) }
            if k.equals(base, "costUsdTicks") { return inner.readIntOrNull(into: &u.costUsdTicks) }
            if allowNested, k.equals(base, "modelUsage") {
                if inner.skipNull() { return true }
                return inner.forEachObjectField(depth: depth + 1) { mk, mr in
                    guard let modelName = mk.makeString(base) else { escape = true; return false }
                    guard let sub = readGrokUsage(&mr, base: base, depth: depth + 2, allowNested: false) else { return false }
                    if let sub { u.perModel.append((modelName, sub)) }
                    return true
                }
            }
            return inner.skipValue(depth: depth + 1)
        }
        guard ok, !escape else { return nil }
        return .some(u)
    }

    private static func decodeGrokFast(
        base: UnsafePointer<UInt8>, count: Int, state: inout AgenticUsageLoader.ParseState
    ) -> Bool {
        var reader = FastUsageJSON(base: base, count: count)
        var epochSeconds: Double?
        var updateKind: FastUsageJSON.ByteSlice?
        var usage: FastGrokUsage?
        var escape = false

        let ok = reader.forEachObjectField(depth: 0) { key, r in
            if key.equals(base, "timestamp") { return r.readDoubleOrNull(into: &epochSeconds) }
            if key.equals(base, "params") {
                if r.skipNull() { return true }
                return r.forEachObjectField(depth: 1) { pk, pr in
                    if pk.equals(base, "update") {
                        if pr.skipNull() { return true }
                        return pr.forEachObjectField(depth: 2) { uk, ur in
                            if uk.equals(base, "sessionUpdate") {
                                return ur.readUnescapedStringOrNull(into: &updateKind, escape: &escape)
                            }
                            if uk.equals(base, "usage") {
                                guard let u = readGrokUsage(&ur, base: base, depth: 3, allowNested: true) else { return false }
                                usage = u; return true
                            }
                            return ur.skipValue(depth: 3)
                        }
                    }
                    return pr.skipValue(depth: 2)
                }
            }
            return r.skipValue(depth: 1)
        }
        guard ok, !escape, reader.atEnd() else { return false }
        guard updateKind?.equals(base, "turn_completed") == true, let usage, let epochSeconds else { return true }
        let timestamp = Date(timeIntervalSince1970: TimeInterval(epochSeconds))
        let activePerModel = usage.perModel.filter { _, use in
            (use.inputTokens ?? 0) > 0 || (use.outputTokens ?? 0) > 0 || (use.totalTokens ?? 0) > 0
        }
        if activePerModel.isEmpty {
            appendGrok(usage: usage, model: "grok-unknown", timestamp: timestamp, into: &state.records)
        } else {
            let ordered = activePerModel.count <= 1 ? activePerModel : activePerModel.sorted { $0.0 < $1.0 }
            for (model, use) in ordered {
                appendGrok(usage: use, model: model, timestamp: timestamp, into: &state.records)
            }
        }
        return true
    }

    private static func appendGrok(
        usage: FastGrokUsage, model: String, timestamp: Date, into records: inout [AgenticUsageRecord]
    ) {
        let input = max(0, usage.inputTokens ?? 0)
        let cached = min(input, max(0, usage.cachedReadTokens ?? 0))
        records.append(AgenticUsageRecord(
            provider: .grok, dedupKey: nil, model: model, timestamp: timestamp,
            inputTokens: input - cached, cacheWriteTokens: 0, cacheWrite1hTokens: 0,
            cacheReadTokens: cached, outputTokens: max(0, usage.outputTokens ?? 0),
            thinkingTokens: usage.reasoningTokens, isFast: false,
            nativeCostUSD: usage.costUsdTicks.flatMap { $0 >= 0 ? Double($0) / 1e10 : nil }
        ))
    }

    private static func decodeGrokFallback(from line: Data, decoder: JSONDecoder, into records: inout [AgenticUsageRecord]) {
        guard let raw = try? decoder.decode(RawGrokLine.self, from: line),
              let update = raw.params?.update, update.sessionUpdate == "turn_completed",
              let usage = update.usage, let epochSeconds = raw.timestamp else { return }
        let timestamp = Date(timeIntervalSince1970: TimeInterval(epochSeconds))
        let perModel = usage.modelUsage?.filter { _, use in
            (use.inputTokens ?? 0) > 0 || (use.outputTokens ?? 0) > 0 || (use.totalTokens ?? 0) > 0
        } ?? [:]
        if perModel.isEmpty {
            appendRawGrok(usage: usage, model: "grok-unknown", timestamp: timestamp, into: &records)
        } else {
            for (model, use) in perModel.sorted(by: { $0.key < $1.key }) {
                appendRawGrok(usage: use, model: model, timestamp: timestamp, into: &records)
            }
        }
    }

    private static func appendRawGrok(
        usage: RawGrokUsage, model: String, timestamp: Date, into records: inout [AgenticUsageRecord]
    ) {
        let input = max(0, usage.inputTokens ?? 0)
        let cached = min(input, max(0, usage.cachedReadTokens ?? 0))
        records.append(AgenticUsageRecord(
            provider: .grok, dedupKey: nil, model: model, timestamp: timestamp,
            inputTokens: input - cached, cacheWriteTokens: 0, cacheWrite1hTokens: 0,
            cacheReadTokens: cached, outputTokens: max(0, usage.outputTokens ?? 0),
            thinkingTokens: usage.reasoningTokens, isFast: false,
            nativeCostUSD: usage.costUsdTicks.flatMap { $0 >= 0 ? Double($0) / 1e10 : nil }
        ))
    }

    // MARK: Kimi

    static func decodeKimi(
        base: UnsafePointer<UInt8>, count: Int, state: inout AgenticUsageLoader.ParseState
    ) -> AgenticUsageRecord? {
        switch decodeKimiFast(base: base, count: count, state: &state) {
        case .parsed(let rec): return rec
        case .ignored: return nil
        case .fallback:
            return decodeKimiFallback(from: Data(bytes: base, count: count), decoder: state.decoder)
        }
    }

    private static func decodeKimiFast(
        base: UnsafePointer<UInt8>, count: Int, state: inout AgenticUsageLoader.ParseState
    ) -> FastUsageJSON.DecodeResult<AgenticUsageRecord> {
        var reader = FastUsageJSON(base: base, count: count)
        var typeSlice: FastUsageJSON.ByteSlice?
        var scopeSlice: FastUsageJSON.ByteSlice?
        var modelSlice: FastUsageJSON.ByteSlice?
        var epochMs: Double?
        var hasUsage = false
        var inputOther: Int?
        var output: Int?
        var cacheRead: Int?
        var cacheCreate: Int?
        var escape = false

        let ok = reader.forEachObjectField(depth: 0) { key, r in
            if key.equals(base, "type") { return r.readUnescapedStringOrNull(into: &typeSlice, escape: &escape) }
            if key.equals(base, "usageScope") { return r.readUnescapedStringOrNull(into: &scopeSlice, escape: &escape) }
            if key.equals(base, "model") { return r.readUnescapedStringOrNull(into: &modelSlice, escape: &escape) }
            if key.equals(base, "time") { return r.readDoubleOrNull(into: &epochMs) }
            if key.equals(base, "usage") {
                if r.skipNull() { return true }
                hasUsage = true
                return r.forEachObjectField(depth: 1) { uk, ur in
                    if uk.equals(base, "inputOther") { return ur.readIntOrNull(into: &inputOther) }
                    if uk.equals(base, "output") { return ur.readIntOrNull(into: &output) }
                    if uk.equals(base, "inputCacheRead") { return ur.readIntOrNull(into: &cacheRead) }
                    if uk.equals(base, "inputCacheCreation") { return ur.readIntOrNull(into: &cacheCreate) }
                    return ur.skipValue(depth: 2)
                }
            }
            return r.skipValue(depth: 1)
        }
        guard ok, !escape, reader.atEnd() else { return .fallback }
        guard typeSlice?.equals(base, "usage.record") == true,
              scopeSlice?.equals(base, "turn") == true,
              hasUsage, let modelSlice, let epochMs else { return .ignored }
        guard let interned = state.modelCache.lookup(base: base, slice: modelSlice, transform: { raw in
            raw.hasPrefix("kimi-code/") ? String(raw.dropFirst("kimi-code/".count)) : raw
        }), let model = interned else { return .fallback }
        return .parsed(AgenticUsageRecord(
            provider: .kimi, dedupKey: nil, model: model,
            timestamp: Date(timeIntervalSince1970: TimeInterval(epochMs) / 1000),
            inputTokens: max(0, inputOther ?? 0), cacheWriteTokens: max(0, cacheCreate ?? 0), cacheWrite1hTokens: 0,
            cacheReadTokens: max(0, cacheRead ?? 0), outputTokens: max(0, output ?? 0),
            thinkingTokens: nil, isFast: false, nativeCostUSD: nil
        ))
    }

    private static func decodeKimiFallback(from line: Data, decoder: JSONDecoder) -> AgenticUsageRecord? {
        guard let raw = try? decoder.decode(RawKimiLine.self, from: line),
              raw.type == "usage.record", raw.usageScope == "turn",
              let usage = raw.usage, let rawModel = raw.model, let epochMilliseconds = raw.time else { return nil }
        let model = rawModel.hasPrefix("kimi-code/") ? String(rawModel.dropFirst("kimi-code/".count)) : rawModel
        return AgenticUsageRecord(
            provider: .kimi, dedupKey: nil, model: model,
            timestamp: Date(timeIntervalSince1970: TimeInterval(epochMilliseconds) / 1000),
            inputTokens: max(0, usage.inputOther ?? 0), cacheWriteTokens: max(0, usage.inputCacheCreation ?? 0),
            cacheWrite1hTokens: 0, cacheReadTokens: max(0, usage.inputCacheRead ?? 0),
            outputTokens: max(0, usage.output ?? 0), thinkingTokens: nil, isFast: false, nativeCostUSD: nil
        )
    }
}

// MARK: - Raw JSONL shapes (fallback Codable structs)

enum RawFlexibleTimestamp: Decodable, Sendable {
    case iso(String)
    case epoch(Double)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            self = .iso(string)
        } else {
            self = .epoch(try container.decode(Double.self))
        }
    }
}

private struct RawClaudeLine: Decodable {
    let type: String?; let requestId: String?; let timestamp: String?; let message: RawClaudeMessage?
}

private struct RawClaudeMessage: Decodable {
    let id: String?; let model: String?; let usage: RawClaudeUsage?
}

private struct RawClaudeUsage: Decodable {
    let inputTokens: Int?; let cacheCreationInputTokens: Int?; let cacheReadInputTokens: Int?; let outputTokens: Int?
    let speed: String?; let serviceTier: String?; let inferenceGeo: String?
    let cacheCreation: RawClaudeCacheCreation?; let outputTokensDetails: RawClaudeOutputTokensDetails?

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens", cacheCreationInputTokens = "cache_creation_input_tokens"
        case cacheReadInputTokens = "cache_read_input_tokens", outputTokens = "output_tokens"
        case speed, serviceTier = "service_tier", inferenceGeo = "inference_geo"
        case cacheCreation = "cache_creation", outputTokensDetails = "output_tokens_details"
    }
}

private struct RawClaudeCacheCreation: Decodable {
    let ephemeral5mInputTokens: Int?; let ephemeral1hInputTokens: Int?

    enum CodingKeys: String, CodingKey {
        case ephemeral5mInputTokens = "ephemeral_5m_input_tokens"
        case ephemeral1hInputTokens = "ephemeral_1h_input_tokens"
    }
}

private struct RawClaudeOutputTokensDetails: Decodable {
    let thinkingTokens: Int?

    enum CodingKeys: String, CodingKey { case thinkingTokens = "thinking_tokens" }
}

struct RawCodexLine: Decodable {
    let type: String?; let timestamp: RawFlexibleTimestamp?; let ordinal: Int?; let payload: RawCodexPayload?
}

struct RawCodexPayload: Decodable {
    let id: String?; let threadID: String?; let sessionID: String?; let responseID: String?; let serviceTier: String?
    let usage: RawCodexTokenUsage?; let threadTokenUsage: RawCodexTokenUsage?
    let type: String?; let model: String?
    let collaborationMode: RawCodexCollaborationMode?; let state: RawCodexWorldState?; let info: RawCodexTokenInfo?

    enum CodingKeys: String, CodingKey {
        case id, threadID = "thread_id", sessionID = "session_id", responseID = "response_id"
        case serviceTier = "service_tier", usage, threadTokenUsage = "thread_token_usage"
        case type, model, collaborationMode = "collaboration_mode", state, info
    }
}

struct RawCodexWorldState: Decodable {
    let collaborationMode: RawCodexCollaborationMode?

    enum CodingKeys: String, CodingKey { case collaborationMode = "collaboration_mode" }
}

struct RawCodexCollaborationMode: Decodable {
    let model: String?; let settings: RawCodexCollaborationSettings?
    var resolvedModel: String? { model ?? settings?.model }
}

struct RawCodexCollaborationSettings: Decodable { let model: String? }

struct RawCodexTokenInfo: Decodable {
    let totalTokenUsage: RawCodexTokenUsage?; let lastTokenUsage: RawCodexTokenUsage?

    enum CodingKeys: String, CodingKey {
        case totalTokenUsage = "total_token_usage", lastTokenUsage = "last_token_usage"
    }
}

struct RawCodexTokenUsage: Codable, Equatable, Sendable {
    let inputTokens: Int?; let cachedInputTokens: Int?; let cacheWriteInputTokens: Int?
    let outputTokens: Int?; let reasoningOutputTokens: Int?

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens", cachedInputTokens = "cached_input_tokens"
        case cacheWriteInputTokens = "cache_write_input_tokens", outputTokens = "output_tokens"
        case reasoningOutputTokens = "reasoning_output_tokens"
    }

    init(
        inputTokens: Int?, cachedInputTokens: Int?, cacheWriteInputTokens: Int?,
        outputTokens: Int?, reasoningOutputTokens: Int?
    ) {
        self.inputTokens = inputTokens; self.cachedInputTokens = cachedInputTokens
        self.cacheWriteInputTokens = cacheWriteInputTokens; self.outputTokens = outputTokens
        self.reasoningOutputTokens = reasoningOutputTokens
    }

    func subtracting(_ previous: RawCodexTokenUsage?) -> RawCodexTokenUsage {
        func delta(_ current: Int?, _ earlier: Int?) -> Int? {
            guard let current else { return nil }
            return max(0, current - (earlier ?? 0))
        }
        return RawCodexTokenUsage(
            inputTokens: delta(inputTokens, previous?.inputTokens),
            cachedInputTokens: delta(cachedInputTokens, previous?.cachedInputTokens),
            cacheWriteInputTokens: delta(cacheWriteInputTokens, previous?.cacheWriteInputTokens),
            outputTokens: delta(outputTokens, previous?.outputTokens),
            reasoningOutputTokens: delta(reasoningOutputTokens, previous?.reasoningOutputTokens)
        )
    }
}

private struct RawGrokLine: Decodable { let timestamp: Double?; let params: RawGrokParams? }
private struct RawGrokParams: Decodable { let update: RawGrokUpdate? }
private struct RawGrokUpdate: Decodable { let sessionUpdate: String?; let usage: RawGrokUsage? }
private struct RawGrokUsage: Decodable {
    let inputTokens: Int?; let outputTokens: Int?; let totalTokens: Int?
    let cachedReadTokens: Int?; let reasoningTokens: Int?; let costUsdTicks: Int?
    let modelUsage: [String: RawGrokUsage]?
}

private struct RawKimiLine: Decodable {
    let type: String?; let model: String?; let usage: RawKimiUsage?; let usageScope: String?; let time: Double?
}
private struct RawKimiUsage: Decodable {
    let inputOther: Int?; let output: Int?; let inputCacheRead: Int?; let inputCacheCreation: Int?
}
