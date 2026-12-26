import Foundation
import Observation

extension Notification.Name {
    static let droneTerminalClientDidChange = Notification.Name("droneTerminalClientDidChange")
}

enum TerminalDestinationKind: String, Codable, Sendable {
    case local
    case drone
    case invalid
}

struct TerminalDestination: Equatable, Sendable, Codable {
    let kind: TerminalDestinationKind
    let droneID: UUID?
    let remoteSessionID: UUID?
    let droneName: String?

    static let local = TerminalDestination(kind: .local)

    init(
        kind: TerminalDestinationKind,
        droneID: UUID? = nil,
        remoteSessionID: UUID? = nil,
        droneName: String? = nil
    ) {
        self.kind = kind
        self.droneID = droneID
        self.remoteSessionID = remoteSessionID
        self.droneName = droneName
    }

    static func drone(
        droneID: UUID,
        name: String? = nil,
        remoteSessionID: UUID? = nil
    ) -> TerminalDestination {
        TerminalDestination(
            kind: .drone,
            droneID: droneID,
            remoteSessionID: remoteSessionID,
            droneName: name
        )
    }

    static func restored(
        kindRaw: String?,
        droneIDRaw: String?,
        remoteSessionIDRaw: String?,
        droneNameRaw: String? = nil
    ) -> TerminalDestination {
        let kind = kindRaw.flatMap(TerminalDestinationKind.init(rawValue:)) ?? .local
        let droneID = droneIDRaw.flatMap(UUID.init(uuidString:))
        let remoteSessionID = remoteSessionIDRaw.flatMap(UUID.init(uuidString:))
        if kindRaw != nil, TerminalDestinationKind(rawValue: kindRaw!) == nil {
            return TerminalDestination(kind: .invalid, droneID: droneID, remoteSessionID: remoteSessionID)
        }
        if droneIDRaw != nil && droneID == nil || remoteSessionIDRaw != nil && remoteSessionID == nil {
            return TerminalDestination(kind: .invalid, droneID: droneID, remoteSessionID: remoteSessionID)
        }
        return TerminalDestination(
            kind: kind,
            droneID: droneID,
            remoteSessionID: remoteSessionID,
            droneName: droneNameRaw
        )
    }

    var ownership: TerminalDestinationOwnership {
        TerminalDestinationOwnership(kind: kind, droneID: droneID)
    }

    var isValid: Bool {
        switch kind {
        case .local:
            droneID == nil && remoteSessionID == nil
        case .drone:
            droneID != nil
        case .invalid:
            false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case droneID
        case remoteSessionID
        case droneName
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kindRaw = try container.decodeIfPresent(String.self, forKey: .kind)
        kind = kindRaw.flatMap(TerminalDestinationKind.init(rawValue:)) ?? (kindRaw == nil ? .local : .invalid)
        droneID = try container.decodeIfPresent(UUID.self, forKey: .droneID)
        remoteSessionID = try container.decodeIfPresent(UUID.self, forKey: .remoteSessionID)
        droneName = try container.decodeIfPresent(String.self, forKey: .droneName)
    }
}

struct TerminalDestinationOwnership: Hashable, Sendable {
    let kind: TerminalDestinationKind
    let droneID: UUID?
}

struct TerminalSessionIdentity: Hashable, Sendable {
    let paneID: UUID
    let ownership: TerminalDestinationOwnership
    let generation: UInt64

    var runtimeCacheKey: String {
        "\(paneID.uuidString):\(ownership.kind.rawValue):\(ownership.droneID?.uuidString ?? "local"):\(generation)"
    }
}

enum TerminalSessionFailure: Error, Equatable, Sendable {
    case invalidDestination
    case destinationChanged
    case droneUnavailable(UUID)
    case remoteSessionMissing
    case staleGeneration
    case remoteSessionConflict
}

enum TerminalSessionBootstrap: Sendable {
    /// A local pane. `command` replaces the default shell when non-nil.
    case local(command: String?)
    case remote
    case unavailable(TerminalSessionFailure)
}

struct TerminalSessionRestoration: Sendable {
    let identity: TerminalSessionIdentity
    let remoteSessionID: UUID?
}

enum TerminalSessionInput: Equatable, Sendable {
    case literal(String)
    case enter
    case bytes(Data)
}

struct TerminalSessionRuntime: Sendable {
    let shellPID: pid_t?
    let cursorVisible: Bool
}

protocol PilotTerminalSession: Sendable {
    var identity: TerminalSessionIdentity { get }
    var destination: TerminalDestination { get }
    var hasRuntimeSnapshot: Bool { get }

    func bootstrap(workingDirectory: String?) -> TerminalSessionBootstrap
    func restore(workingDirectory: String?) async throws -> TerminalSessionRestoration
    func send(_ input: TerminalSessionInput) async -> Bool
    func sendCompanion(_ input: TerminalSessionInput) async -> Bool
    func runFastCommand(_ command: String) async -> Bool
    func foregroundActivity(
        unavailableActivity: TerminalProcessActivity
    ) async -> TerminalProcessActivity
    func interrupt() async -> Bool
    func currentDirectory() async -> String?
    func currentDirectorySnapshot() -> String?
    func runtimeSnapshot() -> TerminalSessionRuntime?
    @MainActor func visibleContents() -> String?
    func close() async -> Bool
    func suspend() async
    func resize(columns: UInt16, rows: UInt16) async -> Bool
    func setOutputHandler(_ handler: @escaping @Sendable (String) -> Void) async
}

extension PilotTerminalSession {
    func resize(columns: UInt16, rows: UInt16) async -> Bool { false }
    func setOutputHandler(_ handler: @escaping @Sendable (String) -> Void) async {}

    func sendCompanion(_ input: TerminalSessionInput) async -> Bool {
        await send(input)
    }

    func runFastCommand(_ command: String) async -> Bool {
        guard let command = TerminalFastCommandStore.executableCommand(from: command),
              await interrupt(),
              await send(.literal(command)) else {
            return false
        }
        return await send(.enter)
    }

    func currentDirectory() async -> String? {
        currentDirectorySnapshot()
    }
}

struct LocalTerminalSession: PilotTerminalSession {
    typealias CompanionInput = @MainActor (TerminalSessionInput) async -> Bool

    let identity: TerminalSessionIdentity
    let persistentSessionName: String
    private let companionInput: CompanionInput?

    var destination: TerminalDestination { .local }
    var hasRuntimeSnapshot: Bool { PersistentTerminalSession.hasPaneRuntimeSnapshot() }

    init(
        identity: TerminalSessionIdentity,
        persistentSessionName: String,
        companionInput: CompanionInput? = nil
    ) {
        self.identity = identity
        self.persistentSessionName = persistentSessionName
        self.companionInput = companionInput
    }

    func bootstrap(workingDirectory: String?) -> TerminalSessionBootstrap {
        .local(command: PersistentTerminalSession.bootstrapCommand(
            sessionName: persistentSessionName,
            workingDirectory: workingDirectory,
            paneID: identity.paneID
        ))
    }

    func restore(workingDirectory: String?) async throws -> TerminalSessionRestoration {
        TerminalSessionRestoration(identity: identity, remoteSessionID: nil)
    }

    func send(_ input: TerminalSessionInput) async -> Bool {
        switch input {
        case .literal(let text):
            return await PersistentTerminalSession.sendLiteral(text, sessionName: persistentSessionName)
        case .enter:
            return await PersistentTerminalSession.sendKeys(["Enter"], sessionName: persistentSessionName)
        case .bytes(let data):
            guard let text = String(data: data, encoding: .utf8) else { return false }
            return await PersistentTerminalSession.sendLiteral(text, sessionName: persistentSessionName)
        }
    }

    func sendCompanion(_ input: TerminalSessionInput) async -> Bool {
        if let companionInput { return await companionInput(input) }
        if await sendGhosttyCompanion(input) { return true }
        return await send(input)
    }

    @MainActor
    private func sendGhosttyCompanion(_ input: TerminalSessionInput) -> Bool {
        guard let terminal = GhosttyMetalView.view(for: identity.paneID), terminal.surface != nil else {
            return false
        }
        switch input {
        case .literal(let text):
            terminal.pasteText(text)
        case .enter:
            terminal.sendEnter()
        case .bytes:
            return false
        }
        return true
    }

    func foregroundActivity(
        unavailableActivity: TerminalProcessActivity = .idle
    ) async -> TerminalProcessActivity {
        await PersistentTerminalSession.foregroundActivity(
            sessionName: persistentSessionName,
            unavailableActivity: unavailableActivity
        )
    }

    func interrupt() async -> Bool {
        await PersistentTerminalSession.stopForegroundCommand(sessionName: persistentSessionName)
    }

    func currentDirectorySnapshot() -> String? {
        PersistentTerminalSession.currentDirectory(sessionName: persistentSessionName)
    }

    func runtimeSnapshot() -> TerminalSessionRuntime? {
        guard let runtime = PersistentTerminalSession.paneRuntime(sessionName: persistentSessionName) else {
            return nil
        }
        return TerminalSessionRuntime(shellPID: runtime.shellPID, cursorVisible: runtime.cursorVisible)
    }

    @MainActor func visibleContents() -> String? {
        GhosttyMetalView.view(for: identity.paneID)?.viewportText() ?? PersistentTerminalSession.visibleContents(sessionName: persistentSessionName)
    }

    func close() async -> Bool {
        await PersistentTerminalSession.closeSession(sessionName: persistentSessionName)
    }

    func suspend() async {}
}

struct DroneTerminalSessionReference: Hashable, Sendable {
    let droneID: UUID
    let sessionID: UUID
    let generation: UInt64
}

protocol DroneTerminalClient: AnyObject, Sendable {
    var droneID: UUID { get }

    func createTerminal(
        workingDirectory: String?,
        generation: UInt64,
        requestID: UUID
    ) async throws -> UUID
    func attachTerminal(_ reference: DroneTerminalSessionReference) async throws
    func attachTerminal(_ reference: DroneTerminalSessionReference, after cursor: DroneTerminalCursor) async throws
    func sendInput(_ data: Data, to reference: DroneTerminalSessionReference) async throws
    func foregroundActivity(
        for reference: DroneTerminalSessionReference
    ) async throws -> TerminalProcessActivity
    func currentDirectory(for reference: DroneTerminalSessionReference) async throws -> String?
    func runFastCommand(_ command: String, for reference: DroneTerminalSessionReference) async throws
    func interrupt(_ reference: DroneTerminalSessionReference) async throws
    func detach(_ reference: DroneTerminalSessionReference) async throws
    func close(_ reference: DroneTerminalSessionReference) async throws
    func resynchronize(_ reference: DroneTerminalSessionReference) async throws
    func resize(columns: UInt16, rows: UInt16, for reference: DroneTerminalSessionReference) async throws
    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        for reference: DroneTerminalSessionReference
    ) async
}

extension DroneTerminalClient {
    func attachTerminal(_ reference: DroneTerminalSessionReference, after cursor: DroneTerminalCursor) async throws {
        try await attachTerminal(reference)
    }

    func resynchronize(_ reference: DroneTerminalSessionReference) async throws {
        throw DroneRemoteTerminalError.remote(code: "remoteRejected")
    }

    func resize(columns: UInt16, rows: UInt16, for reference: DroneTerminalSessionReference) async throws {
        throw DroneRemoteTerminalError.remote(code: "remoteRejected")
    }

    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        for reference: DroneTerminalSessionReference
    ) async {}
}

/// Retained across connection generations, never across destinations. Raw bytes
/// preserve UTF-8 characters split over protocol records; rendered history is bounded
/// in a 256 KiB ring buffer to avoid O(N) shifting and redundant UTF-8 decodes.
final class DroneTerminalResumeState: @unchecked Sendable {
    private static let maxBytes = 256 * 1_024

    private let lock = NSLock()
    private var storedSessionID: UUID?
    private var storedCursor = DroneTerminalCursor.zero
    private var displayCursor = DroneTerminalCursor.zero
    private var initialGrid: DroneResizeBody?
    private var outputSanitizer: DroneTerminalOutputSanitizer
    private var storage = ContiguousArray<UInt8>()
    private var head = 0
    private var byteCount = 0
    private var cachedDecoded: String?
    private var awaitingSnapshot = false
    private var displayIdentity: TerminalSessionIdentity?
    private var outputHandler: (@Sendable (String) -> Void)?
    private let rawDelivery = DispatchQueue(label: "app.blau.pilot.drone-render-delivery")
    typealias DrainHandler = @Sendable (Data, @escaping @Sendable (Bool) -> Void) -> Void
    private var rawOutputHandler: DrainHandler?
    private var rendererOwnsHistory = false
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
    var contents: String? {
        lock.withLock { byteCount == 0 ? nil : decodeLocked() }
    }

    func prepareInitialGrid(_ grid: DroneResizeBody) {
        lock.withLock { if initialGrid == nil { initialGrid = grid } }
    }

    var createGrid: DroneResizeBody? { lock.withLock { initialGrid } }

    func activate(_ identity: TerminalSessionIdentity) {
        lock.withLock { displayIdentity = identity }
    }

    func deactivate(_ identity: TerminalSessionIdentity) {
        lock.withLock {
            if displayIdentity == identity {
                if rawOutputHandler != nil, displayCursor != storedCursor {
                    storedCursor = displayCursor
                    outputSanitizer.reset()
                }
                displayIdentity = nil
                rawOutputHandler = nil
                rendererOwnsHistory = false
            }
        }
    }

    func setOutputHandler(_ handler: @escaping @Sendable (String) -> Void, identity: TerminalSessionIdentity) {
        lock.withLock {
            guard displayIdentity == identity else { return }
            outputHandler = handler
        }
    }

    /// Receives each accepted record's bytes in order, for a real terminal
    /// renderer. Retained history is not replayed.
    func setRawOutputHandler(_ handler: @escaping DrainHandler, identity: TerminalSessionIdentity, rendersViewport: Bool) {
        lock.withLock {
            guard displayIdentity == identity else { return }
            if rawOutputHandler == nil { displayCursor = storedCursor }
            if rendersViewport, !rendererOwnsHistory, byteCount > 0 {
                let firstCount = min(byteCount, storage.count - head)
                var initial = Data(storage[head ..< head + firstCount])
                initial.append(contentsOf: storage.prefix(byteCount - firstCount))
                rawDelivery.async { [initial] in handler(initial) { _ in } }
                head = 0; byteCount = 0; cachedDecoded = nil
                storage.removeAll()
            }
            rendererOwnsHistory = rendersViewport
            rawOutputHandler = handler
        }
    }

    @discardableResult
    func deliver(_ output: DroneOutputBody, identity: TerminalSessionIdentity, completion: @escaping @Sendable (Bool) -> Void) -> Bool {
        let delivered: Bool? = lock.withLock {
            guard displayIdentity == identity, let bytes = ingestLocked(output) else { return false }
            guard let handler = rawOutputHandler else { return true }
            let cursor = storedCursor
            rawDelivery.async { [self] in
                handler(bytes) { [self] written in
                    let current = lock.withLock {
                        guard displayIdentity == identity else { return false }
                        if written, cursor.sequence >= displayCursor.sequence { displayCursor = cursor }
                        return written
                    }
                    completion(current)
                }
            }
            return nil
        }
        if let delivered { completion(delivered) }
        if delivered != false { publish(identity: identity) }
        return delivered != false
    }

    func publish(identity: TerminalSessionIdentity) {
        let shouldSchedule: Bool = lock.withLock {
            guard displayIdentity == identity, outputHandler != nil else { return false }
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

    func resetForResynchronization(at cursor: DroneTerminalCursor? = nil) {
        lock.withLock {
            storedCursor = cursor ?? .zero
            displayCursor = cursor ?? .zero
            outputSanitizer.reset()
            storage.removeAll(keepingCapacity: false)
            head = 0
            byteCount = 0
            cachedDecoded = nil
            awaitingSnapshot = cursor == nil
        }
    }

    func ingest(_ output: DroneOutputBody) -> Bool {
        lock.withLock { ingestLocked(output) != nil }
    }

    /// Validates wire ordering, advances the wire cursor, sanitizes untrusted
    /// remote PTY bytes off `@MainActor`, and stores the sanitized bytes.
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
        if rendererOwnsHistory { return incoming }
        guard !incoming.isEmpty else { return incoming }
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

final class DroneTerminalSession: PilotTerminalSession, @unchecked Sendable {
    let identity: TerminalSessionIdentity
    private let client: any DroneTerminalClient
    private let lock = NSLock()
    private var retired = false
    private var closeTask: Task<Bool, Never>?
    let resumeState: DroneTerminalResumeState
    private var attached = false
    private var restoration: (id: UUID, task: Task<TerminalSessionRestoration, any Error>)?
    private let initialWorkingDirectory: String?
    private lazy var directoryCache: TerminalRuntimeCache<String> = {
        TerminalRuntimeCache<String> { [weak self] _ in
            guard let self, let droneID = identity.ownership.droneID else { return nil }
            do {
                return try await self.currentDirectory(droneID: droneID)
            } catch {
                return nil
            }
        }
    }()

    init(
        identity: TerminalSessionIdentity,
        remoteSessionID: UUID?,
        client: any DroneTerminalClient,
        resumeState: DroneTerminalResumeState? = nil,
        workingDirectory: String? = nil
    ) {
        self.identity = identity
        self.resumeState = resumeState ?? DroneTerminalResumeState(sessionID: remoteSessionID)
        self.client = client
        initialWorkingDirectory = workingDirectory
        self.resumeState.activate(identity)
    }

    func uses(_ candidate: (any DroneTerminalClient)?) -> Bool {
        candidate.map { ObjectIdentifier($0) == ObjectIdentifier(client) } ?? false
    }

    func retire() {
        lock.withLock {
            retired = true
            restoration?.task.cancel()
        }
        resumeState.deactivate(identity)
    }

    var destination: TerminalDestination {
        TerminalDestination(
            kind: identity.ownership.kind,
            droneID: identity.ownership.droneID,
            remoteSessionID: remoteSessionID
        )
    }

    var hasRuntimeSnapshot: Bool { true }

    private var remoteSessionID: UUID? {
        resumeState.sessionID
    }

    func bootstrap(workingDirectory: String?) -> TerminalSessionBootstrap {
        .remote
    }

    func startRestoring() {
        Task { [weak self] in _ = try? await self?.restore(workingDirectory: nil) }
    }

    func restore(workingDirectory: String?) async throws -> TerminalSessionRestoration {
        let pending = try lock.withLock { () throws -> (id: UUID, task: Task<TerminalSessionRestoration, any Error>) in
            guard !retired else { throw TerminalSessionFailure.staleGeneration }
            if let restoration { return restoration }
            let pending = (id: UUID(), task: Task { [self] in
                try await performRestore(workingDirectory: workingDirectory ?? initialWorkingDirectory)
            })
            restoration = pending
            return pending
        }
        do {
            return try await pending.task.value
        } catch {
            lock.withLock {
                if restoration?.id == pending.id { restoration = nil }
            }
            throw error
        }
    }

    var usesNativePTY: Bool {
        (client as? DroneRemoteTerminalClient)?.capabilities.contains(DroneProtocol.terminalV2Capability) == true
    }

    func prepareInitialGrid(_ grid: DroneResizeBody) {
        if usesNativePTY { resumeState.prepareInitialGrid(grid) }
    }

    private func performRestore(workingDirectory: String?) async throws -> TerminalSessionRestoration {
        guard !lock.withLock({ retired }) else { throw TerminalSessionFailure.staleGeneration }
        guard client.droneID == identity.ownership.droneID else {
            throw TerminalSessionFailure.destinationChanged
        }
        let sessionID: UUID
        if let remoteSessionID {
            sessionID = remoteSessionID
        } else {
            let requestID = TerminalRunTargetStore.requestID(paneID: identity.paneID)
            if let grid = resumeState.createGrid, let remote = client as? DroneRemoteTerminalClient {
                sessionID = try await remote.createTerminal(requestID: requestID, grid: grid)
            } else {
                sessionID = try await client.createTerminal(workingDirectory: workingDirectory,
                                                           generation: identity.generation, requestID: requestID)
            }
            try resumeState.adopt(sessionID)
        }
        let reference = try reference()
        await subscribe(reference)
        do {
            try await client.attachTerminal(reference, after: resumeState.cursor)
        } catch {
            guard Self.isOutputGap(error) else { throw error }
            _ = try self.reference()
            resumeState.resetForResynchronization()
            resumeState.publish(identity: identity)
            try await client.resynchronize(reference)
        }
        _ = try self.reference()
        lock.withLock { attached = !retired }
        return TerminalSessionRestoration(identity: identity, remoteSessionID: sessionID)
    }

    private static func isOutputGap(_ error: any Error) -> Bool {
        if case DroneRemoteTerminalError.remote(let code) = error { return code == "outputGap" }
        return (error as? DroneTerminalError) == .outputGap
    }

    func send(_ input: TerminalSessionInput) async -> Bool {
        let data: Data
        switch input {
        case .literal(let text):
            data = Data(text.utf8)
        case .enter:
            data = Data([13])
        case .bytes(let bytes):
            data = bytes
        }
        do {
            if !lock.withLock({ attached && !retired }) { _ = try await restore(workingDirectory: nil) }
            try await client.sendInput(data, to: reference())
            return true
        } catch {
            return false
        }
    }

    func foregroundActivity(
        unavailableActivity: TerminalProcessActivity = .idle
    ) async -> TerminalProcessActivity {
        do {
            return try await client.foregroundActivity(for: reference())
        } catch {
            return unavailableActivity
        }
    }

    func interrupt() async -> Bool {
        do {
            try await client.interrupt(reference())
            return true
        } catch {
            return false
        }
    }

    func runFastCommand(_ command: String) async -> Bool {
        guard let command = TerminalFastCommandStore.executableCommand(from: command) else { return false }
        do {
            _ = try await restore(workingDirectory: nil)
            try await client.runFastCommand(command, for: reference())
            return true
        } catch {
            return false
        }
    }

    func currentDirectory() async -> String? {
        guard let droneID = identity.ownership.droneID else { return nil }
        return try? await currentDirectory(droneID: droneID)
    }

    func currentDirectorySnapshot() -> String? {
        directoryCache.snapshot(for: identity.runtimeCacheKey)
    }

    func runtimeSnapshot() -> TerminalSessionRuntime? {
        TerminalSessionRuntime(shellPID: nil, cursorVisible: true)
    }

    @MainActor func visibleContents() -> String? {
        GhosttyMetalView.view(for: identity.paneID)?.viewportText() ?? resumeState.contents
    }

    func setOutputHandler(_ handler: @escaping @Sendable (String) -> Void) async {
        guard !lock.withLock({ retired }) else { return }
        resumeState.setOutputHandler(handler, identity: identity)
        resumeState.publish(identity: identity)
    }

    func setRawOutputHandler(_ handler: @escaping @Sendable (Data) -> Void) {
        guard !lock.withLock({ retired }) else { return }
        resumeState.setRawOutputHandler({ data, complete in
            handler(data)
            complete(true)
        }, identity: identity, rendersViewport: false)
    }

    func setDrainingOutputHandler(_ handler: @escaping DroneTerminalResumeState.DrainHandler) {
        guard !lock.withLock({ retired }) else { return }
        resumeState.setRawOutputHandler(handler, identity: identity, rendersViewport: true)
    }

    private func subscribe(_ reference: DroneTerminalSessionReference) async {
        if let remote = client as? DroneRemoteTerminalClient {
            await remote.setDrainingOutputHandler({ [weak self] output, done in
                guard let self, !lock.withLock({ retired }) else { done(false); return }
                resumeState.deliver(output, identity: identity, completion: done)
            }, onResync: { [weak self] cursor in
                guard let self, !lock.withLock({ retired }) else { return }
                resumeState.resetForResynchronization(at: cursor)
            }, for: reference)
        } else {
            await client.setOutputHandler({ [weak self] output in
                guard let self, !lock.withLock({ retired }) else { return false }
                return resumeState.deliver(output, identity: identity) { _ in }
            }, for: reference)
        }
    }

    func resize(columns: UInt16, rows: UInt16) async -> Bool {
        await resize(DroneResizeBody(columns: columns, rows: rows))
    }

    func resize(_ grid: DroneResizeBody) async -> Bool {
        do {
            _ = try await restore(workingDirectory: nil)
            if usesNativePTY, let remote = client as? DroneRemoteTerminalClient {
                try await remote.resize(grid, for: reference())
            } else {
                try await client.resize(columns: grid.columns, rows: grid.rows, for: reference())
            }
            return true
        } catch {
            return false
        }
    }

    func close() async -> Bool {
        let task = lock.withLock { () -> Task<Bool, Never> in
            if let closeTask { return closeTask }
            retired = true
            let pending = restoration?.task
            pending?.cancel()
            let client = client
            let resumeState = resumeState
            let identity = identity
            let cache = directoryCache
            let task = Task<Bool, Never> {
                if let pending { _ = try? await pending.value }
                cache.invalidate(identity.runtimeCacheKey)
                guard let sessionID = resumeState.sessionID else { return true }
                guard let droneID = identity.ownership.droneID, client.droneID == droneID else { return false }
                let reference = DroneTerminalSessionReference(
                    droneID: droneID,
                    sessionID: sessionID,
                    generation: identity.generation
                )
                await client.setOutputHandler({ _ in false }, for: reference)
                do {
                    try await client.close(reference)
                    return true
                } catch {
                    return false
                }
            }
            closeTask = task
            return task
        }
        resumeState.deactivate(identity)
        return await task.value
    }

    func suspend() async {
        guard let reference = try? reference() else { return }
        lock.withLock { attached = false; restoration = nil }
        try? await client.detach(reference)
    }

    private func currentDirectory(droneID: UUID) async throws -> String? {
        guard client.droneID == droneID else { throw TerminalSessionFailure.destinationChanged }
        return try await client.currentDirectory(for: reference())
    }

    private func reference() throws -> DroneTerminalSessionReference {
        guard !lock.withLock({ retired }) else { throw TerminalSessionFailure.staleGeneration }
        guard let droneID = identity.ownership.droneID,
              client.droneID == droneID else {
            throw TerminalSessionFailure.destinationChanged
        }
        guard let sessionID = remoteSessionID else {
            throw TerminalSessionFailure.remoteSessionMissing
        }
        return DroneTerminalSessionReference(
            droneID: droneID,
            sessionID: sessionID,
            generation: identity.generation
        )
    }

}

struct UnavailableTerminalSession: PilotTerminalSession {
    let identity: TerminalSessionIdentity
    let destination: TerminalDestination
    let failure: TerminalSessionFailure

    var hasRuntimeSnapshot: Bool { true }

    func bootstrap(workingDirectory: String?) -> TerminalSessionBootstrap {
        .unavailable(failure)
    }

    func restore(workingDirectory: String?) async throws -> TerminalSessionRestoration {
        throw failure
    }

    func send(_ input: TerminalSessionInput) async -> Bool { false }

    func foregroundActivity(
        unavailableActivity: TerminalProcessActivity = .idle
    ) async -> TerminalProcessActivity {
        unavailableActivity
    }

    func interrupt() async -> Bool { false }
    func currentDirectorySnapshot() -> String? { nil }
    func runtimeSnapshot() -> TerminalSessionRuntime? { nil }
    @MainActor func visibleContents() -> String? { nil }
    func close() async -> Bool { false }
    func suspend() async {}
}

final class TerminalSessionProvider: @unchecked Sendable {
    typealias DroneClientResolver = @Sendable (UUID) -> (any DroneTerminalClient)?

    static let shared = TerminalSessionProvider()

    private struct Record {
        let destination: TerminalDestination
        let session: any PilotTerminalSession
        let workingDirectory: String?
    }

    private var connectionObserver: (any NSObjectProtocol)?
    private let lock = NSLock()
    private var records: [UUID: Record] = [:]
    private var generations: [UUID: UInt64] = [:]
    private var resumeStates: [UUID: DroneTerminalResumeState] = [:]
    private var droneClientResolver: DroneClientResolver

    init(droneClientResolver: @escaping DroneClientResolver = { _ in nil }) {
        self.droneClientResolver = droneClientResolver
        connectionObserver = NotificationCenter.default.addObserver(
            forName: .droneTerminalClientDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            guard let id = notification.object as? UUID else { return }
            // DroneStore publishes client changes synchronously on the main actor.
            MainActor.assumeIsolated { self?.clientDidChange(droneID: id) }
        }
    }

    deinit {
        if let connectionObserver { NotificationCenter.default.removeObserver(connectionObserver) }
    }

    @MainActor
    private func clientDidChange(droneID: UUID) {
        let affected = lock.withLock {
            records.filter {
                $0.value.destination.kind == .drone && $0.value.destination.isValid
                    && $0.value.destination.droneID == droneID
            }
        }
        for (paneID, record) in affected {
            replaceRemote(paneID: paneID, record: record)
        }
    }

    @MainActor
    private func replaceRemote(paneID: UUID, record: Record) {
        let resolver = lock.withLock { droneClientResolver }
        let client = record.destination.droneID.flatMap(resolver)
        let generation = lock.withLock { () -> UInt64 in
            if let remote = record.session as? DroneTerminalSession {
                resumeStates[paneID] = remote.resumeState
                remote.retire()
            }
            let next = (generations[paneID] ?? 1) + 1
            generations[paneID] = next
            return next
        }
        let identity = TerminalSessionIdentity(paneID: paneID, ownership: record.destination.ownership, generation: generation)
        let replacement: any PilotTerminalSession
        if let client, client.droneID == record.destination.droneID {
            replacement = DroneTerminalSession(identity: identity, remoteSessionID: record.destination.remoteSessionID,
                                               client: client, resumeState: lock.withLock { resumeStates[paneID] },
                                               workingDirectory: record.workingDirectory)
        } else {
            replacement = UnavailableTerminalSession(identity: identity, destination: record.destination,
                                                     failure: .droneUnavailable(record.destination.droneID!))
        }
        lock.withLock {
            records[paneID] = Record(destination: record.destination, session: replacement,
                                     workingDirectory: record.workingDirectory)
        }
        (replacement as? DroneTerminalSession)?.startRestoring()
    }

    func configure(droneClientResolver: @escaping DroneClientResolver) {
        lock.withLock { self.droneClientResolver = droneClientResolver }
    }

    @MainActor
    func session(for pane: Pane) -> any PilotTerminalSession {
        let destination = pane.terminalDestination
        if let record = lock.withLock({ records[pane.id] }) {
            guard record.destination.ownership == destination.ownership,
                  destination.isValid else {
                return UnavailableTerminalSession(
                    identity: TerminalSessionIdentity(
                        paneID: pane.id,
                        ownership: destination.ownership,
                        generation: record.session.identity.generation
                    ),
                    destination: destination,
                    failure: .destinationChanged
                )
            }
            if let persistedID = destination.remoteSessionID,
               let recordID = record.destination.remoteSessionID,
               persistedID != recordID {
                return UnavailableTerminalSession(
                    identity: record.session.identity,
                    destination: destination,
                    failure: .remoteSessionConflict
                )
            }
            if destination.kind == .drone, let droneID = destination.droneID {
                let resolver = lock.withLock { droneClientResolver }
                let client = resolver(droneID)
                let remote = record.session as? DroneTerminalSession
                if (remote != nil && !remote!.uses(client)) || (remote == nil && client != nil) {
                    return reconnect(pane: pane)
                }
            }
            return record.session
        }
        return makeSession(for: pane, destination: destination, generation: generation(for: pane.id))
    }

    @MainActor
    func existingSession(for pane: Pane) -> (any PilotTerminalSession)? {
        let destination = pane.terminalDestination
        return lock.withLock {
            guard destination.isValid, let record = records[pane.id],
                  record.destination.ownership == destination.ownership,
                  record.destination.remoteSessionID == destination.remoteSessionID
            else { return nil }
            return record.session
        }
    }

    @MainActor
    func reconnect(pane: Pane) -> any PilotTerminalSession {
        let destination = pane.terminalDestination
        _ = lock.withLock {
            if let record = records[pane.id], record.destination.ownership != destination.ownership {
                return record.session.identity.generation
            }
            if let remote = records[pane.id]?.session as? DroneTerminalSession {
                resumeStates[pane.id] = remote.resumeState
                remote.retire()
            }
            let next = (generations[pane.id] ?? 1) + 1
            generations[pane.id] = next
            records.removeValue(forKey: pane.id)
            return next
        }
        return session(for: pane)
    }

    @MainActor
    func isCurrent(_ identity: TerminalSessionIdentity, for pane: Pane) -> Bool {
        lock.withLock {
            records[pane.id]?.session.identity == identity
                && pane.terminalDestination.ownership == identity.ownership
        }
    }

    /// Keyed by identifier so a deletion can invalidate the session after its
    /// save has already deleted the pane model.
    func invalidate(paneID: UUID, session: any PilotTerminalSession) {
        lock.withLock {
            guard records[paneID]?.session.identity == session.identity else { return }
            (session as? DroneTerminalSession)?.retire()
            resumeStates.removeValue(forKey: paneID)
            records.removeValue(forKey: paneID)
            generations[paneID] = session.identity.generation + 1
        }
    }

    @MainActor
    func restore(pane: Pane) async throws -> TerminalSessionRestoration {
        let session = session(for: pane)
        do {
            let restoration = try await session.restore(workingDirectory: pane.currentDirectory)
            try adopt(restoration.remoteSessionID, restoration: restoration, pane: pane, session: session)
            return restoration
        } catch {
            if let remoteSessionID = (session as? DroneTerminalSession)?.destination.remoteSessionID {
                try? adopt(remoteSessionID, restoration: TerminalSessionRestoration(
                    identity: session.identity,
                    remoteSessionID: remoteSessionID
                ), pane: pane, session: session)
            }
            throw error
        }
    }

    @MainActor
    private func adopt(
        _ remoteSessionID: UUID?,
        restoration: TerminalSessionRestoration,
        pane: Pane,
        session: any PilotTerminalSession
    ) throws {
        guard isCurrent(restoration.identity, for: pane) else {
            throw TerminalSessionFailure.staleGeneration
        }
        guard let remoteSessionID else { return }
        try pane.adoptRemoteSessionID(remoteSessionID, identity: restoration.identity)
        lock.withLock {
            records[pane.id] = Record(destination: pane.terminalDestination, session: session, workingDirectory: pane.currentDirectory)
        }
    }

    private func generation(for paneID: UUID) -> UInt64 {
        lock.withLock {
            let generation = generations[paneID] ?? 1
            generations[paneID] = generation
            return generation
        }
    }

    @MainActor
    private func makeSession(
        for pane: Pane,
        destination: TerminalDestination,
        generation: UInt64
    ) -> any PilotTerminalSession {
        let identity = TerminalSessionIdentity(
            paneID: pane.id,
            ownership: destination.ownership,
            generation: generation
        )
        let session: any PilotTerminalSession
        if !destination.isValid {
            session = UnavailableTerminalSession(
                identity: identity,
                destination: destination,
                failure: .invalidDestination
            )
        } else {
            switch destination.kind {
            case .local:
                session = LocalTerminalSession(
                    identity: identity,
                    persistentSessionName: pane.persistentSessionName
                )
            case .drone:
                guard let droneID = destination.droneID else {
                    return UnavailableTerminalSession(
                        identity: identity,
                        destination: destination,
                        failure: .invalidDestination
                    )
                }
                let resolver = lock.withLock { droneClientResolver }
                if let client = resolver(droneID), client.droneID == droneID {
                    session = DroneTerminalSession(
                        identity: identity,
                        remoteSessionID: destination.remoteSessionID,
                        client: client,
                        resumeState: lock.withLock { resumeStates[pane.id] },
                        workingDirectory: pane.currentDirectory
                    )
                } else {
                    session = UnavailableTerminalSession(
                        identity: identity,
                        destination: destination,
                        failure: .droneUnavailable(droneID)
                    )
                }
            case .invalid:
                session = UnavailableTerminalSession(
                    identity: identity,
                    destination: destination,
                    failure: .invalidDestination
                )
            }
        }
        lock.withLock {
            records[pane.id] = Record(destination: destination, session: session, workingDirectory: pane.currentDirectory)
        }
        if lock.withLock({ resumeStates[pane.id] != nil }) {
            (session as? DroneTerminalSession)?.startRestoring()
        }
        return session
    }
}

extension Pane {
    var terminalDestination: TerminalDestination {
        TerminalDestination.restored(
            kindRaw: terminalDestinationRaw,
            droneIDRaw: terminalDroneIDRaw,
            remoteSessionIDRaw: terminalRemoteSessionIDRaw,
            droneNameRaw: terminalDroneNameRaw
        )
    }

    @MainActor
    var terminalSession: any PilotTerminalSession {
        TerminalSessionProvider.shared.session(for: self)
    }

    @MainActor
    func visibleTerminalContents() -> String? {
        terminalSession.visibleContents()
    }

    @MainActor
    func liveShellCurrentDirectory() -> String? {
        guard kind == .terminal else { return nil }
        return terminalSession.currentDirectorySnapshot()
    }

    @MainActor
    func restoreTerminalSession() async throws -> TerminalSessionRestoration {
        try await TerminalSessionProvider.shared.restore(pane: self)
    }
}

/// Presentation lifecycle shared by the transcript frontends. Client changes must
/// retry the initial binding too, not only retain an already-installed callback.
@Observable
@MainActor
final class DroneTerminalPresentation {
    private(set) var contents = ""
    private(set) var status = "Connecting…"
    private(set) var isConnected = false
    private(set) var isActive = false
    /// The remote shell is gone, so reconnecting cannot bring it back.
    private(set) var hasEnded = false
    /// The Drone is reachable but its owner has not allowed terminals.
    private(set) var needsTerminalAccess = false
    @ObservationIgnored var onUpdate: (() -> Void)?
    /// Set together by a real terminal renderer: raw bytes replace `contents`,
    /// and `onBind` runs before the first byte of each connection.
    @ObservationIgnored var onRawOutput: (@Sendable (Data) -> Void)?
    @ObservationIgnored var onDrainedOutput: DroneTerminalResumeState.DrainHandler?
    @ObservationIgnored var initialGrid: DroneResizeBody?
    private(set) var usesNativePTY = false
    @ObservationIgnored var onBind: (() -> Void)?
    @ObservationIgnored var accessRetryInterval: Duration = .seconds(5)
    @ObservationIgnored private let pane: Pane
    @ObservationIgnored private let provider: TerminalSessionProvider
    @ObservationIgnored private var observer: (any NSObjectProtocol)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    init(pane: Pane, provider: TerminalSessionProvider = .shared) {
        self.pane = pane
        self.provider = provider
        observer = NotificationCenter.default.addObserver(
            forName: .droneTerminalClientDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            guard let id = notification.object as? UUID else { return }
            MainActor.assumeIsolated {
                guard let self, self.isActive, self.pane.terminalDestination.droneID == id else { return }
                self.rebind()
            }
        }
    }

    func start() {
        guard !isActive else { return }
        isActive = true
        rebind()
    }

    func retry() {
        if isActive { rebind() } else { start() }
    }

    func stop() {
        isActive = false
        generation &+= 1
        task?.cancel()
        task = nil
        isConnected = false
        onUpdate?()
    }

    /// `quietly` keeps the access instructions in place while checking again.
    private func rebind(quietly: Bool = false) {
        generation &+= 1
        let candidate = generation
        task?.cancel()
        isConnected = false
        hasEnded = false
        if !quietly {
            needsTerminalAccess = false
            status = "Connecting…"
            onUpdate?()
        }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let session = provider.session(for: pane)
                let remote = session as? DroneTerminalSession
                usesNativePTY = remote?.usesNativePTY == true
                if let initialGrid { remote?.prepareInitialGrid(initialGrid) }
                if let onDrainedOutput {
                    onBind?()
                    (session as? DroneTerminalSession)?.setDrainingOutputHandler(onDrainedOutput)
                } else if let onRawOutput {
                    onBind?()
                    (session as? DroneTerminalSession)?.setRawOutputHandler(onRawOutput)
                }
                let restored = try await provider.restore(pane: pane)
                guard isCurrent(candidate), provider.isCurrent(restored.identity, for: pane) else { return }
                if onRawOutput == nil && onDrainedOutput == nil {
                    contents = session.visibleContents() ?? ""
                    await session.setOutputHandler { [weak self] updated in
                        Task { @MainActor in
                            guard let self, self.isActive, self.generation == candidate,
                                  self.provider.isCurrent(restored.identity, for: self.pane) else { return }
                            self.contents = updated
                            self.onUpdate?()
                        }
                    }
                }
                guard isCurrent(candidate), provider.isCurrent(restored.identity, for: pane) else { return }
                isConnected = true
                needsTerminalAccess = false
                status = "Connected"
            } catch {
                guard isCurrent(candidate) else { return }
                hasEnded = Self.isEnded(error)
                needsTerminalAccess = Self.isUnauthorized(error)
                status = "Unavailable: \(Self.reason(for: error))"
            }
            if isCurrent(candidate) {
                task = nil
                onUpdate?()
                if needsTerminalAccess { checkAccessLater() }
            }
        }
    }

    /// The Drone does not announce a new grant, so ask again while the pane waits.
    private func checkAccessLater() {
        let candidate = generation
        task = Task { [weak self, accessRetryInterval] in
            try? await Task.sleep(for: accessRetryInterval)
            guard let self, !Task.isCancelled, isCurrent(candidate) else { return }
            rebind(quietly: true)
        }
    }

    func resize(columns: UInt16, rows: UInt16) async -> Bool {
        await resize(DroneResizeBody(columns: columns, rows: rows))
    }

    func resize(_ grid: DroneResizeBody) async -> Bool {
        guard isActive, isConnected else { return false }
        let candidate = generation
        let session = provider.session(for: pane)
        let resized: Bool
        if let remote = session as? DroneTerminalSession { resized = await remote.resize(grid) }
        else { resized = await session.resize(columns: grid.columns, rows: grid.rows) }
        return resized && isCurrent(candidate) && provider.isCurrent(session.identity, for: pane)
    }

    /// Keys typed while disconnected are dropped, never held for a later shell.
    func sendBytes(_ data: Data) async {
        guard isActive, isConnected else { return }
        _ = await provider.session(for: pane).send(.bytes(data))
    }

    private static func isEnded(_ error: any Error) -> Bool {
        if case DroneRemoteTerminalError.remote(let code) = error {
            return code == "invalidState" || code == "invalidSession"
        }
        return false
    }

    private static func isUnauthorized(_ error: any Error) -> Bool {
        if case DroneRemoteTerminalError.remote("unauthorized") = error { return true }
        return false
    }

    private static func reason(for error: any Error) -> String {
        switch error {
        case TerminalSessionFailure.droneUnavailable: return "this Drone is offline"
        case DroneRemoteTerminalError.remote(let code):
            switch code {
            case "unauthorized": return "this Drone hasn't granted terminal access"
            case "invalidState", "invalidSession": return "this session has ended"
            case DroneWireErrorCode.droneDraining: return "this Drone is draining"
            default: return code
            }
        default: return String(describing: error)
        }
    }

    func send(_ command: String) async -> Bool {
        guard isActive, isConnected, !command.isEmpty else { return false }
        let candidate = generation
        let session = provider.session(for: pane)
        let sent = await session.send(.literal(command))
        let entered = sent ? await session.send(.enter) : false
        guard isCurrent(candidate), provider.isCurrent(session.identity, for: pane) else { return false }
        if !entered {
            status = "Input failed"
            onUpdate?()
        }
        return entered
    }

    private func isCurrent(_ candidate: UInt64) -> Bool {
        isActive && generation == candidate && !Task.isCancelled
    }

    isolated deinit {
        task?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}
