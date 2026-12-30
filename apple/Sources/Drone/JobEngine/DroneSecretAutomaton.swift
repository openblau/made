import Foundation

// MARK: - Immutable Aho-Corasick Multi-Pattern Automaton

/// Compact, immutable, `Sendable` Aho-Corasick automaton using a 256-entry root
/// transition table and compressed sparse row (CSR) transitions for non-root states.
/// Guarantees single-pass O(N) scanning independent of pattern count.
struct DroneAhoCorasickAutomaton: Sendable {
    static let empty = DroneAhoCorasickAutomaton(patterns: [])

    let isEmpty: Bool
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

    init(patterns: [[UInt8]]) {
        guard !patterns.isEmpty else {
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

        for pattern in patterns where !pattern.isEmpty {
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
    func step(from state: Int32, byte: UInt8) -> Int32 {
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
    func isMatchState(_ state: Int32) -> Bool {
        isMatch[Int(state)]
    }

    /// Scans raw bytes in one O(N) pass while simultaneously detecting whether
    /// any escape, standalone 8-bit or UTF-8 C1 control (`0x80...0x9F` / `0xC2 0x80...0x9F`),
    /// backspace, or non-CRLF carriage return is present. Valid multi-byte UTF-8
    /// continuation bytes (`0x80...0xBF` inside 2/3/4-byte sequences such as `✓`,
    /// `─`, `│`, `🚀`, or accented letters) remain on the zero-allocation fast path.
    func scanRawAndDetectControls(
        _ raw: UnsafeRawBufferPointer,
        start: Int,
        length: Int
    ) -> (matched: Bool, needsCanonicalization: Bool) {
        guard !isEmpty, length > 0 else { return (false, false) }
        var state: Int32 = 0
        var needsCanonicalization = false
        // 0 = ground, 1..3 = expecting UTF-8 continuation bytes, 4 = pending 0xC2 lead byte.
        var utf8State: UInt8 = 0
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
                if byte < 0x80 {
                    utf8State = 0
                    if byte <= 0x1B {
                        if byte == 0x1B || byte == 0x08 {
                            needsCanonicalization = true
                        } else if byte == 0x0D && !(endsWithLF && index + 1 == lastIndex) {
                            needsCanonicalization = true
                        }
                    }
                } else if utf8State >= 1 && utf8State <= 3 && byte <= 0xBF {
                    utf8State -= 1
                } else if utf8State == 4 {
                    if byte <= 0x9F {
                        needsCanonicalization = true
                    } else if byte <= 0xBF {
                        utf8State = 0
                    } else {
                        utf8State = Self.utf8LeadState(for: byte)
                    }
                } else if byte <= 0x9F {
                    needsCanonicalization = true
                } else {
                    utf8State = Self.utf8LeadState(for: byte)
                }
            }
            index += 1
        }
        return (false, needsCanonicalization)
    }

    @inline(__always)
    private static func utf8LeadState(for byte: UInt8) -> UInt8 {
        if byte == 0xC2 { return 4 }
        if byte >= 0xC3 && byte <= 0xDF { return 1 }
        if byte >= 0xE0 && byte <= 0xEF { return 2 }
        if byte >= 0xF0 && byte <= 0xF4 { return 3 }
        return 0
    }

    enum IdlePrefixSafety {
        case matched
        case hold
        case safeToFlush(retainedVisiblePrefix: [UInt8])
    }

    /// Evaluates whether a buffered incomplete line is strictly safe to flush on
    /// an interactive idle boundary without weakening secret detection:
    /// requires zero secret match, `.ground` VT500 state, no un-terminated BS/CR
    /// overwrite controls, and Aho-Corasick root state (`0`) at the trailing
    /// visible bytes (no active partial-secret prefix match).
    func inspectIdlePrefixSafety(
        _ raw: UnsafeRawBufferPointer,
        initialEscapeState: DroneVT500EscapeState,
        carriedVisiblePrefix: [UInt8],
        maxRetainedVisible: Int
    ) -> IdlePrefixSafety {
        guard !isEmpty, !raw.isEmpty else { return .hold }
        if raw[raw.count - 1] == 0x0D { return .hold }
        var parser = DroneVT500Parser(state: initialEscapeState)
        var visibleState: Int32 = 0
        var visible = carriedVisiblePrefix
        visible.reserveCapacity(carriedVisiblePrefix.count + raw.count)
        for byte in carriedVisiblePrefix {
            visibleState = step(from: visibleState, byte: byte)
            if isMatch[Int(visibleState)] { return .matched }
        }
        var matched = false
        var sawOverwrite = false
        for index in 0 ..< raw.count {
            parser.feed(raw[index]) { emitted in
                guard !matched else { return }
                if emitted == 0x08 || emitted == 0x0D {
                    sawOverwrite = true
                    return
                }
                visibleState = step(from: visibleState, byte: emitted)
                if isMatch[Int(visibleState)] {
                    matched = true
                    return
                }
                visible.append(emitted)
            }
            if matched { return .matched }
        }
        guard parser.state.isGround, !sawOverwrite, visibleState == 0 else {
            return .hold
        }
        let retained: [UInt8] = if maxRetainedVisible <= 0 {
            []
        } else if visible.count > maxRetainedVisible {
            Array(visible.suffix(maxRetainedVisible))
        } else {
            visible
        }
        return .safeToFlush(retainedVisiblePrefix: retained)
    }

    func matches(_ bytes: [UInt8], range: Range<Int>? = nil) -> Bool {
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
        let edgeCount = hi - lo
        if edgeCount == 0 { return -1 }
        if edgeCount <= 8 {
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

// MARK: - ECMA-48 / VT500 Escape Parser

/// Full ECMA-48 / VT500 escape parser state, UTF-8 continuation aware so valid
/// multi-byte UTF-8 sequences containing `0x80...0x9F` (e.g. `✓`, `🚀`) are never
/// misclassified as 8-bit C1 controls.
enum DroneVT500EscapeState: Equatable, Sendable {
    case ground
    case pendingC2
    case utf8Continuation(UInt8)
    case escape
    case escapeIntermediate
    case csi
    case controlString
    case controlStringEsc
    case controlStringPendingC2

    var isGround: Bool {
        if case .ground = self { return true }
        return false
    }
}

struct DroneVT500Parser {
    var state: DroneVT500EscapeState

    init(state: DroneVT500EscapeState = .ground) {
        self.state = state
    }

    /// Consumes one input byte and invokes `emit` for each visible ground byte
    /// (including C0 BS `0x08` and CR `0x0D` for virtual-line overwrite canonicalization).
    @inline(__always)
    mutating func feed(_ byte: UInt8, emit: (UInt8) -> Void) {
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
            if byte == 0x5C { // ST: ESC \
                state = .ground
            } else if byte == 0x1B {
                state = .controlStringEsc
            } else {
                state = .escape
                feedEscape(byte)
            }
        case .controlStringPendingC2:
            if byte == 0x9C { // UTF-8 ST (U+009C)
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
        case 0x5B: // CSI: ESC [
            state = .csi
        case 0x50, 0x58, 0x5D, 0x5E, 0x5F: // DCS, SOS, OSC, PM, APC
            state = .controlString
        case 0x20 ... 0x2F: // nF sequence intermediates (e.g. ESC ( B)
            state = .escapeIntermediate
        case 0x30 ... 0x7E, 0x18, 0x1A: // Fp / Fe / Fs 2-byte escape or CAN/SUB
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
        case 0x9B: // 8-bit CSI
            state = .csi
        case 0x90, 0x98, 0x9D, 0x9E, 0x9F: // 8-bit DCS, SOS, OSC, PM, APC
            state = .controlString
        default:
            state = .ground
        }
    }
}

// MARK: - Active Multi-Job Secret Scrubber Registry

/// Thread-safe registry of all active job secret scrubbers. Compiles a single
/// combined immutable Aho-Corasick `DroneSecretScrubber` per generation so every
/// concurrent terminal and agent session scans in one O(N) pass and drains buffered
/// partial lines cleanly whenever jobs start or stop.
final class DroneActiveSecretScrubberRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var scrubbersByJob: [String: DroneSecretScrubber] = [:]
    private var combinedScrubber: DroneSecretScrubber = .empty
    private var generation: UInt64 = 0

    var currentGeneration: UInt64 {
        lock.withLock { generation }
    }

    func register(_ scrubber: DroneSecretScrubber, for jobId: String) {
        guard scrubber.hasPatterns else { return }
        lock.withLock {
            scrubbersByJob[jobId] = scrubber
            rebuildCombinedLocked()
        }
    }

    func remove(for jobId: String) {
        lock.withLock {
            if scrubbersByJob.removeValue(forKey: jobId) != nil {
                rebuildCombinedLocked()
            }
        }
    }

    func removeAll() {
        lock.withLock {
            if !scrubbersByJob.isEmpty {
                scrubbersByJob.removeAll()
                rebuildCombinedLocked()
            }
        }
    }

    func snapshot() -> (generation: UInt64, scrubber: DroneSecretScrubber) {
        lock.withLock { (generation, combinedScrubber) }
    }

    func snapshotIfChanged(since seen: UInt64) -> (generation: UInt64, scrubber: DroneSecretScrubber)? {
        lock.withLock {
            guard generation != seen else { return nil }
            return (generation, combinedScrubber)
        }
    }

    func scrub(_ data: Data) -> Data {
        let current = lock.withLock { combinedScrubber }
        guard current.hasPatterns, !data.isEmpty else { return data }
        return current.scrubData(data)
    }

    func makeStreamingSession(
        maxLineBufferBytes: Int = DroneStreamingSecretScrubber.defaultMaxLineBufferBytes
    ) -> DroneActiveStreamingScrubber {
        DroneActiveStreamingScrubber(registry: self, maxLineBufferBytes: maxLineBufferBytes)
    }

    private func rebuildCombinedLocked() {
        combinedScrubber = DroneSecretScrubber.combining(Array(scrubbersByJob.values))
        generation &+= 1
    }
}

/// Per-session thread-safe streaming scrubber bound to a `DroneActiveSecretScrubberRegistry`.
/// Automatically synchronizes on generation changes and drains buffered partial lines
/// through the updated combined Aho-Corasick pattern set with zero silent partial-line loss.
final class DroneActiveStreamingScrubber: @unchecked Sendable {
    private let registry: DroneActiveSecretScrubberRegistry
    private let lock = NSLock()
    private var seenGeneration: UInt64
    private var streaming: DroneStreamingSecretScrubber

    init(
        registry: DroneActiveSecretScrubberRegistry,
        maxLineBufferBytes: Int = DroneStreamingSecretScrubber.defaultMaxLineBufferBytes
    ) {
        self.registry = registry
        let initial = registry.snapshot()
        seenGeneration = initial.generation
        streaming = initial.scrubber.makeStreamingScrubber(maxLineBufferBytes: maxLineBufferBytes)
    }

    func scrub(_ data: Data) -> Data {
        lock.withLock {
            var output = syncGenerationLocked()
            if !data.isEmpty {
                let scrubbed = streaming.scrub(data)
                if output.isEmpty {
                    output = scrubbed
                } else if !scrubbed.isEmpty {
                    output.append(scrubbed)
                }
            }
            return output
        }
    }

    func refreshPolicy() -> Data {
        lock.withLock { syncGenerationLocked() }
    }

    func scrubResyncSnapshot(_ data: Data) -> Data {
        lock.withLock {
            _ = syncGenerationLocked()
            streaming.reset()
            guard !data.isEmpty else { return Data() }
            return streaming.scrubber.scrubData(data)
        }
    }

    var hasPendingData: Bool {
        lock.withLock { streaming.hasPendingData }
    }

    func flushIdleSafePartial() -> Data {
        lock.withLock {
            var output = syncGenerationLocked()
            let flushed = streaming.flushIdleSafePartial()
            if output.isEmpty {
                output = flushed
            } else if !flushed.isEmpty {
                output.append(flushed)
            }
            return output
        }
    }

    func finish() -> Data {
        lock.withLock {
            var output = syncGenerationLocked()
            let tail = streaming.finish()
            if output.isEmpty {
                output = tail
            } else if !tail.isEmpty {
                output.append(tail)
            }
            return output
        }
    }

    private func syncGenerationLocked() -> Data {
        guard let updated = registry.snapshotIfChanged(since: seenGeneration) else {
            return Data()
        }
        seenGeneration = updated.generation
        return streaming.updateScrubber(updated.scrubber)
    }
}
