#if os(macOS)
import Foundation

actor DroneTerminalEngine: DroneTerminalServicing {
    fileprivate struct Attachment {
        let pairingID: UUID
        let connectionID: UUID
    }

    fileprivate struct Record: Codable {
        let sessionID: DroneSessionID
        let pairingID: UUID
        let workspaceID: UUID
        let tmuxName: String
        let environment: [String: String]
        var columns: UInt16
        var rows: UInt16
        var cursor: DroneTerminalCursor
        let createdAt: Date
        var closedAt: Date?
        var exited: Bool
        var lastOutputTimestamp: Double?
        var backendMode: DroneTerminalBackendMode?
        var localLaunchFingerprint: String?
        var keepOpen: Bool?
        var exitCode: Int32?
    }

    fileprivate struct CreateRecord: Codable {
        let key: String
        let pairingID: UUID
        let body: DroneCreateBody
        let sessionID: DroneSessionID
        let storedAt: Date
    }

    fileprivate struct Catalog: Codable {
        /// The catalog layout this build reads and writes. A catalog without a
        /// version predates versioning and uses layout 1; any other is quarantined.
        static let currentSchemaVersion = 1

        var records: [Record] = []
        var creates: [CreateRecord] = []
        var schemaVersion: Int? = Catalog.currentSchemaVersion
    }

    fileprivate final class Session {
        var record: Record
        var buffer: DroneTerminalOutputBuffer
        var statuses = DroneOSCInterceptor()
        var resumeVerifier: DroneProgramResumeVerifier?
        var resumeRegistration: DronePTYProgramResume?
        var pendingStatus: Task<Void, Never>?
        var vtTracker: DroneVTScreenTracker
        let outputTap: (any DronePTYOutputTap)?
        let isSimulated: Bool
        var pty: DronePTY?
        var streamTask: Task<Void, Never>?
        var deadlineTask: Task<Void, Never>?
        var idleCompactionTask: Task<Void, Never>?
        var attachment: Attachment?
        var lostAttachment: (connection: UUID, expires: ContinuousClock.Instant)?
        var acknowledgedCursor: DroneTerminalCursor
        var attachBaselineCursor: DroneTerminalCursor
        var sentCursor: DroneTerminalCursor
        var requiresResynchronization: Bool
        var isBackpressured = false
        var inputBucket: DroneInputTokenBucket

        init(
            record: Record,
            configuration: DroneTerminalConfiguration,
            recovered: Bool,
            outputTap: (any DronePTYOutputTap)? = nil,
            isSimulated: Bool = false
        ) {
            self.record = record
            self.outputTap = outputTap
            self.isSimulated = isSimulated
            buffer = DroneTerminalOutputBuffer(
                baseCursor: record.cursor,
                maximumBytes: configuration.maximumScrollbackBytes,
                maximumRecords: configuration.maximumScrollbackRecords
            )
            vtTracker = DroneVTScreenTracker(columns: record.columns, rows: record.rows)
            acknowledgedCursor = record.cursor
            attachBaselineCursor = record.cursor
            sentCursor = record.cursor
            requiresResynchronization = recovered
            inputBucket = DroneInputTokenBucket(
                ratePerSecond: configuration.maximumInputsPerSecond,
                burstCapacity: configuration.maximumInputBurst
            )
        }
    }

    private let configuration: DroneTerminalConfiguration
    private let releaseDirectory: URL?
    private let workspaces: [UUID: URL]
    private let backend: any DroneTerminalBackend
    private let catalogURL: URL
    private let catalogEncoder: JSONEncoder
    private let catalogWriter: DroneTerminalCatalogWriter
    typealias StatusSink = @Sendable (DroneSessionID, UUID, UUID, DroneProgramStatusSnapshot) async -> Void
    private var statusSink: StatusSink?
    private let resumeHooks: DroneProgramResumeHooks?
    private let scrubStatusText: @Sendable (String) -> String
    private let outputTapFactory: DronePTYOutputTapFactory?
    /// Catalogs recovery moved aside instead of loading; nonzero is unhealthy storage.
    nonisolated let quarantinedCatalogCount: Int
    nonisolated let backendMode: DroneTerminalBackendMode
    private var sessions: [DroneSessionID: Session] = [:]
    private var creates: [CreateRecord] = []
    private var outputWaiters: [DroneSessionID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var catalogRevision: UInt64 = 0
    private var debouncedPersistTask: Task<Void, Never>?
    private var isShutDown = false

    init(
        workspaces: [UUID: URL],
        stateDirectory: URL,
        backendMode: DroneTerminalBackendMode = .rawPTY,
        tmuxExecutable: String? = DroneTmux.locate(),
        tmuxSocketName: String = "blau-drone",
        shellExecutable: String? = nil,
        configuration: DroneTerminalConfiguration = DroneTerminalConfiguration(),
        resumeHooks: DroneProgramResumeHooks? = nil,
        scrubStatusText: @escaping @Sendable (String) -> String = { $0 },
        releaseDirectory: URL? = nil,
        outputTransformFactory: DroneTerminalOutputTransformFactory? = nil,
        outputTapFactory: DronePTYOutputTapFactory? = nil
    ) throws {
        guard configuration.maximumLiveSessions > 0,
              configuration.maximumInputBytes > 0,
              configuration.maximumInputBytes <= DroneLimits.maxInputBytes,
              configuration.maximumInputsPerSecond > 0,
              configuration.maximumInputBurst > 0,
              configuration.maximumScrollbackBytes > 0,
              configuration.maximumScrollbackRecords > 0,
              configuration.maximumReconnectQueueBytes > 0,
              configuration.maximumReconnectQueueRecords > 0,
              configuration.maximumIdempotencyEntries > 0,
              configuration.maximumRetainedSessionsPerPairing > 0,
              configuration.maximumPairingCatalogBytes > 0,
              configuration.maximumCatalogBytes
                >= configuration.maximumPairingCatalogBytes + DroneTerminalEngine.catalogEnvelopeBytes
        else { throw DroneTerminalError.invalidState }

        switch backendMode {
        case .rawPTY:
            backend = try DroneRawPTYBackend(shellExecutable: shellExecutable)
        case .legacyTmux:
            backend = try DroneTmuxBackend(executable: tmuxExecutable, socketName: tmuxSocketName)
        }
        self.backendMode = backendMode
        self.configuration = configuration
        self.releaseDirectory = releaseDirectory
        self.workspaces = workspaces.mapValues { $0.standardizedFileURL.resolvingSymlinksInPath() }
        self.resumeHooks = resumeHooks
        self.scrubStatusText = scrubStatusText
        self.outputTapFactory = Self.composeTapFactory(
            transformFactory: outputTransformFactory,
            tapFactory: outputTapFactory
        )

        try FileManager.default.createDirectory(
            at: stateDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        catalogURL = stateDirectory.appendingPathComponent("terminals.json")
        catalogWriter = DroneTerminalCatalogWriter(catalogURL: catalogURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        catalogEncoder = encoder
        let quarantineURL = stateDirectory.appendingPathComponent("quarantine", isDirectory: true)
        let catalog = try DroneTerminalEngine.loadCatalog(
            from: catalogURL,
            quarantine: quarantineURL,
            maximumBytes: configuration.maximumCatalogBytes
        )
        quarantinedCatalogCount = DroneTerminalEngine.entryCount(in: quarantineURL)
        for var record in catalog.records {
            if record.localLaunchFingerprint != nil, !record.exited {
                record.exited = true
                record.exitCode = 1
            }
            sessions[record.sessionID] = Session(
                record: record,
                configuration: configuration,
                recovered: record.closedAt == nil && !record.exited,
                outputTap: self.outputTapFactory?(record.sessionID)
            )
        }
        creates = catalog.creates
    }

    func create(
        _ body: DroneCreateBody,
        pairingID: UUID,
        idempotencyKey: String
    ) async throws -> DroneTerminalSnapshot {
        try await create(body, pairingID: pairingID, idempotencyKey: idempotencyKey, localLaunch: nil)
    }

    func create(_ body: DroneCreateBody, pairingID: UUID, idempotencyKey: String, localLaunch: DroneLocalPTYLaunch?) async throws -> DroneTerminalSnapshot {
        let request = DroneEnvelope(
            kind: .create,
            requestID: UUID(),
            idempotencyKey: idempotencyKey,
            body: .create(body)
        )
        try request.validate()
        if localLaunch == nil { try DroneAuthorization.authorize(create: body, registeredWorkspaces: Set(workspaces.keys)) }
        pruneExpiredState()
        if let existing = creates.first(where: {
            $0.key == idempotencyKey && $0.pairingID == pairingID
        }) {
            guard let session = sessions[existing.sessionID],
                  existing.body.workspaceID == body.workspaceID,
                  existing.body.columns == body.columns,
                  existing.body.rows == body.rows,
                  session.record.localLaunchFingerprint == localLaunch?.fingerprint,
                  session.record.environment == body.environment
            else { throw DroneProtocolError.idempotencyConflict }
            return snapshot(session)
        }
        guard creates.count(where: { $0.pairingID == pairingID })
                < configuration.maximumIdempotencyEntries,
              liveSessions.count < configuration.maximumLiveSessions
        else { throw DroneTerminalError.resourceLimit }
        guard let directory = localLaunch?.directory ?? workspaces[body.workspaceID],
              FileManager.default.fileExists(atPath: directory.path)
        else { throw DroneTerminalError.unauthorized }
        let storedBody = DroneCreateBody(
            workspaceID: body.workspaceID,
            environment: [:],
            columns: body.columns,
            rows: body.rows
        )
        guard reserveCatalogSpace(
            Self.recordFootprintBytes + Self.environmentFootprint(body.environment)
                + Self.createFootprintBytes,
            for: pairingID
        ) else { throw DroneTerminalError.resourceLimit }

        let sessionID = DroneSessionID()
        var environment = localLaunch?.environment ?? terminalEnvironment(requested: body.environment)
        let context = DroneEnvironmentPolicy.terminalContext(session: sessionID.rawValue, workspace: "ws:" + DroneEnvironmentPolicy.workspaceUUID(body.effectiveWorkspaceId).uuidString.lowercased(),
                                                           host: ProcessInfo.processInfo.hostName, release: releaseDirectory, path: environment["PATH"])
        environment.merge(context) { _, trusted in trusted }
        let name = Self.tmuxName(for: sessionID)
        let now = Date()
        let record = Record(
            sessionID: sessionID,
            pairingID: pairingID,
            workspaceID: body.workspaceID,
            tmuxName: name,
            environment: body.environment,
            columns: body.columns,
            rows: body.rows,
            cursor: .zero,
            createdAt: now,
            closedAt: nil,
            exited: false,
            lastOutputTimestamp: nil,
            backendMode: localLaunch == nil ? backendMode : .rawPTY,
            localLaunchFingerprint: localLaunch?.fingerprint, keepOpen: localLaunch?.keepOpen
        )
        let session = Session(
            record: record,
            configuration: configuration,
            recovered: false,
            outputTap: outputTapFactory?(sessionID)
        )
        if backendMode == .rawPTY, localLaunch == nil, let resumeHooks, let verifier = DroneProgramResumeVerifier() {
            session.resumeVerifier = verifier
            session.resumeRegistration = DronePTYProgramResume(session: sessionID, token: verifier.token, hooks: resumeHooks)
            environment["OSC7577_TOKEN"] = verifier.token
        }
        sessions[sessionID] = session
        creates.append(CreateRecord(
            key: idempotencyKey,
            pairingID: pairingID,
            body: storedBody,
            sessionID: sessionID,
            storedAt: now
        ))

        let spec = DroneTerminalSessionLaunchSpec(
            sessionID: sessionID,
            tmuxName: name,
            workingDirectory: directory.path,
            environment: environment,
            columns: body.columns,
            rows: body.rows
        )
        do {
            try await persistImmediate()
            let pty: DronePTY
            if let localLaunch {
                pty = try await localLaunch.start(spec)
            } else { pty = try await backend.startSession(spec, isRecovery: false) }

            guard sessions[sessionID] === session, session.record.closedAt == nil, !isShutDown else {
                await backend.terminateSession(
                    pty: pty,
                    sessionName: name,
                    environment: environment,
                    waitForExit: false
                )
                throw DroneTerminalError.invalidState
            }
            attachPTY(pty, to: session)
            if let timeout = localLaunch?.timeout {
                session.deadlineTask = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.expireLocalProcess(sessionID)
                }
            }
            scheduleIdleCompaction(for: session)
        } catch {
            stopPTYStream(for: session)
            let pty = session.pty
            session.pty = nil
            sessions.removeValue(forKey: sessionID)
            creates.removeAll { $0.sessionID == sessionID }
            await backend.terminateSession(
                pty: pty,
                sessionName: name,
                environment: environment,
                waitForExit: false
            )
            throw error
        }
        return snapshot(session)
    }

    func attach(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID,
        after cursor: DroneTerminalCursor
    ) async throws -> DroneTerminalSnapshot {
        let session = try liveSession(sessionID, pairingID: pairingID)
        guard !session.requiresResynchronization else { throw DroneTerminalError.outputGap }
        _ = try session.buffer.replay(after: cursor)
        try setAttachment(session, pairingID: pairingID, connectionID: connectionID)
        cancelIdleCompaction(for: session)
        session.acknowledgedCursor = cursor
        session.attachBaselineCursor = session.buffer.endCursor
        session.sentCursor = cursor
        session.isBackpressured = false
        try await startPTYIfNeeded(for: session, isRecovery: false)
        // Re-check after suspension: newly attached healthy clients always clear prior slow-reader stalls.
        guard let current = sessions[sessionID],
              current.attachment?.connectionID == connectionID,
              current.record.closedAt == nil, !current.record.exited
        else { throw DroneTerminalError.invalidState }
        updateBackpressure(current)
        if !current.isBackpressured { current.pty?.resumeReading() }
        return snapshot(current)
    }

    func resynchronize(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) async throws -> DroneTerminalSnapshot {
        let session = try liveSession(sessionID, pairingID: pairingID)
        try setAttachment(session, pairingID: pairingID, connectionID: connectionID)
        cancelIdleCompaction(for: session)
        let wasRecovered = session.requiresResynchronization
        try await startPTYIfNeeded(for: session, isRecovery: wasRecovered)

        let rawVisible: Data
        if let external = try await backend.captureExternalResyncSnapshot(
            sessionName: session.record.tmuxName,
            environment: terminalEnvironment(requested: session.record.environment)
        ) {
            rawVisible = external
        } else {
            rawVisible = session.vtTracker.renderResyncSnapshot()
        }

        guard let current = sessions[sessionID],
              current.attachment?.connectionID == connectionID,
              current.record.closedAt == nil, !current.record.exited
        else { throw DroneTerminalError.invalidState }

        let base = current.buffer.endCursor
        let visible = current.outputTap?.processResyncSnapshot(rawVisible, sessionID: sessionID) ?? rawVisible
        current.buffer = DroneTerminalOutputBuffer(
            baseCursor: base,
            maximumBytes: configuration.maximumScrollbackBytes,
            maximumRecords: configuration.maximumScrollbackRecords
        )
        current.acknowledgedCursor = base
        current.attachBaselineCursor = base
        current.sentCursor = base
        for chunk in Self.split(visible) {
            try current.buffer.append(data: chunk)
        }
        current.attachBaselineCursor = current.buffer.endCursor
        current.requiresResynchronization = false
        current.isBackpressured = false
        current.pty?.resumeReading()
        wakeOutputWaiters(for: sessionID)
        scheduleDebouncedPersist()
        return snapshot(current)
    }

    func input(
        _ data: Data,
        sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) throws {
        let session = try attachedSession(
            sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        guard !data.isEmpty, data.count <= configuration.maximumInputBytes else {
            throw DroneTerminalError.malformedInput
        }
        guard session.inputBucket.consume() else {
            throw DroneTerminalError.inputRateLimit
        }
        try requirePTY(session).write(data)
        if data.contains(3) {
            let previous = session.statuses.revision
            session.statuses.processEnded()
            publishStatus(session, previous: previous)
        }
    }

    func readOutput(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID,
        maximumChunks: Int = 32
    ) throws -> DroneTerminalOutputPage {
        let session = try attachedSession(
            sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        guard (1 ... DroneLimits.maxReconnectQueueRecords).contains(maximumChunks) else {
            throw DroneTerminalError.malformedInput
        }
        let chunks = try session.buffer.replay(after: session.sentCursor, maximumChunks: maximumChunks)
        if let last = chunks.last {
            session.sentCursor = DroneTerminalCursor(output: last)
        }
        return DroneTerminalOutputPage(
            chunks: chunks,
            cursor: session.sentCursor,
            isBackpressured: session.isBackpressured,
            isFinal: session.record.exited && session.sentCursor == session.buffer.endCursor
        )
    }

    func waitForOutput(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) async throws {
        let session = try attachedSession(
            sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        if session.sentCursor != session.buffer.endCursor || session.record.exited {
            return
        }
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled,
                      let current = try? attachedSession(
                          sessionID,
                          pairingID: pairingID,
                          connectionID: connectionID
                      ),
                      current.sentCursor == current.buffer.endCursor,
                      !current.record.exited
                else {
                    continuation.resume()
                    return
                }
                outputWaiters[sessionID, default: [:]][token] = continuation
            }
        } onCancel: {
            Task { await self.cancelOutputWaiter(sessionID: sessionID, token: token) }
        }
    }

    func acknowledge(
        _ cursor: DroneTerminalCursor,
        sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) throws {
        let session = try attachedSession(
            sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        guard cursor.sequence >= session.acknowledgedCursor.sequence,
              cursor.sequence <= session.sentCursor.sequence,
              session.buffer.contains(cursor)
        else { throw DroneTerminalError.invalidCursor }
        session.acknowledgedCursor = cursor
        updateBackpressure(session)
        if !session.isBackpressured { session.pty?.resumeReading() }
    }

    func resize(
        columns: UInt16,
        rows: UInt16,
        sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) async throws {
        let session = try attachedSession(
            sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        guard columns > 0, rows > 0,
              columns <= DroneLimits.maxTerminalColumns,
              rows <= DroneLimits.maxTerminalRows
        else { throw DroneTerminalError.malformedInput }
        let pty = try requirePTY(session)
        let sessionName = session.record.tmuxName
        let environment = terminalEnvironment(requested: session.record.environment)
        try await backend.resize(
            pty: pty,
            sessionName: sessionName,
            columns: columns,
            rows: rows,
            environment: environment
        )
        guard let current = sessions[sessionID], current.record.closedAt == nil else { return }
        current.record.columns = columns
        current.record.rows = rows
        current.vtTracker.resize(columns: columns, rows: rows)
        scheduleDebouncedPersist()
    }

    func detach(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) throws {
        let session = try liveSession(sessionID, pairingID: pairingID)
        if let attachment = session.attachment {
            guard attachment.pairingID == pairingID,
                  attachment.connectionID == connectionID
            else { throw DroneTerminalError.unauthorized }
            session.attachment = nil
        }
        // Detaching immediately clears attached slow-reader backpressure so the
        // remote shell runs freely into the 8 MiB head-dropping scrollback ring.
        session.isBackpressured = false
        session.pty?.resumeReading()
        wakeOutputWaiters(for: sessionID)
        scheduleIdleCompaction(for: session)
        scheduleDebouncedPersist()
    }

    func resumeAttachments(pairingID: UUID, previous: UUID, replacement: UUID) async -> [DroneSessionID] {
        var restored: [DroneSessionID] = []
        for session in sessions.values where session.record.pairingID == pairingID {
            let wasActive = session.attachment?.connectionID == previous
            let wasLost = session.attachment == nil && session.lostAttachment?.connection == previous
                && (session.lostAttachment?.expires ?? .now) > .now
            guard wasActive || wasLost, !session.requiresResynchronization else { continue }
            session.attachment = nil
            session.lostAttachment = nil
            let id = session.record.sessionID
            if (try? await attach(id, pairingID: pairingID, connectionID: replacement, after: session.acknowledgedCursor)) != nil {
                restored.append(id)
            }
        }
        return restored
    }

    func disconnect(pairingID: UUID, connectionID: UUID) {
        disconnect(pairingID: pairingID, connectionID: connectionID, retainForResume: false)
    }

    func disconnect(pairingID: UUID, connectionID: UUID, retainForResume: Bool) {
        var disconnectedAny = false
        for session in sessions.values where session.attachment?.pairingID == pairingID
            && session.attachment?.connectionID == connectionID {
            session.lostAttachment = retainForResume ? (connectionID, .now + .seconds(60)) : nil
            session.attachment = nil
            session.isBackpressured = false
            session.pty?.resumeReading()
            wakeOutputWaiters(for: session.record.sessionID)
            scheduleIdleCompaction(for: session)
            disconnectedAny = true
        }
        if disconnectedAny { scheduleDebouncedPersist() }
    }

    func interrupt(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) throws {
        let session = try attachedSession(
            sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        try requirePTY(session).write(Data([3]))
    }

    func runFastCommand(
        _ command: String,
        sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) async throws {
        let executable = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !executable.isEmpty, executable.utf8.count <= configuration.maximumFastCommandBytes,
              !executable.utf8.contains(0)
        else { throw DroneTerminalError.malformedInput }
        _ = try attachedSession(sessionID, pairingID: pairingID, connectionID: connectionID)
        for _ in 0 ..< 3 {
            let session = try attachedSession(
                sessionID,
                pairingID: pairingID,
                connectionID: connectionID
            )
            let current = try await activity(sessionID, pairingID: pairingID)
            if current.isIdle { break }
            try requirePTY(session).write(Data([3]))
            for _ in 0 ..< 5 {
                try await Task.sleep(for: .milliseconds(100))
                if try await activity(sessionID, pairingID: pairingID).isIdle { break }
            }
        }
        let session = try attachedSession(
            sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        guard try await activity(sessionID, pairingID: pairingID).isIdle else {
            throw DroneTerminalError.invalidState
        }
        let pty = try requirePTY(session)
        let environment = terminalEnvironment(requested: session.record.environment)
        try await backend.sendFastCommand(
            executable,
            pty: pty,
            sessionName: session.record.tmuxName,
            environment: environment
        )
    }

    func activity(
        _ sessionID: DroneSessionID,
        pairingID: UUID
    ) async throws -> DroneActivityBody {
        let session = try liveSession(sessionID, pairingID: pairingID)
        let runtime = try await backend.activity(
            pty: session.pty,
            sessionName: session.record.tmuxName,
            environment: terminalEnvironment(requested: session.record.environment)
        )
        return DroneActivityBody(
            command: runtime.command,
            shellPID: runtime.shellPID,
            isIdle: runtime.isIdle,
            lastOutputTimestamp: session.record.lastOutputTimestamp
        )
    }

    func workingDirectory(
        _ sessionID: DroneSessionID,
        pairingID: UUID
    ) async throws -> DroneWorkingDirectoryBody {
        let session = try liveSession(sessionID, pairingID: pairingID)
        let fallback = session.vtTracker.modes.workingDirectoryHint
            ?? workspaces[session.record.workspaceID]?.path
            ?? NSHomeDirectory()
        let path = try await backend.workingDirectory(
            pty: session.pty,
            sessionName: session.record.tmuxName,
            fallbackDirectory: fallback,
            environment: terminalEnvironment(requested: session.record.environment)
        )
        return DroneWorkingDirectoryBody(path: path)
    }

    func close(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID? = nil
    ) async throws {
        guard let session = sessions[sessionID], session.record.pairingID == pairingID else {
            throw DroneTerminalError.invalidSession
        }
        if session.record.closedAt != nil { return }
        if let connectionID, let attachment = session.attachment {
            guard attachment.pairingID == pairingID,
                  attachment.connectionID == connectionID
            else { throw DroneTerminalError.unauthorized }
        }
        cancelIdleCompaction(for: session)
        stopPTYStream(for: session)
        let pty = session.pty
        session.pty = nil
        session.attachment = nil
        session.record.closedAt = Date()
        session.resumeVerifier = nil
        session.resumeRegistration = nil
        wakeOutputWaiters(for: sessionID)
        if !session.isSimulated {
            let environment = terminalEnvironment(requested: session.record.environment)
            await backend.terminateSession(
                pty: pty,
                sessionName: session.record.tmuxName,
                environment: environment,
                waitForExit: false
            )
        }
        try await persistImmediate()
    }

    func snapshot(_ sessionID: DroneSessionID, pairingID: UUID) throws -> DroneTerminalSnapshot {
        snapshot(try liveSession(sessionID, pairingID: pairingID))
    }

    /// Same-UID control socket access leaves the active transport attachment and replay cursor intact.
    func captureLocal(_ id: DroneSessionID, format: String, trim: Bool, unwrap: Bool, lines: Int?, offset: UInt64?) async throws -> (text: String, next: UInt64, final: Bool) {
        guard let session = sessions[id], session.record.closedAt == nil else { throw DroneTerminalError.invalidState }
        var tracker = session.vtTracker
        let data: Data
        var next = session.buffer.endCursor.offset
        if let offset {
            guard offset >= session.buffer.baseCursor.offset, offset <= next else { throw DroneTerminalError.outputGap }
            var bytes = Data()
            for chunk in session.buffer.chunks where chunk.offset + UInt64(chunk.data.count) > offset {
                let skip = offset > chunk.offset ? Int(offset - chunk.offset) : 0
                let remaining = 24 * 1024 - bytes.count
                bytes.append(chunk.data.dropFirst(skip).prefix(remaining))
                if bytes.count == 24 * 1024 { break }
            }
            next = offset + UInt64(bytes.count)
            data = bytes
            tracker = DroneVTScreenTracker(columns: session.record.columns, rows: session.record.rows)
            tracker.feed(bytes)
        } else if session.record.localLaunchFingerprint == nil, lines == nil, let external = try await backend.captureExternalResyncSnapshot(sessionName: session.record.tmuxName,
                                                                                  environment: terminalEnvironment(requested: session.record.environment)) {
            guard sessions[id] === session else { throw DroneTerminalError.invalidState }
            data = session.outputTap?.processResyncSnapshot(external, sessionID: id) ?? external
            tracker = DroneVTScreenTracker(columns: session.record.columns, rows: session.record.rows)
            tracker.feed(data)
        } else {
            data = tracker.renderResyncSnapshot()
        }
        let rendered: String
        if format == "vt", offset != nil || (lines == nil && !trim && !unwrap) {
            rendered = String(decoding: data, as: UTF8.self)
        } else {
            let text = tracker.captureText(trim: trim, unwrap: unwrap, limit: lines, styled: format == "vt")
            rendered = format == "html" ? "<pre>" + text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") + "</pre>" : text
        }
        return (rendered, next, session.record.exited && next == session.buffer.endCursor.offset)
    }

    func sendLocal(_ id: DroneSessionID, parts: [(paste: String?, key: String?)]) throws {
        guard let session = sessions[id], session.record.closedAt == nil, !session.record.exited else { throw DroneTerminalError.invalidState }
        var bytes = Data()
        let bracketed = session.vtTracker.modes.bracketedPaste
        let keys = ["enter": "\r", "tab": "\t", "escape": "\u{1b}", "backspace": "\u{7f}", "ctrl-c": "\u{3}", "ctrl-d": "\u{4}",
                    "up": "\u{1b}[A", "down": "\u{1b}[B", "right": "\u{1b}[C", "left": "\u{1b}[D"]
        for part in parts {
            if let paste = part.paste, part.key == nil {
                guard !paste.contains("\u{1b}[201~"), !paste.contains("\u{9b}201~") else { throw DroneTerminalError.malformedInput }
                if bracketed { bytes.append(contentsOf: "\u{1b}[200~".utf8) }
                bytes.append(contentsOf: paste.utf8)
                if bracketed { bytes.append(contentsOf: "\u{1b}[201~".utf8) }
            } else if let key = part.key, part.paste == nil, let value = keys[key.lowercased()] {
                bytes.append(contentsOf: value.utf8)
            } else { throw DroneTerminalError.malformedInput }
            guard bytes.count <= configuration.maximumInputBytes else { throw DroneTerminalError.malformedInput }
        }
        guard !bytes.isEmpty, session.inputBucket.consume() else { throw DroneTerminalError.inputRateLimit }
        try requirePTY(session).write(bytes)
    }

    func localProcessExit(_ id: DroneSessionID, owner: UUID) throws -> Int32? {
        guard let session = sessions[id], session.record.pairingID == owner, session.record.localLaunchFingerprint != nil else { throw DroneTerminalError.unauthorized }
        return session.record.exited || session.record.closedAt != nil ? session.record.exitCode ?? 1 : nil
    }

    func waitLocalProcess(_ id: DroneSessionID, owner: UUID) async throws -> Int32 {
        while true {
            try Task.checkCancellation()
            if let code = try localProcessExit(id, owner: owner) { return code }
            guard let offset = sessions[id]?.buffer.endCursor.offset else { throw DroneTerminalError.invalidState }
            await waitLocalOutput(id, after: offset)
        }
    }

    func waitLocalOutput(_ id: DroneSessionID, after offset: UInt64) async {
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, let session = sessions[id], session.record.closedAt == nil, !session.record.exited,
                      session.buffer.endCursor.offset == offset else { continuation.resume(); return }
                outputWaiters[id, default: [:]][token] = continuation
            }
        } onCancel: { Task { await self.cancelOutputWaiter(sessionID: id, token: token) } }
    }

    func vtModes(for sessionID: DroneSessionID, pairingID: UUID) throws -> DroneVTModes {
        try liveSession(sessionID, pairingID: pairingID).vtTracker.modes
    }

    /// Compacts all detached live sessions immediately (releasing idle PTY read
    /// buffers, shrinking ring storage, and compacting VT screen grids).
    func compactIdleSessions() {
        for session in liveSessions where session.attachment == nil {
            compactSession(session)
        }
    }

    /// Returns backing memory diagnostics for a session (used in compaction tests).
    func sessionCompactionState(
        _ sessionID: DroneSessionID,
        pairingID: UUID
    ) throws -> (vtCompacted: Bool, vtBackingBytes: Int, ringCapacity: Int) {
        let session = try liveSession(sessionID, pairingID: pairingID)
        return (
            session.vtTracker.isCompacted,
            session.vtTracker.estimatedBackingBytes,
            session.buffer.storageCapacity
        )
    }

    func shutdown() async {
        isShutDown = true
        debouncedPersistTask?.cancel()
        debouncedPersistTask = nil
        var activePTYs: [DronePTY] = []
        for session in sessions.values {
            cancelIdleCompaction(for: session)
            stopPTYStream(for: session)
            if let pty = session.pty {
                activePTYs.append(pty)
                session.pty = nil
            }
            session.attachment = nil
            session.resumeVerifier = nil
            session.resumeRegistration = nil
            wakeOutputWaiters(for: session.record.sessionID)
        }
        // Persist terminals.json atomically BEFORE tearing down process groups.
        try? await persistImmediate()
        if !activePTYs.isEmpty {
            await backend.shutdownSessions(activePTYs)
        }
    }

    /// Re-evaluates buffered partial lines across all live sessions when an external
    /// output tap policy changes (e.g. an unrelated agent job starts or stops).
    func refreshOutputTransforms() {
        for session in liveSessions {
            guard let drained = session.outputTap?.refreshPolicy(sessionID: session.record.sessionID),
                  !drained.isEmpty
            else { continue }
            do {
                try appendPreBuffered(drained, to: session)
            } catch {
                if session.attachment != nil {
                    session.pty?.pauseReading()
                    session.isBackpressured = true
                }
            }
        }
    }

    /// Registers a simulated session wired through the real output tap, VT tracker,
    /// cursor assignment, replay buffer, and `.acknowledge` state machine without
    /// allocating a host PTY. Used for deterministic unit tests.
    func createSimulatedSession(
        workspaceID: UUID,
        pairingID: UUID,
        columns: UInt16 = 80,
        rows: UInt16 = 24
    ) throws -> DroneTerminalSnapshot {
        guard workspaces[workspaceID] != nil else { throw DroneTerminalError.unauthorized }
        let sessionID = DroneSessionID()
        let record = Record(
            sessionID: sessionID,
            pairingID: pairingID,
            workspaceID: workspaceID,
            tmuxName: Self.tmuxName(for: sessionID),
            environment: [:],
            columns: columns,
            rows: rows,
            cursor: .zero,
            createdAt: Date(),
            closedAt: nil,
            exited: false,
            lastOutputTimestamp: nil,
            backendMode: backendMode
        )
        let session = Session(
            record: record,
            configuration: configuration,
            recovered: false,
            outputTap: outputTapFactory?(sessionID),
            isSimulated: true
        )
        sessions[sessionID] = session
        return snapshot(session)
    }

    /// Feeds raw output through a session's pre-buffer `DronePTYOutputTap`,
    /// `DroneVTScreenTracker`, and buffer assignment path for deterministic tests.
    func ingestPreBufferOutput(
        _ data: Data,
        isFinal: Bool = false,
        sessionID: DroneSessionID,
        pairingID: UUID
    ) throws {
        let session = try liveSession(sessionID, pairingID: pairingID)
        let transformed = data.isEmpty
            ? Data()
            : (session.outputTap?.processOutput(data, sessionID: sessionID) ?? data)
        if !transformed.isEmpty {
            try appendPreBuffered(transformed, to: session)
        }
        if isFinal {
            if let tail = session.outputTap?.finishOutput(sessionID: sessionID), !tail.isEmpty {
                try appendPreBuffered(tail, to: session)
            }
            try session.buffer.append(data: Data(), isFinal: true)
            session.record.cursor = session.buffer.endCursor
            session.record.exited = true
            wakeOutputWaiters(for: sessionID)
        }
    }

    /// Sample in-memory PTY activity without spawning subprocesses on every refresh.
    func activityCounts() -> (live: Int, attached: Int, recentOutput: Bool) {
        let live = liveSessions
        let attached = live.filter { $0.attachment != nil }
        let now = Date().timeIntervalSince1970
        let recent = attached.contains { session in
            guard let timestamp = session.record.lastOutputTimestamp else { return false }
            return (0 ... 4).contains(now - timestamp)
        }
        return (live.count, attached.count, recent)
    }
}

// MARK: - Ordered PTY Output Ingestion, Backpressure, Persistence & Catalog

extension DroneTerminalEngine {
    func setStatusSink(_ sink: @escaping StatusSink) { statusSink = sink }

    func statusSnapshot(_ id: DroneSessionID, pairingID: UUID) throws -> DroneProgramStatusSnapshot {
        guard let session = sessions[id], session.record.pairingID == pairingID else { throw DroneTerminalError.invalidSession }
        return DroneProgramStatusSnapshot(revision: session.statuses.revision, records: session.statuses.snapshot)
    }

}

private extension DroneTerminalEngine {
    func attachPTY(_ pty: DronePTY, to session: Session) {
        stopPTYStream(for: session)
        session.pty = pty
        let sessionID = session.record.sessionID
        session.streamTask = Task { [weak self] in
            for await chunk in pty.outputStream {
                guard !Task.isCancelled, let self else { return }
                await self.receiveOutput(chunk, sessionID: sessionID, source: pty)
                pty.didConsumeOutput(bytes: chunk.count)
            }
            guard !Task.isCancelled, let self else { return }
            await self.receiveExit(sessionID: sessionID, source: pty)
        }
    }

    private func stopPTYStream(for session: Session) {
        session.deadlineTask?.cancel()
        session.deadlineTask = nil
        session.streamTask?.cancel()
        session.streamTask = nil
    }

    private func publishStatus(_ session: Session, previous: UInt64) {
        guard session.statuses.revision != previous, let attachment = session.attachment, let sink = statusSink else { return }
        let snapshot = DroneProgramStatusSnapshot(revision: session.statuses.revision, records: session.statuses.snapshot)
        // A progress tick replaces the queued update. Terminal and blocked
        // transitions flush immediately; every delivery checks the attachment again.
        let delay = snapshot.records.last?.state == .working
        if delay && session.pendingStatus != nil { return }
        session.pendingStatus?.cancel()
        let id = session.record.sessionID
        session.pendingStatus = Task { [weak self] in
            if delay { do { try await Task.sleep(for: .milliseconds(125)) } catch { return } }
            await self?.deliverStatus(id, connection: attachment.connectionID, sink: sink)
        }
    }

    private func deliverStatus(_ id: DroneSessionID, connection: UUID, sink: StatusSink) async {
        guard let session = sessions[id] else { return }
        session.pendingStatus = nil
        guard session.attachment?.connectionID == connection else { return }
        await sink(id, session.record.pairingID, connection,
                   DroneProgramStatusSnapshot(revision: session.statuses.revision, records: session.statuses.snapshot))
    }

    private func receiveOutput(_ data: Data, sessionID: DroneSessionID, source: DronePTY) {
        guard let session = sessions[sessionID], session.pty === source,
              session.record.closedAt == nil, !session.record.exited
        else { return }
        if session.attachment == nil {
            scheduleIdleCompaction(for: session)
        }
        let previous = session.statuses.revision
        let replies = session.statuses.consume(data, resume: { body in
            guard let hooks = resumeHooks, session.resumeRegistration != nil else { return }
            let now = Int64(Date().timeIntervalSince1970)
            if let decision = session.resumeVerifier?.inspect(body, now: now, ownerForPID: { hooks.owner($0, source.childPID) }), decision != .ignored {
                hooks.report(decision, sessionID, session.record.pairingID)
            }
        }, scrub: scrubStatusText)
        for _ in 0..<replies { try? source.write(DroneOSCInterceptor.reply) }
        publishStatus(session, previous: previous)
        let display = session.statuses.displayBytes(data)
        let transformed = session.outputTap?.processOutput(display, sessionID: sessionID) ?? display
        do {
            if !transformed.isEmpty {
                try appendPreBuffered(transformed, to: session)
            } else {
                session.record.lastOutputTimestamp = Date().timeIntervalSince1970
                updateBackpressure(session)
            }
        } catch {
            if session.attachment != nil {
                source.pauseReading()
                session.isBackpressured = true
            }
        }
    }

    private func appendPreBuffered(_ data: Data, to session: Session) throws {
        let isDetached = session.attachment == nil
        session.vtTracker.feed(data, collectQueryResponses: isDetached)
        if isDetached, let pty = session.pty {
            for response in session.vtTracker.drainQueryResponses() {
                try? pty.write(response)
            }
        }
        for chunk in Self.split(data) {
            try session.buffer.append(data: chunk)
        }
        session.record.cursor = session.buffer.endCursor
        session.record.lastOutputTimestamp = Date().timeIntervalSince1970
        updateBackpressure(session)
        wakeOutputWaiters(for: session.record.sessionID)
    }

    private func expireLocalProcess(_ id: DroneSessionID) {
        guard let session = sessions[id], !session.record.exited, let pty = session.pty else { return }
        session.record.exitCode = 124
        pty.close()
    }

    private func receiveExit(sessionID: DroneSessionID, source: DronePTY) async {
        guard let session = sessions[sessionID], session.pty === source,
              session.record.closedAt == nil, !session.record.exited
        else { return }
        if session.record.localLaunchFingerprint != nil {
            if session.record.exitCode == nil {
                let code = await source.waitForExit()
                guard sessions[sessionID] === session, session.pty === source else { return }
                session.record.exitCode = session.record.exitCode ?? code ?? source.terminationSignal.map { 128 + $0 } ?? 1
            }
            session.deadlineTask?.cancel()
            session.deadlineTask = nil
            if session.record.keepOpen != true { session.record.closedAt = Date() }
        }
        cancelIdleCompaction(for: session)
        let previous = session.statuses.revision
        session.statuses.processEnded()
        publishStatus(session, previous: previous)
        if let tail = session.outputTap?.finishOutput(sessionID: sessionID), !tail.isEmpty {
            try? appendPreBuffered(tail, to: session)
        }
        try? session.buffer.append(data: Data(), isFinal: true)
        session.record.cursor = session.buffer.endCursor
        session.record.exited = true
        session.resumeVerifier = nil
        session.resumeRegistration = nil
        session.pty?.close()
        session.pty = nil
        session.streamTask = nil
        session.attachment = nil
        wakeOutputWaiters(for: sessionID)
        scheduleDebouncedPersist()
    }

    private func startPTYIfNeeded(for session: Session, isRecovery: Bool) async throws {
        guard !session.isSimulated, session.pty == nil else { return }
        guard !session.record.exited, session.record.closedAt == nil else {
            throw DroneTerminalError.invalidState
        }
        guard let directory = workspaces[session.record.workspaceID],
              FileManager.default.fileExists(atPath: directory.path)
        else { throw DroneTerminalError.unauthorized }
        let spec = DroneTerminalSessionLaunchSpec(
            sessionID: session.record.sessionID,
            tmuxName: session.record.tmuxName,
            workingDirectory: directory.path,
            environment: terminalEnvironment(requested: session.record.environment),
            columns: session.record.columns,
            rows: session.record.rows
        )
        do {
            let pty = try await backend.startSession(spec, isRecovery: isRecovery)
            guard sessions[session.record.sessionID] === session,
                  session.record.closedAt == nil, !session.record.exited, !isShutDown
            else {
                pty.close()
                throw DroneTerminalError.invalidState
            }
            if session.pty == nil {
                attachPTY(pty, to: session)
            } else {
                pty.close()
            }
        } catch DroneTerminalError.invalidState {
            session.record.exited = true
            throw DroneTerminalError.invalidState
        }
    }

    // MARK: - Backpressure, Waiters & Idle Compaction

    private func setAttachment(
        _ session: Session,
        pairingID: UUID,
        connectionID: UUID
    ) throws {
        if let attachment = session.attachment,
           attachment.pairingID != pairingID || attachment.connectionID != connectionID {
            throw DroneTerminalError.attachmentConflict
        }
        session.lostAttachment = nil
        session.attachment = Attachment(pairingID: pairingID, connectionID: connectionID)
    }

    private func updateBackpressure(_ session: Session) {
        // Detached sessions stream freely into the bounded 8 MiB head-dropping ring.
        guard session.attachment != nil else {
            session.isBackpressured = false
            return
        }
        let effectiveAck = session.acknowledgedCursor.sequence >= session.attachBaselineCursor.sequence
            ? session.acknowledgedCursor
            : session.attachBaselineCursor
        let pendingBytes = session.buffer.endCursor.offset >= effectiveAck.offset
            ? session.buffer.endCursor.offset - effectiveAck.offset
            : 0
        let pendingRecords = session.buffer.endCursor.sequence >= effectiveAck.sequence
            ? session.buffer.endCursor.sequence - effectiveAck.sequence
            : 0
        session.isBackpressured =
            pendingBytes + UInt64(DroneLimits.maxOutputChunkBytes)
                > UInt64(configuration.maximumReconnectQueueBytes)
            || pendingRecords + 1 > UInt64(configuration.maximumReconnectQueueRecords)
        if session.isBackpressured { session.pty?.pauseReading() }
    }

    private func scheduleIdleCompaction(for session: Session) {
        cancelIdleCompaction(for: session)
        guard session.attachment == nil, !session.record.exited, session.record.closedAt == nil else {
            return
        }
        let delay = configuration.idleCompactionDelay
        guard delay.isFinite, delay >= 0 else { return }
        let sessionID = session.record.sessionID
        session.idleCompactionTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled, let self else { return }
            await self.performIdleCompactionIfStillDetached(sessionID: sessionID)
        }
    }

    private func cancelIdleCompaction(for session: Session) {
        session.idleCompactionTask?.cancel()
        session.idleCompactionTask = nil
    }

    private func performIdleCompactionIfStillDetached(sessionID: DroneSessionID) {
        guard let session = sessions[sessionID],
              session.attachment == nil,
              !session.record.exited,
              session.record.closedAt == nil
        else { return }
        session.idleCompactionTask = nil
        compactSession(session)
    }

    private func compactSession(_ session: Session) {
        session.vtTracker.compactForIdle()
        session.buffer.compactStorage()
        session.pty?.releaseIdleBuffers()
    }

    private func cancelOutputWaiter(sessionID: DroneSessionID, token: UUID) {
        let continuation = outputWaiters[sessionID]?.removeValue(forKey: token)
        if outputWaiters[sessionID]?.isEmpty == true {
            outputWaiters.removeValue(forKey: sessionID)
        }
        continuation?.resume()
    }

    private func wakeOutputWaiters(for sessionID: DroneSessionID) {
        guard let waiters = outputWaiters.removeValue(forKey: sessionID) else { return }
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    // MARK: - Persistence & Retention

    private func prepareCatalogSnapshot() throws -> (data: Data, revision: UInt64) {
        pruneExpiredState()
        for session in sessions.values {
            session.record.cursor = session.buffer.endCursor
        }
        let catalog = Catalog(
            records: sessions.values.map(\.record).sorted {
                $0.sessionID.rawValue.uuidString < $1.sessionID.rawValue.uuidString
            },
            creates: creates
        )
        let data = try catalogEncoder.encode(catalog)
        guard data.count <= configuration.maximumCatalogBytes else {
            throw DroneTerminalError.persistenceFailed
        }
        catalogRevision &+= 1
        return (data, catalogRevision)
    }

    private func persistImmediate() async throws {
        debouncedPersistTask?.cancel()
        debouncedPersistTask = nil
        let payload = try prepareCatalogSnapshot()
        try await catalogWriter.write(data: payload.data, revision: payload.revision)
    }

    private func scheduleDebouncedPersist() {
        guard !isShutDown else { return }
        let delay = configuration.persistenceDebounceInterval
        guard delay.isFinite, delay > 0 else {
            Task { try? await self.persistImmediate() }
            return
        }
        if debouncedPersistTask != nil { return }
        debouncedPersistTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.flushDebouncedPersist()
        }
    }

    private func flushDebouncedPersist() async {
        debouncedPersistTask = nil
        guard !isShutDown else { return }
        try? await persistImmediate()
    }

    private func attachedSession(
        _ sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) throws -> Session {
        let session = try liveSession(sessionID, pairingID: pairingID)
        guard let attachment = session.attachment,
              attachment.pairingID == pairingID,
              attachment.connectionID == connectionID
        else { throw DroneTerminalError.invalidState }
        return session
    }

    private func liveSession(
        _ sessionID: DroneSessionID,
        pairingID: UUID
    ) throws -> Session {
        guard let session = sessions[sessionID] else { throw DroneTerminalError.invalidSession }
        guard session.record.pairingID == pairingID else { throw DroneTerminalError.unauthorized }
        guard session.record.closedAt == nil, !session.record.exited else {
            throw DroneTerminalError.invalidState
        }
        return session
    }

    private func requirePTY(_ session: Session) throws -> DronePTY {
        guard let pty = session.pty else { throw DroneTerminalError.invalidState }
        return pty
    }

    private var liveSessions: [Session] {
        sessions.values.filter { $0.record.closedAt == nil && !$0.record.exited }
    }

    private func snapshot(_ session: Session) -> DroneTerminalSnapshot {
        let state: DroneTerminalRuntimeState
        if session.record.closedAt != nil {
            state = .closed
        } else if session.record.exited {
            state = .exited
        } else {
            state = session.attachment == nil ? .detached : .attached
        }
        return DroneTerminalSnapshot(
            sessionID: session.record.sessionID,
            workspaceID: session.record.workspaceID,
            state: state,
            columns: session.record.columns,
            rows: session.record.rows,
            cursor: session.buffer.endCursor,
            isBackpressured: session.isBackpressured,
            requiresResynchronization: session.requiresResynchronization
        )
    }

    private func pruneExpiredState() {
        let now = Date()
        creates.removeAll {
            now.timeIntervalSince($0.storedAt) >= configuration.idempotencyLifetime
        }
        var retained: [UUID: Int] = [:]
        let referenced = Set(creates.map(\.sessionID))
        for session in sessions.values
        where Self.isFinished(session.record) && referenced.contains(session.record.sessionID) {
            retained[session.record.pairingID, default: 0] += 1
        }
        for session in evictableSessions().reversed() {
            let pairingID = session.record.pairingID
            if retained[pairingID, default: 0] < configuration.maximumRetainedSessionsPerPairing {
                retained[pairingID, default: 0] += 1
            } else {
                evict(session)
            }
        }
        var total = catalogFootprint()
        for session in evictableSessions() where total > catalogBudget {
            total -= Self.footprint(of: session.record)
            evict(session)
        }
    }

    private func reserveCatalogSpace(_ bytes: Int, for pairingID: UUID) -> Bool {
        var owned = catalogFootprint(pairingID: pairingID) + bytes
        var total = catalogFootprint() + bytes
        var planned: [Session] = []
        var plannedIDs = Set<DroneSessionID>()
        for session in evictableSessions(pairingID: pairingID)
        where owned > configuration.maximumPairingCatalogBytes || total > catalogBudget {
            let footprint = Self.footprint(of: session.record)
            owned -= footprint
            total -= footprint
            planned.append(session)
            plannedIDs.insert(session.record.sessionID)
        }
        guard owned <= configuration.maximumPairingCatalogBytes else { return false }
        for session in evictableSessions()
        where total > catalogBudget && !plannedIDs.contains(session.record.sessionID) {
            total -= Self.footprint(of: session.record)
            planned.append(session)
        }
        guard total <= catalogBudget else { return false }
        for session in planned {
            evict(session)
        }
        return true
    }

    private func evictableSessions(pairingID: UUID? = nil) -> [Session] {
        let referenced = Set(creates.map(\.sessionID))
        var evictable: [Session] = []
        for session in sessions.values
        where Self.isFinished(session.record) && !referenced.contains(session.record.sessionID) {
            if let pairingID, session.record.pairingID != pairingID { continue }
            evictable.append(session)
        }
        return evictable.sorted { $0.record.createdAt < $1.record.createdAt }
    }

    private func evict(_ session: Session) {
        cancelIdleCompaction(for: session)
        stopPTYStream(for: session)
        let pty = session.pty
        session.pty = nil
        sessions.removeValue(forKey: session.record.sessionID)
        if session.record.closedAt == nil && !session.isSimulated {
            let environment = terminalEnvironment(requested: session.record.environment)
            let name = session.record.tmuxName
            let backend = self.backend
            Task {
                await backend.terminateSession(
                    pty: pty,
                    sessionName: name,
                    environment: environment,
                    waitForExit: false
                )
            }
        } else {
            pty?.close()
        }
    }

    private func catalogFootprint(pairingID: UUID? = nil) -> Int {
        var bytes = 0
        for session in sessions.values where pairingID == nil || session.record.pairingID == pairingID {
            bytes += Self.footprint(of: session.record)
        }
        for create in creates where pairingID == nil || create.pairingID == pairingID {
            bytes += Self.footprint(of: create)
        }
        return bytes
    }

    private var catalogBudget: Int {
        configuration.maximumCatalogBytes - Self.catalogEnvelopeBytes
    }

    private func terminalEnvironment(requested: [String: String]) -> [String: String] {
        DroneEnvironmentPolicy.sanitizedBaseEnvironment(
            requested: requested,
            includeTerm: true,
            includeColorTerm: true,
            includeTemporaryDirectory: true
        )
    }

    private static func loadCatalog(from url: URL, quarantine: URL, maximumBytes: Int) throws -> Catalog {
        guard FileManager.default.fileExists(atPath: url.path) else { return Catalog() }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? Int, size <= maximumBytes,
           let data = try? Data(contentsOf: url),
           let catalog = try? JSONDecoder().decode(Catalog.self, from: data),
           isTrusted(catalog) {
            return catalog
        }
        do {
            let destination = quarantine.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(
                at: destination,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.moveItem(
                at: url,
                to: destination.appendingPathComponent(url.lastPathComponent)
            )
        } catch {
            throw DroneTerminalError.persistenceFailed
        }
        return Catalog()
    }

    private static func isTrusted(_ catalog: Catalog) -> Bool {
        guard (catalog.schemaVersion ?? 1) == Catalog.currentSchemaVersion else { return false }
        var sessionIDs = Set<DroneSessionID>()
        for var record in catalog.records {
            if record.localLaunchFingerprint != nil, !record.exited {
                record.exited = true
                record.exitCode = 1
            }
            guard record.tmuxName == tmuxName(for: record.sessionID),
                  sessionIDs.insert(record.sessionID).inserted
            else { return false }
        }
        return true
    }

    private static let recordFootprintBytes = 640
    private static let createFootprintBytes = 512
    private static let catalogEnvelopeBytes = 1_024

    private static func environmentFootprint(_ environment: [String: String]) -> Int {
        environment.reduce(0) { $0 + 6 * ($1.key.utf8.count + $1.value.utf8.count) + 6 }
    }

    private static func footprint(of record: Record) -> Int {
        recordFootprintBytes + environmentFootprint(record.environment)
    }

    private static func footprint(of create: CreateRecord) -> Int {
        createFootprintBytes + environmentFootprint(create.body.environment)
    }

    private static func isFinished(_ record: Record) -> Bool {
        record.closedAt != nil || record.exited
    }

    private static func tmuxName(for sessionID: DroneSessionID) -> String {
        "drone-\(sessionID.rawValue.uuidString.lowercased())"
    }

}
#endif
