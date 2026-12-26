import CryptoKit
import Darwin
import Foundation
import Testing

// MARK: - §4 Agent Grant Tier

@Suite("Agent Grant Tier (§4)")
struct DroneAgentGrantTierTests {
    @Test("Job create with harness is rejected without agent grant and accepted with agent grant")
    func createWithHarnessRequiresExplicitAgentGrant() async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "agent-grant")
        defer { sandbox.cleanup() }
        let binDir = try sandbox.makeDirectory("bin")
        let workDir = try sandbox.makeDirectory("work")
        _ = try sandbox.createExecutable(named: "claude", in: binDir)

        #expect(!DroneControllerPermissions.all.contains(.agent))
        #expect(DroneControllerPermissions.allWithAgent.contains(.agent))
        #expect(try DronePermissionsPolicy.parse("all") == ["terminal", "jobs", "files", "git"])
        #expect(try DronePermissionsPolicy.parse("agent") == ["agent"])
        #expect(try DronePermissionsPolicy.parse("terminal,jobs,files,git,agent") == ["terminal", "jobs", "files", "git", "agent"])

        let plainCreate = DroneCreateBody(workspaceID: UUID(), environment: [:], columns: 80, rows: 24)
        #expect(!plainCreate.requiresAgentGrant)
        let envRefCreate = DroneCreateBody(
            workspaceID: UUID(), environment: [:], columns: 80, rows: 24,
            envReferences: ["ANTHROPIC_API_KEY": "anthropic-key"]
        )
        #expect(envRefCreate.requiresAgentGrant)
        let harnessCreate = DroneCreateBody(
            workspaceID: UUID(), environment: [:], columns: 120, rows: 40,
            harness: DroneKnownHarness.claudeCode.rawValue, commandTemplate: ["--print", "{{prompt}}"]
        )
        #expect(harnessCreate.requiresAgentGrant)

        let registry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path])
        let quotaGate = try DroneAgentQuotaGate()
        let tmux = RecordingTmuxStub()
        let sessionManager = try DroneAgentSessionManager(registry: registry, quotaGate: quotaGate, tmux: tmux)
        let controllerID = UUID()
        let now: TimeInterval = 1_700_000_000

        let nonAgentSets: [DroneControllerPermissions] = [
            [], .jobs, .terminal, .files, .git, [.jobs, .terminal, .files, .git], .all,
        ]
        for permissions in nonAgentSets {
            let deniedGrant = DroneAgentGrantContext(
                controllerID: controllerID, grantedPermissions: permissions, expiresAt: now + 3_600
            )
            #expect(throws: DroneAgentHarnessError.agentGrantRequired) {
                try deniedGrant.requireAgentGrant(now: now)
            }
            #expect(throws: DroneAgentHarnessError.agentGrantRequired) {
                _ = try registry.resolveCreate(
                    harnessCreate, variables: ["prompt": "summarize diff"],
                    workingDirectory: workDir, grant: deniedGrant, now: now
                )
            }
            let request = try DroneAgentLaunchRequest(
                from: harnessCreate, workingDirectory: workDir,
                jobId: "denied-\(permissions.rawValue)", templateVariables: ["prompt": "summarize diff"]
            )
            await #expect(throws: DroneAgentHarnessError.agentGrantRequired) {
                _ = try await sessionManager.launch(request, grant: deniedGrant)
            }
        }

        let expiredGrant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: .agent, expiresAt: now - 1)
        #expect(throws: DroneAgentHarnessError.agentGrantRequired) {
            _ = try registry.resolveCreate(
                harnessCreate, variables: ["prompt": "summarize diff"],
                workingDirectory: workDir, grant: expiredGrant, now: now
            )
        }
        #expect(DroneAgentHarnessError.agentGrantRequired.wireErrorCode == "unauthorized")
        #expect(DroneAgentHarnessError.agentGrantRequired.protocolError == .unauthorized)
        #expect(!DroneAgentHarnessError.agentGrantRequired.isRetryable)
        #expect(tmux.launchCount == 0)
        #expect(await quotaGate.usageSnapshot().activeJobCount == 0)

        for allowed in [DroneControllerPermissions.agent, .allWithAgent] {
            let grant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: allowed, expiresAt: now + 3_600)
            let resolved = try registry.resolveCreate(
                harnessCreate, variables: ["prompt": "summarize diff"],
                workingDirectory: workDir, grant: grant, now: now
            )
            #expect(resolved.harnessName == "claude-code")
            #expect(resolved.executable == binDir.appendingPathComponent("claude").path)
            #expect(resolved.arguments == ["--print", "summarize diff"])
        }

        let launchGrant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: .agent, expiresAt: nil)
        let acceptedRequest = try DroneAgentLaunchRequest(
            from: harnessCreate, workingDirectory: workDir,
            jobId: "accepted-agent-job", templateVariables: ["prompt": "summarize diff"]
        )
        let snapshot = try await sessionManager.launch(acceptedRequest, grant: launchGrant)
        #expect(snapshot.state == .running)
        #expect(snapshot.harnessName == "claude-code")
        #expect(tmux.launchCount == 1)
        try await sessionManager.close(jobId: "accepted-agent-job", controllerID: controllerID)
    }

    @Test("Tool leases enforce agent tier for secret env references and 1h agent lease lifetime")
    func toolLeaseRegistryEnforcesAgentTierAndLifetime() throws {
        let controllerID = UUID()
        let workspaceID = UUID()
        let now: TimeInterval = 1_700_000_000
        var registry = DroneToolLeaseRegistry(droneID: UUID())

        let standardLease = try registry.issue(
            controllerID: controllerID, workspaceID: workspaceID,
            permissions: [.jobs, .files, .git], lifetime: 900, now: now
        )
        let agentLease = try registry.issue(
            controllerID: controllerID, workspaceID: workspaceID,
            permissions: [.jobs, .agent], lifetime: 3_600, now: now
        )

        #expect(throws: DroneProtocolError.unauthorized) {
            _ = try registry.issue(controllerID: controllerID, workspaceID: workspaceID, permissions: [.jobs], lifetime: 901, now: now)
        }
        #expect(throws: DroneProtocolError.unauthorized) {
            _ = try registry.issue(controllerID: controllerID, workspaceID: workspaceID, permissions: [.agent], lifetime: 3_601, now: now)
        }

        let secretProcess = DroneToolProcessRequest(
            executable: "env", arguments: [], envReferences: ["ANTHROPIC_API_KEY": "anthropic-secret"]
        )
        let deniedEnvelope = DroneEnvelope(
            kind: .toolRun, requestID: UUID(), lease: standardLease,
            idempotencyKey: "agent-lease-denied-0001", body: .toolRun(secretProcess)
        )
        #expect(throws: DroneProtocolError.unauthorized) {
            try registry.authorize(deniedEnvelope, controllerID: controllerID, now: now + 10)
        }

        let allowedEnvelope = DroneEnvelope(
            kind: .toolRun, requestID: UUID(), lease: agentLease,
            idempotencyKey: "agent-lease-allowed-0001", body: .toolRun(secretProcess)
        )
        try registry.authorize(allowedEnvelope, controllerID: controllerID, now: now + 10)

        #expect(throws: DroneWorkerError.invalidArguments) {
            _ = try DroneOwnerCommand.parse(["grant-tools", controllerID.uuidString, workspaceID.uuidString, "jobs", "901"])
        }
        let ownerAgentGrant = try DroneOwnerCommand.parse([
            "grant-tools", controllerID.uuidString, workspaceID.uuidString, "jobs,agent", "3600",
        ])
        #expect(ownerAgentGrant.permissions == ["jobs", "agent"])
        #expect(ownerAgentGrant.lifetimeSeconds == 3_600)
    }
}

// MARK: - §4 Independent Agent Resource Caps

@Suite("Agent Independent Resource Caps (§4)")
struct DroneAgentResourceCapsTests {
    @Test("Agent concurrent job cap is enforced independently of generic jobs bucket")
    func agentConcurrencyBucketIsIndependentOfGenericJobs() async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "agent-caps-concurrency")
        defer { sandbox.cleanup() }
        let workspaceDir = try sandbox.makeDirectory("workspace")
        let workspaceID = UUID()
        let controllerID = UUID()
        let registry = try DroneWorkspaceRegistry(workspaces: [workspaceID: workspaceDir])

        var genericLimits = DroneJobEngineLimits()
        genericLimits.maximumConcurrentJobs = 2
        let jobEngine = try DroneJobEngine(
            stateURL: sandbox.url.appendingPathComponent("jobs.json"),
            workspaces: registry, limits: genericLimits
        )

        let agentCaps = DroneAgentResourceCaps(
            maxConcurrentAgentJobs: 2, maxAgentDurationSeconds: 1_800,
            maxAgentMemoryBytes: 2 * 1_024 * 1_024 * 1_024, maxOutputBytes: 4 * 1_024 * 1_024
        )
        let quotaGate = try DroneAgentQuotaGate(caps: agentCaps)
        let grant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: .agent, expiresAt: nil)

        _ = try await quotaGate.acquire(jobId: "agent-slot-1", controllerID: controllerID, harnessName: "claude-code", grant: grant)
        _ = try await quotaGate.acquire(jobId: "agent-slot-2", controllerID: controllerID, harnessName: "codex", grant: grant)

        let concurrencyErr = DroneAgentHarnessError.agentConcurrencyLimitReached(limit: 2, active: 2)
        await #expect(throws: concurrencyErr) {
            _ = try await quotaGate.acquire(jobId: "agent-slot-3", controllerID: controllerID, harnessName: "opencode", grant: grant)
        }
        #expect(concurrencyErr.wireErrorCode == DroneWireErrorCode.resourceLimit)
        #expect(concurrencyErr.protocolError == .resourceLimit)
        #expect(concurrencyErr.isRetryable)

        // Agent bucket is saturated (2/2), yet generic jobs still acquire their own independent 2 slots.
        let sleepOp = DroneJobOperation.process(DroneProcessOperation(
            executablePath: "/bin/sleep", arguments: ["15"], timeoutMilliseconds: 30_000
        ))
        let genericJob1 = try jobEngine.createJob(DroneJobCreate(
            controllerID: controllerID, idempotencyKey: "generic-bucket-job-0001",
            request: DroneJobRequest(workspaceID: workspaceID, operation: sleepOp)
        ))
        let genericJob2 = try jobEngine.createJob(DroneJobCreate(
            controllerID: controllerID, idempotencyKey: "generic-bucket-job-0002",
            request: DroneJobRequest(workspaceID: workspaceID, operation: sleepOp)
        ))
        #expect(genericJob1.id != genericJob2.id)
        #expect(throws: DroneJobError.resourceLimit) {
            _ = try jobEngine.createJob(DroneJobCreate(
                controllerID: controllerID, idempotencyKey: "generic-bucket-job-0003",
                request: DroneJobRequest(workspaceID: workspaceID, operation: sleepOp)
            ))
        }

        // While generic bucket is saturated (2/2), freeing one agent slot immediately allows a new agent job.
        let released = await quotaGate.release(jobId: "agent-slot-1")
        #expect(released?.jobId == "agent-slot-1")
        let agent3 = try await quotaGate.acquire(jobId: "agent-slot-3", controllerID: controllerID, harnessName: "opencode", grant: grant)
        #expect(agent3.harnessName == "opencode")

        // Per-harness cap limits one harness independently below the global agent cap.
        let perHarnessGate = try DroneAgentQuotaGate(caps: DroneAgentResourceCaps(maxConcurrentAgentJobs: 4))
        let singleCap = DroneAgentResourceCaps(maxConcurrentAgentJobs: 1)
        _ = try await perHarnessGate.acquire(
            jobId: "codex-1", controllerID: controllerID, harnessName: "codex", grant: grant, harnessCaps: singleCap
        )
        await #expect(throws: DroneAgentHarnessError.agentConcurrencyLimitReached(limit: 1, active: 1)) {
            _ = try await perHarnessGate.acquire(
                jobId: "codex-2", controllerID: controllerID, harnessName: "codex", grant: grant, harnessCaps: singleCap
            )
        }
        _ = try await perHarnessGate.acquire(
            jobId: "claude-1", controllerID: controllerID, harnessName: "claude-code", grant: grant, harnessCaps: singleCap
        )

        #expect(await jobEngine.shutdown(timeout: 5))
    }

    @Test("Agent duration, memory, and output caps enforce limits, deadline expiration, and truncation")
    func agentDurationMemoryAndOutputCapsAreEnforced() async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "agent-caps-limits")
        defer { sandbox.cleanup() }
        let binDir = try sandbox.makeDirectory("bin")
        let workDir = try sandbox.makeDirectory("work")
        _ = try sandbox.createExecutable(named: "claude", in: binDir)

        let clock = ControllableClock(initial: 1_700_000_000)
        let caps = DroneAgentResourceCaps(
            maxConcurrentAgentJobs: 2, maxAgentDurationSeconds: 120,
            maxAgentMemoryBytes: 512 * 1_024 * 1_024, maxOutputBytes: 100
        )
        let quotaGate = try DroneAgentQuotaGate(caps: caps, now: { clock.timestamp })
        let controllerID = UUID()
        let grant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: .agent, expiresAt: clock.timestamp + 600)

        await #expect(throws: DroneAgentHarnessError.agentDurationLimitExceeded(requested: 121, limit: 120)) {
            _ = try await quotaGate.acquire(
                jobId: "too-long", controllerID: controllerID, harnessName: "claude-code",
                grant: grant, requestedDurationSeconds: 121
            )
        }
        await #expect(throws: DroneAgentHarnessError.agentMemoryLimitExceeded(
            requested: 512 * 1_024 * 1_024 + 1, limit: 512 * 1_024 * 1_024
        )) {
            _ = try await quotaGate.acquire(
                jobId: "too-much-ram", controllerID: controllerID, harnessName: "claude-code",
                grant: grant, requestedMemoryBytes: 512 * 1_024 * 1_024 + 1
            )
        }
        await #expect(throws: DroneAgentHarnessError.agentOutputLimitExceeded(written: 101, limit: 100)) {
            _ = try await quotaGate.acquire(
                jobId: "too-much-output", controllerID: controllerID, harnessName: "claude-code",
                grant: grant, requestedOutputBytes: 101
            )
        }

        // Grant expiration clamps deadline below requested duration.
        let shortGrant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: .agent, expiresAt: clock.timestamp + 45)
        let lease = try await quotaGate.acquire(
            jobId: "bounded-job", controllerID: controllerID, harnessName: "claude-code",
            grant: shortGrant, requestedDurationSeconds: 120
        )
        #expect(lease.maxDurationSeconds == 45)
        #expect(lease.deadlineAt == clock.timestamp + 45)
        #expect(try await quotaGate.remainingDuration(for: "bounded-job") == 45)
        #expect(try await !quotaGate.isExpired(jobId: "bounded-job"))

        // Output budget enforcement: partial consume + strict requireOutputBudget rejection.
        let first = try await quotaGate.consumeOutputBytes(70, for: "bounded-job")
        #expect(first.acceptedBytes == 70 && first.remainingBytes == 30 && !first.limitReached)
        await #expect(throws: DroneAgentHarnessError.agentOutputLimitExceeded(written: 101, limit: 100)) {
            try await quotaGate.requireOutputBudget(31, for: "bounded-job")
        }
        let second = try await quotaGate.consumeOutputBytes(50, for: "bounded-job")
        #expect(second.acceptedBytes == 30 && second.totalBytesWritten == 100 && second.remainingBytes == 0 && second.limitReached)

        // Deadline expiration and usage summary on release.
        clock.advance(by: 50)
        #expect(try await quotaGate.isExpired(jobId: "bounded-job"))
        #expect(await quotaGate.expiredJobIDs() == ["bounded-job"])
        let usage = try #require(await quotaGate.release(jobId: "bounded-job"))
        #expect(usage.elapsedSeconds == 50 && usage.outputBytesWritten == 100 && usage.outputLimitReached)

        // Session manager deadline enforcement transitions expired sessions to `.timedOut` and releases quota.
        let registry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path], defaultCaps: caps)
        let manager = try DroneAgentSessionManager(
            registry: registry, quotaGate: quotaGate, tmux: RecordingTmuxStub(), now: { clock.timestamp }
        )
        let activeGrant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: .agent, expiresAt: clock.timestamp + 600)
        let request = DroneAgentLaunchRequest(
            jobId: "timed-session", workspaceId: "ws-caps", workingDirectory: workDir,
            harnessName: "claude-code", templateVariables: ["prompt": "build"], requestedDurationSeconds: 30
        )
        _ = try await manager.launch(request, grant: activeGrant)
        clock.advance(by: 35)
        #expect(await manager.enforceDeadlines() == ["timed-session"])
        #expect(try await manager.snapshot(jobId: "timed-session", controllerID: controllerID).state == .timedOut)
        #expect(await quotaGate.usageSnapshot().activeJobCount == 0)

        // Scrollback buffer independently truncates output at `maxOutputBytes`.
        var scrollback = DroneAgentScrollbackBuffer(maxOutputBytes: 16, maxRetainedBytes: 16)
        #expect(scrollback.append(Data("0123456789".utf8)).count == 10)
        #expect(scrollback.append(Data("abcdefghijkl".utf8), isFinal: true).count == 6)
        #expect(scrollback.outputTruncated && scrollback.totalAcceptedBytes == 16)
    }
}

// MARK: - §4 Harness Command Templates, Local Overrides & Injection Safety

@Suite("Agent Harness Templates & Injection Safety (§4)")
struct DroneAgentHarnessTemplateTests {
    struct BuiltInHarnessCase: Sendable {
        let harness: DroneKnownHarness
        let expectedBinary: String
        let expectedPrefixArgs: [String]
    }

    static let allBuiltInCases: [BuiltInHarnessCase] = [
        .init(harness: .claudeCode, expectedBinary: "claude", expectedPrefixArgs: ["--print"]),
        .init(harness: .codex, expectedBinary: "codex", expectedPrefixArgs: ["exec"]),
        .init(harness: .cursorCLI, expectedBinary: "cursor-agent", expectedPrefixArgs: ["--print"]),
        .init(harness: .antigravityCLI, expectedBinary: "agy", expectedPrefixArgs: ["--print"]),
        .init(harness: .grokBuild, expectedBinary: "grok", expectedPrefixArgs: ["--prompt"]),
        .init(harness: .opencode, expectedBinary: "opencode", expectedPrefixArgs: ["run"]),
    ]

    @Test("All 6 built-in harnesses resolve expected binaries and command templates", arguments: allBuiltInCases)
    func builtInHarnessResolvesExpectedTemplate(_ testCase: BuiltInHarnessCase) throws {
        let sandbox = try TemporaryTestDirectory(prefix: "harness-\(testCase.harness.rawValue)")
        defer { sandbox.cleanup() }
        let binDir = try sandbox.makeDirectory("bin")
        let workDir = try sandbox.makeDirectory("work")
        let stubURL = try sandbox.createExecutable(named: testCase.expectedBinary, in: binDir)

        let registry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path])
        let grant = DroneAgentGrantContext(controllerID: UUID(), grantedPermissions: .agent, expiresAt: nil)
        let prompt = "Implement tests for \(testCase.harness.rawValue)"
        let resolved = try registry.resolveCommand(
            harnessName: testCase.harness.rawValue, variables: ["prompt": prompt],
            workingDirectory: workDir, grant: grant
        )

        #expect(resolved.harnessName == testCase.harness.rawValue)
        #expect(resolved.executable == stubURL.path)
        #expect(resolved.arguments == testCase.expectedPrefixArgs + [prompt])
        #expect(resolved.argv == [stubURL.path] + testCase.expectedPrefixArgs + [prompt])
        #expect(resolved.workingDirectory == workDir.standardizedFileURL.resolvingSymlinksInPath().path)

        let availability = try #require(registry.inspectHarness(named: testCase.harness.rawValue))
        #expect(availability.isAvailable && availability.isKnownBuiltIn)
        #expect(availability.resolvedExecutablePath == stubURL.path)
    }

    @Test("cursor-cli falls back to agent binary when cursor-agent is absent")
    func cursorCLIFallsBackToAgentBinary() throws {
        let sandbox = try TemporaryTestDirectory(prefix: "cursor-fallback")
        defer { sandbox.cleanup() }
        let binDir = try sandbox.makeDirectory("bin")
        let fallbackURL = try sandbox.createExecutable(named: "agent", in: binDir)

        let registry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path])
        let grant = DroneAgentGrantContext(controllerID: UUID(), grantedPermissions: .agent, expiresAt: nil)
        let resolved = try registry.resolveCommand(
            harnessName: DroneKnownHarness.cursorCLI.rawValue, variables: ["prompt": "inspect"], grant: grant
        )
        #expect(resolved.executable == fallbackURL.path)
        #expect(resolved.arguments == ["--print", "inspect"])
    }

    @Test("Local harnesses.json overrides built-ins, adds custom harnesses, and rejects unsafe files")
    func localConfigOverridesAndSecurityChecks() throws {
        let sandbox = try TemporaryTestDirectory(prefix: "harness-config")
        defer { sandbox.cleanup() }
        let configDir = try sandbox.makeDirectory("config")
        let customBinDir = try sandbox.makeDirectory("custom-bin")
        let workDir = try sandbox.makeDirectory("work")

        let customClaude = try sandbox.createExecutable(named: "claude-custom", in: customBinDir)
        let customLocal = try sandbox.createExecutable(named: "my-local-agent", in: customBinDir)
        let codexStub = try sandbox.createExecutable(named: "codex", in: customBinDir)

        let configJSON = """
        {
          "schema_version": 1,
          "search_paths": ["\(customBinDir.path)"],
          "resource_caps": {
            "max_concurrent_agent_jobs": 3, "max_agent_duration_seconds": 1800,
            "max_agent_memory_bytes": 2147483648, "max_output_bytes": 8388608
          },
          "harnesses": [
            {
              "name": "claude-code", "binary": "claude-custom",
              "default_command_template": ["--workspace", "{{workspace}}", "--print", "{{prompt}}"],
              "allow_custom_command_template": false,
              "allowed_environment_references": ["ANTHROPIC_API_KEY"],
              "resource_caps": {
                "max_concurrent_agent_jobs": 2, "max_agent_duration_seconds": 900,
                "max_agent_memory_bytes": 4294967296, "max_output_bytes": 4194304
              },
              "enabled": true
            },
            { "name": "grok-build", "binary": "grok", "enabled": false },
            {
              "name": "local-agent", "binary": "my-local-agent",
              "default_command_template": ["run", "--task", "{{prompt}}"], "enabled": true
            }
          ]
        }
        """
        let configURL = DroneAgentHarnessRegistry.defaultConfigURL(in: configDir)
        try Data(configJSON.utf8).write(to: configURL)
        try DroneFileSystem.setMode(0o600, for: configURL)

        let registry = try DroneAgentHarnessRegistry.load(fromConfigDirectory: configDir)
        let grant = DroneAgentGrantContext(controllerID: UUID(), grantedPermissions: .agent, expiresAt: nil)
        let canonicalWorkDir = workDir.standardizedFileURL.resolvingSymlinksInPath().path

        let resolvedClaude = try registry.resolveCommand(
            harnessName: "claude-code", variables: ["prompt": "audit code"], workingDirectory: workDir,
            environmentReferences: ["ANTHROPIC_API_KEY": "anthropic-ref"], grant: grant
        )
        #expect(resolvedClaude.executable == customClaude.path)
        #expect(resolvedClaude.arguments == ["--workspace", canonicalWorkDir, "--print", "audit code"])
        #expect(resolvedClaude.effectiveCaps.maxConcurrentAgentJobs == 2)
        #expect(resolvedClaude.effectiveCaps.maxAgentDurationSeconds == 900)
        #expect(resolvedClaude.effectiveCaps.maxAgentMemoryBytes == 2_147_483_648)
        #expect(resolvedClaude.effectiveCaps.maxOutputBytes == 4_194_304)

        #expect(throws: DroneAgentHarnessError.customCommandTemplateNotAllowed(harness: "claude-code")) {
            _ = try registry.resolveCommand(
                harnessName: "claude-code", commandTemplate: ["--override"], workingDirectory: workDir, grant: grant
            )
        }
        #expect(throws: DroneAgentHarnessError.disallowedEnvironmentReference("OPENAI_API_KEY")) {
            _ = try registry.resolveCommand(
                harnessName: "claude-code", variables: ["prompt": "audit"], workingDirectory: workDir,
                environmentReferences: ["OPENAI_API_KEY": "openai-ref"], grant: grant
            )
        }
        #expect(throws: DroneAgentHarnessError.harnessDisabled("grok-build")) {
            _ = try registry.resolveCommand(harnessName: "grok-build", variables: ["prompt": "test"], grant: grant)
        }

        let resolvedLocal = try registry.resolveCommand(harnessName: "local-agent", variables: ["prompt": "hello"], grant: grant)
        #expect(resolvedLocal.executable == customLocal.path && resolvedLocal.arguments == ["run", "--task", "hello"])
        let resolvedCodex = try registry.resolveCommand(harnessName: "codex", variables: ["prompt": "fix bug"], grant: grant)
        #expect(resolvedCodex.executable == codexStub.path && resolvedCodex.arguments == ["exec", "fix bug"])

        // World-writable and symlinked harnesses.json files are strictly rejected.
        try DroneFileSystem.setMode(0o666, for: configURL)
        #expect(throws: DroneAgentHarnessError.unsafeConfigurationFile) {
            _ = try DroneAgentHarnessRegistry.load(fromConfigDirectory: configDir)
        }
        let symlinkDir = try sandbox.makeDirectory("symlink-config")
        let realTarget = sandbox.url.appendingPathComponent("real-harnesses.json")
        try Data(configJSON.utf8).write(to: realTarget)
        try DroneFileSystem.setMode(0o600, for: realTarget)
        #expect(Darwin.symlink(realTarget.path, DroneAgentHarnessRegistry.defaultConfigURL(in: symlinkDir).path) == 0)
        #expect(throws: DroneAgentHarnessError.unsafeConfigurationFile) {
            _ = try DroneAgentHarnessRegistry.load(fromConfigDirectory: symlinkDir)
        }
    }

    @Test("A 64 KiB prompt reaches stdin byte-for-byte while stdout stays on the PTY")
    func largePromptUsesAnonymousInput() async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "harness-stdin")
        defer { sandbox.cleanup() }
        let bin = try sandbox.makeDirectory("bin")
        _ = try sandbox.createExecutable(named: "claude", content: "#!/bin/sh\n/usr/bin/shasum -a 256\n", in: bin)
        let prompt = "-" + String(repeating: "p", count: 64 * 1024 - 1)
        let registry = try DroneAgentHarnessRegistry(searchPaths: [bin.path])
        let grant = DroneAgentGrantContext(controllerID: UUID(), grantedPermissions: .agent)
        let command = try registry.resolveCommand(harnessName: "claude-code", variables: ["prompt": prompt], grant: grant)
        #expect(command.arguments == ["--print"])
        let bytes = try #require(command.standardInput)
        let input = try DronePromptInput(bytes, keepName: false)
        #expect(!FileManager.default.fileExists(atPath: input.url.path))
        let pty = try DronePTY(executable: command.executable, arguments: command.arguments, environment: ["PATH": "/usr/bin:/bin"],
                               columns: 80, rows: 24, standardInputFD: input.descriptor)
        var output = Data()
        for await chunk in pty.outputStream { output.append(chunk) }
        let digest = SHA256.hash(data: Data(prompt.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(String(decoding: output, as: UTF8.self).contains(digest))
    }

    @Test("Shell metacharacters stay literal argv elements with zero shell execution or recursive expansion")
    func injectionSafetyKeepsMetacharactersLiteralWithoutShellExecution() throws {
        let sandbox = try TemporaryTestDirectory(prefix: "harness-injection")
        defer { sandbox.cleanup() }
        let binDir = try sandbox.makeDirectory("bin")
        let workDir = try sandbox.makeDirectory("work")
        let canaryURL = sandbox.url.appendingPathComponent("injection-canary")
        let argvDumpScript = """
        #!/bin/sh
        printf 'COUNT=%d\\n' "$#"
        for arg in "$@"; do
            printf 'ARG=<%s>\\n' "$arg"
        done
        """
        let stubURL = try sandbox.createExecutable(named: "claude", content: argvDumpScript, in: binDir)

        let registry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path])
        let grant = DroneAgentGrantContext(controllerID: UUID(), grantedPermissions: .agent, expiresAt: nil)
        let adversarialPrompt =
            "; /usr/bin/touch \(canaryURL.path) && $(/usr/bin/touch \(canaryURL.path)) "
                + "`/usr/bin/touch \(canaryURL.path)` | /bin/cat > \(canaryURL.path)\n"
                + "$HOME '{{workspace}}' \"double-quoted\";"

        let resolved = try registry.resolveCommand(
            harnessName: "claude-code", variables: ["prompt": adversarialPrompt],
            workingDirectory: workDir, grant: grant
        )

        #expect(resolved.executable == stubURL.path)
        #expect(resolved.executable != "/bin/sh" && resolved.executable != "/bin/zsh" && resolved.executable != "/bin/bash")
        #expect(resolved.arguments == ["--print", adversarialPrompt])
        #expect(resolved.arguments[1].contains("{{workspace}}"))

        // tmux launch argv uses direct `/usr/bin/env --` execvp and escapes trailing semicolons.
        let target = DroneAgentTmuxTarget(socketName: "blau-test", socketPath: nil, sessionName: "agent-1")
        let tmuxArgs = DroneAgentTmuxRunner.launchArguments(
            target: target, command: resolved, workingDirectory: workDir.path, columns: 120, rows: 40
        )
        let envIndex = try #require(tmuxArgs.firstIndex(of: "/usr/bin/env"))
        #expect(tmuxArgs[envIndex - 1] == "--" && tmuxArgs[envIndex + 1] == "--")
        #expect(tmuxArgs[envIndex + 2] == stubURL.path && tmuxArgs[envIndex + 3] == "--print")
        #expect(tmuxArgs[envIndex + 4] == String(adversarialPrompt.dropLast()) + "\\;")
        #expect(DroneAgentTmuxRunner.escapeTmuxCommandArgument(";") == "\\;")

        // Direct subprocess execution proves metacharacters stay literal and canary is never created.
        let result = try runSubprocess(executable: resolved.executable, arguments: resolved.arguments, workingDirectory: workDir)
        #expect(result.exitCode == 0)
        #expect(!FileManager.default.fileExists(atPath: canaryURL.path))
        let stdout = String(decoding: result.stdout, as: UTF8.self)
        #expect(stdout.contains("COUNT=2\n"))
        #expect(stdout.contains("ARG=<--print>\n"))
        #expect(stdout.contains("ARG=<\(adversarialPrompt)>\n"))
    }
}

// MARK: - §7 Drone Machine State Gate

@Suite("Drone Machine State Gate (§7)")
struct DroneMachineStateGateTests {
    @Test("State gate transitions cleanly through syncing, busy, and draining cycles")
    func stateGateTransitions() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let gate = DroneMachineStateGate(maximumOperations: 1, now: t0)
        #expect(gate.status == .idle && gate.activeJobId == nil && gate.lockedWorkspaceId == nil && gate.isAcceptingWork)

        // idle -> syncing -> idle
        let syncing = try gate.tryBeginSync(workspaceId: "ws-alpha", now: t0.addingTimeInterval(1)).get()
        #expect(syncing.status == .syncing && syncing.lockedWorkspaceId == "ws-alpha" && !syncing.isAcceptingWork)
        #expect(!gate.finishSync(workspaceId: "wrong-ws", now: t0.addingTimeInterval(2)))
        #expect(gate.finishSync(workspaceId: "ws-alpha", now: t0.addingTimeInterval(3)))
        #expect(gate.status == .idle && gate.lockedWorkspaceId == nil && gate.isAcceptingWork)

        // idle -> busy -> idle
        let busy = try gate.tryBeginJob(jobId: "job-42", workspaceId: "ws-alpha", now: t0.addingTimeInterval(4)).get()
        #expect(busy.status == .busy && busy.activeJobId == "job-42" && busy.lockedWorkspaceId == "ws-alpha" && !busy.isAcceptingWork)
        #expect(!gate.finishJob(jobId: "wrong-job", now: t0.addingTimeInterval(5)))
        #expect(gate.finishJob(jobId: "job-42", now: t0.addingTimeInterval(6)))
        #expect(gate.status == .idle && gate.activeJobId == nil && gate.lockedWorkspaceId == nil && gate.isAcceptingWork)

        // idle -> draining -> idle
        let draining = gate.drain(now: t0.addingTimeInterval(7))
        #expect(draining.status == .draining && draining.drainRequested && !draining.isAcceptingWork)
        let resumed = gate.resume(now: t0.addingTimeInterval(8))
        #expect(resumed.status == .idle && !resumed.drainRequested && resumed.isAcceptingWork)

        // Invalid identifiers rejected without mutating state.
        #expect(gate.tryBeginSync(workspaceId: "../escape") == .failure(.invalidIdentifier))
        #expect(gate.tryBeginJob(jobId: "bad job id", workspaceId: "ws-alpha") == .failure(.invalidIdentifier))
        #expect(gate.status == .idle)
    }

    @Test("Single gate blocks both sync and new jobs whenever syncing, busy, or draining")
    func singleGateBlocksCompetingSyncAndJobsInNonIdleStates() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let gate = DroneMachineStateGate(maximumOperations: 1, syncRetryAfterMs: 1_500, jobRetryAfterMs: 4_500, now: t0)

        // While syncing: block competing sync and new job.
        _ = try gate.tryBeginSync(workspaceId: "ws-1", now: t0).get()
        let syncDuringSync = gate.tryBeginSync(workspaceId: "ws-2", now: t0)
        #expect(syncDuringSync == .failure(.workspaceLocked(activeJobId: nil, retryAfterMs: 1_500)))
        #expect(gate.tryBeginJob(jobId: "job-1", workspaceId: "ws-1", now: t0) == .failure(.workspaceLocked(activeJobId: nil, retryAfterMs: 1_500)))
        if case .failure(let error) = syncDuringSync {
            #expect(error.wireErrorCode == "workspace_locked" && error.isRetryable && error.retryAfterMs == 1_500)
        }
        #expect(gate.finishSync(workspaceId: "ws-1", now: t0))

        // While busy: block competing sync and new job, carrying activeJobId.
        _ = try gate.tryBeginJob(jobId: "job-active", workspaceId: "ws-1", now: t0).get()
        #expect(gate.tryBeginSync(workspaceId: "ws-1", now: t0) == .failure(.workspaceLocked(activeJobId: "job-active", retryAfterMs: 4_500)))
        #expect(gate.tryBeginJob(jobId: "job-2", workspaceId: "ws-2", now: t0) == .failure(.workspaceLocked(activeJobId: "job-active", retryAfterMs: 4_500)))
        #expect(gate.finishJob(jobId: "job-active", now: t0))

        // While draining: reject both sync and job with non-retryable draining error.
        _ = gate.drain(now: t0)
        #expect(gate.tryBeginSync(workspaceId: "ws-1", now: t0) == .failure(.draining))
        #expect(gate.tryBeginJob(jobId: "job-3", workspaceId: "ws-1", now: t0) == .failure(.draining))
        #expect(DroneMachineGateError.draining.wireErrorCode == "drone_draining")
        #expect(!DroneMachineGateError.draining.isRetryable && DroneMachineGateError.draining.retryAfterMs == nil)
    }

    @Test("Independent workspaces share slots and drain after every reservation completes")
    func workspaceReservationsAndDrain() throws {
        let gate = DroneMachineStateGate(maximumOperations: 2)
        _ = try gate.tryBeginJob(jobId: "local-build", workspaceId: "api").get()
        _ = try gate.tryBeginSync(workspaceId: "web").get()
        #expect(gate.occupiedWorkspaces == ["api", "web"])
        #expect(!gate.isAcceptingWork)
        #expect(gate.tryBeginSync(workspaceId: "api") == .failure(.workspaceLocked(activeJobId: "local-build", retryAfterMs: 5000)))
        #expect(gate.tryBeginJob(jobId: "third", workspaceId: "cli") == .failure(.workspaceLocked(activeJobId: "local-build", retryAfterMs: 5000)))
        _ = gate.drain()
        #expect(gate.finishJob(jobId: "local-build"))
        #expect(gate.status == .syncing && !gate.isAcceptingWork)
        #expect(gate.tryBeginSync(workspaceId: "api") == .failure(.draining))
        #expect(gate.finishSync(workspaceId: "web"))
        #expect(gate.status == .draining)
    }

    @Test("Drain while busy or syncing finishes active work then atomically enters draining and persists")
    func drainWhileBusyOrSyncingFinishesActiveWorkThenEntersDraining() throws {
        let sandbox = try TemporaryTestDirectory(prefix: "machine-gate-drain")
        defer { sandbox.cleanup() }
        let stateURL = sandbox.url.appendingPathComponent("machine-state.json")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let gate = DroneMachineStateGate(persistenceURL: stateURL, now: t0)

        _ = try gate.tryBeginJob(jobId: "job-in-flight", workspaceId: "ws-main", now: t0).get()
        let duringDrain = gate.drain(now: t0.addingTimeInterval(1))
        #expect(duringDrain.status == .busy && duringDrain.activeJobId == "job-in-flight" && duringDrain.drainRequested && !duringDrain.isAcceptingWork)

        // New work is immediately rejected with `.draining` while the active job continues.
        #expect(gate.tryBeginSync(workspaceId: "ws-main") == .failure(.draining))
        #expect(gate.tryBeginJob(jobId: "job-next", workspaceId: "ws-main") == .failure(.draining))

        // Finishing the active job transitions atomically `.busy -> .draining` (never `.idle`).
        #expect(gate.finishJob(jobId: "job-in-flight", now: t0.addingTimeInterval(5)))
        let afterJob = gate.snapshot()
        #expect(afterJob.status == .draining && afterJob.activeJobId == nil && afterJob.lockedWorkspaceId == nil && afterJob.drainRequested)
        #expect(DroneFileSystem.hasMode(stateURL, mode: 0o600))

        // Persisted drain state survives restart via `restore`.
        let persisted = try #require(try DroneMachineStateGate.readPersistedState(at: stateURL))
        #expect(persisted.status == .draining && persisted.drainRequested)
        let restoredDraining = try DroneMachineStateGate.restore(persistenceURL: stateURL)
        #expect(restoredDraining.status == .draining && restoredDraining.isDrainRequested)

        // Drain requested mid-sync finishes sync then transitions directly to `.draining`.
        _ = gate.resume(now: t0.addingTimeInterval(6))
        _ = try gate.tryBeginSync(workspaceId: "ws-main", now: t0.addingTimeInterval(7)).get()
        let midSyncDrain = gate.drain(now: t0.addingTimeInterval(8))
        #expect(midSyncDrain.status == .syncing && midSyncDrain.drainRequested)
        #expect(gate.finishSync(workspaceId: "ws-main", now: t0.addingTimeInterval(9)))
        #expect(gate.status == .draining)

        // Crash recovery without drain restores cleanly to `.idle` without stale locks.
        _ = gate.resume(now: t0.addingTimeInterval(10))
        _ = try gate.tryBeginJob(jobId: "crashed-job", workspaceId: "ws-main", now: t0.addingTimeInterval(11)).get()
        let restoredIdle = try DroneMachineStateGate.restore(persistenceURL: stateURL)
        #expect(restoredIdle.status == .idle && restoredIdle.activeJobId == nil && !restoredIdle.isDrainRequested)
    }

    @Test("10-second heartbeat snapshot carries status, activeJobId, and wire-compatible JSON")
    func tenSecondHeartbeatSnapshotCarriesStatusAndActiveJobId() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let gate = DroneMachineStateGate(now: t0)
        #expect(DroneMachineStateGate.heartbeatIntervalSeconds == 10)
        #expect(DroneMachineHeartbeatSnapshot.defaultIntervalSeconds == 10)
        #expect(DroneMachineHeartbeatSnapshot.defaultTimeoutSeconds == 30)
        #expect(gate.isHeartbeatDue(now: t0) && gate.nextHeartbeatDelay(now: t0) == 0)

        let idleHB = gate.heartbeatSnapshot(now: t0)
        #expect(idleHB.status == .idle && idleHB.activeJobId == nil && idleHB.intervalSeconds == 10)
        #expect(idleHB.nextHeartbeatAt == t0.addingTimeInterval(10))
        #expect(!gate.isHeartbeatDue(now: t0.addingTimeInterval(4)) && gate.nextHeartbeatDelay(now: t0.addingTimeInterval(4)) == 6)
        #expect(gate.isHeartbeatDue(now: t0.addingTimeInterval(10)) && gate.nextHeartbeatDelay(now: t0.addingTimeInterval(10)) == 0)

        let decodedIdle = try JSONDecoder().decode(DroneHeartbeatBody.self, from: try JSONEncoder().encode(idleHB.wirePayload))
        try decodedIdle.validate()
        #expect(decodedIdle == DroneHeartbeatBody(status: .idle, activeJobId: nil))

        _ = try gate.tryBeginJob(jobId: "job-heartbeat-99", workspaceId: "ws-hb", now: t0.addingTimeInterval(10)).get()
        let busyHB = gate.heartbeatSnapshot(now: t0.addingTimeInterval(10))
        #expect(busyHB.status == .busy && busyHB.activeJobId == "job-heartbeat-99" && busyHB.lockedWorkspaceId == "ws-hb")
        #expect(busyHB.nextHeartbeatAt == t0.addingTimeInterval(20))

        let decodedBusy = try JSONDecoder().decode(DroneHeartbeatBody.self, from: try JSONEncoder().encode(busyHB.wirePayload))
        try decodedBusy.validate()
        #expect(decodedBusy == DroneHeartbeatBody(status: .busy, activeJobId: "job-heartbeat-99"))

        let envelope = DroneEnvelope(kind: .heartbeat, body: .heartbeat(decodedBusy))
        #expect(try DroneProtocolCodec.decode(try DroneProtocolCodec.encode(envelope)) == envelope)
    }
}

// MARK: - Smoke #6: Detached Agent Job, Disconnect/Reconnect Resume & Secret Scrubbing

@Suite("Smoke #6: Detached Agent Job & Scrollback Resume (§4/§6)")
struct DroneDetachedAgentSmokeTests {
    @Test("Smoke #6: Detached agent job with Keychain-resolved env token survives disconnect, resumes from offset, and scrubs secret lines")
    func detachedAgentJobSurvivesDisconnectResumesScrollbackAndScrubsSecrets() async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "smoke6-detached-agent")
        defer { sandbox.cleanup() }
        let binDir = try sandbox.makeDirectory("bin")
        let workDir = try sandbox.makeDirectory("work")
        let secretToken = "sk-ant-smoke6-secret-token-7f9a3c"

        // Store and resolve token via DroneKeychainSecretStore; verify index on disk never stores plaintext.
        let secretIndexURL = sandbox.url.appendingPathComponent("state/secret-refs.json")
        let secretStore = DroneKeychainSecretStore(
            indexFileURL: secretIndexURL,
            broker: FakeKeychainSecretBroker()
        )
        let verification = try secretStore.addSecret(
            name: "anthropic-smoke6", value: secretToken, verifyRoundTrip: true
        )
        #expect(verification.verified && verification.accessPolicy == DroneKeychainAccessPolicy().policyLabel)
        #expect(DroneFileSystem.hasMode(secretIndexURL, mode: 0o600))
        let indexContents = try String(contentsOf: secretIndexURL, encoding: .utf8)
        #expect(indexContents.contains("anthropic-smoke6") && !indexContents.contains(secretToken))

        let resolvedSecrets = try secretStore.resolveEnvironment(references: ["ANTHROPIC_API_KEY": "anthropic-smoke6"])
        #expect(resolvedSecrets.environment == ["ANTHROPIC_API_KEY": secretToken])
        #expect(resolvedSecrets.secretValues == [secretToken])
        #expect(String(describing: resolvedSecrets) == "<redacted>")

        // Stub agent harness runs detached across disconnect and prints raw + Base64 secret lines.
        let harnessScript = """
        #!/bin/sh
        printf 'phase1: boot ok\\n'
        printf 'debug: leaked-raw=%s\\n' "$ANTHROPIC_API_KEY"
        : > .phase1-ready
        ticks=0
        while [ ! -f .continue-phase2 ] && [ "$ticks" -lt 250 ]; do
            /bin/sleep 0.02
            ticks=$((ticks + 1))
        done
        printf 'phase2: resumed after disconnect\\n'
        encoded=$(printf '%s' "$ANTHROPIC_API_KEY" | /usr/bin/base64)
        printf 'debug: leaked-b64=%s\\n' "$encoded"
        printf 'debug: leaked-ansi=\\033[31m%s\\033[0m\\n' "$ANTHROPIC_API_KEY"
        printf 'phase2: completed ok\\n'
        """
        _ = try sandbox.createExecutable(named: "claude", content: harnessScript, in: binDir)

        let scrubber = DroneSecretScrubber(secretValues: resolvedSecrets.secretValues, mode: .stripLine)
        let registry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path])
        let quotaGate = try DroneAgentQuotaGate()
        let tmuxStub = DetachedProcessTmuxStub()
        let manager = try DroneAgentSessionManager(
            registry: registry, quotaGate: quotaGate, tmux: tmuxStub,
            outputScrubber: { data in scrubber.scrubData(data) }
        )

        let controllerID = UUID()
        let grant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: .agent, expiresAt: nil)
        let request = DroneAgentLaunchRequest(
            jobId: "smoke6-agent-job", workspaceId: "ws-smoke6", workingDirectory: workDir,
            harnessName: "claude-code", templateVariables: ["prompt": "run detached task"],
            environmentReferences: ["ANTHROPIC_API_KEY": "anthropic-smoke6"]
        )
        let launched = try await manager.launch(request, grant: grant, resolvedSecrets: resolvedSecrets.environment)
        #expect(launched.state == .running)
        #expect(try #require(tmuxStub.launchEnvironment(for: launched.tmuxTarget.sessionName))["ANTHROPIC_API_KEY"] == secretToken)

        // Read initial scrollback before disconnect; verify raw secret line is scrubbed.
        try await waitUntil(timeoutSeconds: 10) {
            FileManager.default.fileExists(atPath: workDir.appendingPathComponent(".phase1-ready").path)
        }
        var phase1Read: DroneAgentScrollbackReadResult?
        try await waitUntil(timeoutSeconds: 10) {
            let result = try await manager.refreshAndReadScrollback(
                jobId: "smoke6-agent-job", controllerID: controllerID, grant: grant, afterByteOffset: 0
            )
            if !result.chunk.data.isEmpty { phase1Read = result; return true }
            return false
        }
        let beforeDisconnect = try #require(phase1Read)
        let phase1Text = String(decoding: beforeDisconnect.chunk.data, as: UTF8.self)
        #expect(phase1Text == "phase1: boot ok\n")
        #expect(!phase1Text.contains(secretToken) && scrubber.assertNoSecretsInLog(phase1Text))
        #expect(beforeDisconnect.snapshot.state == .running)
        let savedByteOffset = beforeDisconnect.chunk.nextByteOffset
        let savedLineOffset = beforeDisconnect.chunk.nextLineOffset

        // Simulate disconnect: detached process keeps running and completes phase 2.
        try Data("go\n".utf8).write(to: workDir.appendingPathComponent(".continue-phase2"))
        // The stub reports exit only after its reader drains the pipe and
        // reaps the child. Parallel simulator boots can delay that callback.
        try await waitUntil(timeoutSeconds: 30) {
            tmuxStub.hasExited(sessionName: launched.tmuxTarget.sessionName)
        }

        // Simulate reconnect: resume strictly from `savedByteOffset` (no duplicate phase 1 bytes, secrets scrubbed).
        let afterReconnect = try await manager.refreshAndReadScrollback(
            jobId: "smoke6-agent-job", controllerID: controllerID, grant: grant, afterByteOffset: savedByteOffset
        )
        let resumedText = String(decoding: afterReconnect.chunk.data, as: UTF8.self)
        #expect(afterReconnect.chunk.startByteOffset == savedByteOffset && afterReconnect.chunk.isFinal)
        #expect(afterReconnect.snapshot.state == .exited && afterReconnect.snapshot.exitCode == 0)
        #expect(!resumedText.contains("phase1: boot ok"))
        #expect(resumedText == "phase2: resumed after disconnect\nphase2: completed ok\n")
        #expect(!resumedText.contains(secretToken) && !resumedText.contains("leaked-raw") && !resumedText.contains("leaked-b64"))
        #expect(scrubber.assertNoSecretsInLog(resumedText))

        let lineResumed = try await manager.refreshAndReadScrollback(
            jobId: "smoke6-agent-job", controllerID: controllerID, grant: grant, afterLineOffset: savedLineOffset
        )
        #expect(String(decoding: lineResumed.chunk.data, as: UTF8.self) == resumedText)

        #expect(!tmuxStub.controlEnvironmentsContain(key: "ANTHROPIC_API_KEY"))
        #expect(await quotaGate.usageSnapshot().activeJobCount == 0)
        try await manager.close(jobId: "smoke6-agent-job", controllerID: controllerID)
    }

    @Test("DroneJobEngine scrubs Keychain-resolved secret lines from job events and persisted store")
    func jobEngineScrubsResolvedSecretsFromEventsAndDisk() async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "smoke6-job-engine")
        defer { sandbox.cleanup() }
        let workspaceDir = try sandbox.makeDirectory("workspace")
        let stateURL = sandbox.url.appendingPathComponent("jobs.json")
        let secretToken = "sk-engine-smoke6-secret-908172"
        let secretStore = DroneKeychainSecretStore(
            indexFileURL: sandbox.url.appendingPathComponent("secret-refs.json"),
            broker: FakeKeychainSecretBroker()
        )
        try secretStore.addSecret(name: "engine-token", value: secretToken)

        let workspaceID = UUID()
        let controllerID = UUID()
        let engine = try DroneJobEngine(
            stateURL: stateURL, workspaces: try DroneWorkspaceRegistry(workspaces: [workspaceID: workspaceDir]),
            secretLookup: { refName in try secretStore.readSecret(name: refName) }
        )
        let created = try engine.createJob(DroneJobCreate(
            controllerID: controllerID, idempotencyKey: "smoke6-scrub-job-0001",
            request: DroneJobRequest(
                workspaceID: workspaceID,
                operation: .process(DroneProcessOperation(
                    executablePath: "/bin/sh",
                    arguments: ["-c", "printf 'start-ok\\nsecret=%s\\nfinish-ok\\n' \"$ANTHROPIC_API_KEY\""]
                )),
                environmentReferences: ["ANTHROPIC_API_KEY": "engine-token"]
            )
        ))
        let completed = try await waitForTerminalJob(id: created.id, controllerID: controllerID, engine: engine)
        #expect(completed.state == .completed)

        let page = try engine.events(id: created.id, controllerID: controllerID, afterSequence: 0)
        let outputText = page.events.compactMap { event -> String? in
            guard case .output(let chunk) = event.payload else { return nil }
            return String(decoding: chunk.data, as: UTF8.self)
        }.joined()
        #expect(outputText == "start-ok\nfinish-ok\n" && !outputText.contains(secretToken))

        // Verify every persisted job record file on disk contains zero bytes of the secret.
        let persistedFiles = collectRegularFiles(under: stateURL)
        #expect(!persistedFiles.isEmpty)
        for fileURL in persistedFiles {
            #expect(DroneSecretScrubber.assertNoSecretsInSerializedPayload(
                try Data(contentsOf: fileURL), secretValues: [secretToken]
            ))
        }
        _ = await engine.shutdown(timeout: 5)
    }
}

// MARK: - §8 Harvest Packaging, Cleanup & Adversarial Rejection

@Suite("Smoke #7: Harvest Packaging, Cleanup & Adversarial Rejection (§8)")
struct DroneHarvestTests {
    @Test("Smoke #7: Harvest spec with literal paths and globs tars matching files on job completion")
    func harvestSpecWithLiteralsAndGlobsProducesReadableTarOnJobCompletion() async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "smoke7-harvest")
        defer { sandbox.cleanup() }
        let workspaceDir = try sandbox.makeDirectory("workspace")
        let stagingRoot = sandbox.url.appendingPathComponent("harvest-staging", isDirectory: true)
        let extractDir = try sandbox.makeDirectory("extracted")
        let workspaceID = UUID()
        let controllerID = UUID()

        let harvestManager = DroneHarvestManager(stagingRoot: stagingRoot)
        let engine = try DroneJobEngine(
            stateURL: sandbox.url.appendingPathComponent("jobs.json"),
            workspaces: try DroneWorkspaceRegistry(workspaces: [workspaceID: workspaceDir]),
            harvestManager: harvestManager
        )
        let generatorScript = """
        /bin/mkdir -p dist/nested/deep
        printf '{"status":"ok","smoke":7}\\n' > report.json
        printf 'top-level-dist\\n' > dist/top.txt
        printf 'deep-nested-dist\\n' > dist/nested/deep/output.txt
        printf 'binary-ignored\\n' > dist/nested/ignored.bin
        printf 'ephemeral-scratch\\n' > scratch.tmp
        """
        let created = try engine.createJob(DroneJobCreate(
            controllerID: controllerID, idempotencyKey: "smoke7-harvest-job-0001",
            request: DroneJobRequest(
                workspaceID: workspaceID,
                operation: .process(DroneProcessOperation(executablePath: "/bin/sh", arguments: ["-c", generatorScript])),
                harvest: DroneHarvestSpec(patterns: ["dist/**/*.txt", "report.json"])
            )
        ))
        let finished = try await waitForTerminalJob(id: created.id, controllerID: controllerID, engine: engine)
        #expect(finished.state == .completed)

        let artifact = try #require(finished.harvestArtifact)
        #expect(artifact.workspaceId == workspaceID.uuidString && artifact.jobId == created.id.rawValue.uuidString)
        #expect(artifact.archivePath == ".drone-harvest/\(workspaceID.uuidString)/\(created.id.rawValue.uuidString)/harvest.tar")
        #expect(artifact.includedPaths == ["dist/nested/deep/output.txt", "dist/top.txt", "report.json"])
        #expect(artifact.byteCount > 0)
        let expectedSHA = try #require(artifact.sha256)
        #expect(expectedSHA.count == 64)

        // Chunked read reassembles exact archive matching SHA-256.
        var reassembled = Data()
        var offset: UInt64 = 0
        while true {
            let chunk = try await harvestManager.readArchive(relativePath: artifact.archivePath, offset: offset, maxBytes: 1_024)
            reassembled.append(chunk.data)
            offset += UInt64(chunk.data.count)
            if !chunk.truncated { break }
        }
        #expect(reassembled.count == artifact.byteCount)
        #expect(DroneGitBundleSyncValidation.sha256Hex(reassembled) == expectedSHA)

        // Authorized toolRead succeeds; foreign workspace lease is rejected.
        let toolEngine = DroneJobToolEngine(jobs: engine, harvestManager: harvestManager)
        let now = Date().timeIntervalSince1970
        let authLease = DroneToolLease(
            id: UUID(), controllerID: controllerID, droneID: UUID(),
            jobID: DroneJobID(), workspaceID: workspaceID, expiresAt: now + 300
        )
        let toolRead = try await toolEngine.read(
            DroneToolReadRequest(path: artifact.archivePath, maxBytes: DroneLimits.maxToolReadBytes),
            context: DroneToolRequestContext(lease: authLease, requestID: UUID(), idempotencyKey: "smoke7-tool-read-ok-0001")
        )
        #expect(toolRead.data == reassembled && !toolRead.truncated)

        let foreignLease = DroneToolLease(
            id: UUID(), controllerID: controllerID, droneID: UUID(),
            jobID: DroneJobID(), workspaceID: UUID(), expiresAt: now + 300
        )
        await #expect(throws: DroneProtocolError.unauthorized) {
            _ = try await toolEngine.read(
                DroneToolReadRequest(path: artifact.archivePath, maxBytes: 4_096),
                context: DroneToolRequestContext(lease: foreignLease, requestID: UUID(), idempotencyKey: "smoke7-tool-read-bad-001")
            )
        }

        // Extract staged tar archive with `/usr/bin/tar` and verify exact generated contents.
        let tarFile = sandbox.url.appendingPathComponent("downloaded-harvest.tar")
        try reassembled.write(to: tarFile)
        let tarList = try runSubprocess(executable: "/usr/bin/tar", arguments: ["-tf", tarFile.path])
        #expect(tarList.exitCode == 0)
        let entries = String(decoding: tarList.stdout, as: UTF8.self).split(separator: "\n").map(String.init).sorted()
        #expect(entries == ["dist/nested/deep/output.txt", "dist/top.txt", "report.json"])

        let tarExtract = try runSubprocess(executable: "/usr/bin/tar", arguments: ["-xf", tarFile.path, "-C", extractDir.path])
        #expect(tarExtract.exitCode == 0)
        #expect(try String(contentsOf: extractDir.appendingPathComponent("report.json"), encoding: .utf8) == "{\"status\":\"ok\",\"smoke\":7}\n")
        #expect(try String(contentsOf: extractDir.appendingPathComponent("dist/top.txt"), encoding: .utf8) == "top-level-dist\n")
        #expect(try String(contentsOf: extractDir.appendingPathComponent("dist/nested/deep/output.txt"), encoding: .utf8) == "deep-nested-dist\n")
        #expect(!FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("dist/nested/ignored.bin").path))
        #expect(!FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("scratch.tmp").path))
        _ = await engine.shutdown(timeout: 5)
    }

    @Test("Harvest default discard and cleanup purge unharvested output and staged tar archives cleanly")
    func harvestDefaultDiscardAndCleanupPurgeStagedArchivesAndWorkspaceOutput() async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "harvest-cleanup")
        defer { sandbox.cleanup() }

        #expect(DroneHarvestSpec(patterns: ["report.json"]).discardUnharvested)
        #expect(try JSONDecoder().decode(DroneHarvestSpec.self, from: Data("{\"patterns\":[\"report.json\"]}".utf8)).discardUnharvested)

        let stagingRoot = sandbox.url.appendingPathComponent("staging", isDirectory: true)
        let manager = DroneHarvestManager(stagingRoot: stagingRoot)
        let workDir = try sandbox.makeDirectory("work")
        try Data("ephemeral\n".utf8).write(to: workDir.appendingPathComponent("report.json"))
        try Data("retain-me\n".utf8).write(to: workDir.appendingPathComponent("keep.txt"))

        let defaultArtifact = try await manager.harvest(
            workspaceRoot: workDir, workspaceId: "ws-cleanup", jobId: "job-default",
            spec: DroneHarvestSpec(patterns: ["report.json"])
        )
        let retainedArtifact = try await manager.harvest(
            workspaceRoot: workDir, workspaceId: "ws-cleanup", jobId: "job-retain",
            spec: DroneHarvestSpec(patterns: ["keep.txt"], discardUnharvested: false)
        )
        let orphanDir = stagingRoot.appendingPathComponent("ws-cleanup/job-orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: orphanDir.appendingPathComponent("harvest.tar"))

        #expect(try await manager.discardUnharvested(workspaceId: "ws-cleanup") == 2)
        #expect(try await manager.artifact(workspaceId: "ws-cleanup", jobId: "job-default") == nil)
        #expect(!FileManager.default.fileExists(atPath: orphanDir.path))
        await #expect(throws: DroneHarvestError.archiveNotFound) {
            _ = try await manager.readArchive(relativePath: defaultArtifact.archivePath)
        }
        #expect(try await manager.artifact(workspaceId: "ws-cleanup", jobId: "job-retain") == retainedArtifact)
        try await manager.purgeJobArtifact(workspaceId: "ws-cleanup", jobId: "job-retain")
        #expect(try await manager.artifacts(forWorkspace: "ws-cleanup").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: stagingRoot.appendingPathComponent("ws-cleanup").path))

        // Full workspace purge removes both default and retained archives.
        _ = try await manager.harvest(
            workspaceRoot: workDir, workspaceId: "ws-purge", jobId: "job-a",
            spec: DroneHarvestSpec(patterns: ["report.json"], discardUnharvested: true)
        )
        _ = try await manager.harvest(
            workspaceRoot: workDir, workspaceId: "ws-purge", jobId: "job-b",
            spec: DroneHarvestSpec(patterns: ["keep.txt"], discardUnharvested: false)
        )
        #expect(try await manager.purgeHarvestArtifacts(workspaceId: "ws-purge") == 2)
        #expect(try await manager.artifacts(forWorkspace: "ws-purge").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: stagingRoot.appendingPathComponent("ws-purge").path))

        // End-to-end §8 sync cleanup wipes unharvested workspace files AND staged tar archives.
        let repoDir = try sandbox.makeDirectory("pilot-repo")
        try runGit(["init", "--quiet", "-b", "main"], in: repoDir)
        try runGit(["config", "user.name", "Harvest Test"], in: repoDir)
        try runGit(["config", "user.email", "harvest@example.invalid"], in: repoDir)
        try Data("v1\n".utf8).write(to: repoDir.appendingPathComponent("tracked.txt"))
        try runGit(["add", "."], in: repoDir)
        try runGit(["commit", "-qm", "initial"], in: repoDir)

        let syncEngine = try DroneWorkspaceSyncEngine(
            workspacesRoot: sandbox.url.appendingPathComponent("synced-workspaces", isDirectory: true),
            lockGate: DroneMachineLockGate()
        )
        let jobEngine = try DroneJobEngine(
            stateURL: sandbox.url.appendingPathComponent("sync-jobs.json"),
            workspaces: try DroneWorkspaceRegistry(workspaces: [:]), harvestManager: manager
        )
        let toolEngine = DroneJobToolEngine(jobs: jobEngine, syncEngine: syncEngine, harvestManager: manager)
        let lease = DroneToolLease(
            id: UUID(), controllerID: UUID(), droneID: UUID(),
            jobID: DroneJobID(), workspaceID: UUID(), expiresAt: Date().timeIntervalSince1970 + 300
        )
        let builder = DroneGitBundleBuilder()
        guard case .sync(let initialPlan) = try builder.buildSyncPlan(
            repoURL: repoDir, workspaceId: "ws-sync-clean", compression: .none
        ) else {
            Issue.record("Expected initial full git bundle sync plan")
            return
        }
        let firstSync = try await toolEngine.sync(
            initialPlan.makeSyncRequest(),
            context: DroneToolRequestContext(lease: lease, requestID: UUID(), idempotencyKey: "harvest-sync-first-0001")
        )
        try builder.recordAckedSync(repoURL: repoDir, workspaceId: "ws-sync-clean", tip: firstSync.tip)

        let synced = try await syncEngine.requireSynced(workspaceId: "ws-sync-clean")
        let unharvestedFile = synced.worktreeURL.appendingPathComponent("unharvested-junk.tmp")
        let harvestedFile = synced.worktreeURL.appendingPathComponent("output.txt")
        try Data("discard-me\n".utf8).write(to: unharvestedFile)
        try Data("harvest-me\n".utf8).write(to: harvestedFile)
        let stagedArtifact = try await manager.harvest(
            workspaceRoot: synced.worktreeURL, workspaceId: "ws-sync-clean", jobId: "job-before-sync",
            spec: DroneHarvestSpec(patterns: ["output.txt"])
        )

        try Data("v2\n".utf8).write(to: repoDir.appendingPathComponent("tracked.txt"))
        try runGit(["commit", "-qam", "second"], in: repoDir)
        guard case .sync(let deltaPlan) = try builder.buildSyncPlan(
            repoURL: repoDir, workspaceId: "ws-sync-clean", compression: .none
        ) else {
            Issue.record("Expected delta git bundle sync plan")
            return
        }
        _ = try await toolEngine.sync(
            deltaPlan.makeSyncRequest(),
            context: DroneToolRequestContext(lease: lease, requestID: UUID(), idempotencyKey: "harvest-sync-second-001")
        )

        #expect(!FileManager.default.fileExists(atPath: unharvestedFile.path))
        #expect(!FileManager.default.fileExists(atPath: harvestedFile.path))
        #expect(try await manager.artifact(workspaceId: "ws-sync-clean", jobId: "job-before-sync") == nil)
        await #expect(throws: DroneHarvestError.archiveNotFound) {
            _ = try await manager.readArchive(relativePath: stagedArtifact.archivePath)
        }
        _ = await jobEngine.shutdown(timeout: 5)
    }

    static let adversarialPatterns: [String] = [
        "../secret.txt", "dist/../../secret.txt", "..", "./report.json",
        "/etc/passwd", "/tmp/outside.txt", "~/secret.txt",
        "dist\\secret.txt", "dist//report.json", "report\0.json", "dist/***/*.txt",
    ]

    @Test("Adversarial harvest patterns reject traversal, absolute paths, and malformed globs", arguments: adversarialPatterns)
    func adversarialHarvestPatternsAreStrictlyRejected(_ pattern: String) async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "harvest-bad-pattern")
        defer { sandbox.cleanup() }
        let workDir = try sandbox.makeDirectory("work")
        let stagingRoot = sandbox.url.appendingPathComponent("staging", isDirectory: true)
        let manager = DroneHarvestManager(stagingRoot: stagingRoot)
        let spec = DroneHarvestSpec(patterns: [pattern])

        #expect(throws: DroneHarvestError.invalidPattern(pattern)) {
            try DroneHarvestManager.validatePattern(pattern)
        }
        await #expect(throws: DroneHarvestError.invalidPattern(pattern)) {
            _ = try await manager.harvest(workspaceRoot: workDir, workspaceId: "ws-adv", jobId: "job-pat", spec: spec)
        }
        #expect(!FileManager.default.fileExists(atPath: stagingRoot.path))
        if pattern == "../secret.txt" || pattern == "/etc/passwd" {
            #expect(throws: DroneProtocolError.unauthorized) {
                try DroneToolValidation.validate(harvest: spec)
            }
        }
    }

    @Test("Adversarial empty, duplicate, excessive-wildcard specs and traversal archive reads are rejected")
    func adversarialHarvestEdgeSpecsAndArchivePathsAreRejected() async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "harvest-edge-specs")
        defer { sandbox.cleanup() }
        let stagingRoot = sandbox.url.appendingPathComponent("staging", isDirectory: true)
        let manager = DroneHarvestManager(stagingRoot: stagingRoot)

        #expect(throws: DroneHarvestError.invalidPattern("")) {
            try DroneHarvestManager.validateSpec(DroneHarvestSpec(patterns: []))
        }
        #expect(throws: DroneHarvestError.invalidPattern("a.txt")) {
            try DroneHarvestManager.validateSpec(DroneHarvestSpec(patterns: ["a.txt", "a.txt"]))
        }
        let manyWildcards = String(repeating: "*?", count: 10)
        #expect(throws: DroneHarvestError.invalidPattern(manyWildcards)) {
            try DroneHarvestManager.validatePattern(manyWildcards)
        }
        await #expect(throws: DroneHarvestError.invalidArchivePath) {
            _ = try await manager.resolveArchiveURL(forRelativePath: "/etc/passwd")
        }
        await #expect(throws: DroneHarvestError.invalidArchivePath) {
            _ = try await manager.resolveArchiveURL(forRelativePath: ".drone-harvest/ws/../other/harvest.tar")
        }
        await #expect(throws: DroneProtocolError.unauthorized) {
            _ = try await manager.readArchive(relativePath: ".drone-harvest/../etc/passwd")
        }
        #expect(!FileManager.default.fileExists(atPath: stagingRoot.path))
    }

    @Test("Symlinks escaping workspace root are strictly rejected across literal, glob, directory, chained, and cyclic links")
    func symlinksEscapingWorkspaceRootAreStrictlyRejected() async throws {
        let sandbox = try TemporaryTestDirectory(prefix: "harvest-symlink-escape")
        defer { sandbox.cleanup() }
        let outsideDir = try sandbox.makeDirectory("outside")
        let outsideSecret = outsideDir.appendingPathComponent("secret.txt")
        try Data("OUTSIDE_SECRET\n".utf8).write(to: outsideSecret)
        let outsideNested = try sandbox.makeDirectory("outside/nested-dir")
        try Data("OUTSIDE_NESTED\n".utf8).write(to: outsideNested.appendingPathComponent("leak.txt"))

        let workDir = try sandbox.makeDirectory("workspace")
        let distDir = try sandbox.makeDirectory("workspace/dist")
        let stagingRoot = sandbox.url.appendingPathComponent("staging", isDirectory: true)
        let manager = DroneHarvestManager(stagingRoot: stagingRoot)

        func expectSymlinkEscape(_ pattern: String, jobId: String, expectedPath: String) async {
            await #expect(throws: DroneHarvestError.symlinkEscape(expectedPath)) {
                _ = try await manager.harvest(
                    workspaceRoot: workDir, workspaceId: "ws-sym", jobId: jobId,
                    spec: DroneHarvestSpec(patterns: [pattern])
                )
            }
        }

        // 1. Relative and 2. absolute file symlinks escaping workspace.
        #expect(Darwin.symlink("../outside/secret.txt", workDir.appendingPathComponent("rel-escape.txt").path) == 0)
        await expectSymlinkEscape("rel-escape.txt", jobId: "job-rel", expectedPath: "rel-escape.txt")
        #expect(Darwin.symlink(outsideSecret.path, workDir.appendingPathComponent("abs-escape.txt").path) == 0)
        await expectSymlinkEscape("abs-escape.txt", jobId: "job-abs", expectedPath: "abs-escape.txt")

        // 3. Glob matching an escaping file symlink.
        let globEscape = distDir.appendingPathComponent("leak.txt")
        #expect(Darwin.symlink("../../outside/secret.txt", globEscape.path) == 0)
        await expectSymlinkEscape("dist/**/*.txt", jobId: "job-glob", expectedPath: "dist/leak.txt")
        try FileManager.default.removeItem(at: globEscape)

        // 4. Escaping directory symlink matched via glob and literal path.
        #expect(Darwin.symlink("../../outside/nested-dir", distDir.appendingPathComponent("linked-dir").path) == 0)
        await expectSymlinkEscape("dist/**/*.txt", jobId: "job-dir-glob", expectedPath: "dist/linked-dir")
        await expectSymlinkEscape("dist/linked-dir/leak.txt", jobId: "job-dir-lit", expectedPath: "dist/linked-dir")

        // 5. Multi-hop chained symlink escaping workspace.
        #expect(Darwin.symlink("../outside/secret.txt", workDir.appendingPathComponent("hop2.txt").path) == 0)
        #expect(Darwin.symlink("hop2.txt", workDir.appendingPathComponent("hop1.txt").path) == 0)
        await expectSymlinkEscape("hop1.txt", jobId: "job-chain", expectedPath: "hop1.txt")

        // 6. Cyclic symlink loop.
        #expect(Darwin.symlink("loop-b.txt", workDir.appendingPathComponent("loop-a.txt").path) == 0)
        #expect(Darwin.symlink("loop-a.txt", workDir.appendingPathComponent("loop-b.txt").path) == 0)
        await expectSymlinkEscape("loop-a.txt", jobId: "job-loop", expectedPath: "loop-a.txt")
        #expect(try await manager.artifacts(forWorkspace: "ws-sym").isEmpty)

        // 7. Job engine marks job `.failed` with `.harvestFailed` and no artifact on symlink escape.
        let workspaceID = UUID()
        let controllerID = UUID()
        let engine = try DroneJobEngine(
            stateURL: sandbox.url.appendingPathComponent("jobs.json"),
            workspaces: try DroneWorkspaceRegistry(workspaces: [workspaceID: workDir]),
            harvestManager: manager
        )
        let job = try engine.createJob(DroneJobCreate(
            controllerID: controllerID, idempotencyKey: "harvest-symlink-fail-001",
            request: DroneJobRequest(
                workspaceID: workspaceID,
                operation: .process(DroneProcessOperation(executablePath: "/usr/bin/true")),
                harvest: DroneHarvestSpec(patterns: ["rel-escape.txt"])
            )
        ))
        let failed = try await waitForTerminalJob(id: job.id, controllerID: controllerID, engine: engine)
        #expect(failed.state == .failed && failed.failure?.code == .harvestFailed && failed.harvestArtifact == nil)
        _ = await engine.shutdown(timeout: 5)
    }
}

// MARK: - Test Support Helpers

private struct TemporaryTestDirectory {
    let url: URL

    init(prefix: String) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try DroneFileSystem.setMode(0o700, for: dir)
        url = dir
    }

    func makeDirectory(_ relativePath: String) throws -> URL {
        let dir = url.appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try DroneFileSystem.setMode(0o700, for: dir)
        return dir
    }

    @discardableResult
    func createExecutable(named name: String, content: String = "#!/bin/sh\nexit 0\n", in directory: URL) throws -> URL {
        let fileURL = directory.appendingPathComponent(name)
        try Data(content.utf8).write(to: fileURL)
        try DroneFileSystem.setMode(0o700, for: fileURL)
        return fileURL
    }

    func cleanup() { try? FileManager.default.removeItem(at: url) }
}

private final class ControllableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval
    init(initial: TimeInterval) { current = initial }
    var timestamp: TimeInterval { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current += seconds } }
}

private final class FakeKeychainSecretBroker: DroneKeychainSecretBrokering, @unchecked Sendable {
    private struct Key: Hashable { let service: String; let account: String }
    private let lock = NSLock()
    private var items: [Key: Data] = [:]

    func setSecret(_ secretData: Data, service: String, account: String, accessPolicy _: DroneKeychainAccessPolicy) throws {
        lock.withLock { items[Key(service: service, account: account)] = secretData }
    }

    func readSecret(service: String, account: String, accessPolicy _: DroneKeychainAccessPolicy) throws -> Data {
        guard let found = lock.withLock({ items[Key(service: service, account: account)] }) else {
            throw DroneKeychainSecretError.secretNotFound(name: account)
        }
        return found
    }

    func deleteSecret(service: String, account: String, accessPolicy _: DroneKeychainAccessPolicy) throws {
        lock.withLock { _ = items.removeValue(forKey: Key(service: service, account: account)) }
    }
}

private final class RecordingTmuxStub: DroneAgentTmuxControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var launched: [String] = []
    var launchCount: Int { lock.withLock { launched.count } }

    func launchDetached(
        target: DroneAgentTmuxTarget, command: DroneResolvedAgentCommand, workingDirectory: String,
        columns: UInt16, rows: UInt16, environment: [String: String], historyLimit: Int
    ) throws { lock.withLock { launched.append(target.sessionName) } }

    func paneStatus(target: DroneAgentTmuxTarget, environment: [String: String]) throws -> DroneAgentTmuxPaneStatus {
        DroneAgentTmuxPaneStatus(isRunning: true, exitCode: nil, panePID: 4242, currentCommand: "claude")
    }

    func captureScrollback(
        target: DroneAgentTmuxTarget, environment: [String: String], preserveEscapeSequences: Bool, outputLimit: Int
    ) throws -> Data { Data() }

    func sendInput(_ data: Data, target: DroneAgentTmuxTarget, environment: [String: String]) throws {}
    func interrupt(target: DroneAgentTmuxTarget, environment: [String: String]) throws {}
    func terminate(target: DroneAgentTmuxTarget, environment: [String: String]) throws {}
}

/// Real-subprocess detached session backend conforming to `DroneAgentTmuxControlling`
/// without requiring Unix socket bind permissions in sandboxed test environments.
private final class DetachedProcessTmuxStub: DroneAgentTmuxControlling, @unchecked Sendable {
    private final class SessionState {
        let process: Process
        let stdinHandle: FileHandle
        let executableName: String
        let launchEnvironment: [String: String]
        var output = Data()
        var isRunning = true
        var exitCode: Int32?

        init(process: Process, stdinHandle: FileHandle, executableName: String, launchEnvironment: [String: String]) {
            self.process = process
            self.stdinHandle = stdinHandle
            self.executableName = executableName
            self.launchEnvironment = launchEnvironment
        }
    }

    private let lock = NSLock()
    private var sessions: [String: SessionState] = [:]
    private var observedControlEnvironments: [[String: String]] = []

    func launchEnvironment(for sessionName: String) -> [String: String]? { lock.withLock { sessions[sessionName]?.launchEnvironment } }
    func hasExited(sessionName: String) -> Bool { lock.withLock { sessions[sessionName]?.isRunning == false } }
    func controlEnvironmentsContain(key: String) -> Bool { lock.withLock { observedControlEnvironments.contains { $0[key] != nil } } }

    func launchDetached(
        target: DroneAgentTmuxTarget, command: DroneResolvedAgentCommand, workingDirectory: String,
        columns: UInt16, rows: UInt16, environment: [String: String], historyLimit: Int
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        process.environment = environment
        let outputPipe = Pipe()
        let inputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        process.standardInput = inputPipe
        // waitUntilExit() on a background queue can miss the exit and never return.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1) }
        try? outputPipe.fileHandleForWriting.close()

        let state = SessionState(
            process: process, stdinHandle: inputPipe.fileHandleForWriting,
            executableName: URL(fileURLWithPath: command.executable).lastPathComponent,
            launchEnvironment: environment
        )
        lock.withLock { sessions[target.sessionName] = state }

        let readHandle = outputPipe.fileHandleForReading
        let readFD = readHandle.fileDescriptor
        let sessionName = target.sessionName
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { try? readHandle.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while true {
                let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.read(readFD, base, raw.count)
                }
                if bytesRead > 0 {
                    let chunk = Data(buffer.prefix(bytesRead))
                    self?.lock.withLock { self?.sessions[sessionName]?.output.append(chunk) }
                } else if bytesRead < 0, errno == EINTR { continue } else { break }
            }
            exited.wait()
            let code = process.terminationStatus
            self?.lock.withLock {
                self?.sessions[sessionName]?.isRunning = false
                self?.sessions[sessionName]?.exitCode = code
            }
        }
    }

    func paneStatus(target: DroneAgentTmuxTarget, environment: [String: String]) throws -> DroneAgentTmuxPaneStatus {
        lock.withLock {
            observedControlEnvironments.append(environment)
            guard let state = sessions[target.sessionName] else {
                return DroneAgentTmuxPaneStatus(isRunning: false, exitCode: nil, panePID: nil, currentCommand: nil)
            }
            return DroneAgentTmuxPaneStatus(
                isRunning: state.isRunning, exitCode: state.exitCode,
                panePID: state.process.processIdentifier, currentCommand: state.executableName
            )
        }
    }

    func captureScrollback(
        target: DroneAgentTmuxTarget, environment: [String: String],
        preserveEscapeSequences: Bool, outputLimit: Int
    ) throws -> Data {
        lock.withLock {
            observedControlEnvironments.append(environment)
            return sessions[target.sessionName].map { Data($0.output.prefix(outputLimit)) } ?? Data()
        }
    }

    func sendInput(_ data: Data, target: DroneAgentTmuxTarget, environment: [String: String]) throws {
        try lock.withLock { sessions[target.sessionName]?.stdinHandle }?.write(contentsOf: data)
    }

    func interrupt(target: DroneAgentTmuxTarget, environment: [String: String]) throws {
        if let pid = lock.withLock({ sessions[target.sessionName]?.process.processIdentifier }) { _ = Darwin.kill(pid, SIGINT) }
    }

    func terminate(target: DroneAgentTmuxTarget, environment: [String: String]) throws {
        guard let state = lock.withLock({ sessions[target.sessionName] }) else { return }
        try? state.stdinHandle.close()
        if state.process.isRunning {
            state.process.terminate()
            let pid = state.process.processIdentifier
            if pid > 0 { _ = Darwin.kill(pid, SIGKILL) }
        }
    }
}

private struct SubprocessResult {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
}

private func runSubprocess(
    executable: String, arguments: [String], workingDirectory: URL? = nil, environment: [String: String]? = nil
) throws -> SubprocessResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = workingDirectory
    if let environment { process.environment = environment }
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe
    try process.run()
    let stdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    let stderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return SubprocessResult(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr)
}

private func runGit(_ arguments: [String], in directory: URL) throws {
    let result = try runSubprocess(
        executable: "/usr/bin/git", arguments: ["-C", directory.path] + arguments,
        environment: ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
    )
    try #require(result.exitCode == 0)
}

private func waitForTerminalJob(
    id: DroneJobID, controllerID: UUID, engine: DroneJobEngine, timeoutSeconds: TimeInterval = 10
) async throws -> DroneJobSnapshot {
    let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
    var lastSequence: UInt64 = 0
    while ContinuousClock.now < deadline {
        let snapshot = try engine.snapshot(id: id, controllerID: controllerID)
        if snapshot.state.isTerminal { return snapshot }
        lastSequence = snapshot.latestSequence
        await engine.waitForChange(id: id, controllerID: controllerID, afterSequence: lastSequence)
    }
    Issue.record("Timed out waiting for job \(id.rawValue) to reach terminal state")
    return try engine.snapshot(id: id, controllerID: controllerID)
}

private func collectRegularFiles(under directory: URL) -> [URL] {
    guard let enumerator = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: [.isRegularFileKey]
    ) else { return [] }
    var files: [URL] = []
    for case let fileURL as URL in enumerator {
        if (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            files.append(fileURL)
        }
    }
    return files
}

private func waitUntil(timeoutSeconds: TimeInterval, condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
    while ContinuousClock.now < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("Timed out waiting for asynchronous test condition")
}
