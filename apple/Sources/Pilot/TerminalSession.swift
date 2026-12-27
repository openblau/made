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
    var supportsTerminalV2: Bool { get }

    func bootstrap(workingDirectory: String?) -> TerminalSessionBootstrap
    func restore(workingDirectory: String?) async throws -> TerminalSessionRestoration
    func restore(workingDirectory: String?, initialSize: DroneResizeBody?) async throws -> TerminalSessionRestoration
    func send(_ input: TerminalSessionInput) async -> Bool
    func sendCompanion(_ input: TerminalSessionInput) async -> Bool
    func runFastCommand(_ command: String) async -> Bool
    func foregroundActivity(
        unavailableActivity: TerminalProcessActivity
    ) async -> TerminalProcessActivity
    func interrupt() async -> Bool
    func currentDirectory() async -> String?
    func currentDirectorySnapshot() -> String?
    /// Local filesystem working directory on this Mac, or `nil` for remote Drone sessions.
    func localWorkingDirectorySnapshot() -> String?
    /// Display-only remote working directory on a Drone, or `nil` for local sessions.
    func remoteWorkingDirectorySnapshot() -> String?
    func runtimeSnapshot() -> TerminalSessionRuntime?
    func visibleContents() -> String?
    func close() async -> Bool
    func suspend() async
    func resize(columns: UInt16, rows: UInt16) async -> Bool
    func resize(columns: UInt16, rows: UInt16, xpixel: UInt16?, ypixel: UInt16?) async -> Bool
    func setOutputHandler(_ handler: @escaping @Sendable (String) -> Void) async
}

extension PilotTerminalSession {
    var supportsTerminalV2: Bool { false }

    func restore(workingDirectory: String?, initialSize _: DroneResizeBody?) async throws -> TerminalSessionRestoration {
        try await restore(workingDirectory: workingDirectory)
    }

    func resize(columns: UInt16, rows: UInt16) async -> Bool { false }
    func resize(columns: UInt16, rows: UInt16, xpixel _: UInt16?, ypixel _: UInt16?) async -> Bool {
        await resize(columns: columns, rows: rows)
    }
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

    func localWorkingDirectorySnapshot() -> String? {
        destination.kind == .local ? currentDirectorySnapshot() : nil
    }

    func remoteWorkingDirectorySnapshot() -> String? {
        destination.kind == .drone ? currentDirectorySnapshot() : nil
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

    func localWorkingDirectorySnapshot() -> String? {
        currentDirectorySnapshot()
    }

    func remoteWorkingDirectorySnapshot() -> String? {
        nil
    }

    func runtimeSnapshot() -> TerminalSessionRuntime? {
        guard let runtime = PersistentTerminalSession.paneRuntime(sessionName: persistentSessionName) else {
            return nil
        }
        return TerminalSessionRuntime(shellPID: runtime.shellPID, cursorVisible: runtime.cursorVisible)
    }

    func visibleContents() -> String? {
        if Thread.isMainThread,
           let viewport = MainActor.assumeIsolated({
               GhosttyMetalView.view(for: identity.paneID)?.readVisibleViewportText()
           }) {
            return viewport
        }
        return PersistentTerminalSession.visibleContents(sessionName: persistentSessionName)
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
    var supportsTerminalV2: Bool { get }

    func createTerminal(
        workingDirectory: String?,
        generation: UInt64,
        requestID: UUID
    ) async throws -> UUID
    func createTerminal(
        workingDirectory: String?,
        generation: UInt64,
        requestID: UUID,
        initialSize: DroneResizeBody?
    ) async throws -> UUID
    func attachTerminal(_ reference: DroneTerminalSessionReference) async throws
    func attachTerminal(_ reference: DroneTerminalSessionReference, after cursor: DroneTerminalCursor) async throws
    func attachTerminal(
        _ reference: DroneTerminalSessionReference,
        after cursor: DroneTerminalCursor,
        initialSize: DroneResizeBody?,
        resyncIfGapped: Bool
    ) async throws -> DroneAttachedBody?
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
    func resize(
        columns: UInt16,
        rows: UInt16,
        xpixel: UInt16?,
        ypixel: UInt16?,
        for reference: DroneTerminalSessionReference
    ) async throws
    func acknowledgeTerminal(
        _ cursor: DroneTerminalCursor,
        for reference: DroneTerminalSessionReference
    ) async
    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        for reference: DroneTerminalSessionReference
    ) async
    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        onAttached: (@Sendable (DroneAttachedBody) -> Void)?,
        for reference: DroneTerminalSessionReference
    ) async
}

extension DroneTerminalClient {
    var supportsTerminalV2: Bool { false }

    func createTerminal(
        workingDirectory: String?,
        generation: UInt64,
        requestID: UUID,
        initialSize _: DroneResizeBody?
    ) async throws -> UUID {
        try await createTerminal(
            workingDirectory: workingDirectory,
            generation: generation,
            requestID: requestID
        )
    }

    func attachTerminal(_ reference: DroneTerminalSessionReference, after cursor: DroneTerminalCursor) async throws {
        try await attachTerminal(reference)
    }

    func attachTerminal(
        _ reference: DroneTerminalSessionReference,
        after cursor: DroneTerminalCursor,
        initialSize _: DroneResizeBody?,
        resyncIfGapped _: Bool
    ) async throws -> DroneAttachedBody? {
        try await attachTerminal(reference, after: cursor)
        return nil
    }

    func resynchronize(_ reference: DroneTerminalSessionReference) async throws {
        throw DroneRemoteTerminalError.remote(code: "remoteRejected")
    }

    func resize(columns: UInt16, rows: UInt16, for reference: DroneTerminalSessionReference) async throws {
        throw DroneRemoteTerminalError.remote(code: "remoteRejected")
    }

    func resize(
        columns: UInt16,
        rows: UInt16,
        xpixel _: UInt16?,
        ypixel _: UInt16?,
        for reference: DroneTerminalSessionReference
    ) async throws {
        try await resize(columns: columns, rows: rows, for: reference)
    }

    func acknowledgeTerminal(
        _ cursor: DroneTerminalCursor,
        for reference: DroneTerminalSessionReference
    ) async {}

    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        for reference: DroneTerminalSessionReference
    ) async {}

    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        onAttached _: (@Sendable (DroneAttachedBody) -> Void)?,
        for reference: DroneTerminalSessionReference
    ) async {
        await setOutputHandler(handler, for: reference)
    }
}

final class DroneTerminalSession: PilotTerminalSession, @unchecked Sendable {
    let identity: TerminalSessionIdentity
    private let client: any DroneTerminalClient
    private let lock = NSLock()
    private var retired = false
    private var isAttached = false
    private var drainCoupledOutput = false
    private var lastAppliedRemoteSize: DroneResizeBody?
    private var closeTask: Task<Bool, Never>?
    let resumeState: DroneTerminalResumeState
    private var restoration: (id: UUID, task: Task<TerminalSessionRestoration, any Error>)?
    private let initialWorkingDirectory: String?
    /// Per-Drone shared runtime directory cache (`#324` hardening).
    private(set) var directoryCache: TerminalRuntimeCache<String>!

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
        let cacheDroneID = identity.ownership.droneID ?? client.droneID
        self.directoryCache = DroneDirectoryCachePool.shared.registerLoader(
            for: identity.runtimeCacheKey,
            droneID: cacheDroneID
        ) { [weak self] in
            guard let self, let droneID = self.identity.ownership.droneID else { return nil }
            return try? await self.currentDirectory(droneID: droneID)
        }
    }

    func uses(_ candidate: (any DroneTerminalClient)?) -> Bool {
        candidate.map { ObjectIdentifier($0) == ObjectIdentifier(client) } ?? false
    }

    func retire() {
        lock.withLock {
            retired = true
            isAttached = false
            restoration?.task.cancel()
        }
        if let droneID = identity.ownership.droneID {
            DroneDirectoryCachePool.shared.unregisterLoader(
                for: identity.runtimeCacheKey,
                droneID: droneID
            )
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
    var supportsTerminalV2: Bool { client.supportsTerminalV2 }
    var knownRemoteSize: DroneResizeBody? { lock.withLock { lastAppliedRemoteSize } }

    private var remoteSessionID: UUID? {
        resumeState.sessionID
    }

    func bootstrap(workingDirectory: String?) -> TerminalSessionBootstrap {
        .remote
    }

    func startRestoring() {
        Task { [weak self] in _ = try? await self?.restore(workingDirectory: nil, initialSize: nil) }
    }

    func restore(workingDirectory: String?) async throws -> TerminalSessionRestoration {
        try await restore(workingDirectory: workingDirectory, initialSize: nil)
    }

    func restore(
        workingDirectory: String?,
        initialSize: DroneResizeBody?
    ) async throws -> TerminalSessionRestoration {
        let pending = try lock.withLock { () throws -> (id: UUID, task: Task<TerminalSessionRestoration, any Error>) in
            guard !retired else { throw TerminalSessionFailure.staleGeneration }
            if let restoration { return restoration }
            let pending = (id: UUID(), task: Task { [self] in
                try await performRestore(
                    workingDirectory: workingDirectory ?? initialWorkingDirectory,
                    initialSize: initialSize
                )
            })
            restoration = pending
            return pending
        }
        do {
            return try await pending.task.value
        } catch {
            lock.withLock {
                isAttached = false
                if restoration?.id == pending.id { restoration = nil }
            }
            throw error
        }
    }

    private func performRestore(
        workingDirectory: String?,
        initialSize: DroneResizeBody?
    ) async throws -> TerminalSessionRestoration {
        guard !lock.withLock({ retired }) else { throw TerminalSessionFailure.staleGeneration }
        guard client.droneID == identity.ownership.droneID else {
            throw TerminalSessionFailure.destinationChanged
        }
        let sessionID: UUID
        let createdFresh: Bool
        if let remoteSessionID {
            sessionID = remoteSessionID
            createdFresh = false
        } else {
            sessionID = try await client.createTerminal(
                workingDirectory: workingDirectory,
                generation: identity.generation,
                requestID: TerminalRunTargetStore.requestID(paneID: identity.paneID),
                initialSize: initialSize
            )
            try resumeState.adopt(sessionID)
            createdFresh = true
        }
        let reference = try reference()
        await subscribe(reference)
        let attachedBody: DroneAttachedBody?
        do {
            attachedBody = try await client.attachTerminal(
                reference,
                after: resumeState.cursor,
                initialSize: createdFresh ? nil : initialSize,
                resyncIfGapped: client.supportsTerminalV2
            )
        } catch {
            guard Self.isOutputGap(error) else { throw error }
            _ = try self.reference()
            resumeState.resetForResynchronization()
            resumeState.publish(identity: identity)
            try await client.resynchronize(reference)
            attachedBody = nil
        }
        _ = try self.reference()
        lock.withLock {
            if !retired {
                isAttached = true
                if let attachedBody {
                    lastAppliedRemoteSize = attachedBody.resizeBody
                } else if createdFresh, let initialSize {
                    lastAppliedRemoteSize = initialSize
                }
            }
        }
        return TerminalSessionRestoration(identity: identity, remoteSessionID: sessionID)
    }

    private func handleAttachedMetadata(_ attached: DroneAttachedBody) {
        let shouldApply: Bool = lock.withLock {
            guard !retired else { return false }
            lastAppliedRemoteSize = attached.resizeBody
            return true
        }
        guard shouldApply else { return }
        if attached.didResync {
            resumeState.prepareForResync(cursor: attached.terminalCursor)
            resumeState.publish(identity: identity)
        }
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
        // Fast path once attached: send input directly with zero per-keystroke
        // `restore()` await or task contention.
        if let fastRef = attachedReferenceFastPath() {
            do {
                try await client.sendInput(data, to: fastRef)
                return true
            } catch {
                lock.withLock { isAttached = false }
                return false
            }
        }
        do {
            _ = try await restore(workingDirectory: nil, initialSize: nil)
            try await client.sendInput(data, to: reference())
            return true
        } catch {
            return false
        }
    }

    private func attachedReferenceFastPath() -> DroneTerminalSessionReference? {
        guard let sessionID = remoteSessionID,
              let droneID = identity.ownership.droneID,
              client.droneID == droneID
        else { return nil }
        return lock.withLock {
            guard !retired, isAttached else { return nil }
            return DroneTerminalSessionReference(
                droneID: droneID,
                sessionID: sessionID,
                generation: identity.generation
            )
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
            _ = try await restore(workingDirectory: nil, initialSize: nil)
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

    func localWorkingDirectorySnapshot() -> String? {
        nil
    }

    func remoteWorkingDirectorySnapshot() -> String? {
        currentDirectorySnapshot()
    }

    func runtimeSnapshot() -> TerminalSessionRuntime? {
        TerminalSessionRuntime(shellPID: nil, cursorVisible: true)
    }

    func visibleContents() -> String? {
        if Thread.isMainThread,
           let viewport = MainActor.assumeIsolated({
               GhosttyMetalView.view(for: identity.paneID)?.readVisibleViewportText()
           }) {
            return viewport
        }
        return resumeState.contents
    }

    func setOutputHandler(_ handler: @escaping @Sendable (String) -> Void) async {
        guard !lock.withLock({ retired }) else { return }
        lock.withLock { drainCoupledOutput = false }
        resumeState.setOutputHandler(handler, identity: identity)
        resumeState.publish(identity: identity)
    }

    func setRawOutputHandler(_ handler: @escaping @Sendable (Data) -> Void) {
        guard !lock.withLock({ retired }) else { return }
        lock.withLock { drainCoupledOutput = false }
        resumeState.setRawOutputHandler(handler, identity: identity)
    }

    func setSurfaceRawOutputHandler(
        _ handler: @escaping @Sendable (Data, DroneTerminalCursor) -> Void,
        skipsFallbackBuffer: Bool = true,
        drainCoupled: Bool = true
    ) {
        guard !lock.withLock({ retired }) else { return }
        lock.withLock { drainCoupledOutput = drainCoupled }
        resumeState.setRawOutputHandler(
            handler,
            skipsFallbackBuffer: skipsFallbackBuffer,
            identity: identity
        )
    }

    func acknowledgeDrained(_ cursor: DroneTerminalCursor) {
        guard let ref = try? reference() else { return }
        let activeClient = client
        Task {
            await activeClient.acknowledgeTerminal(cursor, for: ref)
        }
    }

    private func subscribe(_ reference: DroneTerminalSessionReference) async {
        await client.setOutputHandler({ [weak self] output in
            self?.appendOutput(output) ?? false
        }, onAttached: { [weak self] attached in
            self?.handleAttachedMetadata(attached)
        }, for: reference)
    }

    private func appendOutput(_ output: DroneOutputBody) -> Bool {
        let state: (sanitized: Data?, drainCoupled: Bool) = lock.withLock {
            guard !retired else { return (nil, false) }
            return (resumeState.ingestSanitized(output), drainCoupledOutput)
        }
        guard let sanitized = state.sanitized else { return false }
        let cursor = DroneTerminalCursor(output: output)
        if state.drainCoupled {
            // Always deliver to drain-coupled surface transport (even empty/final
            // records) so drained `.acknowledge` credits stay exact.
            resumeState.publishRaw(sanitized, cursor: cursor, identity: identity)
            return false
        }
        if !sanitized.isEmpty {
            resumeState.publishRaw(sanitized, cursor: cursor, identity: identity)
            resumeState.publish(identity: identity)
        }
        return true
    }

    func resize(columns: UInt16, rows: UInt16) async -> Bool {
        await resize(columns: columns, rows: rows, xpixel: nil, ypixel: nil)
    }

    func resize(columns: UInt16, rows: UInt16, xpixel: UInt16?, ypixel: UInt16?) async -> Bool {
        do {
            _ = try await restore(workingDirectory: nil, initialSize: nil)
            try await client.resize(
                columns: columns,
                rows: rows,
                xpixel: xpixel,
                ypixel: ypixel,
                for: reference()
            )
            lock.withLock {
                lastAppliedRemoteSize = DroneResizeBody(
                    columns: columns,
                    rows: rows,
                    xpixel: xpixel,
                    ypixel: ypixel
                )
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
            isAttached = false
            let pending = restoration?.task
            pending?.cancel()
            let client = client
            let resumeState = resumeState
            let identity = identity
            let cache = directoryCache!
            let task = Task<Bool, Never> {
                if let pending { _ = try? await pending.value }
                if let droneID = identity.ownership.droneID {
                    DroneDirectoryCachePool.shared.unregisterLoader(
                        for: identity.runtimeCacheKey,
                        droneID: droneID
                    )
                } else {
                    cache.invalidate(identity.runtimeCacheKey)
                }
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
        let ref = try? reference()
        lock.withLock {
            isAttached = false
            restoration = nil
        }
        guard let ref else { return }
        try? await client.detach(ref)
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
    func visibleContents() -> String? { nil }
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
    /// Active 3-tab demand window (`nil` when unmanaged, e.g. standalone unit tests).
    private var demandWindowPaneIDs: Set<UUID>?
    private var droneClientResolver: DroneClientResolver

    init(droneClientResolver: @escaping DroneClientResolver = { _ in nil }) {
        self.droneClientResolver = droneClientResolver
        connectionObserver = NotificationCenter.default.addObserver(
            forName: .droneTerminalClientDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            guard let id = notification.object as? UUID else { return }
            MainActor.assumeIsolated { self?.clientDidChange(droneID: id) }
        }
    }

    deinit {
        if let connectionObserver { NotificationCenter.default.removeObserver(connectionObserver) }
    }

    /// Updates the demand-gated 3-tab sliding stream window. When non-nil,
    /// `replaceRemote` only auto-restores panes inside `paneIDs`.
    func updateDemandWindow(paneIDs: Set<UUID>?) {
        lock.withLock { demandWindowPaneIDs = paneIDs }
    }

    func isPaneInDemandWindow(_ paneID: UUID) -> Bool {
        lock.withLock { isPaneInDemandWindowLocked(paneID) }
    }

    private func isPaneInDemandWindowLocked(_ paneID: UUID) -> Bool {
        demandWindowPaneIDs?.contains(paneID) ?? true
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
        let (generation, shouldAutoRestore) = lock.withLock { () -> (UInt64, Bool) in
            if let remote = record.session as? DroneTerminalSession {
                resumeStates[paneID] = remote.resumeState
                remote.retire()
            }
            let next = (generations[paneID] ?? 1) + 1
            generations[paneID] = next
            return (next, isPaneInDemandWindowLocked(paneID))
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
        if shouldAutoRestore {
            (replacement as? DroneTerminalSession)?.startRestoring()
        }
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
    func restore(
        pane: Pane,
        initialSize: DroneResizeBody? = nil
    ) async throws -> TerminalSessionRestoration {
        let session = session(for: pane)
        let workingDirectory = pane.terminalDestination.kind == .local ? pane.currentDirectory : nil
        do {
            let restoration = try await session.restore(
                workingDirectory: workingDirectory,
                initialSize: initialSize
            )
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
        let localDir = pane.terminalDestination.kind == .local ? pane.currentDirectory : nil
        lock.withLock {
            records[pane.id] = Record(destination: pane.terminalDestination, session: session, workingDirectory: localDir)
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
        let localWorkingDirectory = destination.kind == .local ? pane.currentDirectory : nil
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
                        workingDirectory: nil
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
        let shouldRestore = lock.withLock { () -> Bool in
            records[pane.id] = Record(
                destination: destination,
                session: session,
                workingDirectory: localWorkingDirectory
            )
            return resumeStates[pane.id] != nil && isPaneInDemandWindowLocked(pane.id)
        }
        if shouldRestore {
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

    /// Local Mac working directory only; returns `nil` for remote Drone panes so
    /// remote paths never leak into `GitDirtyStateCache` or `Workspace.rootPath`.
    @MainActor
    func localWorkingDirectory() -> String? {
        guard kind == .terminal, terminalDestination.kind == .local else { return nil }
        return terminalSession.localWorkingDirectorySnapshot()
    }

    /// Display-only remote working directory on a Drone; never used for local
    /// filesystem/git resolution.
    @MainActor
    func remoteWorkingDirectory() -> String? {
        guard kind == .terminal, terminalDestination.kind == .drone else { return nil }
        return terminalSession.remoteWorkingDirectorySnapshot()
    }

    @MainActor
    func liveShellCurrentDirectory() -> String? {
        localWorkingDirectory()
    }

    @MainActor
    func restoreTerminalSession() async throws -> TerminalSessionRestoration {
        try await TerminalSessionProvider.shared.restore(pane: self)
    }
}
