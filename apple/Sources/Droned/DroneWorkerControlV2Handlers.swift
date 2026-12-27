import Darwin
import Foundation

extension DroneControlV2Router {
    // MARK: - Terminal Capture (Scrubbed) & Atomic Send / Send-Key

    func handleTerminalCapture(
        request: DroneControlV2Request,
        params: [String: DroneControlJSON],
        writer: DroneControlStreamWriter
    ) async throws {
        let service = try requireWorkerService()
        let query = params["target"]?.stringValue ?? ""
        let format = params["format"]?.stringValue.flatMap(DroneCaptureFormat.init(rawValue:)) ?? .text
        let trim = params["trim"]?.boolValue ?? false
        let unwrap = params["unwrap"]?.boolValue ?? false
        let viewport = params["viewport"]?.boolValue ?? false
        let lines = params["lines"]?.intValue
        let fromOffset = params["from_offset"]?.uint64Value
        let follow = params["follow"]?.boolValue ?? false

        let descriptors = await collectTargetDescriptors(includeFinished: true)
        let target = try DroneTargetResolver.resolve(query, in: descriptors)
        guard let parsed = target.parsedID else {
            throw DroneTargetResolveError.notFound(query: query)
        }

        let options = DroneCaptureOptions(
            format: format,
            trim: trim,
            unwrap: unwrap,
            viewport: viewport,
            lines: lines,
            fromOffset: fromOffset
        )

        if parsed.kind == .job, let uuid = parsed.uuid {
            let result = try captureJobOutput(service: service, jobID: DroneJobID(rawValue: uuid), options: options)
            let seq = await eventBus.currentSequence
            let rev = await eventBus.currentRevision
            _ = writer.send(
                .success(id: request.id, result: result, seq: seq, revision: rev, stream: false, done: true),
                closeAfterWrite: true
            )
            return
        }

        guard parsed.kind == .term, let uuid = parsed.uuid else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "Capture is supported for term: and job: targets (got '\(target.id)').",
                retryable: false
            ))
        }

        let sessionID = DroneSessionID(rawValue: uuid)
        let initial = try await service.terminals.captureLocal(sessionID, options: options)
        let scrubbedContent = scrubTextViaStreamingScrubber(initial.content, service: service)
        let initialJSON: DroneControlJSON = .object([
            "target_id": .string(target.id),
            "format": .string(initial.format.rawValue),
            "content": .string(scrubbedContent),
            "alt_screen": .bool(initial.altScreen),
            "columns": .int(Int64(initial.columns)),
            "rows": .int(Int64(initial.rows)),
            "offset": .int(Int64(clamping: initial.offset)),
            "truncated": .bool(initial.truncated),
        ])

        if !follow {
            let seq = await eventBus.currentSequence
            let rev = await eventBus.currentRevision
            _ = writer.send(
                .success(id: request.id, result: initialJSON, seq: seq, revision: rev, stream: false, done: true),
                closeAfterWrite: true
            )
            return
        }

        writer.upgradeToStreaming()
        let seq = await eventBus.currentSequence
        let rev = await eventBus.currentRevision
        guard writer.send(.success(id: request.id, result: initialJSON, seq: seq, revision: rev, stream: true, done: false)) else {
            return
        }

        var cursorOffset = initial.offset
        let scrubber = service.activeScrubbers.makeStreamingSession()
        while !writer.isClosed && !Task.isCancelled {
            let page = try await service.terminals.readLocalFollowBytes(sessionID, afterOffset: cursorOffset)
            cursorOffset = page.nextOffset
            if !page.data.isEmpty {
                let scrubbedBytes = scrubber.scrub(page.data)
                if !scrubbedBytes.isEmpty {
                    let text = formatFollowChunk(scrubbedBytes, format: format)
                    let chunkJSON: DroneControlJSON = .object([
                        "target_id": .string(target.id),
                        "format": .string(format.rawValue),
                        "content": .string(text),
                        "offset": .int(Int64(clamping: cursorOffset)),
                        "is_final": .bool(page.isFinal),
                    ])
                    if !writer.send(.success(id: request.id, result: chunkJSON, stream: true, done: page.isFinal)) {
                        return
                    }
                }
            }
            if page.isFinal {
                let tail = scrubber.finish()
                if !tail.isEmpty {
                    let chunkJSON: DroneControlJSON = .object([
                        "target_id": .string(target.id),
                        "format": .string(format.rawValue),
                        "content": .string(formatFollowChunk(tail, format: format)),
                        "offset": .int(Int64(clamping: cursorOffset)),
                        "is_final": .bool(true),
                    ])
                    _ = writer.send(.success(id: request.id, result: chunkJSON, stream: true, done: true), closeAfterWrite: true)
                } else {
                    writer.finish()
                }
                return
            }
            try await service.terminals.waitForLocalOutput(sessionID, afterOffset: cursorOffset)
        }
    }

    func handleTerminalSend(params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        let service = try requireWorkerService()
        let query = params["target"]?.stringValue ?? ""
        let descriptors = await collectTargetDescriptors(includeFinished: false)
        let target = try DroneTargetResolver.resolve(query, in: descriptors, kindFilter: .term)
        guard let uuid = target.parsedID?.uuid else {
            throw DroneTargetResolveError.notFound(query: query)
        }
        let sessionID = DroneSessionID(rawValue: uuid)
        let modes = try await service.terminals.localModes(for: sessionID)
        let rawParts = params["parts"]?.arrayValue ?? []
        guard !rawParts.isEmpty else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "'parts' must contain at least one paste, text, or key item.",
                retryable: false
            ))
        }
        var parts: [DroneTerminalSendPart] = []
        parts.reserveCapacity(rawParts.count)
        for item in rawParts {
            guard let obj = item.objectValue else {
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.invalidParams,
                    message: "Each element of 'parts' must be an object with 'paste', 'text', or 'key'.",
                    retryable: false
                ))
            }
            if let paste = obj["paste"]?.stringValue {
                parts.append(.paste(paste))
            } else if let text = obj["text"]?.stringValue {
                parts.append(.text(text))
            } else if let keyName = obj["key"]?.stringValue {
                let encoded = try DroneTerminalKeyEncoder.encode(
                    keyName,
                    applicationCursorKeys: modes.applicationCursorKeys
                )
                parts.append(.key(bytes: encoded.bytes, tmuxKeyName: encoded.tmuxKeyName))
            } else {
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.invalidParams,
                    message: "Part object must contain 'paste', 'text', or 'key'.",
                    retryable: false
                ))
            }
        }
        let outcome = try await service.terminals.sendLocalParts(
            parts,
            to: sessionID,
            encodePaste: DroneTerminalKeyEncoder.encodePaste
        )
        return .object([
            "target_id": .string(target.id),
            "bytes_written": .int(Int64(outcome.bytesWritten)),
            "bracketed_paste": .bool(outcome.bracketedPaste),
        ])
    }

    func handleTerminalSendKey(params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        let service = try requireWorkerService()
        let query = params["target"]?.stringValue ?? ""
        let keyNames = params["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let repeatCount = params["repeat"]?.intValue ?? 1
        guard !keyNames.isEmpty, (1 ... 100).contains(repeatCount) else {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "'keys' must be non-empty and 'repeat' must be in 1...100.",
                retryable: false
            ))
        }
        let descriptors = await collectTargetDescriptors(includeFinished: false)
        let target = try DroneTargetResolver.resolve(query, in: descriptors, kindFilter: .term)
        guard let uuid = target.parsedID?.uuid else {
            throw DroneTargetResolveError.notFound(query: query)
        }
        let sessionID = DroneSessionID(rawValue: uuid)
        let modes = try await service.terminals.localModes(for: sessionID)
        var parts: [DroneTerminalSendPart] = []
        for _ in 0 ..< repeatCount {
            for name in keyNames {
                let encoded = try DroneTerminalKeyEncoder.encode(
                    name,
                    applicationCursorKeys: modes.applicationCursorKeys
                )
                parts.append(.key(bytes: encoded.bytes, tmuxKeyName: encoded.tmuxKeyName))
            }
        }
        let outcome = try await service.terminals.sendLocalParts(
            parts,
            to: sessionID,
            encodePaste: DroneTerminalKeyEncoder.encodePaste
        )
        return .object([
            "target_id": .string(target.id),
            "keys_sent": .int(Int64(parts.count)),
            "bytes_written": .int(Int64(outcome.bytesWritten)),
        ])
    }

    // MARK: - Machine & Admin Handlers

    func handleMachineDrain(
        request: DroneControlV2Request,
        params: [String: DroneControlJSON],
        writer: DroneControlStreamWriter
    ) async throws {
        let wait = params["wait"]?.boolValue ?? false
        let timeoutMs = params["timeout_ms"]?.intValue

        let snapshot: DroneMachineStateSnapshot
        if let workerService {
            snapshot = await workerService.drain()
        } else {
            snapshot = machineGate.drain()
            log.record("machine.draining")
            await eventBus.publish(
                topic: snapshot.status == .draining ? "machine.draining" : "machine.status",
                payload: [
                    "machine_status": .string(snapshot.status.rawValue),
                    "drain_requested": .bool(snapshot.drainRequested),
                ]
            )
        }

        if !wait || snapshot.status == .draining {
            let seq = await eventBus.currentSequence
            let rev = await eventBus.currentRevision
            _ = writer.send(
                .success(id: request.id, result: Self.machineStateJSON(snapshot), seq: seq, revision: rev, stream: false, done: true),
                closeAfterWrite: true
            )
            return
        }

        writer.upgradeToStreaming()
        let subscription = try await eventBus.subscribe(
            topics: ["machine.*"],
            scope: .local,
            includeSnapshot: true,
            snapshotBuilder: { [self] in
                Self.machineStateJSON(machineGate.snapshot())
            }
        )
        let bus = eventBus
        let subID = subscription.id
        writer.setCancelHandler { Task { await bus.unsubscribe(subID) } }
        defer { Task { await bus.unsubscribe(subID) } }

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
            let current = machineGate.snapshot()
            if current.status == .draining {
                let seq = await eventBus.currentSequence
                let rev = await eventBus.currentRevision
                _ = writer.send(
                    .success(id: request.id, result: Self.machineStateJSON(current), seq: seq, revision: rev, stream: false, done: true),
                    closeAfterWrite: true
                )
                return
            }
            if case .backpressureDisconnect = item {
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.backpressureDisconnect,
                    message: "Event stream disconnected due to slow consumer.",
                    retryable: true
                ))
            }
        }

        if timeoutTask != nil && machineGate.status != .draining {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.timeout,
                message: "Timed out waiting for worker to finish draining.",
                retryable: true
            ))
        }
    }

    func handleMachineResume() async -> DroneControlJSON {
        let snapshot: DroneMachineStateSnapshot
        if let workerService {
            snapshot = await workerService.resume()
        } else {
            snapshot = machineGate.resume()
            log.record("machine.resumed")
            await eventBus.publish(
                topic: "machine.resumed",
                payload: [
                    "machine_status": .string(snapshot.status.rawValue),
                    "drain_requested": .bool(snapshot.drainRequested),
                ]
            )
        }
        return Self.machineStateJSON(snapshot)
    }

    func handleMachineBench(params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        let service = try requireWorkerService()
        let bytes = params["bytes"]?.intValue
        if let bytes, !(1 ... DroneControlRequest.maxBenchmarkBytes).contains(bytes) {
            throw DroneControlV2Error.remote(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "'bytes' must be in 1...\(DroneControlRequest.maxBenchmarkBytes).",
                retryable: false
            ))
        }
        let summary = try await service.runLocalBenchmark(bytes: bytes)
        return try DroneControlJSON.fromEncodable(summary)
    }

    func handleControllerAdmin(method: String, params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        let service = try requireWorkerService()
        switch method {
        case "controllers.list":
            let controllers = await service.connectedControllerIDs()
            let approvals = await service.approvalSummaries()
            let progress = await service.pairingProgress()
            return .object([
                "controllers": .array(controllers.map { .string($0.uuidString) }),
                "approvals": try DroneControlJSON.fromEncodable(approvals),
                "pairing_progress": .object(Dictionary(uniqueKeysWithValues: progress.map { ($0.key.uuidString, .string($0.value.rawValue)) })),
            ])
        case "controllers.approve":
            guard let idString = params["request_id"]?.stringValue, let requestID = UUID(uuidString: idString) else {
                throw Self.invalidParam("Invalid 'request_id' UUID.")
            }
            if let names = params["permissions"]?.arrayValue?.compactMap(\.stringValue) {
                let perms = DroneWorkerService.permissions(from: names)
                try await service.approvePairing(requestID: requestID, initialGrants: perms)
            } else {
                await service.resolvePairing(requestID: requestID, approved: true)
            }
            return .object(["approved": .bool(true), "request_id": .string(requestID.uuidString)])
        case "controllers.reject":
            guard let idString = params["request_id"]?.stringValue, let requestID = UUID(uuidString: idString) else {
                throw Self.invalidParam("Invalid 'request_id' UUID.")
            }
            await service.resolvePairing(requestID: requestID, approved: false)
            return .object(["rejected": .bool(true), "request_id": .string(requestID.uuidString)])
        case "controllers.grant", "controllers.revoke_grants":
            guard let idString = params["controller_id"]?.stringValue, let controllerID = UUID(uuidString: idString),
                  let names = params["permissions"]?.arrayValue?.compactMap(\.stringValue)
            else { throw Self.invalidParam("Invalid 'controller_id' or 'permissions'.") }
            let cmd = method == "controllers.grant" ? "grant" : "revoke-grants"
            _ = try await service.ownerControl(DroneControlRequest(command: cmd, controllerID: controllerID, permissions: names))
            return .object([
                (method == "controllers.grant" ? "granted" : "revoked_grants"): .bool(true),
                "controller_id": .string(controllerID.uuidString),
                "permissions": .array(names.map { .string($0) }),
            ])
        case "controllers.grant_tools":
            guard let idString = params["controller_id"]?.stringValue, let controllerID = UUID(uuidString: idString),
                  let wsString = params["workspace_id"]?.stringValue, let workspaceID = UUID(uuidString: wsString),
                  let names = params["permissions"]?.arrayValue?.compactMap(\.stringValue),
                  let lifetime = params["lifetime_seconds"]?.intValue
            else { throw Self.invalidParam("Invalid arguments for controllers.grant_tools.") }
            let result = try await service.ownerControl(DroneControlRequest(
                command: "grant-tools",
                controllerID: controllerID,
                workspaceID: workspaceID,
                permissions: names,
                lifetimeSeconds: lifetime
            ))
            guard let lease = result.toolLease else { throw DroneWorkerError.invalidResponse }
            return .object(["tool_lease": try DroneControlJSON.fromEncodable(lease)])
        case "controllers.revoke":
            guard let idString = params["controller_id"]?.stringValue, let controllerID = UUID(uuidString: idString) else {
                throw Self.invalidParam("Invalid 'controller_id' UUID.")
            }
            let revokeSecrets = params["revoke_secrets"]?.boolValue ?? false
            let result = try await service.ownerControl(DroneControlRequest(
                command: "revoke",
                controllerID: controllerID,
                revokeSecrets: revokeSecrets
            ))
            return .object([
                "revoked": .bool(true),
                "controller_id": .string(controllerID.uuidString),
                "revoked_secret_count": .int(Int64(result.revokedSecretCount ?? 0)),
            ])
        case "controllers.reload_trusted":
            let identity = DroneMachineIdentity.current(configuredName: paths.displayName)
            try await service.reloadTrustedControllers(
                displayName: identity.displayName,
                hostName: identity.hostName,
                hardwareModel: identity.hardwareModel,
                processor: identity.processor
            )
            return .object(["reloaded": .bool(true)])
        default:
            throw DroneWorkerError.invalidArguments
        }
    }

    func handleSecretsAdmin(method: String, params: [String: DroneControlJSON]) async throws -> DroneControlJSON {
        switch method {
        case "secrets.list":
            let refs = try secretStore.listSecretReferenceMetadata()
            return .object([
                "references": try DroneControlJSON.fromEncodable(refs),
                "count": .int(Int64(refs.count)),
            ])
        case "secrets.register":
            let name = params["name"]?.stringValue ?? ""
            _ = try secretStore.registerSecretReference(name: name)
            log.record("secrets.registered")
            return .object(["registered": .bool(true), "name": .string(name)])
        case "secrets.remove":
            let name = params["name"]?.stringValue ?? ""
            try await secretStore.deleteSecretAsync(name: name)
            log.record("secrets.removed")
            return .object(["removed": .bool(true), "name": .string(name)])
        case "secrets.verify":
            if let name = params["name"]?.stringValue {
                let res = try await secretStore.verifySecretAsync(name: name)
                log.record("secrets.verified")
                return .object(["verified": .bool(res.verified), "count": .int(1)])
            }
            let all = try await secretStore.verifyAllSecretsAsync()
            log.record("secrets.verified")
            return .object(["verified": .bool(all.allSatisfy(\.verified)), "count": .int(Int64(all.count))])
        case "secrets.revoke":
            if let name = params["name"]?.stringValue {
                try await secretStore.deleteSecretAsync(name: name)
                log.record("secrets.revoked")
                return .object(["revoked": .bool(true), "count": .int(1)])
            }
            let deleted = try await secretStore.revokeAllSecretsAsync()
            log.record("secrets.revoked")
            return .object(["revoked": .bool(true), "count": .int(Int64(deleted.count))])
        default:
            throw DroneWorkerError.invalidArguments
        }
    }

    // MARK: - Capture & Command Helpers

    func captureJobOutput(
        service: DroneWorkerService,
        jobID: DroneJobID,
        options: DroneCaptureOptions
    ) throws -> DroneControlJSON {
        guard let snap = service.jobs.allSnapshots().first(where: { $0.id == jobID }) else {
            throw DroneTargetResolveError.notFound(query: DroneTargetID(kind: .job, uuid: jobID.rawValue).canonical)
        }
        var raw = Data()
        var afterSeq: UInt64 = 0
        while true {
            let page = try service.jobs.events(id: jobID, controllerID: snap.controllerID, afterSequence: afterSeq, maximumEvents: 256)
            for event in page.events {
                if case .output(let out) = event.payload {
                    raw.append(out.data)
                }
                afterSeq = event.sequence
            }
            if !page.hasMore || page.events.isEmpty { break }
        }
        if let fromOffset = options.fromOffset {
            let skip = Int(min(fromOffset, UInt64(raw.count)))
            raw = Data(raw.dropFirst(skip))
        }
        let scrubbed = scrubDataViaStreamingScrubber(raw, service: service)
        var text = String(decoding: scrubbed, as: UTF8.self)
        if options.trim {
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
                var s = String(line)
                while s.last == " " || s.last == "\r" { s.removeLast() }
                return s
            }
            while lines.last?.isEmpty == true { lines.removeLast() }
            if let limit = options.lines, limit > 0, lines.count > limit {
                lines = Array(lines.suffix(limit))
            }
            text = lines.joined(separator: "\n")
        } else if let limit = options.lines, limit > 0 {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lines.count > limit { text = lines.suffix(limit).joined(separator: "\n") }
        }
        if options.format == .html {
            text = "<pre class=\"drone-capture\">" + Self.escapeHTML(text) + "</pre>"
        }
        return .object([
            "target_id": .string(DroneTargetID(kind: .job, uuid: jobID.rawValue).canonical),
            "format": .string(options.format.rawValue),
            "content": .string(text),
            "alt_screen": .bool(false),
            "columns": .int(0),
            "rows": .int(0),
            "offset": .int(Int64(raw.count)),
            "truncated": .bool(false),
        ])
    }

    func scrubTextViaStreamingScrubber(_ text: String, service: DroneWorkerService) -> String {
        let scrubbed = scrubDataViaStreamingScrubber(Data(text.utf8), service: service)
        return String(decoding: scrubbed, as: UTF8.self)
    }

    func scrubDataViaStreamingScrubber(_ data: Data, service: DroneWorkerService) -> Data {
        let session = service.activeScrubbers.makeStreamingSession()
        var out = session.scrub(data)
        let tail = session.finish()
        if !tail.isEmpty { out.append(tail) }
        return out
    }

    func formatFollowChunk(_ data: Data, format: DroneCaptureFormat) -> String {
        let text = String(decoding: data, as: UTF8.self)
        if format == .html { return Self.escapeHTML(text) }
        return text
    }

    static func resolveCommand(argv: [String], shellMode: String) throws -> (String, [String]) {
        switch shellMode {
        case "none":
            let executable = argv[0]
            let resolved = try resolveExecutablePath(executable)
            return (resolved, Array(argv.dropFirst()))
        case "sh":
            return ("/bin/sh", ["-c", argv.joined(separator: " ")])
        case "zsh":
            return ("/bin/zsh", ["-c", argv.joined(separator: " ")])
        case "bash":
            return ("/bin/bash", ["-c", argv.joined(separator: " ")])
        default:
            throw invalidParam("Unsupported shell mode '\(shellMode)'; expected none, sh, zsh, or bash.")
        }
    }

    static func resolveExecutablePath(_ raw: String) throws -> String {
        guard !raw.isEmpty, !raw.utf8.contains(0) else {
            throw invalidParam("Executable path must be non-empty.")
        }
        if raw.contains("/") {
            guard FileManager.default.isExecutableFile(atPath: raw) else {
                throw DroneControlV2Error.remote(DroneControlErrorDetail(
                    code: DroneControlErrorCode.notFound,
                    message: "Executable not found or not executable: \(raw)",
                    retryable: false
                ))
            }
            return raw
        }
        let searchPaths = DroneEnvironmentPolicy.defaultPath.split(separator: ":").map(String.init)
        for dir in searchPaths {
            let candidate = "\(dir)/\(raw)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        throw DroneControlV2Error.remote(DroneControlErrorDetail(
            code: DroneControlErrorCode.notFound,
            message: "Executable '\(raw)' not found in standard PATH.",
            retryable: false
        ))
    }

    static func machineStateJSON(_ snapshot: DroneMachineStateSnapshot) -> DroneControlJSON {
        var obj: [String: DroneControlJSON] = [
            "machine_status": .string(snapshot.status.rawValue),
            "drain_requested": .bool(snapshot.drainRequested),
            "accepting_work": .bool(snapshot.isAcceptingWork),
        ]
        if let activeJobId = snapshot.activeJobId { obj["active_job_id"] = .string(activeJobId) }
        if let lockedWorkspace = snapshot.lockedWorkspaceId { obj["locked_workspace_id"] = .string(lockedWorkspace) }
        return .object(obj)
    }

    static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func invalidParam(_ message: String) -> DroneControlV2Error {
        .remote(DroneControlErrorDetail(code: DroneControlErrorCode.invalidParams, message: message, retryable: false))
    }
}
