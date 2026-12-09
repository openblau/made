import Foundation
import zlib

/// The CLI or editor a usage record came from. Local log parsing lives in
/// `AgenticUsageLoader`; Cursor's dashboard history uses `CursorUsageHistory`.
enum AgenticProvider: String, Sendable, CaseIterable, Codable {
    case claude
    case codex
    case cursor
    case grok
    case kimi
    /// Google's agent CLIs: Antigravity (`agy`) and Gemini CLI.
    case gemini

    var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .grok: "Grok"
        case .kimi: "Kimi"
        case .gemini: "Gemini"
        }
    }

    /// Asset-catalog brand mark, shared with the Plan Usage inspector cards.
    var brandSymbol: String {
        switch self {
        case .claude: "BrandAnthropic"
        case .codex: "BrandOpenAI"
        case .cursor: "BrandCursor"
        case .grok: "BrandGrok"
        case .kimi: "BrandMoonshot"
        case .gemini: "BrandGemini"
        }
    }
}

/// One priced agent-CLI API call, parsed from a local usage log
/// (`~/.claude/projects`, `~/.codex/sessions`, `~/.grok/sessions`,
/// `~/.kimi-code`, or `~/.gemini`).
///
/// The same call can be replayed into several log files (Claude Code replays
/// assistant messages; Codex replays session history on resume), so records
/// only become billable after `AgenticUsageLoader` deduplicates on
/// `dedupKey`. Token counts are kept in the raw categories the APIs report;
/// `AgenticUsagePricing` turns them into dollars.
struct AgenticUsageRecord: Sendable, Equatable, Codable {
    let provider: AgenticProvider
    /// Provider-scoped identity for deduplication, or `nil` for records that
    /// never deduplicate (Grok and Kimi logs are append-once).
    let dedupKey: String?
    /// Canonical model identifier: aliases resolved, provider prefixes and
    /// date suffixes stripped by the provider's parser.
    let model: String
    /// The record's timestamp (UTC).
    let timestamp: Date
    /// Uncached input tokens.
    let inputTokens: Int
    /// All cache-write tokens.
    let cacheWriteTokens: Int
    /// Portion of `cacheWriteTokens` written with a 1-hour TTL
    /// (`usage.cache_creation.ephemeral_1h_input_tokens`, Claude only). Kept
    /// separately so pricing can bill 1h writes at their own multiplier.
    let cacheWrite1hTokens: Int
    /// Cache-read tokens.
    let cacheReadTokens: Int
    let outputTokens: Int
    /// Reasoning/thinking output tokens. `nil` means "not reported", not
    /// zero — only some providers and versions log it.
    let thinkingTokens: Int?
    /// Whether the call billed at the priority tier (Claude `speed: "fast"`).
    let isFast: Bool
    /// Exact USD cost reported by the source (Grok logs or Cursor history).
    /// When present it wins over the pricing table.
    let nativeCostUSD: Double?

    /// Logged processing tier and geography; absent metadata uses standard
    /// global API-equivalent rates.
    var serviceTier: String? = nil
    var inferenceGeo: String? = nil

    /// Cursor and Antigravity resell other providers' models: those keep
    /// their own series identity while sharing the underlying API rates.
    var pricingModel: String {
        AgenticModel.resoldModel(model)?.model ?? model
    }

    /// Every token the API processed for this call.
    var totalTokens: Int {
        inputTokens + cacheWriteTokens + cacheReadTokens + outputTokens
    }

    /// All input-side tokens, cached or not — the denominator for the
    /// "% of observed input" stat and the >200k pricing-tier trigger.
    var observedInputTokens: Int {
        inputTokens + cacheWriteTokens + cacheReadTokens
    }
}

/// Model-identity policy: canonical ids, display names, and the fixed
/// presentation order shared by the chart legend, color palette, and lists.
enum AgenticModel {
    /// Canonicalizes a raw Claude `message.model` value, or returns `nil`
    /// when the record must be skipped entirely (`<synthetic>` placeholder
    /// responses carry no real cost).
    static func canonicalize(_ raw: String) -> String? {
        guard raw != "<synthetic>" else { return nil }
        let model = aliases[raw] ?? raw
        return strippingDateSuffix(model)
    }

    /// Canonicalizes a model id logged by the Antigravity CLI. Its ids carry
    /// the session's reasoning effort ("gemini-4-neon-high"), which selects
    /// a thinking budget rather than a separately priced model. Claude and
    /// GPT models it serves are namespaced, like Cursor's, so they chart as
    /// Antigravity usage instead of merging into Claude Code's or Codex's
    /// series.
    static func canonicalizeAntigravity(_ raw: String) -> String {
        var model = raw
        for suffix in antigravityEffortSuffixes where model.hasSuffix(suffix) {
            model = String(model.dropLast(suffix.count))
            break
        }
        return model.hasPrefix("gemini-") ? model : antigravityPrefix + model
    }

    private static let antigravityEffortSuffixes = ["-minimal", "-low", "-medium", "-xhigh", "-high", "-max"]
    private static let cursorPrefix = "cursor/"
    private static let antigravityPrefix = "antigravity/"

    /// Splits a namespaced id ("cursor/gpt-6-sol") into the reseller's name
    /// and the underlying model, or returns `nil` for a first-party id.
    static func resoldModel(_ canonical: String) -> (reseller: String, model: String)? {
        if canonical.hasPrefix(cursorPrefix) {
            return ("Cursor", String(canonical.dropFirst(cursorPrefix.count)))
        }
        if canonical.hasPrefix(antigravityPrefix) {
            return ("Antigravity", String(canonical.dropFirst(antigravityPrefix.count)))
        }
        return nil
    }

    /// Bare aliases occasionally logged in place of full identifiers.
    private static let aliases: [String: String] = [
        "fable": "claude-fable-5",
        "haiku": "claude-haiku-4-5",
    ]

    /// "claude-haiku-4-5-20251001" -> "claude-haiku-4-5".
    private static func strippingDateSuffix(_ model: String) -> String {
        let trimmed: String? = model.utf8.withContiguousStorageIfAvailable { buf -> String? in
            guard let base = buf.baseAddress else { return nil }
            let n = buf.count
            // OpenAI snapshots use a hyphenated ISO date (-YYYY-MM-DD, 11 bytes).
            if n > 11,
               base[n - 11] == 0x2D, base[n - 6] == 0x2D, base[n - 3] == 0x2D,
               isDigits(base, from: n - 10, count: 4),
               isDigits(base, from: n - 5, count: 2),
               isDigits(base, from: n - 2, count: 2) {
                return String(decoding: UnsafeBufferPointer(start: base, count: n - 11), as: UTF8.self)
            }
            // Claude snapshots use -YYYYMMDD (9 bytes).
            if n > 9,
               base[n - 9] == 0x2D,
               isDigits(base, from: n - 8, count: 8) {
                return String(decoding: UnsafeBufferPointer(start: base, count: n - 9), as: UTF8.self)
            }
            return nil
        } ?? nil
        if let trimmed { return trimmed }
        if model.utf8.withContiguousStorageIfAvailable({ _ in true }) == true { return model }
        if model.count > 11 {
            let suffix = model.suffix(11)
            let parts = suffix.dropFirst().split(separator: "-")
            if suffix.first == "-", parts.map(\.count) == [4, 2, 2],
               parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
                return String(model.dropLast(11))
            }
        }
        guard model.count > 9 else { return model }
        let suffix = model.suffix(9)
        guard suffix.first == "-", suffix.dropFirst().allSatisfy(\.isNumber) else { return model }
        return String(model.dropLast(9))
    }

    @inline(__always)
    private static func isDigits(_ base: UnsafePointer<UInt8>, from start: Int, count: Int) -> Bool {
        for i in start..<(start + count) {
            let b = base[i]
            if b < 48 || b > 57 { return false }
        }
        return true
    }

    /// Human name for a canonical id: "claude-opus-4-8" -> "Opus 4.8",
    /// "gemini-4-neon" -> "Gemini 4 Neon". Other ids are already presentable
    /// ("gpt-5.6-sol", "k3") and pass through unchanged, as do unrecognized
    /// shapes, so nothing renders blank.
    static func displayName(for canonical: String) -> String {
        if let resold = resoldModel(canonical) {
            return resold.reseller + " · " + displayName(for: resold.model)
        }
        if canonical.hasPrefix("gemini-") {
            return canonical.split(separator: "-")
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: " ")
        }
        guard canonical.hasPrefix("claude-") else { return canonical }
        let parts = canonical.dropFirst("claude-".count).split(separator: "-")
        guard let family = parts.first, !family.isEmpty else { return canonical }
        let version = parts.dropFirst()
        guard !version.isEmpty, version.allSatisfy({ $0.allSatisfy(\.isNumber) }) else {
            return canonical
        }
        return family.prefix(1).uppercased() + family.dropFirst() + " " + version.joined(separator: ".")
    }

    /// Fixed presentation order, grouped by provider. The chart color scale,
    /// legend, stacking order, and hero list all follow this so a model keeps
    /// its identity as range filters change the set of visible series. Models
    /// not listed here sort after all known ones; pricing is resolved separately.
    static let presentationOrder: [String] = [
        "claude-opus-5-5",
        "claude-sonnet-5-5",
        "claude-opus-5",
        "claude-fable-5-1",
        "claude-fable-5",
        "claude-opus-4-8",
        "claude-opus-4-7",
        "claude-opus-4-6",
        "claude-opus-4-5",
        "claude-sonnet-5",
        "claude-sonnet-4-6",
        "claude-sonnet-4-5",
        "claude-haiku-4-5",
        "claude-mythos-5-1",
        "claude-mythos-5",
        "gpt-6-astra",
        "gpt-6.1-sol",
        "gpt-6-sol",
        "gpt-6-luna",
        "gpt-5.6-sol",
        "gpt-5.5",
        "gpt-5.4",
        "gpt-5.3-codex",
        "gpt-5.3-codex-spark",
        "gpt-5.2-codex",
        "gpt-5.1-codex-mini",
        "gpt-5-codex",
        "gpt-5",
        "grok-4.7-build",
        "grok-4.7",
        "grok-4.6-build",
        "grok-4.6",
        "grok-4.5-build",
        "grok-4.5",
        "k3",
        "k3-256k",
        "k3-max",
        "kimi-k3",
        "moonshot-ai/kimi-k3",
        "kimi-for-coding",
        "kimi-for-coding-highspeed",
        "gemini-4-neon",
        "gemini-4-carbon",
        "gemini-4-argon",
        "gemini-4-hydrogen",
        "gemini-3.8-flash",
        "gemini-3.1-pro-preview",
    ]

    private static let presentationOrderIndex: [String: Int] = Dictionary(
        uniqueKeysWithValues: presentationOrder.enumerated().map { ($0.element, $0.offset) }
    )

    /// Sort key into `presentationOrder`; unknown models share the tail slot.
    static func orderIndex(for canonical: String) -> Int {
        presentationOrderIndex[canonical] ?? presentationOrder.count
    }
}

// MARK: - Compact Versioned Binary Cache ("MAGU")

enum UsageBinaryCache {
    private static let magic: (UInt8, UInt8, UInt8, UInt8) = (0x4D, 0x41, 0x47, 0x55) // "MAGU"
    private static let headerBytes = 16
    private static let maxStrings = 1_000_000
    private static let maxEntries = 1_000_000
    private static let maxStringBytes = 65_536

    static func hasMagicHeader(_ data: Data) -> Bool {
        guard data.count >= headerBytes else { return false }
        return data.withUnsafeBytes { raw in
            guard let b = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            return b[0] == magic.0 && b[1] == magic.1 && b[2] == magic.2 && b[3] == magic.3
        }
    }

    static func encode(_ cache: AgenticUsageLoader.PersistedCache, maxBytes: Int) -> Data? {
        var stringTable: [String] = []
        var stringIndex: [String: UInt32] = [:]
        func intern(_ s: String) -> UInt32 {
            if let existing = stringIndex[s] { return existing }
            let idx = UInt32(stringTable.count)
            stringTable.append(s)
            stringIndex[s] = idx
            return idx
        }

        var recordEstimate = 0
        for entry in cache.entries.values {
            recordEstimate += entry.totalRecordCount
            if let m = entry.codex.model { _ = intern(m) }
            if let sid = entry.codex.sessionID { _ = intern(sid) }
            if let st = entry.codex.serviceTier { _ = intern(st) }
            for rec in entry.records {
                _ = intern(rec.model)
                if let st = rec.serviceTier { _ = intern(st) }
                if let geo = rec.inferenceGeo { _ = intern(geo) }
            }
            for rec in entry.trailingRecords {
                _ = intern(rec.model)
                if let st = rec.serviceTier { _ = intern(st) }
                if let geo = rec.inferenceGeo { _ = intern(geo) }
            }
        }

        var payload: [UInt8] = []
        payload.reserveCapacity(min(maxBytes, max(4096, recordEstimate * 40 + cache.entries.count * 128)))

        appendVarint(UInt64(stringTable.count), to: &payload)
        for s in stringTable {
            appendRawString(s, to: &payload)
        }

        appendVarint(UInt64(cache.entries.count), to: &payload)
        for (path, entry) in cache.entries {
            guard payload.count <= maxBytes else { return nil }
            appendRawString(path, to: &payload)
            payload.append(providerToByte(entry.provider))
            if let id = entry.identity {
                payload.append(1)
                appendFixed(id.device, to: &payload)
                appendFixed(id.inode, to: &payload)
            } else {
                payload.append(0)
            }
            appendVarint(UInt64(max(0, entry.size)), to: &payload)
            appendFixed(entry.modificationDate.timeIntervalSince1970.bitPattern, to: &payload)
            appendVarint(UInt64(max(0, entry.committedOffset)), to: &payload)
            appendVarint(UInt64(entry.trailingLine.count), to: &payload)
            payload.append(contentsOf: entry.trailingLine)
            let entryFlags: UInt8 = (entry.trailingLineIsOversized ? 1 : 0) | (entry.trailingLineNeedsWarning ? 2 : 0)
            payload.append(entryFlags)
            encodeCodexState(entry.codex, intern: intern, to: &payload)
            appendVarint(UInt64(max(0, entry.skippedLineCount)), to: &payload)
            appendVarint(UInt64(max(0, entry.trailingSkippedLineCount)), to: &payload)
            appendVarint(UInt64(entry.records.count), to: &payload)
            for rec in entry.records { encodeRecord(rec, intern: intern, to: &payload) }
            appendVarint(UInt64(entry.trailingRecords.count), to: &payload)
            for rec in entry.trailingRecords { encodeRecord(rec, intern: intern, to: &payload) }
        }

        let totalSize = headerBytes + payload.count
        guard totalSize <= maxBytes else { return nil }
        let checksum: UInt32 = payload.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), !payload.isEmpty else { return 0 }
            return UInt32(truncatingIfNeeded: crc32(0, ptr, uInt(payload.count)))
        }
        var out = Data(capacity: totalSize)
        out.append(contentsOf: [magic.0, magic.1, magic.2, magic.3])
        var ver = UInt32(cache.version).littleEndian
        var crc = checksum.littleEndian
        var flags = UInt32(0).littleEndian
        withUnsafeBytes(of: &ver) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &crc) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &flags) { out.append(contentsOf: $0) }
        out.append(contentsOf: payload)
        return out
    }

    static func decode(
        _ data: Data, expectedVersion: Int, maxRecords: Int
    ) -> AgenticUsageLoader.PersistedCache? {
        guard data.count >= headerBytes else { return nil }
        return data.withUnsafeBytes { raw -> AgenticUsageLoader.PersistedCache? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            guard base[0] == magic.0, base[1] == magic.1, base[2] == magic.2, base[3] == magic.3 else { return nil }
            let version = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
            guard version == expectedVersion else { return nil }
            let storedCRC = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            let payloadLen = data.count - headerBytes
            let actualCRC: UInt32 = payloadLen > 0
                ? UInt32(truncatingIfNeeded: crc32(0, base + headerBytes, uInt(payloadLen))) : 0
            guard storedCRC == actualCRC else { return nil }

            var cursor = BinaryCursor(base: base, count: data.count, pos: headerBytes)
            guard let stringCount64 = cursor.readVarint(), stringCount64 <= UInt64(maxStrings) else { return nil }
            let stringCount = Int(stringCount64)
            var strings: [String] = []
            strings.reserveCapacity(stringCount)
            for _ in 0..<stringCount {
                guard let s = cursor.readString(maxBytes: maxStringBytes) else { return nil }
                strings.append(s)
            }

            guard let entryCount64 = cursor.readVarint(), entryCount64 <= UInt64(maxEntries) else { return nil }
            let entryCount = Int(entryCount64)
            var entries: [String: AgenticUsageLoader.CacheEntry] = [:]
            entries.reserveCapacity(entryCount)
            var totalRecords = 0

            for _ in 0..<entryCount {
                guard let path = cursor.readString(maxBytes: maxStringBytes),
                      let provByte = cursor.readByte(),
                      let provider = byteToProvider(provByte),
                      let hasId = cursor.readByte() else { return nil }
                var identity: AgenticUsageLoader.FileIdentity?
                if hasId == 1 {
                    guard let dev = cursor.readUInt64(), let ino = cursor.readUInt64() else { return nil }
                    identity = AgenticUsageLoader.FileIdentity(device: dev, inode: ino)
                } else if hasId != 0 { return nil }

                guard let size64 = cursor.readVarint(), size64 <= UInt64(Int.max),
                      let mtimeBits = cursor.readUInt64(),
                      let committed64 = cursor.readVarint(), committed64 <= UInt64(Int.max),
                      let trailingLen64 = cursor.readVarint(), trailingLen64 <= UInt64(AgenticUsageLoader.maxLineBytes),
                      let trailingLine = cursor.readData(byteCount: Int(trailingLen64)),
                      let entryFlags = cursor.readByte(),
                      let codex = decodeCodexState(&cursor, strings: strings),
                      let skipped64 = cursor.readVarint(), skipped64 <= UInt64(Int.max),
                      let trailingSkipped64 = cursor.readVarint(), trailingSkipped64 <= 1,
                      let recCount64 = cursor.readVarint(), recCount64 <= UInt64(maxRecords - totalRecords) else { return nil }
                let recCount = Int(recCount64)
                totalRecords += recCount
                var records: [AgenticUsageRecord] = []
                records.reserveCapacity(recCount)
                for _ in 0..<recCount {
                    guard let rec = decodeRecord(&cursor, strings: strings) else { return nil }
                    records.append(rec)
                }
                guard let tRecCount64 = cursor.readVarint(), tRecCount64 <= UInt64(maxRecords - totalRecords) else { return nil }
                let tRecCount = Int(tRecCount64)
                totalRecords += tRecCount
                var trailingRecords: [AgenticUsageRecord] = []
                trailingRecords.reserveCapacity(tRecCount)
                for _ in 0..<tRecCount {
                    guard let rec = decodeRecord(&cursor, strings: strings) else { return nil }
                    trailingRecords.append(rec)
                }

                entries[path] = AgenticUsageLoader.CacheEntry(
                    provider: provider,
                    identity: identity,
                    size: Int(size64),
                    modificationDate: Date(timeIntervalSince1970: Double(bitPattern: mtimeBits)),
                    committedOffset: Int(committed64),
                    trailingLine: trailingLine,
                    trailingLineIsOversized: (entryFlags & 1) != 0,
                    trailingLineNeedsWarning: (entryFlags & 2) != 0,
                    codex: codex,
                    records: records,
                    skippedLineCount: Int(skipped64),
                    trailingRecords: trailingRecords,
                    trailingSkippedLineCount: Int(trailingSkipped64)
                )
            }
            guard cursor.pos == data.count else { return nil }
            return AgenticUsageLoader.PersistedCache(version: version, entries: entries)
        }
    }

    private static func encodeRecord(_ r: AgenticUsageRecord, intern: (String) -> UInt32, to out: inout [UInt8]) {
        var flags: UInt8 = 0
        if r.isFast { flags |= 1 }
        if r.dedupKey != nil { flags |= 2 }
        if r.thinkingTokens != nil { flags |= 4 }
        if r.nativeCostUSD != nil { flags |= 8 }
        if r.serviceTier != nil { flags |= 16 }
        if r.inferenceGeo != nil { flags |= 32 }
        if r.cacheWriteTokens != 0 { flags |= 64 }
        if r.cacheWrite1hTokens != 0 { flags |= 128 }
        out.append(flags)
        out.append(providerToByte(r.provider))
        appendVarint(UInt64(intern(r.model)), to: &out)
        appendFixed(r.timestamp.timeIntervalSince1970.bitPattern, to: &out)
        appendVarint(UInt64(max(0, r.inputTokens)), to: &out)
        appendVarint(UInt64(max(0, r.cacheReadTokens)), to: &out)
        appendVarint(UInt64(max(0, r.outputTokens)), to: &out)
        if r.cacheWriteTokens != 0 { appendVarint(UInt64(max(0, r.cacheWriteTokens)), to: &out) }
        if r.cacheWrite1hTokens != 0 { appendVarint(UInt64(max(0, r.cacheWrite1hTokens)), to: &out) }
        if let t = r.thinkingTokens { appendVarint(UInt64(bitPattern: Int64(t)), to: &out) }
        if let c = r.nativeCostUSD { appendFixed(c.bitPattern, to: &out) }
        if let st = r.serviceTier { appendVarint(UInt64(intern(st)), to: &out) }
        if let geo = r.inferenceGeo { appendVarint(UInt64(intern(geo)), to: &out) }
        if let dk = r.dedupKey { appendRawString(dk, to: &out) }
    }

    private static func decodeRecord(_ c: inout BinaryCursor, strings: [String]) -> AgenticUsageRecord? {
        guard let flags = c.readByte(),
              let provByte = c.readByte(), let provider = byteToProvider(provByte),
              let modelIdx = c.readVarint(), Int(modelIdx) < strings.count,
              let tsBits = c.readUInt64(),
              let inp = c.readVarint(), inp <= UInt64(Int.max),
              let cRead = c.readVarint(), cRead <= UInt64(Int.max),
              let outTok = c.readVarint(), outTok <= UInt64(Int.max) else { return nil }
        var cWrite = 0
        if (flags & 64) != 0 {
            guard let v = c.readVarint(), v <= UInt64(Int.max) else { return nil }
            cWrite = Int(v)
        }
        var cWrite1h = 0
        if (flags & 128) != 0 {
            guard let v = c.readVarint(), v <= UInt64(Int.max) else { return nil }
            cWrite1h = Int(v)
        }
        var thinking: Int?
        if (flags & 4) != 0 {
            guard let v = c.readVarint() else { return nil }
            thinking = Int(Int64(bitPattern: v))
        }
        var nativeCost: Double?
        if (flags & 8) != 0 {
            guard let bits = c.readUInt64() else { return nil }
            nativeCost = Double(bitPattern: bits)
        }
        var serviceTier: String?
        if (flags & 16) != 0 {
            guard let idx = c.readVarint(), Int(idx) < strings.count else { return nil }
            serviceTier = strings[Int(idx)]
        }
        var inferenceGeo: String?
        if (flags & 32) != 0 {
            guard let idx = c.readVarint(), Int(idx) < strings.count else { return nil }
            inferenceGeo = strings[Int(idx)]
        }
        var dedupKey: String?
        if (flags & 2) != 0 {
            guard let dk = c.readString(maxBytes: maxStringBytes) else { return nil }
            dedupKey = dk
        }
        var rec = AgenticUsageRecord(
            provider: provider, dedupKey: dedupKey, model: strings[Int(modelIdx)],
            timestamp: Date(timeIntervalSince1970: Double(bitPattern: tsBits)),
            inputTokens: Int(inp), cacheWriteTokens: cWrite, cacheWrite1hTokens: cWrite1h,
            cacheReadTokens: Int(cRead), outputTokens: Int(outTok), thinkingTokens: thinking,
            isFast: (flags & 1) != 0, nativeCostUSD: nativeCost
        )
        rec.serviceTier = serviceTier
        rec.inferenceGeo = inferenceGeo
        return rec
    }

    private static func encodeCodexState(_ s: AgenticUsageLoader.CodexState, intern: (String) -> UInt32, to out: inout [UInt8]) {
        var flags: UInt8 = 0
        if s.model != nil { flags |= 1 }
        if s.totals != nil { flags |= 2 }
        if s.sessionID != nil { flags |= 4 }
        if s.serviceTier != nil { flags |= 8 }
        if s.lastResponseUsage != nil { flags |= 16 }
        out.append(flags)
        if let m = s.model { appendVarint(UInt64(intern(m)), to: &out) }
        if let t = s.totals { encodeCodexUsage(t, to: &out) }
        if let id = s.sessionID { appendVarint(UInt64(intern(id)), to: &out) }
        if let st = s.serviceTier { appendVarint(UInt64(intern(st)), to: &out) }
        if let l = s.lastResponseUsage { encodeCodexUsage(l, to: &out) }
    }

    private static func decodeCodexState(_ c: inout BinaryCursor, strings: [String]) -> AgenticUsageLoader.CodexState? {
        guard let flags = c.readByte() else { return nil }
        var state = AgenticUsageLoader.CodexState()
        if (flags & 1) != 0 {
            guard let idx = c.readVarint(), Int(idx) < strings.count else { return nil }
            state.model = strings[Int(idx)]
        }
        if (flags & 2) != 0 {
            guard let u = decodeCodexUsage(&c) else { return nil }
            state.totals = u
        }
        if (flags & 4) != 0 {
            guard let idx = c.readVarint(), Int(idx) < strings.count else { return nil }
            state.sessionID = strings[Int(idx)]
        }
        if (flags & 8) != 0 {
            guard let idx = c.readVarint(), Int(idx) < strings.count else { return nil }
            state.serviceTier = strings[Int(idx)]
        }
        if (flags & 16) != 0 {
            guard let u = decodeCodexUsage(&c) else { return nil }
            state.lastResponseUsage = u
        }
        return state
    }

    private static func encodeCodexUsage(_ u: RawCodexTokenUsage, to out: inout [UInt8]) {
        var mask: UInt8 = 0
        if u.inputTokens != nil { mask |= 1 }
        if u.cachedInputTokens != nil { mask |= 2 }
        if u.cacheWriteInputTokens != nil { mask |= 4 }
        if u.outputTokens != nil { mask |= 8 }
        if u.reasoningOutputTokens != nil { mask |= 16 }
        out.append(mask)
        if let v = u.inputTokens { appendVarint(UInt64(bitPattern: Int64(v)), to: &out) }
        if let v = u.cachedInputTokens { appendVarint(UInt64(bitPattern: Int64(v)), to: &out) }
        if let v = u.cacheWriteInputTokens { appendVarint(UInt64(bitPattern: Int64(v)), to: &out) }
        if let v = u.outputTokens { appendVarint(UInt64(bitPattern: Int64(v)), to: &out) }
        if let v = u.reasoningOutputTokens { appendVarint(UInt64(bitPattern: Int64(v)), to: &out) }
    }

    private static func decodeCodexUsage(_ c: inout BinaryCursor) -> RawCodexTokenUsage? {
        guard let mask = c.readByte() else { return nil }
        func readOpt(_ bit: UInt8) -> Int?? {
            guard (mask & bit) != 0 else { return .some(nil) }
            guard let v = c.readVarint() else { return nil }
            return .some(Int(Int64(bitPattern: v)))
        }
        guard let a = readOpt(1), let b = readOpt(2), let d = readOpt(4), let e = readOpt(8), let f = readOpt(16) else { return nil }
        return RawCodexTokenUsage(inputTokens: a, cachedInputTokens: b, cacheWriteInputTokens: d, outputTokens: e, reasoningOutputTokens: f)
    }

    private static func providerToByte(_ p: AgenticProvider) -> UInt8 {
        switch p {
        case .claude: 0; case .codex: 1; case .cursor: 2; case .grok: 3; case .kimi: 4; case .gemini: 5
        }
    }

    private static func byteToProvider(_ b: UInt8) -> AgenticProvider? {
        switch b {
        case 0: .claude; case 1: .codex; case 2: .cursor; case 3: .grok; case 4: .kimi; case 5: .gemini; default: nil
        }
    }

    @inline(__always)
    private static func appendVarint(_ value: UInt64, to out: inout [UInt8]) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
    }

    @inline(__always)
    private static func appendFixed(_ value: UInt64, to out: inout [UInt8]) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }

    private static func appendRawString(_ s: String, to out: inout [UInt8]) {
        let utf8 = s.utf8
        appendVarint(UInt64(utf8.count), to: &out)
        out.append(contentsOf: utf8)
    }

    private struct BinaryCursor {
        let base: UnsafePointer<UInt8>
        let count: Int
        var pos: Int

        @inline(__always)
        mutating func readByte() -> UInt8? {
            guard pos < count else { return nil }
            let b = base[pos]; pos &+= 1; return b
        }

        @inline(__always)
        mutating func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while pos < count {
                let b = base[pos]; pos &+= 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return result }
                shift &+= 7
                if shift >= 64 { return nil }
            }
            return nil
        }

        @inline(__always)
        mutating func readUInt64() -> UInt64? {
            guard pos + 8 <= count else { return nil }
            let raw = UnsafeRawPointer(base).loadUnaligned(fromByteOffset: pos, as: UInt64.self)
            pos &+= 8
            return UInt64(littleEndian: raw)
        }

        mutating func readData(byteCount len: Int) -> Data? {
            guard len >= 0, pos + len <= count else { return nil }
            let d = len == 0 ? Data() : Data(bytes: base + pos, count: len)
            pos &+= len
            return d
        }

        mutating func readString(maxBytes: Int) -> String? {
            guard let len64 = readVarint(), len64 <= UInt64(maxBytes) else { return nil }
            let len = Int(len64)
            guard pos + len <= count else { return nil }
            let s = String(decoding: UnsafeBufferPointer(start: base + pos, count: len), as: UTF8.self)
            pos &+= len
            return s
        }
    }
}

// MARK: - Timestamps (Zero-Alloc Fast ASCII RFC 3339 + Foundation Fallback)

extension AgenticUsageLoader {
    private nonisolated static let fractionalISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private nonisolated static let plainISO8601 = Date.ISO8601FormatStyle()

    nonisolated static func parseISOTimestamp(_ string: String) -> Date? {
        let fast = string.utf8.withContiguousStorageIfAvailable { buf -> Date? in
            guard let base = buf.baseAddress else { return nil }
            return parseISOTimestampUTF8(base, start: 0, end: buf.count)
        } ?? nil
        if let fast { return fast }
        if let date = try? fractionalISO8601.parse(string) { return date }
        return try? plainISO8601.parse(string)
    }

    /// Zero-allocation pure-ASCII RFC 3339 / ISO-8601 parser (`YYYY-MM-DD[T|t| ]HH:MM:SS(.frac)?(Z|±HH:MM)`).
    nonisolated static func parseISOTimestampUTF8(_ base: UnsafePointer<UInt8>, start: Int, end: Int) -> Date? {
        let len = end - start
        guard len >= 20 else { return nil }
        guard base[start + 4] == 0x2D, base[start + 7] == 0x2D,
              base[start + 13] == 0x3A, base[start + 16] == 0x3A else { return nil }
        let sep = base[start + 10]
        guard sep == 0x54 || sep == 0x74 || sep == 0x20 else { return nil }

        guard let year = parse4Digits(base, at: start),
              let month = parse2Digits(base, at: start + 5),
              let day = parse2Digits(base, at: start + 8),
              let hour = parse2Digits(base, at: start + 11),
              let minute = parse2Digits(base, at: start + 14),
              let second = parse2Digits(base, at: start + 17) else { return nil }

        guard month >= 1 && month <= 12,
              day >= 1 && day <= daysInMonth(year: year, month: month),
              hour <= 23, minute <= 59, second <= 59 else { return nil }

        var pos = start + 19
        var frac = 0.0
        if pos < end, base[pos] == 0x2E {
            pos += 1
            let fracStart = pos
            var fracInt = 0
            var fracScale = 1.0
            while pos < end {
                let b = base[pos]
                if b >= 48 && b <= 57 {
                    if pos - fracStart < 9 {
                        fracInt = fracInt * 10 + Int(b - 48)
                        fracScale *= 10.0
                    }
                    pos += 1
                } else {
                    break
                }
            }
            guard pos > fracStart else { return nil }
            frac = Double(fracInt) / fracScale
        }

        guard pos < end else { return nil }
        let tz = base[pos]
        var tzOffsetSeconds = 0
        if tz == 0x5A || tz == 0x7A {
            guard pos + 1 == end else { return nil }
        } else if tz == 0x2B || tz == 0x2D {
            let sign = tz == 0x2B ? 1 : -1
            let rem = end - (pos + 1)
            if rem == 5, base[pos + 3] == 0x3A,
               let tzH = parse2Digits(base, at: pos + 1), let tzM = parse2Digits(base, at: pos + 4),
               tzH <= 23, tzM <= 59 {
                tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
            } else if rem == 4,
                      let tzH = parse2Digits(base, at: pos + 1), let tzM = parse2Digits(base, at: pos + 3),
                      tzH <= 23, tzM <= 59 {
                tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
            } else if rem == 2, let tzH = parse2Digits(base, at: pos + 1), tzH <= 23 {
                tzOffsetSeconds = sign * tzH * 3600
            } else {
                return nil
            }
        } else {
            return nil
        }

        // Howard Hinnant's civil-to-days formula (proleptic Gregorian).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = month + (month > 2 ? -3 : 9)
        let doy = (153 * m + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = Int64(era) * 146_097 + Int64(doe) - 719_468
        let totalSeconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second - tzOffsetSeconds)
        return Date(timeIntervalSince1970: Double(totalSeconds) + frac)
    }

    @inline(__always)
    private nonisolated static func parse2Digits(_ base: UnsafePointer<UInt8>, at pos: Int) -> Int? {
        let d0 = Int(base[pos]) - 48
        let d1 = Int(base[pos + 1]) - 48
        guard d0 >= 0 && d0 <= 9 && d1 >= 0 && d1 <= 9 else { return nil }
        return d0 * 10 + d1
    }

    @inline(__always)
    private nonisolated static func parse4Digits(_ base: UnsafePointer<UInt8>, at pos: Int) -> Int? {
        guard let hi = parse2Digits(base, at: pos), let lo = parse2Digits(base, at: pos + 2) else { return nil }
        return hi * 100 + lo
    }

    @inline(__always)
    private nonisolated static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return ((year % 4 == 0 && year % 100 != 0) || year % 400 == 0) ? 29 : 28
        default: return 0
        }
    }

    nonisolated static func parseFlexibleTimestamp(_ value: RawFlexibleTimestamp) -> Date? {
        switch value {
        case .iso(let string):
            return parseISOTimestamp(string)
        case .epoch(let number):
            let seconds = number > 1e12 ? number / 1000 : number
            return Date(timeIntervalSince1970: seconds)
        }
    }
}
