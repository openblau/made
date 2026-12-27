import Foundation
import Synchronization

/// 3-tier presentation and stream demand state for a Pilot terminal pane.
enum TerminalPresentationTier: Equatable, Sendable {
    /// Pane is visible in the active workspace: Metal rendering active (once
    /// connected) and remote stream attached.
    case active
    /// Pane sits in an immediate neighbor workspace (`active - 1` or `active + 1`):
    /// Metal rendering is occluded (0 GPU frames), while the remote stream stays
    /// warm and attached for 0-RTT zero-flicker workspace switching.
    case warm
    /// Pane sits outside the 3-tab sliding window (or is collapsed / hidden):
    /// Metal rendering is occluded and the remote stream is cleanly detached.
    case dormant
}

/// Computes the demand-gated 3-tab sliding stream window (`[active - 1, active, active + 1]`)
/// across ordered workspaces so neighbor Drone panes stay warm without keeping
/// distant workspaces streaming over the wire.
struct TerminalStreamWindow: Equatable, Sendable {
    let activeWorkspaceIDs: Set<UUID>
    let warmWorkspaceIDs: Set<UUID>

    var inWindowWorkspaceIDs: Set<UUID> {
        activeWorkspaceIDs.union(warmWorkspaceIDs)
    }

    func tier(for workspaceID: UUID) -> TerminalPresentationTier {
        if activeWorkspaceIDs.contains(workspaceID) { return .active }
        if warmWorkspaceIDs.contains(workspaceID) { return .warm }
        return .dormant
    }

    static func compute(
        orderedWorkspaceIDs: [UUID],
        activeWorkspaceID: UUID?,
        isWindowActive: Bool
    ) -> TerminalStreamWindow {
        guard let activeWorkspaceID,
              let activeIndex = orderedWorkspaceIDs.firstIndex(of: activeWorkspaceID) else {
            return TerminalStreamWindow(activeWorkspaceIDs: [], warmWorkspaceIDs: [])
        }

        var warm = Set<UUID>()
        if activeIndex > 0 {
            warm.insert(orderedWorkspaceIDs[activeIndex - 1])
        }
        if activeIndex + 1 < orderedWorkspaceIDs.count {
            warm.insert(orderedWorkspaceIDs[activeIndex + 1])
        }

        if isWindowActive {
            return TerminalStreamWindow(
                activeWorkspaceIDs: [activeWorkspaceID],
                warmWorkspaceIDs: warm
            )
        }
        // When the window is occluded/backgrounded or showing a global mode,
        // keep the active workspace + immediate neighbors warm (0 GPU frames)
        // rather than marking them actively rendering.
        warm.insert(activeWorkspaceID)
        return TerminalStreamWindow(activeWorkspaceIDs: [], warmWorkspaceIDs: warm)
    }
}

/// Shares one `TerminalRuntimeCache<String>` per Drone ID across all
/// `DroneTerminalSession` instances targeting that Drone (`#324` hardening),
/// eliminating per-session 512-slot cache allocations while keeping cache
/// invalidation scoped to `TerminalSessionIdentity.runtimeCacheKey`.
final class DroneDirectoryCachePool: @unchecked Sendable {
    static let shared = DroneDirectoryCachePool()

    private final class LoaderTable: @unchecked Sendable {
        private let loaders = Mutex<[String: @Sendable () async -> String?]>([:])

        func get(_ key: String) -> (@Sendable () async -> String?)? {
            loaders.withLock { $0[key] }
        }

        func set(_ key: String, loader: @escaping @Sendable () async -> String?) {
            loaders.withLock { $0[key] = loader }
        }

        func remove(_ key: String) {
            loaders.withLock { _ = $0.removeValue(forKey: key) }
        }
    }

    private final class DroneBucket: @unchecked Sendable {
        let loaders = LoaderTable()
        let cache: TerminalRuntimeCache<String>

        init() {
            let loaders = self.loaders
            self.cache = TerminalRuntimeCache<String> { key in
                guard let loader = loaders.get(key) else { return nil }
                return await loader()
            }
        }
    }

    private let buckets = Mutex<[UUID: DroneBucket]>([:])

    func cache(for droneID: UUID) -> TerminalRuntimeCache<String> {
        bucket(for: droneID).cache
    }

    func registerLoader(
        for key: String,
        droneID: UUID,
        loader: @escaping @Sendable () async -> String?
    ) -> TerminalRuntimeCache<String> {
        let entry = bucket(for: droneID)
        entry.loaders.set(key, loader: loader)
        return entry.cache
    }

    func unregisterLoader(for key: String, droneID: UUID) {
        guard let entry = buckets.withLock({ $0[droneID] }) else { return }
        entry.loaders.remove(key)
        entry.cache.invalidate(key)
    }

    private func bucket(for droneID: UUID) -> DroneBucket {
        buckets.withLock { storage in
            if let existing = storage[droneID] {
                return existing
            }
            let created = DroneBucket()
            storage[droneID] = created
            return created
        }
    }
}

/// Retained across connection generations, never across destinations. Raw bytes
/// preserve UTF-8 characters split over protocol records; rendered history is bounded
/// in a 256 KiB ring buffer when used by the `NSTextView` fallback and skipped
/// completely when a native Ghostty surface owns rendering and viewport reads.
final class DroneTerminalResumeState: @unchecked Sendable {
    private static let maxBytes = 256 * 1_024
    private static let maxPendingRawBytes = 2 * 1_048_576

    private let lock = NSLock()
    private var storedSessionID: UUID?
    private var storedCursor = DroneTerminalCursor.zero
    private var outputSanitizer: DroneTerminalOutputSanitizer
    private var storage = ContiguousArray<UInt8>()
    private var head = 0
    private var byteCount = 0
    private var cachedDecoded: String?
    private var awaitingSnapshot = false
    private var skipsFallbackRing = false
    private var pendingRawChunks: [(data: Data, cursor: DroneTerminalCursor)] = []
    private var pendingRawBytes = 0
    private var displayIdentity: TerminalSessionIdentity?
    private var outputHandler: (@Sendable (String) -> Void)?
    private var rawOutputHandler: (@Sendable (Data, DroneTerminalCursor) -> Void)?
    private var scheduledPublishIdentity: TerminalSessionIdentity?

    init(
        sessionID: UUID?,
        outputSanitizer: DroneTerminalOutputSanitizer = DroneTerminalOutputSanitizer()
    ) {
        storedSessionID = sessionID
        self.outputSanitizer = outputSanitizer
    }

    var sessionID: UUID? { lock.withLock { storedSessionID } }
    var cursor: DroneTerminalCursor { lock.withLock { storedCursor } }
    var storedByteCount: Int { lock.withLock { byteCount } }
    var contents: String? {
        lock.withLock { byteCount == 0 ? nil : decodeLocked() }
    }

    func activate(_ identity: TerminalSessionIdentity) {
        lock.withLock { displayIdentity = identity }
    }

    func deactivate(_ identity: TerminalSessionIdentity) {
        lock.withLock {
            if displayIdentity == identity { displayIdentity = nil }
        }
    }

    func setOutputHandler(_ handler: @escaping @Sendable (String) -> Void, identity: TerminalSessionIdentity) {
        lock.withLock {
            guard displayIdentity == identity else { return }
            skipsFallbackRing = false
            pendingRawChunks.removeAll(keepingCapacity: false)
            pendingRawBytes = 0
            outputHandler = handler
        }
    }

    /// Receives each accepted record's bytes in order, for a real terminal
    /// renderer. Atomically drains any pre-bind buffered raw chunks in order so
    /// early prompts arriving before handler registration are never dropped.
    func setRawOutputHandler(_ handler: @escaping @Sendable (Data) -> Void, identity: TerminalSessionIdentity) {
        setRawOutputHandler(
            { data, _ in handler(data) },
            skipsFallbackBuffer: false,
            identity: identity
        )
    }

    func setRawOutputHandler(
        _ handler: @escaping @Sendable (Data, DroneTerminalCursor) -> Void,
        skipsFallbackBuffer: Bool,
        identity: TerminalSessionIdentity
    ) {
        let buffered: [(data: Data, cursor: DroneTerminalCursor)] = lock.withLock {
            guard displayIdentity == identity else { return [] }
            rawOutputHandler = handler
            skipsFallbackRing = skipsFallbackBuffer
            if skipsFallbackBuffer {
                storage.removeAll(keepingCapacity: false)
                head = 0
                byteCount = 0
                cachedDecoded = nil
            }
            let drained = pendingRawChunks
            pendingRawChunks.removeAll(keepingCapacity: false)
            pendingRawBytes = 0
            return drained
        }
        for item in buffered {
            handler(item.data, item.cursor)
        }
    }

    func publishRaw(_ data: Data, cursor: DroneTerminalCursor, identity: TerminalSessionIdentity) {
        let handler: (@Sendable (Data, DroneTerminalCursor) -> Void)? = lock.withLock {
            guard displayIdentity == identity else { return nil }
            if let rawOutputHandler {
                return rawOutputHandler
            }
            if outputHandler == nil, !data.isEmpty {
                appendPendingRawLocked(data, cursor: cursor)
            }
            return nil
        }
        handler?(data, cursor)
    }

    private func appendPendingRawLocked(_ data: Data, cursor: DroneTerminalCursor) {
        pendingRawChunks.append((data: data, cursor: cursor))
        pendingRawBytes += data.count
        while pendingRawBytes > Self.maxPendingRawBytes, pendingRawChunks.count > 1 {
            let dropped = pendingRawChunks.removeFirst()
            pendingRawBytes -= dropped.data.count
        }
    }

    func publish(identity: TerminalSessionIdentity) {
        let shouldSchedule: Bool = lock.withLock {
            guard displayIdentity == identity, outputHandler != nil, !skipsFallbackRing else { return false }
            if scheduledPublishIdentity == identity { return false }
            scheduledPublishIdentity = identity
            return true
        }
        guard shouldSchedule else { return }
        Task { @MainActor [weak self] in
            let delivery = self?.lock.withLock { () -> (String, (@Sendable (String) -> Void))? in
                guard let self else { return nil }
                if self.scheduledPublishIdentity == identity {
                    self.scheduledPublishIdentity = nil
                }
                guard self.displayIdentity == identity, let handler = self.outputHandler else { return nil }
                return (self.decodeLocked(), handler)
            }
            if let (contents, handler) = delivery { handler(contents) }
        }
    }

    func adopt(_ id: UUID) throws {
        try lock.withLock {
            guard storedSessionID == nil || storedSessionID == id else {
                throw TerminalSessionFailure.remoteSessionConflict
            }
            storedSessionID = id
        }
    }

    func resetForResynchronization() {
        lock.withLock {
            storedCursor = .zero
            outputSanitizer.reset()
            storage.removeAll(keepingCapacity: false)
            head = 0
            byteCount = 0
            cachedDecoded = nil
            pendingRawChunks.removeAll(keepingCapacity: false)
            pendingRawBytes = 0
            awaitingSnapshot = true
        }
    }

    /// Atomically aligns cursor and sanitizer state to the exact starting cursor
    /// returned in `DroneAttachedBody` for 1-RTT `resyncIfGapped` recovery.
    func prepareForResync(cursor: DroneTerminalCursor) {
        lock.withLock {
            storedCursor = cursor
            outputSanitizer.reset()
            storage.removeAll(keepingCapacity: false)
            head = 0
            byteCount = 0
            cachedDecoded = nil
            pendingRawChunks.removeAll(keepingCapacity: false)
            pendingRawBytes = 0
            awaitingSnapshot = false
        }
    }

    func ingest(_ output: DroneOutputBody) -> Bool {
        lock.withLock { ingestLocked(output) != nil }
    }

    /// Validates wire ordering, advances the wire cursor, sanitizes untrusted
    /// remote PTY bytes off `@MainActor`, and stores the sanitized bytes (skipping
    /// the 256 KiB fallback ring when Ghostty is attached).
    /// Returns `nil` when `output` is duplicate or out of order.
    func ingestSanitized(_ output: DroneOutputBody) -> Data? {
        lock.withLock { ingestLocked(output) }
    }

    func append(_ output: DroneOutputBody) -> String? {
        lock.withLock {
            guard ingestLocked(output) != nil else { return nil }
            return decodeLocked()
        }
    }

    private func ingestLocked(_ output: DroneOutputBody) -> Data? {
        if awaitingSnapshot {
            storage.removeAll(keepingCapacity: true)
            head = 0
            byteCount = 0
            awaitingSnapshot = false
        } else {
            guard output.sequence == storedCursor.sequence, output.offset == storedCursor.offset else { return nil }
        }
        // Advance the protocol cursor on raw wire bytes so reattach and ack
        // offsets remain exact even when dangerous escapes are stripped.
        storedCursor = DroneTerminalCursor(output: output)

        let incoming = outputSanitizer.sanitize(output.data)
        guard !incoming.isEmpty else { return incoming }
        if skipsFallbackRing {
            return incoming
        }
        cachedDecoded = nil

        let incomingCount = incoming.count
        if incomingCount >= Self.maxBytes {
            if storage.count != Self.maxBytes {
                storage = ContiguousArray<UInt8>(repeating: 0, count: Self.maxBytes)
            }
            let skip = incomingCount - Self.maxBytes
            incoming.withUnsafeBytes { srcRaw in
                guard let srcBase = srcRaw.baseAddress else { return }
                storage.withUnsafeMutableBytes { dstRaw in
                    guard let dstBase = dstRaw.baseAddress else { return }
                    dstBase.copyMemory(from: srcBase.advanced(by: skip), byteCount: Self.maxBytes)
                }
            }
            head = 0
            byteCount = Self.maxBytes
        } else if incomingCount > 0 {
            if storage.count < Self.maxBytes && head + byteCount + incomingCount <= Self.maxBytes {
                // Fast linear growth before the 256 KiB ring fills.
                storage.append(contentsOf: incoming)
                byteCount += incomingCount
            } else {
                // Promote to fixed 256 KiB ring buffer in place.
                if storage.count < Self.maxBytes {
                    storage.append(contentsOf: repeatElement(0, count: Self.maxBytes - storage.count))
                }
                let overflow = byteCount + incomingCount - Self.maxBytes
                if overflow > 0 {
                    head = (head + overflow) % Self.maxBytes
                    byteCount -= overflow
                }
                let writeStart = (head + byteCount) % Self.maxBytes
                let firstPart = min(incomingCount, Self.maxBytes - writeStart)
                let secondPart = incomingCount - firstPart
                incoming.withUnsafeBytes { srcRaw in
                    guard let srcBase = srcRaw.baseAddress else { return }
                    storage.withUnsafeMutableBytes { dstRaw in
                        guard let dstBase = dstRaw.baseAddress else { return }
                        dstBase.advanced(by: writeStart).copyMemory(from: srcBase, byteCount: firstPart)
                        if secondPart > 0 {
                            dstBase.copyMemory(from: srcBase.advanced(by: firstPart), byteCount: secondPart)
                        }
                    }
                }
                byteCount += incomingCount
            }
        }

        // Avoid beginning the retained viewport in the middle of a UTF-8 scalar.
        let capacity = storage.count
        if capacity > 0 {
            while byteCount > 0, (storage[head] & 0xC0) == 0x80 {
                head += 1
                if head == capacity { head = 0 }
                byteCount -= 1
            }
            if byteCount == 0 {
                head = 0
                if capacity < Self.maxBytes { storage.removeAll(keepingCapacity: true) }
            }
        }
        return incoming
    }

    private func decodeLocked() -> String {
        if let cachedDecoded { return cachedDecoded }
        let decoded: String
        if byteCount == 0 {
            decoded = ""
        } else if head + byteCount <= storage.count {
            decoded = String(decoding: storage[head..<(head + byteCount)], as: UTF8.self)
        } else {
            let firstCount = storage.count - head
            let secondCount = byteCount - firstCount
            let linear = [UInt8](unsafeUninitializedCapacity: byteCount) { buffer, initializedCount in
                storage.withUnsafeBytes { srcRaw in
                    guard let srcBase = srcRaw.baseAddress, let dstBase = buffer.baseAddress else { return }
                    UnsafeMutableRawPointer(dstBase).copyMemory(from: srcBase.advanced(by: head), byteCount: firstCount)
                    UnsafeMutableRawPointer(dstBase.advanced(by: firstCount)).copyMemory(from: srcBase, byteCount: secondCount)
                }
                initializedCount = byteCount
            }
            decoded = String(decoding: linear, as: UTF8.self)
        }
        cachedDecoded = decoded
        return decoded
    }
}
