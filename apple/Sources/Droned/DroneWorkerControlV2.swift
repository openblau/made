import Darwin
import Foundation

/// Local Control API v2 method router owned by `DroneDaemon`.
/// Validates every incoming request against `DroneControlSchemaRegistry`
/// (`additionalProperties: false`) and returns structured `DroneControlV2Response`
/// / `DroneControlErrorEnvelope` frames over the non-blocking Unix control server.
struct DroneControlV2Router: Sendable {
    static let localOwnerControllerID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    let paths: DronePaths
    let log: DroneLog
    let machineGate: DroneMachineStateGate
    let secretStore: DroneKeychainSecretStore
    let eventBus: DroneEventBus
    let workerService: DroneWorkerService?

    func handle(_ request: DroneControlV2Request, writer: DroneControlStreamWriter) async {
        do {
            _ = try DroneControlSchemaRegistry.validate(method: request.method, params: request.params)
            let params = request.params ?? [:]
            switch request.method {
            case "api.list":
                await sendUnary(DroneControlSchemaRegistry.apiListJSON(), id: request.id, writer: writer)
            case "api.describe":
                let methodName = params["method"]?.stringValue ?? ""
                let described = try DroneControlSchemaRegistry.apiDescribeJSON(method: methodName)
                await sendUnary(described, id: request.id, writer: writer)
            case "api.llms":
                let result: DroneControlJSON = .object([
                    "markdown": .string(DroneControlSchemaRegistry.renderLLMsMarkdown()),
                    "api_revision": .string(DroneVersion.controlAPIRevision),
                    "schema_hash": .string(DroneControlSchemaRegistry.schemaHash),
                    "version": .string(DroneVersion.marketing),
                ])
                await sendUnary(result, id: request.id, writer: writer)
            case "server.version":
                await sendUnary(DroneControlSchemaRegistry.serverVersionJSON(), id: request.id, writer: writer)
            case "events.subscribe":
                try await handleEventsSubscribe(request: request, params: params, writer: writer)
            case "target.resolve":
                let resolved = try await handleTargetResolve(params: params)
                await sendUnary(resolved, id: request.id, writer: writer)
            case "sessions.list":
                let listed = try await handleSessionsList(params: params)
                await sendUnary(listed, id: request.id, writer: writer)
            case "sessions.describe":
                let described = try await handleSessionsDescribe(params: params)
                await sendUnary(described, id: request.id, writer: writer)
            case "sessions.label":
                let labeled = try await handleSessionsLabel(params: params)
                await sendUnary(labeled, id: request.id, writer: writer)
            case "sessions.close":
                let closed = try await handleSessionsClose(params: params)
                await sendUnary(closed, id: request.id, writer: writer)
            case "jobs.run":
                let created = try await handleJobsRun(params: params)
                await sendUnary(created, id: request.id, writer: writer)
            case "jobs.wait":
                try await handleJobsWait(request: request, params: params, writer: writer)
            case "terminal.capture":
                try await handleTerminalCapture(request: request, params: params, writer: writer)
            case "terminal.send":
                let sent = try await handleTerminalSend(params: params)
                await sendUnary(sent, id: request.id, writer: writer)
            case "terminal.send_key":
                let sent = try await handleTerminalSendKey(params: params)
                await sendUnary(sent, id: request.id, writer: writer)
            case "machine.status":
                let status = await buildMachineStatusJSON(includeControllers: true)
                await sendUnary(status, id: request.id, writer: writer)
            case "machine.drain":
                try await handleMachineDrain(request: request, params: params, writer: writer)
            case "machine.resume":
                let resumed = await handleMachineResume()
                await sendUnary(resumed, id: request.id, writer: writer)
            case "machine.bench":
                let result = try await handleMachineBench(params: params)
                await sendUnary(result, id: request.id, writer: writer)
            case "controllers.list", "controllers.approve", "controllers.reject",
                 "controllers.grant", "controllers.revoke_grants", "controllers.grant_tools",
                 "controllers.revoke", "controllers.reload_trusted":
                let result = try await handleControllerAdmin(method: request.method, params: params)
                await sendUnary(result, id: request.id, writer: writer)
            case "secrets.list", "secrets.register", "secrets.remove",
                 "secrets.verify", "secrets.revoke":
                let result = try await handleSecretsAdmin(method: request.method, params: params)
                await sendUnary(result, id: request.id, writer: writer)
            default:
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.unknownMethod,
                    message: "Unknown method '\(request.method)'.",
                    retryable: false,
                    didYouMean: DroneStringSuggestions.didYouMean(
                        for: request.method,
                        candidates: DroneControlSchemaRegistry.methodNames
                    )
                ))
            }
        } catch {
            let detail = Self.mapError(error)
            _ = writer.send(.failure(id: request.id, error: detail), closeAfterWrite: true)
        }
    }

    private func sendUnary(
        _ result: DroneControlJSON,
        id: String,
        writer: DroneControlStreamWriter
    ) async {
        let seq = await eventBus.currentSequence
        let rev = await eventBus.currentRevision
        _ = writer.send(
            .success(id: id, result: result, seq: seq, revision: rev, stream: false, done: true),
            closeAfterWrite: true
        )
    }

    // MARK: - Events Subscription (Subscribe-Before-Snapshot + 8 MiB Slow-Consumer Cutoff)

    private func handleEventsSubscribe(
        request: DroneControlV2Request,
        params: [String: DroneControlJSON],
        writer: DroneControlStreamWriter
    ) async throws {
        let topics = params["topics"]?.arrayValue?.compactMap(\.stringValue) ?? ["*"]
        let includeSnapshot = params["include_snapshot"]?.boolValue ?? true
        let sinceSeq = params["since_seq"]?.uint64Value
        var resolvedTargetID: String?
        if let targetQuery = params["target"]?.stringValue {
            let descriptors = await collectTargetDescriptors(includeFinished: true)
            let resolved = try DroneTargetResolver.resolve(targetQuery, in: descriptors)
            resolvedTargetID = resolved.id
        }

        // Validate topics BEFORE upgrading to streaming so invalid topics get immediate error.
        _ = try DroneEventTopicValidator.validate(topics, allowLocalOnly: true)
        writer.upgradeToStreaming()

        let subscription = try await eventBus.subscribe(
            topics: topics,
            targetID: resolvedTargetID,
            scope: .local,
            includeSnapshot: includeSnapshot,
            sinceSeq: sinceSeq,
            snapshotBuilder: { [self] in
                await buildEventSnapshotJSON()
            }
        )
        let bus = eventBus
        let subID = subscription.id
        writer.setCancelHandler {
            Task { await bus.unsubscribe(subID) }
        }

        for await item in subscription.stream {
            if writer.isClosed || Task.isCancelled { break }
            switch item {
            case .snapshot(let snapshotSeq, let revision, let payload):
                let result: DroneControlJSON = .object([
                    "type": .string("snapshot"),
                    "snapshot_seq": .int(Int64(clamping: snapshotSeq)),
                    "revision": .int(Int64(clamping: revision)),
                    "snapshot": payload,
                ])
                let sent = writer.send(.success(
                    id: request.id,
                    result: result,
                    seq: snapshotSeq,
                    revision: revision,
                    stream: true,
                    done: false
                ))
                if !sent { break }

            case .event(let event, _):
                let result: DroneControlJSON = .object([
                    "type": .string("event"),
                    "event": event.toPublicJSON(),
                ])
                let sent = writer.send(.success(
                    id: request.id,
                    result: result,
                    seq: event.seq,
                    revision: event.revision,
                    stream: true,
                    done: false
                ))
                if !sent { break }

            case .backpressureDisconnect(let queuedBytes, let limitBytes):
                let err = DroneControlErrorDetail(
                    code: DroneControlErrorCode.backpressureDisconnect,
                    message: "Subscriber exceeded \(limitBytes)-byte event buffer (\(queuedBytes) bytes queued).",
                    retryable: true,
                    details: [
                        "queued_bytes": .int(Int64(queuedBytes)),
                        "limit_bytes": .int(Int64(limitBytes)),
                    ]
                )
                _ = writer.send(.failure(id: request.id, error: err), closeAfterWrite: true)
                return
            }
        }
        await eventBus.unsubscribe(subscription.id)
        writer.finish()
    }

    // MARK: - Target Resolution & Session Management

    private func handleTargetResolve(params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        let kindFilter = params["kind"]?.stringValue.flatMap(DroneTargetKind.init(rawValue:))
        let descriptors = await collectTargetDescriptors(includeFinished: true)
        var queries: [String] = []
        if let single = params["target"]?.stringValue {
            queries.append(single)
        }
        if let multiple = params["targets"]?.arrayValue {
            queries.append(contentsOf: multiple.compactMap(\.stringValue))
        }
        guard !queries.isEmpty else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "Provide 'target' or 'targets' to target.resolve.",
                retryable: false
            ))
        }
        let resolved = try DroneTargetResolver.resolveAll(queries, in: descriptors, kindFilter: kindFilter)
        return .object([
            "resolved": .array(resolved.map { $0.toJSON() }),
        ])
    }

    private func handleSessionsList(params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        let kindFilter = params["kind"]?.stringValue.flatMap(DroneTargetKind.init(rawValue:))
        let workspaceFilter = params["workspace"]?.stringValue
        let includeFinished = params["include_finished"]?.boolValue ?? false
        var descriptors = await collectTargetDescriptors(includeFinished: includeFinished)
        if let kindFilter {
            descriptors = descriptors.filter { $0.kind == kindFilter }
        }
        if let workspaceFilter {
            descriptors = descriptors.filter { $0.workspace?.lowercased() == workspaceFilter.lowercased() }
        }
        let rev = await eventBus.currentRevision
        return .object([
            "sessions": .array(descriptors.map { $0.toJSON() }),
            "revision": .int(Int64(clamping: rev)),
        ])
    }

    private func handleSessionsDescribe(params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        let query = params["target"]?.stringValue ?? ""
        let descriptors = await collectTargetDescriptors(includeFinished: true)
        let target = try DroneTargetResolver.resolve(query, in: descriptors)
        var details: [String: DroneControlJSON] = [:]
        if let service = workerService, let parsed = target.parsedID {
            switch parsed.kind {
            case .term:
                if let uuid = parsed.uuid,
                   let summary = await service.terminals.localSummary(for: DroneSessionID(rawValue: uuid)) {
                    details["columns"] = .int(Int64(summary.columns))
                    details["rows"] = .int(Int64(summary.rows))
                    details["alt_screen"] = .bool(summary.altScreen)
                    details["bracketed_paste"] = .bool(summary.bracketedPaste)
                    details["cursor_offset"] = .int(Int64(clamping: summary.cursorOffset))
                    details["keep_open"] = .bool(summary.keepOpenOnExit)
                    if let exitCode = summary.exitCode {
                        details["exit_code"] = .int(Int64(exitCode))
                    }
                }
            case .job:
                if let uuid = parsed.uuid,
                   let snap = service.jobs.allSnapshots().first(where: { $0.id.rawValue == uuid }) {
                    details["latest_sequence"] = .int(Int64(clamping: snap.latestSequence))
                    details["cancellation_requested"] = .bool(snap.cancellationRequested)
                    if case .process(let proc) = snap.result {
                        if let code = proc.exitCode { details["exit_code"] = .int(Int64(code)) }
                        if let sig = proc.signal { details["signal"] = .int(Int64(sig)) }
                    }
                    if let failure = snap.failure {
                        details["failure_code"] = .string(failure.code.rawValue)
                        details["failure_message"] = .string(failure.message)
                    }
                }
            case .ws:
                if let root = paths.workspace {
                    details["path"] = .string(root.path)
                }
            case .agent, .pipe:
                break
            }
        }
        return .object([
            "target": target.toJSON(),
            "details": .object(details),
        ])
    }

    private func handleSessionsLabel(params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        let service = try requireWorkerService()
        let query = params["target"]?.stringValue ?? ""
        let rawLabel = params["label"]?.stringValue ?? ""
        let label = try DroneTargetResolver.validateLabel(rawLabel)
        let descriptors = await collectTargetDescriptors(includeFinished: true)
        let target = try DroneTargetResolver.resolve(query, in: descriptors)
        if let parsed = target.parsedID, parsed.kind == .term, let uuid = parsed.uuid {
            _ = try await service.terminals.setLabel(label, for: DroneSessionID(rawValue: uuid))
        } else {
            await service.setLocalTargetLabel(label, for: target.id)
        }
        let rev = await eventBus.currentRevision
        return .object([
            "target_id": .string(target.id),
            "label": .string(label),
            "revision": .int(Int64(clamping: rev)),
        ])
    }

    private func handleSessionsClose(params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        let service = try requireWorkerService()
        var queries: [String] = []
        if let single = params["target"]?.stringValue { queries.append(single) }
        if let many = params["targets"]?.arrayValue { queries.append(contentsOf: many.compactMap(\.stringValue)) }
        let descriptors = await collectTargetDescriptors(includeFinished: true)
        // Pre-flight all-or-nothing resolution before closing anything.
        let targets = try DroneTargetResolver.resolveAll(queries, in: descriptors)
        var closed: [String] = []
        for target in targets {
            guard let parsed = target.parsedID else { continue }
            switch parsed.kind {
            case .term:
                if let uuid = parsed.uuid {
                    try? await service.terminals.closeLocal(DroneSessionID(rawValue: uuid))
                    closed.append(target.id)
                }
            case .job:
                if let uuid = parsed.uuid,
                   let snap = service.jobs.allSnapshots().first(where: { $0.id.rawValue == uuid }) {
                    _ = try? service.jobs.cancelJob(id: snap.id, controllerID: snap.controllerID)
                    closed.append(target.id)
                }
            case .pipe:
                if let uuid = parsed.uuid {
                    _ = await service.pipes.closeLocal(DroneSessionID(rawValue: uuid))
                    closed.append(target.id)
                }
            case .agent, .ws:
                break
            }
        }
        return .object(["closed": .array(closed.map { .string($0) })])
    }

    // MARK: - Shell-Free `jobs.run` & Zero-Polling `jobs.wait`

    private func handleJobsRun(params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        let service = try requireWorkerService()
        let rawArgv = params["argv"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard !rawArgv.isEmpty else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "'argv' must contain at least an executable.",
                retryable: false
            ))
        }
        let shellMode = params["shell"]?.stringValue ?? "none"
        let usePTY = params["pty"]?.boolValue ?? false
        let keepOpen = params["keep_open"]?.boolValue ?? false
        let relativeCwd = params["cwd"]?.stringValue ?? "."
        let label: String? = try params["label"]?.stringValue.map(DroneTargetResolver.validateLabel)
        let workspaceParam = params["workspace"]?.stringValue
        let timeoutMs = params["timeout_ms"]?.intValue ?? 300_000
        let cols = UInt16(clamping: params["cols"]?.intValue ?? 80)
        let rows = UInt16(clamping: params["rows"]?.intValue ?? 24)

        // Validate plain `--env`: strictly non-secret and non-forbidden.
        var localEnv: [String: String] = [:]
        if let envObj = params["env"]?.objectValue {
            for (key, rawVal) in envObj {
                guard let value = rawVal.stringValue else {
                    throw DroneControlV2Error.remote(DroneControlErrorDetail(
                        code: DroneControlErrorCode.invalidParams,
                        message: "Environment value for '\(key)' must be a string.",
                        retryable: false
                    ))
                }
                guard DroneEnvironmentPolicy.isValidEnvironmentVariableIdentifier(key),
                      !DroneEnvironmentPolicy.isAlwaysForbiddenEnvironmentVariableName(key),
                      !value.utf8.contains(0)
                else {
                    throw DroneControlV2Error.remote(DroneControlErrorDetail(
                        code: DroneControlErrorCode.invalidParams,
                        message: "Forbidden or invalid environment variable '\(key)'.",
                        retryable: false
                    ))
                }
                if DroneEnvironmentPolicy.looksLikeSecretReferenceValue(value) {
                    throw DroneControlV2Error.remote(DroneControlErrorDetail(
                        code: DroneControlErrorCode.secretReferenceRejected,
                        message: "Plain --env cannot carry secret references ('\(key)'); use --env-ref \(key)=<secret-name> instead.",
                        retryable: false
                    ))
                }
                localEnv[key] = value
            }
        }

        // Validate `--env-ref`: strict Keychain secret reference bindings.
        var envRefs: [String: String]?
        if let refObj = params["env_ref"]?.objectValue, !refObj.isEmpty {
            var refs: [String: String] = [:]
            for (key, rawVal) in refObj {
                guard let secretName = rawVal.stringValue,
                      DroneKeychainSecretValidation.isValidEnvironmentVariableName(key),
                      DroneKeychainSecretValidation.isValidSecretName(secretName)
                else {
                    throw DroneControlV2Error.remote(DroneControlErrorDetail(
                        code: DroneControlErrorCode.invalidParams,
                        message: "Invalid Keychain secret reference binding '\(key)'.",
                        retryable: false
                    ))
                }
                refs[key] = secretName
            }
            envRefs = refs
        }

        // Build final argv strictly shell-free when shell == "none".
        let (executablePath, finalArguments) = try Self.resolveCommand(argv: rawArgv, shellMode: shellMode)

        // Inject server-side Turn-0 context (DRONE_WORKSPACE, DRONE_HOST, DRONE_BIN_DIR + PATH).
        let workspaceID = DroneWorkspaceIDs.default
        let workspaceKey = workspaceParam.flatMap { value -> String? in
            if value == "default" || UUID(uuidString: value) == workspaceID { return nil }
            return value
        }
        let workspaceName = workspaceKey ?? workspaceID.uuidString.lowercased()
        DroneEnvironmentPolicy.injectTurn0Context(
            DroneEnvironmentPolicy.Turn0Context(
                sessionID: nil,
                workspace: workspaceName,
                host: service.localHostName,
                binDirectory: service.localBinDirectory
            ),
            into: &localEnv
        )

        if usePTY {
            var ptyEnv = localEnv
            var scrubberKey: String?
            if let envRefs, !envRefs.isEmpty {
                let resolved = try await secretStore.resolveEnvironmentAsync(references: envRefs)
                for (k, v) in resolved.environment { ptyEnv[k] = v }
                let scrubber = DroneSecretScrubber(secretValues: resolved.secretValues)
                if scrubber.hasPatterns {
                    let key = "local-pty-\(UUID().uuidString)"
                    service.activeScrubbers.register(scrubber, for: key)
                    scrubberKey = key
                    await service.terminals.refreshOutputTransforms()
                }
            }
            let workingDirectory = try service.workspaces.resolve(
                relativeCwd,
                workspaceID: workspaceID,
                workspaceKey: workspaceKey
            )
            do {
                let summary = try await service.terminals.createLocalPTYSession(
                    workspaceID: workspaceID,
                    workspaceKey: workspaceKey,
                    workingDirectory: workingDirectory,
                    executable: executablePath,
                    arguments: finalArguments,
                    localEnvironment: ptyEnv,
                    label: label,
                    columns: cols,
                    rows: rows,
                    keepOpenOnExit: keepOpen,
                    pairingID: Self.localOwnerControllerID
                )
                let targetID = DroneTargetID(kind: .term, uuid: summary.sessionID.rawValue).canonical
                let seq = await eventBus.currentSequence
                let rev = await eventBus.currentRevision
                var obj: [String: DroneControlJSON] = [
                    "target_id": .string(targetID),
                    "kind": .string("term"),
                    "state": .string(summary.state.rawValue),
                    "workspace": .string(summary.workspace),
                    "pty": .bool(true),
                    "keep_open": .bool(keepOpen),
                    "seq": .int(Int64(clamping: seq)),
                    "revision": .int(Int64(clamping: rev)),
                ]
                if let label = summary.label { obj["label"] = .string(label) }
                return .object(obj)
            } catch {
                if let scrubberKey {
                    service.activeScrubbers.remove(for: scrubberKey)
                    await service.terminals.refreshOutputTransforms()
                }
                throw error
            }
        }

        // Default shell-free execution via DroneJobEngine.
        let operation = DroneProcessOperation(
            executablePath: executablePath,
            arguments: finalArguments,
            relativeDirectory: relativeCwd,
            timeoutMilliseconds: max(1_000, min(timeoutMs, Int(DroneLimits.maxToolTimeout * 1_000)))
        )
        let jobRequest = DroneJobRequest(
            workspaceID: workspaceID,
            operation: .process(operation),
            environment: [:],
            workspaceKey: workspaceKey,
            environmentReferences: envRefs
        )
        let create = DroneJobCreate(
            controllerID: Self.localOwnerControllerID,
            idempotencyKey: "local-run-\(UUID().uuidString)",
            request: jobRequest
        )
        let snapshot = try service.jobs.createJob(create, localEnvironment: localEnv)
        let targetID = DroneTargetID(kind: .job, uuid: snapshot.id.rawValue).canonical
        if let label {
            await service.setLocalTargetLabel(label, for: targetID)
        }
        let seq = await eventBus.currentSequence
        let rev = await eventBus.currentRevision
        var obj: [String: DroneControlJSON] = [
            "target_id": .string(targetID),
            "kind": .string("job"),
            "state": .string(snapshot.state.rawValue),
            "workspace": .string(snapshot.request.effectiveWorkspaceId),
            "pty": .bool(false),
            "seq": .int(Int64(clamping: seq)),
            "revision": .int(Int64(clamping: rev)),
        ]
        if let label { obj["label"] = .string(label) }
        return .object(obj)
    }

    private func handleJobsWait(
        request: DroneControlV2Request,
        params: [String: DroneControlJSON],
        writer: DroneControlStreamWriter
    ) async throws {
        var queries: [String] = []
        if let single = params["target"]?.stringValue { queries.append(single) }
        if let many = params["targets"]?.arrayValue { queries.append(contentsOf: many.compactMap(\.stringValue)) }
        let descriptors = await collectTargetDescriptors(includeFinished: true)
        // Pre-flight all-or-nothing target resolution before subscribing.
        let resolved = try DroneTargetResolver.resolveAll(queries, in: descriptors)
        let targetIDs = Set(resolved.map(\.id))
        let timeoutMs = params["timeout_ms"]?.intValue

        writer.upgradeToStreaming()

        // Subscribe-Before-Snapshot on DroneEventBus: zero polling, zero race with fast exit!
        let subscription = try await eventBus.subscribe(
            topics: ["job.*", "session.*"],
            targetID: nil,
            scope: .local,
            includeSnapshot: true,
            snapshotBuilder: { [self] in
                let current = await collectTargetDescriptors(includeFinished: true)
                return .array(current.filter { targetIDs.contains($0.id) }.map { $0.toJSON() })
            }
        )
        let bus = eventBus
        let subID = subscription.id
        writer.setCancelHandler {
            Task { await bus.unsubscribe(subID) }
        }
        defer { Task { await bus.unsubscribe(subID) } }

        var finishedResults: [String: DroneControlJSON] = [:]
        var timeoutTask: Task<Void, Never>?
        if let timeoutMs, timeoutMs > 0 {
            timeoutTask = Task {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                await bus.unsubscribe(subID)
            }
        }
        defer { timeoutTask?.cancel() }

        for await item in subscription.stream {
            if writer.isClosed || Task.isCancelled { return }
            switch item {
            case .snapshot(_, _, let payload):
                for entry in payload.arrayValue ?? [] {
                    guard let id = entry["id"]?.stringValue, targetIDs.contains(id),
                          let state = entry["state"]?.stringValue,
                          Self.isTerminalTargetState(state)
                    else { continue }
                    finishedResults[id] = entry
                }
            case .event(let event, _):
                guard let id = event.targetID, targetIDs.contains(id),
                      let state = event.payload["state"]?.stringValue,
                      Self.isTerminalTargetState(state)
                else { continue }
                var entry: [String: DroneControlJSON] = [
                    "id": .string(id),
                    "target_id": .string(id),
                    "state": .string(state),
                ]
                if let code = event.payload["exit_code"] { entry["exit_code"] = code }
                if let sig = event.payload["signal"] { entry["signal"] = sig }
                if let fail = event.payload["failure_code"] { entry["failure_code"] = fail }
                finishedResults[id] = .object(entry)
            case .backpressureDisconnect:
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.backpressureDisconnect,
                    message: "Event stream disconnected due to slow consumer backpressure.",
                    retryable: true
                ))
            }
            if finishedResults.count >= targetIDs.count {
                let ordered = resolved.compactMap { finishedResults[$0.id] }
                let seq = await eventBus.currentSequence
                let rev = await eventBus.currentRevision
                _ = writer.send(
                    .success(
                        id: request.id,
                        result: .object(["results": .array(ordered)]),
                        seq: seq,
                        revision: rev,
                        stream: false,
                        done: true
                    ),
                    closeAfterWrite: true
                )
                return
            }
        }

        if timeoutTask != nil && finishedResults.count < targetIDs.count {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.timeout,
                message: "Timed out waiting for target(s) to finish.",
                retryable: true
            ))
        }
    }

    // MARK: - Helpers

    func buildEventSnapshotJSON() async -> DroneControlJSON {
        let machine = await buildMachineStatusJSON(includeControllers: true)
        let sessions = await collectTargetDescriptors(includeFinished: false)
        return .object([
            "status": machine,
            "sessions": .array(sessions.map { $0.toJSON() }),
        ])
    }

    func buildMachineStatusJSON(includeControllers: Bool) async -> DroneControlJSON {
        let health = await workerService?.healthSnapshot(allowCachedProbe: includeControllers)
        var status = DroneControlResponse(paths: paths, workerHealth: health)
        let machineSnapshot = await workerService?.machineStateSnapshot() ?? machineGate.snapshot()
        status.machineStatus = machineSnapshot.status
        status.drainRequested = machineSnapshot.drainRequested
        status.activeJobId = machineSnapshot.activeJobId
        if let workerService {
            status.approvals = await workerService.approvalSummaries()
            status.listeningPort = await workerService.listeningPort
            if includeControllers {
                status.controllers = await workerService.connectedControllerIDs()
                status.pairingProgress = await workerService.pairingProgress()
                status.activity = await workerService.activitySummary()
            }
            let synced = await workerService.syncedWorkspaceSummaries()
            if !synced.isEmpty { status.syncedWorkspaces = synced }
            status.benchmarkSummary = await workerService.benchmarkSummary()
        }
        if let bootstrapRecord = try? DroneBootstrapRecord.load(from: paths.bootstrapManifest) {
            status.bootstrapState = bootstrapRecord.controlBootstrapState(
                brewfileCheckPassed: bootstrapRecord.isBootstrapped
            )
        }
        if let references = try? secretStore.listSecretReferenceMetadata() {
            status.secretReferenceCount = references.count
        }
        return (try? DroneControlJSON.fromEncodable(status)) ?? .object([:])
    }

    func collectTargetDescriptors(includeFinished: Bool) async -> [DroneTargetDescriptor] {
        guard let service = workerService else { return [] }
        let labels = await service.allLocalTargetLabels()
        var items: [DroneTargetDescriptor] = []

        let terminalSummaries = await service.terminals.listLocalSummaries(includeFinished: includeFinished)
        for term in terminalSummaries {
            let id = DroneTargetID(kind: .term, uuid: term.sessionID.rawValue).canonical
            items.append(DroneTargetDescriptor(
                id: id,
                kind: .term,
                index: 0,
                label: term.label ?? labels[id],
                workspace: term.workspace,
                state: term.state.rawValue,
                createdAt: term.createdAt,
                summary: "\(term.columns)x\(term.rows)",
                exitCode: term.exitCode
            ))
        }

        for job in service.jobs.allSnapshots() {
            if !includeFinished && job.state.isTerminal { continue }
            let id = DroneTargetID(kind: .job, uuid: job.id.rawValue).canonical
            var exitCode: Int32?
            var signal: Int32?
            if case .process(let proc) = job.result {
                exitCode = proc.exitCode
                signal = proc.signal
            }
            items.append(DroneTargetDescriptor(
                id: id,
                kind: .job,
                index: 0,
                label: labels[id],
                workspace: job.request.effectiveWorkspaceId,
                state: job.state.rawValue,
                createdAt: Date(timeIntervalSince1970: job.createdAt),
                summary: nil,
                exitCode: exitCode,
                signal: signal
            ))
        }

        let agentSummaries = await service.localAgentTargetSummaries(includeFinished: includeFinished)
        for agent in agentSummaries {
            let id = "agent:\(agent.sessionID.rawValue.uuidString.lowercased())"
            items.append(DroneTargetDescriptor(
                id: id,
                kind: .agent,
                index: 0,
                label: labels[id],
                workspace: agent.workspace,
                state: agent.state,
                createdAt: agent.createdAt,
                summary: nil
            ))
        }

        let pipeSummaries = await service.pipes.listLocalSummaries()
        for pipe in pipeSummaries {
            let id = DroneTargetID(kind: .pipe, uuid: pipe.sessionID.rawValue).canonical
            items.append(DroneTargetDescriptor(
                id: id,
                kind: .pipe,
                index: 0,
                label: labels[id],
                workspace: DroneWorkspaceIDs.default.uuidString.lowercased(),
                state: pipe.attached ? "attached" : "detached",
                createdAt: Date(),
                summary: nil
            ))
        }

        if paths.workspace != nil {
            let defaultWSID = "ws:default"
            items.append(DroneTargetDescriptor(
                id: defaultWSID,
                kind: .ws,
                index: 0,
                label: labels[defaultWSID] ?? "default",
                workspace: DroneWorkspaceIDs.default.uuidString.lowercased(),
                state: "ready",
                createdAt: .distantPast,
                summary: paths.workspace?.lastPathComponent
            ))
            for synced in await service.syncedWorkspaceSummaries() {
                let wsID = "ws:\(synced.workspaceId)"
                items.append(DroneTargetDescriptor(
                    id: wsID,
                    kind: .ws,
                    index: 0,
                    label: labels[wsID] ?? synced.workspaceId,
                    workspace: synced.workspaceId,
                    state: "synced",
                    createdAt: synced.syncedAt,
                    summary: String(synced.tip.prefix(12))
                ))
            }
        }

        // Assign deterministic 1-based display indices.
        return items.enumerated().map { offset, item in
            DroneTargetDescriptor(
                id: item.id,
                kind: item.kind,
                index: offset + 1,
                label: item.label,
                workspace: item.workspace,
                state: item.state,
                createdAt: item.createdAt,
                summary: item.summary,
                exitCode: item.exitCode,
                signal: item.signal
            )
        }
    }

    func requireWorkerService() throws -> DroneWorkerService {
        guard let workerService else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.executionDisabled,
                message: "Worker execution is disabled; configure a workspace with 'drone setup'.",
                retryable: false
            ))
        }
        return workerService
    }

    private static func isTerminalTargetState(_ state: String) -> Bool {
        ["completed", "failed", "cancelled", "exited", "closed"].contains(state)
    }

    static func mapError(_ error: any Error) -> DroneControlErrorDetail {
        if let v2 = error as? DroneControlV2Error { return v2.errorDetail }
        if let targetErr = error as? DroneTargetResolveError { return targetErr.errorDetail }
        if let gateErr = error as? DroneMachineGateError {
            return DroneControlErrorDetail(
                code: gateErr.wireErrorCode,
                message: gateErr == .draining ? "Worker is draining." : "Workspace is locked.",
                retryable: gateErr.isRetryable,
                retryAfterMs: gateErr.retryAfterMs
            )
        }
        if let secretErr = error as? DroneKeychainSecretError {
            return DroneControlErrorDetail(
                code: DroneControlErrorCode.secretResolutionFailed,
                message: secretErr.errorDescription ?? "Keychain secret resolution failed.",
                retryable: false
            )
        }
        if let protocolErr = error as? DroneProtocolError {
            return DroneControlErrorDetail(
                code: protocolErr == .unauthorized ? DroneControlErrorCode.unauthorized : DroneControlErrorCode.invalidParams,
                message: "Protocol error: \(protocolErr).",
                retryable: false
            )
        }
        if let termErr = error as? DroneTerminalError {
            return DroneControlErrorDetail(
                code: termErr == .invalidSession ? DroneControlErrorCode.targetNotFound : DroneControlErrorCode.internalError,
                message: "Terminal error: \(termErr).",
                retryable: false
            )
        }
        return DroneControlErrorDetail(
            code: DroneControlErrorCode.internalError,
            message: "Control operation failed.",
            retryable: false
        )
    }
}

extension DroneWorkerService {
    func setLocalTargetLabel(_ label: String, for targetID: String) {
        localTargetLabels[targetID] = label
        let bus = eventBus
        Task {
            await bus.publish(
                topic: "session.updated",
                targetID: targetID,
                localOnly: false,
                mutatesState: true,
                payload: ["label": .string(label)]
            )
        }
    }

    func allLocalTargetLabels() -> [String: String] {
        localTargetLabels
    }

    struct LocalAgentSummary: Sendable {
        let sessionID: DroneSessionID
        let workspace: String
        let state: String
        let createdAt: Date
    }

    func localAgentTargetSummaries(includeFinished: Bool) -> [LocalAgentSummary] {
        agentSessions.values
            .filter { includeFinished || !$0.finalized }
            .map { entry in
                LocalAgentSummary(
                    sessionID: entry.sessionID,
                    workspace: entry.workspaceId,
                    state: entry.finalized ? "exited" : "running",
                    createdAt: Date()
                )
            }
    }
}
