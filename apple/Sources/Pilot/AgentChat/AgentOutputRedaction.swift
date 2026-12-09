import Foundation

/// Redacted text plus what the policy did to it.
struct AgentRedaction: Equatable, Sendable {
    var text: String
    /// True when any secret span was masked; drives the `redacted` chip.
    var redacted: Bool
    /// Lines dropped past `maximumLines`; drives `truncated · show all`.
    var truncatedLines: Int
}

/// Masks secrets, then truncates to `maximumLines` (nil: no limit).
/// Replacement is `••••`; keyed values keep their key. Redacting before
/// truncating means a secret straddling the cut can't leak its head.
func redactOutput(_ text: String, maximumLines: Int? = 200) -> AgentRedaction {
    let masked = AgentRedactionPolicy.mask(text, rules: AgentRedactionPolicy.allRules, hintMatcher: AgentRedactionPolicy.allHintMatcher)
    guard let maximumLines, maximumLines >= 0 else {
        return AgentRedaction(text: masked.text, redacted: masked.redacted, truncatedLines: 0)
    }
    let (kept, dropped) = AgentRedactionPolicy.truncateLines(masked.text, maximumLines: maximumLines)
    return AgentRedaction(text: kept, redacted: masked.redacted, truncatedLines: dropped)
}

/// Redacts secret-named keys' values and every string value, recursively.
/// In string arrays (argv), the element after a secret flag (`--token`) is
/// masked too.
func redactJSON(_ value: JSONValue) -> (value: JSONValue, redacted: Bool) {
    var redacted = false
    let result = AgentRedactionPolicy.redactJSON(value, redacted: &redacted)
    return (result, redacted)
}

/// Single-line redaction for labels, tooltips, and accessibility text:
/// masks secrets, then folds line breaks and control characters into single
/// spaces and escapes bidi overrides so a label can't reorder itself.
func redactInline(_ text: String) -> String {
    let masked = AgentRedactionPolicy.mask(text, rules: AgentRedactionPolicy.allRules, hintMatcher: AgentRedactionPolicy.allHintMatcher).text
    return AgentRedactionPolicy.singleLine(masked)
}

/// Prose and notices keep their layout and are masked only for known-secret
/// shapes (prefixed tokens, bearer tokens, Authorization headers, PEM keys),
/// so ordinary sentences like "the token is invalid" stay untouched.
func redactProse(_ text: String) -> String {
    AgentRedactionPolicy.mask(text, rules: AgentRedactionPolicy.proseRules, hintMatcher: AgentRedactionPolicy.proseHintMatcher).text
}

/// Whole-content mask for files whose name marks them as secrets (`.env*`,
/// `*.pem`, `id_rsa*`, `id_ed25519*`, `.netrc`, `.npmrc`, `credentials*`);
/// everything else goes through `redactOutput`.
func redactFileContent(path: String, text: String, maximumLines: Int? = 200) -> AgentRedaction {
    guard isSecretLikePath(path) else { return redactOutput(text, maximumLines: maximumLines) }
    return AgentRedaction(text: text.isEmpty ? "" : AgentRedactionPolicy.maskText, redacted: !text.isEmpty, truncatedLines: 0)
}

/// True for file names whose whole content is treated as secret.
func isSecretLikePath(_ path: String) -> Bool {
    let name = (path as NSString).lastPathComponent.lowercased()
    guard !name.isEmpty else { return false }
    if name.hasPrefix(".env") || name.hasSuffix(".pem") || name == ".netrc" || name == ".npmrc"
        || name == ".pgpass" || name == ".git-credentials" {
        return true
    }
    if name == "config.json", (path as NSString).deletingLastPathComponent.lowercased().hasSuffix(".docker") { return true }
    return name.hasPrefix("id_rsa") || name.hasPrefix("id_ed25519") || name.hasPrefix("credentials")
}

/// True when a step reads or writes a file whose whole content is masked:
/// any location, edit, subject, diff, or `*path*` input field names one.
func agentStepTouchesSecretFile(_ tool: AgentChatItem.ToolCall, input: JSONValue?, blocks: [ACPToolContent] = [],
                                secretPath: (String) -> Bool = isSecretLikePath) -> Bool {
    for location in tool.locations.prefix(64) where secretPath(location.path) { return true }
    for edit in tool.edits.prefix(64) where secretPath(edit.path) { return true }
    if let subject = tool.subject, secretPath(subject) { return true }
    for case .diff(let path, _, _) in blocks.prefix(64) where secretPath(path) { return true }
    if case .object(let object)? = input {
        for (key, value) in object where key.lowercased().contains("path") {
            if let path = value.stringValue, secretPath(path) { return true }
        }
    }
    return false
}

/// Masks every string in a secret file's payload except path fields and what
/// the step runs or looks for (`command`, `cmd`, `pattern`, `query`, `url`),
/// so the file content never reaches a sink while a shell request still shows
/// exactly what will run (with the ordinary key-pattern redaction).
func maskSecretFileContent(_ value: JSONValue, key: String = "") -> JSONValue {
    switch value {
    case .string(let text):
        let lowered = key.lowercased()
        return lowered.contains("path") || secretFileVisibleFields.contains(lowered) || text.isEmpty
            ? value : .string(AgentRedactionPolicy.maskText)
    case .array(let list):
        return .array(list.map { maskSecretFileContent($0, key: key) })
    case .object(let object):
        return .object(Dictionary(uniqueKeysWithValues: object.map { ($0, maskSecretFileContent($1, key: $0)) }))
    case .null, .bool, .number:
        return value
    }
}

private let secretFileVisibleFields: Set<String> = ["command", "cmd", "pattern", "query", "url"]

/// Redacts off the main actor when `text` exceeds
/// `AgentRedactionPolicy.offMainThresholdBytes`; smaller text runs inline.
func redactOutputInBackground(_ text: String, maximumLines: Int? = 200) async -> AgentRedaction {
    guard text.utf8.count > AgentRedactionPolicy.offMainThresholdBytes else {
        return redactOutput(text, maximumLines: maximumLines)
    }
    return await Task.detached(priority: .userInitiated) {
        redactOutput(text, maximumLines: maximumLines)
    }.value
}

/// A small bounded cache of redactions keyed by (item key, revision,
/// variant). A new revision of a key replaces its older entries; past
/// `capacity`, the oldest insertions go first. O(1) lookup, insert, and eviction.
@MainActor
final class AgentRedactionCache {
    struct Key: Hashable, Sendable {
        var key: String
        var revision: Int
        /// Distinguishes several texts of one item, e.g. "input" / "output:200".
        var variant: String
    }

    private struct SlotKey: Hashable {
        var key: String
        var variant: String
    }

    private struct Node {
        var slot: SlotKey
        var revision: Int
        var value: AgentRedaction
        var prev: Int
        var next: Int
    }

    let capacity: Int
    private var indexBySlot: [SlotKey: Int] = [:]
    private var nodes: [Node] = []
    private var head = -1
    private var tail = -1

    init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
        let initial = min(self.capacity, 256)
        indexBySlot.reserveCapacity(initial)
        nodes.reserveCapacity(initial)
    }

    var count: Int { indexBySlot.count }

    func redaction(
        key: String,
        revision: Int,
        variant: String = "",
        compute: () -> AgentRedaction
    ) -> AgentRedaction {
        let slot = SlotKey(key: key, variant: variant)
        let existingIdx = indexBySlot[slot]
        if let idx = existingIdx, nodes[idx].revision == revision {
            return nodes[idx].value
        }
        let value = compute()
        insert(value, slot: slot, revision: revision, existingIdx: existingIdx)
        return value
    }

    func cached(key: String, revision: Int, variant: String = "") -> AgentRedaction? {
        let slot = SlotKey(key: key, variant: variant)
        guard let idx = indexBySlot[slot], nodes[idx].revision == revision else { return nil }
        return nodes[idx].value
    }

    func removeAll() {
        indexBySlot.removeAll(keepingCapacity: true)
        nodes.removeAll(keepingCapacity: true)
        head = -1
        tail = -1
    }

    private func insert(_ value: AgentRedaction, slot: SlotKey, revision: Int, existingIdx: Int?) {
        if let idx = existingIdx {
            nodes[idx].revision = revision
            nodes[idx].value = value
            moveToTail(idx)
            return
        }
        if nodes.count >= capacity, head != -1 {
            let idx = head
            indexBySlot.removeValue(forKey: nodes[idx].slot)
            nodes[idx].slot = slot
            nodes[idx].revision = revision
            nodes[idx].value = value
            indexBySlot[slot] = idx
            moveToTail(idx)
            return
        }
        let idx = nodes.count
        nodes.append(Node(slot: slot, revision: revision, value: value, prev: tail, next: -1))
        if tail != -1 {
            nodes[tail].next = idx
        } else {
            head = idx
        }
        tail = idx
        indexBySlot[slot] = idx
    }

    private func moveToTail(_ idx: Int) {
        guard idx != tail else { return }
        let prev = nodes[idx].prev
        let next = nodes[idx].next
        if prev != -1 { nodes[prev].next = next } else { head = next }
        if next != -1 { nodes[next].prev = prev }
        nodes[idx].prev = tail
        nodes[idx].next = -1
        if tail != -1 { nodes[tail].next = idx } else { head = idx }
        tail = idx
    }
}

// MARK: - Policy

/// The pattern table. Every quantifier is bounded so hostile input can't make
/// a match run away; prefixed tokens carry minimum lengths so words like
/// `sk-learn` and git SHAs never match.
enum AgentRedactionPolicy {
    static let maskText = "••••"
    static let maskUTF8: [UInt8] = Array("••••".utf8)
    static let offMainThresholdBytes = 64 * 1_024
    static let pemHintBit: UInt64 = 1 << 62

    struct Rule: Sendable {
        enum Replacement: Sendable {
            case whole, keepFirstGroup, prefixHint, keyedValue, flagValue
        }

        enum FastKind: Sendable {
            case authorizationHeader, cookieHeader, bearerToken, urlCredentials, puttyPrivateLines
            case anthropic, openai, github, githubPat, slack, aws, google, gitlab, npm, stripe, jwt
            case keyedValue, cliFlagValue
        }

        var name: String
        var kind: FastKind
        var regex: NSRegularExpression
        var replacement: Replacement
        var hints: [String]
    }

    /// Flat contiguous 256-column completed Aho-Corasick DFA (~38 KiB L1-resident)
    /// returning the exact `UInt64` bitmask of rule indices whose hints matched.
    /// Non-ASCII bytes transition to state 0 directly in the table, except the 4
    /// UTF-8 lead bytes (0xC4, 0xC5, 0xE2, 0xEF) that can open ICU ASCII case-folds,
    /// which use sentinel `0xFF` for a fast 2-byte verification.
    struct ASCIIHintMatcher: Sendable {
        private static let utf8CheckSentinel: UInt8 = 0xFF
        private let gotoTable: [UInt8]
        private let matchedMask: [UInt64]
        private let maxHintLength: Int

        init(ruleHints: [[String]], extraHints: [(String, UInt64)] = []) {
            var trieTransitions: [[Int]] = [Array(repeating: -1, count: 128)]
            var emitMasks: [UInt64] = [0]
            var longestHint = 0

            func insert(_ hint: String, bit: UInt64) {
                var node = 0
                var length = 0
                for rawByte in hint.utf8 {
                    let byte = Int(rawByte >= 65 && rawByte <= 90 ? rawByte &+ 32 : rawByte)
                    guard byte < 128 else { continue }
                    length += 1
                    let existing = trieTransitions[node][byte]
                    if existing >= 0 {
                        node = existing
                    } else {
                        let next = trieTransitions.count
                        trieTransitions[node][byte] = next
                        trieTransitions.append(Array(repeating: -1, count: 128))
                        emitMasks.append(0)
                        node = next
                    }
                }
                if length > longestHint { longestHint = length }
                emitMasks[node] |= bit
            }

            for (index, hints) in ruleHints.enumerated() where index < 62 {
                let bit = UInt64(1) << index
                for hint in hints { insert(hint, bit: bit) }
            }
            for (hint, bit) in extraHints { insert(hint, bit: bit) }

            let stateCount = trieTransitions.count
            precondition(stateCount < Int(Self.utf8CheckSentinel), "Aho-Corasick state count exceeds UInt8 table")
            var failure = Array(repeating: 0, count: stateCount)
            var dfa = Array(repeating: UInt8(0), count: stateCount * 256)
            var queue: [Int] = []
            queue.reserveCapacity(stateCount)

            for byte in 0..<128 {
                let child = trieTransitions[0][byte]
                if child >= 0 {
                    dfa[byte] = UInt8(child)
                    queue.append(child)
                }
            }

            var head = 0
            while head < queue.count {
                let state = queue[head]
                head += 1
                let fail = failure[state]
                let stateBase = state * 256
                let failBase = fail * 256
                for byte in 0..<128 {
                    let child = trieTransitions[state][byte]
                    if child >= 0 {
                        let childFail = Int(dfa[failBase + byte])
                        failure[child] = childFail
                        emitMasks[child] |= emitMasks[childFail]
                        dfa[stateBase + byte] = UInt8(child)
                        queue.append(child)
                    } else {
                        dfa[stateBase + byte] = dfa[failBase + byte]
                    }
                }
            }

            // Mirror lowercase 'a'...'z' into uppercase 'A'...'Z', and mark the 4
            // UTF-8 lead bytes that can open ICU ASCII case-folding scalars.
            for state in 0..<stateCount {
                let base = state * 256
                for upper in 65...90 { dfa[base + upper] = dfa[base + upper + 32] }
                dfa[base + 0xC4] = Self.utf8CheckSentinel
                dfa[base + 0xC5] = Self.utf8CheckSentinel
                dfa[base + 0xE2] = Self.utf8CheckSentinel
                dfa[base + 0xEF] = Self.utf8CheckSentinel
            }

            self.gotoTable = dfa
            self.matchedMask = emitMasks
            self.maxHintLength = longestHint
        }

        func matchMask(_ text: String) -> UInt64 {
            let result = text.utf8.withContiguousStorageIfAvailable { buffer -> UInt64 in
                guard let base = buffer.baseAddress else { return 0 }
                return scanBuffer(base, count: buffer.count)
            }
            if let result { return result }
            return scanNonContiguous(text.utf8)
        }

        func canSkip(_ text: String) -> Bool { matchMask(text) == 0 }

        @inline(__always)
        private static func isFoldableNonASCII(_ base: UnsafePointer<UInt8>, at index: Int, count: Int) -> Bool {
            let rawByte = base[index]
            if rawByte == 0xE2, index + 2 < count, base[index + 1] == 0x84, base[index + 2] == 0xAA { return true }
            if rawByte == 0xC5, index + 1 < count, base[index + 1] == 0xBF { return true }
            if rawByte == 0xC4, index + 1 < count, base[index + 1] == 0xB0 { return true }
            if rawByte == 0xEF, index + 2 < count, base[index + 1] == 0xAC { return true }
            return false
        }

        private func scanBuffer(_ base: UnsafePointer<UInt8>, count: Int) -> UInt64 {
            gotoTable.withUnsafeBufferPointer { gotoBuf in
                matchedMask.withUnsafeBufferPointer { maskBuf in
                    guard let gotoPtr = gotoBuf.baseAddress, let maskPtr = maskBuf.baseAddress else { return 0 }
                    let sentinel = Int(Self.utf8CheckSentinel)
                    let overlap = max(0, maxHintLength - 1)
                    if count >= 512, count > overlap + 64 {
                        // Four independent lockstep DFA lanes break the loop-carried
                        // state load-use dependency chain on wide OoO cores.
                        let quarter = (count - overlap) >> 2
                        let span = quarter + overlap
                        let o1 = quarter
                        let o2 = quarter &* 2
                        let o3 = quarter &* 3
                        var s0 = 0
                        var s1 = 0
                        var s2 = 0
                        var s3 = 0
                        var mask: UInt64 = 0
                        var k = 0
                        while k < span {
                            var n0 = Int(gotoPtr[(s0 &<< 8) &+ Int(base[k])])
                            var n1 = Int(gotoPtr[(s1 &<< 8) &+ Int(base[o1 &+ k])])
                            var n2 = Int(gotoPtr[(s2 &<< 8) &+ Int(base[o2 &+ k])])
                            var n3 = Int(gotoPtr[(s3 &<< 8) &+ Int(base[o3 &+ k])])
                            if n0 == sentinel || n1 == sentinel || n2 == sentinel || n3 == sentinel {
                                if n0 == sentinel {
                                    if Self.isFoldableNonASCII(base, at: k, count: count) { return UInt64.max }
                                    n0 = 0
                                }
                                if n1 == sentinel {
                                    if Self.isFoldableNonASCII(base, at: o1 &+ k, count: count) { return UInt64.max }
                                    n1 = 0
                                }
                                if n2 == sentinel {
                                    if Self.isFoldableNonASCII(base, at: o2 &+ k, count: count) { return UInt64.max }
                                    n2 = 0
                                }
                                if n3 == sentinel {
                                    if Self.isFoldableNonASCII(base, at: o3 &+ k, count: count) { return UInt64.max }
                                    n3 = 0
                                }
                            }
                            s0 = n0; s1 = n1; s2 = n2; s3 = n3
                            mask |= maskPtr[s0] | maskPtr[s1] | maskPtr[s2] | maskPtr[s3]
                            k &+= 1
                        }
                        var tail = o3 &+ span
                        var state = s3
                        while tail < count {
                            let next = Int(gotoPtr[(state &<< 8) &+ Int(base[tail])])
                            if next != sentinel {
                                state = next
                                mask |= maskPtr[state]
                            } else {
                                if Self.isFoldableNonASCII(base, at: tail, count: count) { return UInt64.max }
                                state = 0
                            }
                            tail &+= 1
                        }
                        return mask
                    }

                    var state = 0
                    var mask: UInt64 = 0
                    var index = 0
                    while index < count {
                        let next = Int(gotoPtr[(state &<< 8) &+ Int(base[index])])
                        if next != sentinel {
                            state = next
                            mask |= maskPtr[state]
                        } else {
                            if Self.isFoldableNonASCII(base, at: index, count: count) { return UInt64.max }
                            state = 0
                        }
                        index &+= 1
                    }
                    return mask
                }
            }
        }

        private func scanNonContiguous(_ utf8: String.UTF8View) -> UInt64 {
            gotoTable.withUnsafeBufferPointer { gotoBuf in
                matchedMask.withUnsafeBufferPointer { maskBuf in
                    guard let gotoPtr = gotoBuf.baseAddress, let maskPtr = maskBuf.baseAddress else { return 0 }
                    var state = 0
                    var mask: UInt64 = 0
                    var index = utf8.startIndex
                    let end = utf8.endIndex
                    while index < end {
                        let rawByte = utf8[index]
                        let next = gotoPtr[(state &<< 8) &+ Int(rawByte)]
                        if next != Self.utf8CheckSentinel {
                            state = Int(next)
                            mask |= maskPtr[state]
                        } else {
                            if rawByte == 0xE2 {
                                let n1 = utf8.index(after: index)
                                if n1 < end, utf8[n1] == 0x84 {
                                    let n2 = utf8.index(after: n1)
                                    if n2 < end, utf8[n2] == 0xAA { return UInt64.max }
                                }
                            } else if rawByte == 0xC5 {
                                let n1 = utf8.index(after: index)
                                if n1 < end, utf8[n1] == 0xBF { return UInt64.max }
                            } else if rawByte == 0xC4 {
                                let n1 = utf8.index(after: index)
                                if n1 < end, utf8[n1] == 0xB0 { return UInt64.max }
                            } else if rawByte == 0xEF {
                                let n1 = utf8.index(after: index)
                                if n1 < end, utf8[n1] == 0xAC { return UInt64.max }
                            }
                            state = 0
                        }
                        index = utf8.index(after: index)
                    }
                    return mask
                }
            }
        }
    }

    private static func rule(
        _ name: String,
        kind: Rule.FastKind,
        _ pattern: String,
        _ replacement: Rule.Replacement,
        caseInsensitive: Bool = false,
        hints: [String]
    ) -> Rule {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        // swiftlint:disable:next force_try
        let regex = try! NSRegularExpression(pattern: pattern, options: options)
        return Rule(name: name, kind: kind, regex: regex, replacement: replacement, hints: hints)
    }

    static let secretKeyPattern =
        #"(?:[A-Za-z0-9]{1,64}[_.-]){0,8}[A-Za-z0-9]{0,64}(?:password|passwd|secret|token|apikey|authorization|cookie)"#
        + #"|(?:[A-Za-z0-9]{1,64}[_.-]){0,8}[A-Za-z0-9]{0,64}secret(?:[_.-][A-Za-z0-9]{1,64}){1,4}"#
        + #"|(?:[A-Za-z0-9]{1,64}[_.-]){1,8}(?:key|pass|pwd)"#
        + #"|(?:[A-Za-z0-9]{1,64}[_.-]){0,8}[A-Za-z0-9]{0,64}(?:private|access|secret|signing|encryption|master|client)key"#
        + #"|auth"#

    private static let secretKeyRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: "^(?:\(secretKeyPattern))$", options: [.caseInsensitive])
    }()

    private static let cliFlagRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: "^-{1,2}(?:\(secretKeyPattern))$", options: [.caseInsensitive])
    }()

    static let authorizationHeader = rule(
        "authorization-header", kind: .authorizationHeader,
        #"(\b(?:proxy-)?authorization\\?["']?[ \t]{0,8}[:=][ \t]{0,8}\\?["']?(?:(?:bearer|basic|token|digest|negotiate)[ \t]{1,8})?)[^\s"'\\,;}]{1,8192}"#,
        .keepFirstGroup, caseInsensitive: true, hints: ["authorization"]
    )
    static let cookieHeader = rule(
        "cookie-header", kind: .cookieHeader,
        #"(\b(?:set-)?cookie\\?["']?[ \t]{0,8}:[ \t]{0,8}(?:\\?["'])?)[^\r\n"'\\]{1,8192}"#,
        .keepFirstGroup, caseInsensitive: true, hints: ["cookie"]
    )
    static let urlCredentials = rule(
        "url-credentials", kind: .urlCredentials,
        #"(\b[A-Za-z][A-Za-z0-9+.-]{1,32}://[^\s:/@"'<>]{0,256}:)[^\s@/"'<>]{1,1024}(?=@)"#,
        .keepFirstGroup, hints: ["://"]
    )
    static let bearerToken = rule(
        "bearer", kind: .bearerToken,
        #"(\bbearer[ \t]{1,8})[A-Za-z0-9._~+/=-]{16,4096}"#,
        .keepFirstGroup, caseInsensitive: true, hints: ["bearer"]
    )
    static let puttyPrivateLines = rule(
        "putty-private", kind: .puttyPrivateLines,
        #"(Private-Lines:[ \t]{0,8}[0-9]{1,4}\r?\n)[A-Za-z0-9+/=]{1,128}(?=\r?\n|$)(?:\r?\n[A-Za-z0-9+/=]{1,128}(?=\r?\n|$)){0,511}"#,
        .keepFirstGroup, hints: ["private-lines"]
    )
    static let prefixedTokens: [Rule] = [
        rule("anthropic", kind: .anthropic, #"\bsk-ant-[A-Za-z0-9_-]{20,512}"#, .prefixHint, hints: ["sk-ant-"]),
        rule("openai", kind: .openai, #"\bsk-(?=[A-Za-z0-9_-]{0,512}[0-9])[A-Za-z0-9_-]{20,512}"#, .prefixHint, hints: ["sk-"]),
        rule("github", kind: .github, #"\b(?:ghp|gho|ghs|ghu|ghr)_[A-Za-z0-9]{20,255}"#, .prefixHint, hints: ["ghp_", "gho_", "ghs_", "ghu_", "ghr_"]),
        rule("github-pat", kind: .githubPat, #"\bgithub_pat_[A-Za-z0-9_]{20,255}"#, .prefixHint, hints: ["github_pat_"]),
        rule("slack", kind: .slack, #"\bxox[abprs]-[A-Za-z0-9-]{10,255}"#, .prefixHint, hints: ["xox"]),
        rule("aws", kind: .aws, #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#, .prefixHint, hints: ["akia", "asia"]),
        rule("google", kind: .google, #"\bAIza[0-9A-Za-z_-]{35}"#, .prefixHint, hints: ["aiza"]),
        rule("gitlab", kind: .gitlab, #"\bglpat-[A-Za-z0-9_-]{20,255}"#, .prefixHint, hints: ["glpat-"]),
        rule("npm", kind: .npm, #"\bnpm_[A-Za-z0-9]{36}\b"#, .prefixHint, hints: ["npm_"]),
        rule("stripe", kind: .stripe, #"\b(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,255}"#, .prefixHint, hints: ["_live_", "_test_"]),
        rule("jwt", kind: .jwt, #"\beyJ[A-Za-z0-9_-]{7,4096}\.[A-Za-z0-9_-]{10,4096}\.[A-Za-z0-9_-]{10,4096}"#, .prefixHint, hints: ["eyj"]),
    ]
    static let keyedValue = rule(
        "keyed-value", kind: .keyedValue,
        #"((?<![A-Za-z0-9_.-])[A-Za-z0-9_.-]{1,4096}+\\?["']?[ \t]{0,8}[:=][ \t]{0,8})"#
            + #"(?=(\\?"([^"\\\r\n]{1,4096})|'([^'\r\n]{1,4096})'|([^\s"'\\,;&}\]\)\[{]{1,4096})))"#,
        .keyedValue, caseInsensitive: true, hints: keyHints
    )
    static let cliFlagValue = rule(
        "cli-flag", kind: .cliFlagValue,
        #"((?<![A-Za-z0-9_.-])-[A-Za-z0-9_.-]{1,4096}+[ \t]{1,8})"#
            + #"(?=("([^"\r\n]{1,4096})"|'([^'\r\n]{1,4096})'|([^\s"'\\,;&}\]\)\[{-][^\s"'\\,;&}\]\)\[{]{0,4095})))"#,
        .flagValue, caseInsensitive: true, hints: keyHints
    )

    private static let keyHints = ["pass", "pwd", "secret", "token", "key", "auth", "cookie"]
    static let allRules: [Rule] = [authorizationHeader, cookieHeader, bearerToken, urlCredentials, puttyPrivateLines]
        + prefixedTokens + [keyedValue, cliFlagValue]
    static let proseRules: [Rule] = [authorizationHeader, bearerToken, urlCredentials, puttyPrivateLines] + prefixedTokens
    static let allHintMatcher = ASCIIHintMatcher(
        ruleHints: allRules.map(\.hints),
        extraHints: [("-----begin", pemHintBit), ("-----end", pemHintBit)]
    )
    static let proseHintMatcher = ASCIIHintMatcher(
        ruleHints: proseRules.map(\.hints),
        extraHints: [("-----begin", pemHintBit), ("-----end", pemHintBit)]
    )

    private static let pemBegin: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: #"-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----"#)
    }()
    private static let pemEnd: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: #"-----END [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----"#)
    }()

    // MARK: Masking

    static func mask(_ text: String, rules: [Rule], hintMatcher: ASCIIHintMatcher) -> (text: String, redacted: Bool) {
        guard !text.isEmpty else { return (text, false) }
        let matchedMask = hintMatcher.matchMask(text)
        if matchedMask == 0 { return (text, false) }
        if matchedMask == UInt64.max { return maskRegexFallback(text, rules: rules) }

        var current = text
        var redacted = false
        if (matchedMask & pemHintBit) != 0 {
            let pem = maskPEM(current)
            if pem.redacted {
                current = pem.text
                redacted = true
            }
        }
        let ruleBits = matchedMask & ~pemHintBit
        guard ruleBits != 0 else { return (current, redacted) }

        var ownedBytes: [UInt8]?
        for (index, rule) in rules.enumerated() {
            guard rule.hints.isEmpty || (ruleBits & (UInt64(1) << index)) != 0 else { continue }
            if let existing = ownedBytes {
                if let replaced = AgentRedactionUTF8.apply(rule.kind, to: existing) {
                    ownedBytes = replaced
                    redacted = true
                }
            } else {
                let replaced: [UInt8]? = current.utf8.withContiguousStorageIfAvailable { buf in
                    AgentRedactionUTF8.apply(rule.kind, base: buf.baseAddress, byteCount: buf.count)
                } ?? AgentRedactionUTF8.apply(rule.kind, to: Array(current.utf8))
                if let replaced {
                    ownedBytes = replaced
                    redacted = true
                }
            }
        }
        if let ownedBytes { return (String(decoding: ownedBytes, as: UTF8.self), redacted) }
        return (current, redacted)
    }

    private static func maskRegexFallback(_ text: String, rules: [Rule]) -> (text: String, redacted: Bool) {
        var current = text
        var redacted = false
        if current.contains("-----BEGIN") || current.contains("-----END") {
            let pem = maskPEM(current)
            current = pem.text
            redacted = redacted || pem.redacted
        }
        let lowered = current.lowercased()
        for rule in rules where rule.hints.isEmpty || rule.hints.contains(where: lowered.contains) {
            let result = applyRegex(rule, to: current)
            if result.redacted {
                current = result.text
                redacted = true
            }
        }
        return (current, redacted)
    }

    private static func maskPEM(_ text: String) -> (text: String, redacted: Bool) {
        let source = text as NSString
        let output = NSMutableString()
        var cursor = 0
        var redacted = false
        if let end = pemEnd.firstMatch(in: text, range: NSRange(location: 0, length: source.length)),
           pemBegin.firstMatch(in: text, range: NSRange(location: 0, length: end.range.location)) == nil,
           let body = orphanArmorBody(source, before: end.range.location) {
            output.append(source.substring(to: body))
            output.append("\(maskText)\n")
            output.append(source.substring(with: end.range))
            cursor = end.range.upperBound
            redacted = true
        }
        while cursor < source.length,
              let begin = pemBegin.firstMatch(in: text, range: NSRange(location: cursor, length: source.length - cursor)) {
            redacted = true
            output.append(source.substring(with: NSRange(location: cursor, length: begin.range.upperBound - cursor)))
            output.append("\n\(maskText)\n")
            let after = begin.range.upperBound
            guard let end = pemEnd.firstMatch(in: text, range: NSRange(location: after, length: source.length - after)) else {
                cursor = source.length
                break
            }
            output.append(source.substring(with: end.range))
            cursor = end.range.upperBound
        }
        guard redacted else { return (text, false) }
        if cursor < source.length { output.append(source.substring(from: cursor)) }
        return (output as String, true)
    }

    private static func orphanArmorBody(_ source: NSString, before location: Int) -> Int? {
        guard location > 0, source.character(at: location - 1) == 0x0A else { return nil }
        var (start, body, lines) = (location, nil as Int?, 0)
        while start > 0, lines < 1_024 {
            lines += 1
            let line = source.lineRange(for: NSRange(location: start - 1, length: 0))
            var end = line.location + line.length
            while end > line.location {
                let ch = source.character(at: end - 1)
                if ch == 0x0A || ch == 0x0D || ch == 0x0B || ch == 0x0C || ch == 0x85 || ch == 0x2028 || ch == 0x2029 {
                    end -= 1
                } else {
                    break
                }
            }
            let len = end - line.location
            if len == 0 {
                start = line.location
                continue
            }
            if len <= 128, isBase64UTF16(source, start: line.location, end: end) {
                body = line.location
            } else {
                break
            }
            start = line.location
        }
        return body
    }

    private static func isBase64UTF16(_ source: NSString, start: Int, end: Int) -> Bool {
        var idx = start
        while idx < end {
            let ch = source.character(at: idx)
            let ok = (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) || (ch >= 48 && ch <= 57)
                || ch == 43 || ch == 47 || ch == 61
            if !ok { return false }
            idx += 1
        }
        return true
    }

    // MARK: Regex Fallback & JSON

    private static func applyRegex(_ rule: Rule, to text: String) -> (text: String, redacted: Bool) {
        let source = text as NSString
        let matches = rule.regex.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return (text, false) }
        let output = NSMutableString()
        var cursor = 0
        var redacted = false
        for match in matches where match.range.location >= cursor {
            let span = replacedSpan(match)
            guard let replacement = replacement(for: match, span: span, rule: rule, in: source) else { continue }
            output.append(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            output.append(replacement)
            cursor = span.upperBound
            redacted = true
        }
        guard redacted else { return (text, false) }
        output.append(source.substring(from: cursor))
        return (output as String, true)
    }

    private static func replacedSpan(_ match: NSTextCheckingResult) -> NSRange {
        var upper = match.range.upperBound
        for index in 1..<match.numberOfRanges {
            let range = match.range(at: index)
            if range.location != NSNotFound { upper = max(upper, range.upperBound) }
        }
        return NSRange(location: match.range.location, length: upper - match.range.location)
    }

    private static func replacement(for match: NSTextCheckingResult, span: NSRange, rule: Rule, in source: NSString) -> String? {
        if rule.replacement == .keyedValue || rule.replacement == .flagValue {
            guard secretKeyEnds(source.substring(with: match.range(at: 1)), flag: rule.replacement == .flagValue) else { return nil }
        }
        let matched = source.substring(with: span)
        guard !matched.contains("•") else { return nil }
        switch rule.replacement {
        case .whole: return maskText
        case .keepFirstGroup: return source.substring(with: match.range(at: 1)) + maskText
        case .prefixHint: return matched.count >= 16 ? String(matched.prefix(4)) + maskText : maskText
        case .keyedValue, .flagValue: return keyedReplacement(for: match, in: source)
        }
    }

    private static func secretKeyEnds(_ prefix: String, flag: Bool) -> Bool {
        let token = Array(prefix.unicodeScalars.prefix { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil
                                                                        || $0 == "_" || $0 == "." || $0 == "-") })
        var separators = 0
        for start in stride(from: token.count - 1, through: 0, by: -1) {
            let previous = start > 0 ? token[start - 1] : nil
            let opens = flag ? token[start] == "-" && (previous == nil || previous == ".") : previous == nil || previous == "-" || previous == "."
            if opens {
                let key = String(String.UnicodeScalarView(token[start...]))
                if flag ? isSecretFlag(key) : isSecretKey(key) { return true }
            }
            if token[start] == "_" || token[start] == "." || token[start] == "-" { separators += 1 }
            if separators > 14 { return false }
        }
        return false
    }

    private static func keyedReplacement(for match: NSTextCheckingResult, in source: NSString) -> String? {
        let key = source.substring(with: match.range(at: 1))
        if match.range(at: 3).location != NSNotFound {
            let value = source.substring(with: match.range(at: 3))
            let opening = source.substring(with: NSRange(
                location: match.range(at: 1).upperBound,
                length: match.range(at: 3).location - match.range(at: 1).upperBound
            ))
            return value.contains("•") ? nil : key + opening + maskText
        }
        if match.range(at: 4).location != NSNotFound { return key + "'" + maskText + "'" }
        guard match.range(at: 5).location != NSNotFound else { return nil }
        let value = source.substring(with: match.range(at: 5))
        return isLiteral(value) ? nil : key + maskText
    }

    private static func isLiteral(_ value: String) -> Bool {
        switch value.lowercased() {
        case "true", "false", "null", "nil", "none", "yes", "no",
             "bearer", "basic", "token", "digest", "negotiate": return true
        default:
            return value.hasPrefix("$") || value.hasPrefix("%") || Double(value) != nil
        }
    }

    static func isSecretKey(_ key: String) -> Bool {
        let fast = key.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            guard let base = buf.baseAddress else { return false }
            for i in 0..<buf.count where base[i] >= 0x80 { return nil }
            return AgentRedactionUTF8.isSecretKeyBytes(base, start: 0, end: buf.count)
        } ?? nil
        if let fast { return fast }
        return secretKeyRegex.firstMatch(in: key, range: NSRange(location: 0, length: (key as NSString).length)) != nil
    }

    private static func isSecretFlag(_ text: String) -> Bool {
        let fast = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            guard let base = buf.baseAddress else { return false }
            guard buf.count >= 5, buf.count <= 600, base[0] == 0x2D else { return false }
            for i in 0..<buf.count where base[i] >= 0x80 { return nil }
            return AgentRedactionUTF8.isSecretFlagBytes(base, start: 0, end: buf.count)
        } ?? nil
        if let fast { return fast }
        return text.hasPrefix("-") && text.count <= 600
            && cliFlagRegex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    static func redactJSON(_ value: JSONValue, redacted: inout Bool) -> JSONValue {
        switch value {
        case .string(let text):
            let masked = mask(text, rules: allRules, hintMatcher: allHintMatcher)
            if masked.redacted { redacted = true }
            return .string(masked.text)
        case .array(let elements):
            var result: [JSONValue] = []
            result.reserveCapacity(elements.count)
            var maskNext = false
            for element in elements {
                if maskNext, case .string(let text) = element, !text.isEmpty {
                    result.append(.string(maskText))
                    redacted = true
                    maskNext = false
                    continue
                }
                maskNext = false
                if case .string(let text) = element, isSecretFlag(text) { maskNext = true }
                result.append(redactJSON(element, redacted: &redacted))
            }
            return .array(result)
        case .object(let object):
            var result: [String: JSONValue] = [:]
            result.reserveCapacity(object.count)
            for (key, child) in object {
                let maskedKey = mask(key, rules: allRules, hintMatcher: allHintMatcher)
                if maskedKey.redacted { redacted = true }
                if case .string(let text) = child, !text.isEmpty, isSecretKey(key) {
                    result[maskedKey.text] = .string(maskText)
                    redacted = true
                } else {
                    result[maskedKey.text] = redactJSON(child, redacted: &redacted)
                }
            }
            return .object(result)
        case .null, .bool, .number:
            return value
        }
    }

    // MARK: Text shaping

    static func truncateLines(_ text: String, maximumLines: Int) -> (String, Int) {
        guard !text.isEmpty else { return (text, 0) }
        let fast = text.utf8.withContiguousStorageIfAvailable { buf -> (String, Int) in
            guard let base = buf.baseAddress else { return (text, 0) }
            let count = buf.count
            var newlines = 0
            var cutOffset = -1
            var pos = 0
            while pos < count {
                guard let nl = AgentRedactionUTF8.findByte(base, byte: 0x0A, from: pos, count: count) else { break }
                newlines &+= 1
                if newlines == maximumLines { cutOffset = nl }
                pos = nl + 1
            }
            let lineCount = newlines + (base[count - 1] == 0x0A ? 0 : 1)
            guard lineCount > maximumLines else { return (text, 0) }
            guard maximumLines > 0, cutOffset >= 0 else { return ("", lineCount) }
            let keptEnd = (cutOffset > 0 && base[cutOffset - 1] == 0x0D) ? cutOffset - 1 : cutOffset
            let kept = String(decoding: UnsafeBufferPointer(start: base, count: keptEnd), as: UTF8.self)
            return (kept, lineCount - maximumLines)
        }
        if let fast { return fast }

        let utf8 = text.utf8
        var newlines = 0
        var cut: String.Index?
        for index in utf8.indices where utf8[index] == 0x0A {
            newlines += 1
            if newlines == maximumLines { cut = index }
        }
        let lineCount = newlines + (utf8.last == 0x0A ? 0 : 1)
        guard lineCount > maximumLines else { return (text, 0) }
        guard maximumLines > 0, let cut else { return ("", lineCount) }
        var kept = String(text[..<cut])
        if kept.hasSuffix("\r") { kept.removeLast() }
        return (kept, lineCount - maximumLines)
    }

    static func singleLine(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let fast = text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            guard let base = buf.baseAddress else { return "" }
            let count = buf.count
            var clean = base[0] != 0x20 && base[count - 1] != 0x20
            var prevSpace = false
            var i = 0
            while i < count {
                let b = base[i]
                if b >= 0x80 { return nil }
                if b < 0x20 || b == 0x7F {
                    clean = false
                } else if b == 0x20 {
                    if prevSpace { clean = false }
                    prevSpace = true
                } else {
                    prevSpace = false
                }
                i &+= 1
            }
            if clean { return text }
            var out: [UInt8] = []
            out.reserveCapacity(count)
            var lastWasSpace = true
            i = 0
            while i < count {
                let b = base[i]
                if b <= 0x20 || b == 0x7F {
                    if !lastWasSpace { out.append(0x20) }
                    lastWasSpace = true
                } else {
                    out.append(b)
                    lastWasSpace = false
                }
                i &+= 1
            }
            while out.last == 0x20 { out.removeLast() }
            return String(decoding: out, as: UTF8.self)
        } ?? nil
        if let fast { return fast }

        var output = String.UnicodeScalarView()
        var lastWasSpace = true
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v < 0x80 {
                if v <= 0x20 || v == 0x7F {
                    if !lastWasSpace { output.append(" ") }
                    lastWasSpace = true
                } else {
                    output.append(scalar)
                    lastWasSpace = false
                }
            } else if isBidiControl(scalar) {
                output.append(contentsOf: escaped(scalar).unicodeScalars)
                lastWasSpace = false
            } else if scalar.properties.generalCategory == .control || scalar == "\u{2028}" || scalar == "\u{2029}"
                        || scalar.properties.isWhitespace {
                if !lastWasSpace { output.append(" ") }
                lastWasSpace = true
            } else {
                output.append(scalar)
                lastWasSpace = false
            }
        }
        var result = String(output)
        while result.hasSuffix(" ") { result.removeLast() }
        return result
    }

    static func escapeControls(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let cleanASCII = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            guard let base = buf.baseAddress else { return true }
            for i in 0..<buf.count {
                let b = base[i]
                if b >= 0x80 || (b < 0x20 && b != 0x0A && b != 0x09) || b == 0x7F { return false }
            }
            return true
        } ?? false
        if cleanASCII { return text }

        var output = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v < 0x80 {
                if v == 0x0A || v == 0x09 || (v >= 0x20 && v != 0x7F) {
                    output.append(scalar)
                } else {
                    output.append(contentsOf: escaped(scalar).unicodeScalars)
                }
            } else if isBidiControl(scalar) || scalar.properties.generalCategory == .control
                        || scalar.properties.generalCategory == .format
                        || scalar == "\u{2028}" || scalar == "\u{2029}" {
                output.append(contentsOf: escaped(scalar).unicodeScalars)
            } else {
                output.append(scalar)
            }
        }
        return String(output)
    }

    static func isBidiControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }

    private static func escaped(_ scalar: Unicode.Scalar) -> String {
        "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
    }
}
