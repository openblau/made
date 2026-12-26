import Darwin
import Foundation
import Synchronization
import Testing

@Suite("Drone Bootstrap, Brewfile, and Doctor")
struct DroneBootstrapTests {
    // MARK: - §5 Canonical Brewfile & packaging/drone/Brewfile Parity

    @Test("Canonical Brewfile matches packaging/drone/Brewfile byte-for-byte with all 6 entries")
    func canonicalBrewfileMatchesPackagedBrewfileAndListsAllHarnesses() throws {
        let brewfileURL = Self.repositoryRootURL()
            .appendingPathComponent("packaging/drone/Brewfile")
        let packagedData = try Data(contentsOf: brewfileURL)
        let packagedContent = try #require(String(data: packagedData, encoding: .utf8))

        #expect(packagedData == Data(DroneBootstrapManifest.canonicalBrewfile.utf8))
        #expect(packagedContent == DroneBootstrapManifest.canonicalBrewfile)
        #expect(
            DroneBootstrapManifest.sha256Hex(of: packagedData)
                == DroneBootstrapManifest.canonicalBrewfileSHA256
        )

        let expectedDirectives = [
            "cask \"claude-code\"",
            "cask \"codex\"",
            "cask \"cursor-cli\"",
            "cask \"antigravity-cli\"",
            "cask \"grok-build\"",
            "brew \"opencode\"",
            "brew \"kimi-code\"",
        ]
        #expect(DroneBootstrapManifest.entries.count == 7)
        #expect(DroneBootstrapManifest.entries.map(\.brewfileDirective) == expectedDirectives)

        let parsedDirectives = packagedContent
            .split(whereSeparator: \.isNewline)
            .map { line -> String in
                let withoutComment = line.split(
                    separator: "#",
                    maxSplits: 1,
                    omittingEmptySubsequences: false
                ).first ?? ""
                return String(withoutComment).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
        #expect(parsedDirectives == expectedDirectives)

        for directive in expectedDirectives {
            #expect(packagedContent.contains(directive))
            #expect(DroneBootstrapManifest.canonicalBrewfile.contains(directive))
        }

        #expect(
            DroneBootstrapManifest.caskPackages == [
                "claude-code",
                "codex",
                "cursor-cli",
                "antigravity-cli",
                "grok-build",
            ]
        )
        #expect(DroneBootstrapManifest.brewPackages == ["opencode", "kimi-code"])
        #expect(
            DroneBootstrapManifest.entries.map(\.primaryBinary) == [
                "claude",
                "codex",
                "cursor-agent",
                "agy",
                "grok",
                "opencode",
                "kimi",
            ]
        )

        let claudeEntry = try #require(DroneBootstrapManifest.entry(forPackage: "claude-code"))
        #expect(claudeEntry.kind == .cask)
        #expect(claudeEntry.binaryNames == ["claude"])
        #expect(claudeEntry.provider == "Anthropic")

        let opencodeEntry = try #require(DroneBootstrapManifest.entry(forPackage: "opencode"))
        #expect(opencodeEntry.kind == .brew)
        #expect(opencodeEntry.binaryNames == ["opencode"])
        #expect(opencodeEntry.provider == "OpenCode")

        #expect(DroneBootstrapManifest.entry(forPackage: "nonexistent-harness") == nil)
    }

    // MARK: - Smoke #1: First-Launch Idempotent Bootstrap

    @Test("Smoke #1: First launch runs brew bundle once, records installed versions, and second launch never invokes brew")
    func smokeOneFirstLaunchBootstrapsOnceAndSecondLaunchNeverInvokesBrew() throws {
        try withBootstrapSandbox { sandbox in
            let fakeBrew = try sandbox.installFakeBrew()
            let stateBrewfile = DroneBootstrapManifest.brewfileURL(in: sandbox.paths)
            let expectedVersions: [String: String] = [
                "claude-code": "1.0.42",
                "codex": "0.24.0",
                "cursor-cli": "2025.4.1",
                "antigravity-cli": "0.9.1",
                "grok-build": "0.3.2",
                "opencode": "2.0.4",
            ]

            let runner = MockBootstrapCommandRunner { invocation in
                switch invocation.arguments {
                case ["bundle", "--file", stateBrewfile.path, "--no-upgrade"]:
                    return DroneBootstrapCommandResult(
                        exitCode: 0,
                        standardOutput: "Homebrew Bundle complete! 6 Brewfile dependencies now installed.\n"
                    )
                case ["list", "--versions"]:
                    return DroneBootstrapCommandResult(
                        exitCode: 0,
                        standardOutput: [
                            "git 2.47.1",
                            "opencode 2.0.4",
                            "ripgrep 14.1.1",
                        ].joined(separator: "\n") + "\n"
                    )
                case ["list", "--cask", "--versions"]:
                    return DroneBootstrapCommandResult(
                        exitCode: 0,
                        standardOutput: [
                            "1password 8.10.50",
                            "antigravity-cli 0.9.1",
                            "claude-code 1.0.42",
                            "codex 0.24.0",
                            "cursor-cli 2025.4.1",
                            "grok-build 0.3.2",
                        ].joined(separator: "\n") + "\n"
                    )
                default:
                    Issue.record("Unexpected command invocation: \(invocation.executable) \(invocation.arguments)")
                    return DroneBootstrapCommandResult(exitCode: 1, standardError: "unexpected command")
                }
            }

            let firstLaunchDate = Date(timeIntervalSinceReferenceDate: 780_000_000)
            let bootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: runner,
                searchPaths: [sandbox.binDir.path]
            )

            let firstOutcome = try bootstrapper.bootstrapOnceIfNeeded(now: firstLaunchDate)
            #expect(!firstOutcome.wasAlreadyBootstrapped)

            let expectedRecord = DroneBootstrapRecord(
                bootstrappedAt: firstLaunchDate,
                brewfileSHA256: DroneBootstrapManifest.canonicalBrewfileSHA256,
                installedVersions: expectedVersions,
                brewPath: fakeBrew.path
            )
            #expect(firstOutcome == .bootstrapped(expectedRecord))

            let invocations = runner.invocations
            let bundleInvocations = invocations.filter { $0.arguments.first == "bundle" }
            #expect(bundleInvocations.count == 1)
            #expect(invocations.count == 3)
            #expect(bundleInvocations.first?.executable == fakeBrew.path)
            #expect(
                bundleInvocations.first?.arguments
                    == ["bundle", "--file", stateBrewfile.path, "--no-upgrade"]
            )
            #expect(bundleInvocations.first?.environment == ["HOMEBREW_NO_AUTO_UPDATE": "1"])

            // State Brewfile and manifest are written privately with exact content.
            #expect(DroneFileSystem.hasMode(sandbox.paths.state, mode: 0o700))
            #expect(DroneFileSystem.hasMode(stateBrewfile, mode: 0o600))
            #expect(try Data(contentsOf: stateBrewfile) == Data(DroneBootstrapManifest.canonicalBrewfile.utf8))
            #expect(DroneFileSystem.hasMode(sandbox.paths.bootstrapManifest, mode: 0o600))

            let manifestData = try Data(contentsOf: sandbox.paths.bootstrapManifest)
            let manifestJSON = try #require(
                try JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
            )
            #expect(manifestJSON["schema_version"] as? Int == DroneBootstrapRecord.currentSchemaVersion)
            #expect(manifestJSON["brewfile_sha256"] as? String == DroneBootstrapManifest.canonicalBrewfileSHA256)
            #expect(manifestJSON["brew_path"] as? String == fakeBrew.path)
            #expect(manifestJSON["installed_versions"] as? [String: String] == expectedVersions)

            let persistedRecord = try #require(try bootstrapper.loadBootstrapRecord())
            #expect(persistedRecord == expectedRecord)
            #expect(persistedRecord.isBootstrapped)
            #expect(
                persistedRecord.controlBootstrapState(brewfileCheckPassed: true)
                    == DroneControlBootstrapState(
                        completed: true,
                        brewfileCheckPassed: true,
                        installedHarnesses: expectedVersions,
                        updatedAt: firstLaunchDate
                    )
            )

            // Second launch on the same bootstrapper must never invoke brew again.
            let secondLaunchDate = firstLaunchDate.addingTimeInterval(3_600)
            let secondOutcome = try bootstrapper.bootstrapOnceIfNeeded(now: secondLaunchDate)
            #expect(secondOutcome.wasAlreadyBootstrapped)
            #expect(secondOutcome == .alreadyBootstrapped(expectedRecord))
            #expect(runner.callCount == 3)

            // Even a fresh bootstrapper with no brew on PATH and a trapping runner returns alreadyBootstrapped.
            let neverCalledRunner = MockBootstrapCommandRunner { invocation in
                Issue.record("brew must never be invoked after bootstrap: \(invocation)")
                return DroneBootstrapCommandResult(exitCode: 99, standardError: "should not run")
            }
            let secondInstance = DroneBootstrapper(
                paths: sandbox.paths,
                runner: neverCalledRunner,
                searchPaths: []
            )
            let thirdOutcome = try secondInstance.bootstrapOnceIfNeeded(
                now: secondLaunchDate.addingTimeInterval(600)
            )
            #expect(thirdOutcome.wasAlreadyBootstrapped)
            #expect(thirdOutcome == .alreadyBootstrapped(expectedRecord))
            #expect(neverCalledRunner.invocations.isEmpty)
        }
    }

    @Test("Failed brew bundle throws without persisting bootstrap-manifest.json and allows retry")
    func failedBrewBundleDoesNotPersistManifestAndAllowsRetry() throws {
        try withBootstrapSandbox { sandbox in
            let fakeBrew = try sandbox.installFakeBrew()
            let stateBrewfile = DroneBootstrapManifest.brewfileURL(in: sandbox.paths)

            let failingRunner = MockBootstrapCommandRunner { _ in
                DroneBootstrapCommandResult(
                    exitCode: 1,
                    standardError: "Error: Cask 'codex' failed to install\n"
                )
            }
            let failingBootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: failingRunner,
                searchPaths: [sandbox.binDir.path]
            )

            #expect(
                throws: DroneBootstrapError.brewBundleFailed(
                    exitCode: 1,
                    output: "Error: Cask 'codex' failed to install"
                )
            ) {
                _ = try failingBootstrapper.bootstrapOnceIfNeeded()
            }
            #expect(failingRunner.callCount == 1)
            #expect(!FileManager.default.fileExists(atPath: sandbox.paths.bootstrapManifest.path))
            #expect(try failingBootstrapper.loadBootstrapRecord() == nil)

            let retryRunner = MockBootstrapCommandRunner { invocation in
                switch invocation.arguments {
                case ["bundle", "--file", stateBrewfile.path, "--no-upgrade"]:
                    return DroneBootstrapCommandResult(exitCode: 0)
                case ["list", "--versions"]:
                    return DroneBootstrapCommandResult(exitCode: 0, standardOutput: "opencode 2.0.4\n")
                case ["list", "--cask", "--versions"]:
                    return DroneBootstrapCommandResult(exitCode: 0, standardOutput: "codex 0.24.0\n")
                default:
                    return DroneBootstrapCommandResult(exitCode: 1, standardError: "unexpected")
                }
            }
            let retryBootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: retryRunner,
                searchPaths: [sandbox.binDir.path]
            )
            let retryDate = Date(timeIntervalSinceReferenceDate: 780_010_000)
            let outcome = try retryBootstrapper.bootstrapOnceIfNeeded(now: retryDate)
            #expect(!outcome.wasAlreadyBootstrapped)
            #expect(outcome.record.brewPath == fakeBrew.path)
            #expect(outcome.record.installedVersions == ["opencode": "2.0.4", "codex": "0.24.0"])
            #expect(FileManager.default.fileExists(atPath: sandbox.paths.bootstrapManifest.path))
        }
    }

    @Test("Bootstrap fails closed when brew is missing or manifest/Brewfile files are unsafe or corrupt")
    func bootstrapFailsClosedOnMissingBrewAndUnsafeOrCorruptFiles() throws {
        try withBootstrapSandbox { sandbox in
            let runner = MockBootstrapCommandRunner { _ in
                DroneBootstrapCommandResult(exitCode: 0)
            }

            // Missing brew executable on PATH.
            let missingBrewBootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: runner,
                searchPaths: [sandbox.binDir.path]
            )
            #expect(throws: DroneBootstrapError.brewNotFound) {
                _ = try missingBrewBootstrapper.bootstrapOnceIfNeeded()
            }
            #expect(runner.invocations.isEmpty)

            // Symlinked state Brewfile is rejected before invoking brew.
            _ = try sandbox.installFakeBrew()
            try DroneFileSystem.ensurePrivateDirectory(sandbox.paths.state)
            let targetFile = sandbox.root.appendingPathComponent("external-Brewfile")
            try Data("brew \"opencode\"\n".utf8).write(to: targetFile)
            let stateBrewfile = DroneBootstrapManifest.brewfileURL(in: sandbox.paths)
            #expect(symlink(targetFile.path, stateBrewfile.path) == 0)

            let bootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: runner,
                searchPaths: [sandbox.binDir.path]
            )
            #expect(throws: DroneBootstrapError.unsafeBrewfile) {
                _ = try bootstrapper.bootstrapOnceIfNeeded()
            }
            #expect(runner.invocations.isEmpty)

            // Symlinked bootstrap-manifest.json is rejected.
            let manifestTarget = sandbox.root.appendingPathComponent("external-manifest.json")
            try Data("{}".utf8).write(to: manifestTarget)
            #expect(symlink(manifestTarget.path, sandbox.paths.bootstrapManifest.path) == 0)
            #expect(throws: DroneBootstrapError.unsafeManifestFile) {
                _ = try DroneBootstrapRecord.load(from: sandbox.paths.bootstrapManifest)
            }
            try FileManager.default.removeItem(at: sandbox.paths.bootstrapManifest)

            // Corrupt JSON manifest is rejected.
            try Data("{not valid json".utf8).write(to: sandbox.paths.bootstrapManifest)
            #expect(throws: DroneBootstrapError.corruptManifest) {
                _ = try DroneBootstrapRecord.load(from: sandbox.paths.bootstrapManifest)
            }

            // Unknown schema version is rejected.
            let futureSchema = Data("""
            {
              "schema_version": 99,
              "bootstrapped_at": 780000000,
              "brewfile_sha256": "abc",
              "installed_versions": {},
              "brew_path": "/opt/homebrew/bin/brew"
            }
            """.utf8)
            try futureSchema.write(to: sandbox.paths.bootstrapManifest)
            #expect(throws: DroneBootstrapError.corruptManifest) {
                _ = try DroneBootstrapRecord.load(from: sandbox.paths.bootstrapManifest)
            }
        }
    }

    @Test("parseBrewVersions normalizes tap names, picks latest version, and filters allowed packages")
    func parseBrewVersionsNormalizesAndFiltersOutput() {
        let output = """
        oven-sh/tap/opencode 1.9.0 2.0.5
        claude-code 1.0.40 1.0.42
        unrelated-pkg 9.9.9
        malformed-line-without-version
        """
        let parsed = DroneBootstrapManifest.parseBrewVersions(
            output,
            allowedPackages: ["opencode", "claude-code"]
        )
        #expect(parsed == [
            "opencode": "2.0.5",
            "claude-code": "1.0.42",
        ])
    }

    // MARK: - drone doctor Pass-Fail Gate

    @Test("Doctor passes when all 6 harness binaries are on PATH and brew bundle check exits 0")
    func doctorPassesWhenAllHarnessBinariesExistAndBrewBundleCheckSucceeds() throws {
        try withBootstrapSandbox { sandbox in
            let fakeBrew = try sandbox.installFakeBrew()
            // Install 5 direct executables and 1 Homebrew-style symlink to verify symlink resolution.
            var expectedPaths = try sandbox.installAllHarnessBinaries(excluding: ["opencode"])
            let cellarBinary = try sandbox.installExecutable(
                named: "opencode-real",
                directory: sandbox.root
            )
            let symlinkedOpencode = sandbox.binDir.appendingPathComponent("opencode")
            #expect(symlink(cellarBinary.path, symlinkedOpencode.path) == 0)
            expectedPaths["opencode"] = symlinkedOpencode

            try DroneFileSystem.ensurePrivateDirectory(sandbox.paths.state)
            let stateBrewfile = DroneBootstrapManifest.brewfileURL(in: sandbox.paths)
            try DroneFileSystem.writeAtomically(
                Data(DroneBootstrapManifest.canonicalBrewfile.utf8),
                to: stateBrewfile,
                mode: 0o600
            )
            let bootstrapDate = Date(timeIntervalSinceReferenceDate: 780_020_000)
            let record = DroneBootstrapRecord(
                bootstrappedAt: bootstrapDate,
                brewfileSHA256: DroneBootstrapManifest.canonicalBrewfileSHA256,
                installedVersions: ["opencode": "2.0.4"],
                brewPath: fakeBrew.path
            )
            try record.save(to: sandbox.paths.bootstrapManifest)

            let runner = MockBootstrapCommandRunner { invocation in
                #expect(invocation.executable == fakeBrew.path)
                #expect(invocation.arguments == ["bundle", "check", "--file", stateBrewfile.path])
                #expect(invocation.environment == ["HOMEBREW_NO_AUTO_UPDATE": "1"])
                return DroneBootstrapCommandResult(
                    exitCode: 0,
                    standardOutput: "The Brewfile's dependencies are satisfied.\n"
                )
            }

            let bootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: runner,
                searchPaths: [sandbox.binDir.path]
            )
            let report = bootstrapper.runDoctorChecks()

            #expect(runner.callCount == 1)
            #expect(report.passed)
            #expect(report.allBinariesFound)
            #expect(report.missingBinaries.isEmpty)
            #expect(report.binaries.count == DroneBootstrapManifest.entries.count + 1)
            #expect(report.brewPath == fakeBrew.path)
            #expect(report.brewBundleCheckPassed)
            #expect(report.brewBundleCheckExitCode == 0)
            #expect(report.bootstrapRecord == record)
            #expect(report.controlBootstrapState.completed)
            #expect(report.controlBootstrapState.brewfileCheckPassed)

            for entry in DroneBootstrapManifest.entries {
                let status = try #require(report.binaries.first { $0.name == entry.packageName })
                let expectedPath = try #require(expectedPaths[entry.primaryBinary]?.path)
                #expect(status.found)
                #expect(status.binary == entry.primaryBinary)
                #expect(status.resolvedPath == expectedPath)
                #expect(
                    report.rendered.contains("harness_\(entry.packageName)=ok (\(entry.primaryBinary): \(expectedPath))")
                )
            }

            #expect(report.rendered.contains("brew_bundle_check=ok"))
            #expect(report.rendered.contains("brew_bundle_exit_code=0"))
            #expect(report.rendered.contains("brew_path=\(fakeBrew.path)"))
            #expect(report.rendered.contains("bootstrapped=true"))
            #expect(report.rendered.contains("bootstrap_gate=ok"))

            let encoded = try JSONEncoder().encode(report)
            let decoded = try JSONDecoder().decode(DroneBootstrapDoctorReport.self, from: encoded)
            #expect(decoded == report)
        }
    }

    @Test(
        "Doctor fails with clear missing binary report when any harness binary is absent from PATH",
        arguments: DroneBootstrapManifest.entries
    )
    func doctorFailsWhenAnySingleHarnessBinaryIsMissing(missingEntry: DroneBootstrapEntry) throws {
        try withBootstrapSandbox { sandbox in
            _ = try sandbox.installFakeBrew()
            _ = try sandbox.installAllHarnessBinaries(excluding: [missingEntry.primaryBinary])

            let runner = MockBootstrapCommandRunner { _ in
                DroneBootstrapCommandResult(
                    exitCode: 0,
                    standardOutput: "The Brewfile's dependencies are satisfied.\n"
                )
            }
            let bootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: runner,
                searchPaths: [sandbox.binDir.path]
            )
            let report = bootstrapper.runDoctorChecks()

            #expect(report.brewBundleCheckPassed)
            #expect(report.brewBundleCheckExitCode == 0)
            #expect(!report.allBinariesFound)
            #expect(!report.passed)
            #expect(report.missingBinaries.count == 1)

            let missing = try #require(report.missingBinaries.first)
            #expect(missing.name == missingEntry.packageName)
            #expect(missing.binary == missingEntry.primaryBinary)
            #expect(missing.resolvedPath == nil)
            #expect(!missing.found)
            #expect(
                report.rendered.contains("harness_\(missingEntry.packageName)=missing (\(missingEntry.primaryBinary))")
            )
            #expect(report.rendered.contains("bootstrap_gate=failed"))
        }
    }

    @Test("Doctor fails when a harness file on PATH is non-executable or multiple binaries are missing")
    func doctorRejectsNonExecutableBinaryAndReportsAllMissingHarnesses() throws {
        try withBootstrapSandbox { sandbox in
            _ = try sandbox.installFakeBrew()
            _ = try sandbox.installAllHarnessBinaries(excluding: ["cursor-agent", "agy"])
            // Place a non-executable file named `cursor-agent` on PATH — must still be reported missing.
            _ = try sandbox.installExecutable(named: "cursor-agent", mode: 0o644)

            let runner = MockBootstrapCommandRunner { _ in
                DroneBootstrapCommandResult(exitCode: 0)
            }
            let bootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: runner,
                searchPaths: [sandbox.binDir.path]
            )
            let report = bootstrapper.runDoctorChecks()

            #expect(report.brewBundleCheckPassed)
            #expect(!report.allBinariesFound)
            #expect(!report.passed)
            #expect(Set(report.missingBinaries.map(\.name)) == ["cursor-cli", "antigravity-cli"])
            #expect(Set(report.missingBinaries.map(\.binary)) == ["cursor-agent", "agy"])
            #expect(report.rendered.contains("harness_cursor-cli=missing (cursor-agent)"))
            #expect(report.rendered.contains("harness_antigravity-cli=missing (agy)"))
            #expect(report.rendered.contains("bootstrap_gate=failed"))
        }
    }

    @Test("Doctor fails when all 6 binaries are present on PATH but brew bundle check exits non-zero")
    func doctorFailsWhenAllBinariesPresentButBrewBundleCheckReturnsNonZero() throws {
        try withBootstrapSandbox { sandbox in
            let fakeBrew = try sandbox.installFakeBrew()
            _ = try sandbox.installAllHarnessBinaries()

            let runner = MockBootstrapCommandRunner { invocation in
                #expect(invocation.executable == fakeBrew.path)
                #expect(invocation.arguments.prefix(3) == ["bundle", "check", "--file"])
                return DroneBootstrapCommandResult(
                    exitCode: 1,
                    standardError: [
                        "brew bundle can't satisfy your Brewfile's dependencies.",
                        "Cask grok-build needs to be installed or updated.",
                    ].joined(separator: "\n")
                )
            }
            let bootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: runner,
                searchPaths: [sandbox.binDir.path]
            )
            let report = bootstrapper.runDoctorChecks()

            #expect(runner.callCount == 1)
            #expect(report.allBinariesFound)
            #expect(report.missingBinaries.isEmpty)
            #expect(!report.brewBundleCheckPassed)
            #expect(report.brewBundleCheckExitCode == 1)
            #expect(report.brewBundleCheckOutput.contains("grok-build"))
            #expect(!report.passed)
            #expect(!report.controlBootstrapState.brewfileCheckPassed)

            #expect(report.rendered.contains("brew_bundle_check=failed"))
            #expect(report.rendered.contains("brew_bundle_exit_code=1"))
            #expect(report.rendered.contains("brew_bundle_diagnostic="))
            #expect(report.rendered.contains("grok-build"))
            #expect(report.rendered.contains("bootstrap_gate=failed"))
        }
    }

    @Test("Doctor fails cleanly when brew is missing from PATH or brew bundle check times out")
    func doctorFailsWhenBrewIsMissingOrBundleCheckTimesOut() throws {
        try withBootstrapSandbox { sandbox in
            _ = try sandbox.installAllHarnessBinaries()

            // Case 1: brew is absent from PATH.
            let unusedRunner = MockBootstrapCommandRunner { invocation in
                Issue.record("Runner should not be called when brew is missing: \(invocation)")
                return DroneBootstrapCommandResult(exitCode: 0)
            }
            let noBrewBootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: unusedRunner,
                searchPaths: [sandbox.binDir.path]
            )
            let noBrewReport = noBrewBootstrapper.runDoctorChecks()
            #expect(unusedRunner.invocations.isEmpty)
            #expect(noBrewReport.allBinariesFound)
            #expect(noBrewReport.brewPath == nil)
            #expect(!noBrewReport.brewBundleCheckPassed)
            #expect(noBrewReport.brewBundleCheckExitCode == 127)
            #expect(noBrewReport.brewBundleCheckOutput == "brew executable not found")
            #expect(!noBrewReport.passed)
            #expect(noBrewReport.rendered.contains("brew_path=missing"))
            #expect(noBrewReport.rendered.contains("bootstrap_gate=failed"))

            // Case 2: brew is present, but `brew bundle check` times out.
            let fakeBrew = try sandbox.installFakeBrew()
            let timeoutRunner = MockBootstrapCommandRunner { invocation in
                throw DroneBootstrapError.commandTimedOut(
                    executable: invocation.executable,
                    arguments: invocation.arguments,
                    timeout: invocation.timeout
                )
            }
            let timeoutBootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: timeoutRunner,
                searchPaths: [sandbox.binDir.path],
                checkTimeout: 5
            )
            let timeoutReport = timeoutBootstrapper.runDoctorChecks()
            #expect(timeoutReport.allBinariesFound)
            #expect(timeoutReport.brewPath == fakeBrew.path)
            #expect(!timeoutReport.brewBundleCheckPassed)
            #expect(timeoutReport.brewBundleCheckExitCode == 124)
            #expect(timeoutReport.brewBundleCheckOutput.contains("timed out"))
            #expect(!timeoutReport.passed)
            #expect(timeoutReport.rendered.contains("bootstrap_gate=failed"))
        }
    }

    @Test("Doctor stages temporary canonical Brewfile when absent, cleans it up, and validates explicit Brewfile")
    func doctorStagesTemporaryBrewfileAndValidatesExplicitBrewfile() throws {
        try withBootstrapSandbox { sandbox in
            _ = try sandbox.installFakeBrew()
            _ = try sandbox.installAllHarnessBinaries()

            // 1. No state Brewfile exists: doctor stages a temporary canonical Brewfile and deletes it afterward.
            let capturedPath = Mutex<String?>(nil)
            let capturedContent = Mutex<Data?>(nil)
            let stagingRunner = MockBootstrapCommandRunner { invocation in
                if invocation.arguments.count == 4,
                   invocation.arguments[0] == "bundle",
                   invocation.arguments[1] == "check",
                   invocation.arguments[2] == "--file" {
                    let path = invocation.arguments[3]
                    capturedPath.withLock { $0 = path }
                    let data = try? Data(contentsOf: URL(fileURLWithPath: path))
                    capturedContent.withLock { $0 = data }
                }
                return DroneBootstrapCommandResult(exitCode: 0)
            }

            let bootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: stagingRunner,
                searchPaths: [sandbox.binDir.path]
            )
            let stagedReport = bootstrapper.runDoctorChecks()
            #expect(stagedReport.passed)
            let tempPath = try #require(capturedPath.withLock { $0 })
            #expect(capturedContent.withLock { $0 } == Data(DroneBootstrapManifest.canonicalBrewfile.utf8))
            #expect(!FileManager.default.fileExists(atPath: tempPath))

            // 2. Explicit regular Brewfile path is forwarded verbatim.
            let explicitBrewfile = sandbox.root.appendingPathComponent("custom-Brewfile")
            try Data(DroneBootstrapManifest.canonicalBrewfile.utf8).write(to: explicitBrewfile)
            let explicitRunner = MockBootstrapCommandRunner { invocation in
                #expect(invocation.arguments == ["bundle", "check", "--file", explicitBrewfile.path])
                return DroneBootstrapCommandResult(exitCode: 0)
            }
            let explicitBootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: explicitRunner,
                searchPaths: [sandbox.binDir.path]
            )
            let explicitReport = explicitBootstrapper.runDoctorChecks(brewfileURL: explicitBrewfile)
            #expect(explicitReport.passed)
            #expect(explicitRunner.callCount == 1)

            // 3. Symlinked explicit Brewfile is rejected without invoking brew.
            let symlinkBrewfile = sandbox.root.appendingPathComponent("symlink-Brewfile")
            #expect(symlink(explicitBrewfile.path, symlinkBrewfile.path) == 0)
            let symlinkRunner = MockBootstrapCommandRunner { invocation in
                Issue.record("Symlinked Brewfile must not invoke brew: \(invocation)")
                return DroneBootstrapCommandResult(exitCode: 0)
            }
            let symlinkBootstrapper = DroneBootstrapper(
                paths: sandbox.paths,
                runner: symlinkRunner,
                searchPaths: [sandbox.binDir.path]
            )
            let symlinkReport = symlinkBootstrapper.runDoctorChecks(brewfileURL: symlinkBrewfile)
            #expect(!symlinkReport.passed)
            #expect(!symlinkReport.brewBundleCheckPassed)
            #expect(symlinkReport.brewBundleCheckExitCode == 1)
            #expect(symlinkRunner.invocations.isEmpty)
        }
    }

    @Test("Doctor CLI options parse brew check flags and reject conflicting arguments")
    func doctorOptionsValidateBrewFlags() throws {
        #expect(try DroneDoctorOptions.parse([]) == DroneDoctorOptions())
        #expect(try DroneDoctorOptions.parse(["--skip-brew-check"]).skipBrewCheck)
        #expect(
            try DroneDoctorOptions.parse(["--brewfile", "/tmp/Brewfile"]).brewfilePath
                == "/tmp/Brewfile"
        )
        #expect(
            try DroneDoctorOptions.parse(["--brewfile=/tmp/Brewfile"]).brewfilePath
                == "/tmp/Brewfile"
        )

        for invalidArguments in [
            ["--skip-brew-check", "--brewfile", "/tmp/Brewfile"],
            ["--brewfile"],
            ["--brewfile="],
            ["--bench", "--skip-brew-check"],
            ["--bench", "--brewfile", "/tmp/Brewfile"],
        ] {
            #expect(throws: DroneWorkerError.invalidArguments) {
                _ = try DroneDoctorOptions.parse(invalidArguments)
            }
        }
    }

    // MARK: - Helpers

    private static func repositoryRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func withBootstrapSandbox(_ body: (BootstrapTestSandbox) throws -> Void) throws {
        let sandbox = try BootstrapTestSandbox()
        defer { sandbox.cleanup() }
        try body(sandbox)
    }
}

private struct MockCommandInvocation: Equatable, Sendable {
    let executable: String
    let arguments: [String]
    let environment: [String: String]?
    let timeout: TimeInterval
}

private final class MockBootstrapCommandRunner: DroneBootstrapCommandRunner {
    private let recorded: Mutex<[MockCommandInvocation]>
    private let handler: @Sendable (MockCommandInvocation) throws -> DroneBootstrapCommandResult

    init(
        handler: @escaping @Sendable (MockCommandInvocation) throws -> DroneBootstrapCommandResult
    ) {
        recorded = Mutex([])
        self.handler = handler
    }

    var invocations: [MockCommandInvocation] {
        recorded.withLock { $0 }
    }

    var callCount: Int {
        recorded.withLock { $0.count }
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        timeout: TimeInterval
    ) throws -> DroneBootstrapCommandResult {
        let invocation = MockCommandInvocation(
            executable: executable,
            arguments: arguments,
            environment: environment,
            timeout: timeout
        )
        recorded.withLock { $0.append(invocation) }
        return try handler(invocation)
    }
}

private struct BootstrapTestSandbox {
    let root: URL
    let binDir: URL
    let paths: DronePaths

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-bootstrap-tests-\(UUID().uuidString)", isDirectory: true)
        binDir = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try DroneFileSystem.setMode(0o700, for: root)
        let workerRoot = root.appendingPathComponent("worker", isDirectory: true)
        paths = DronePaths(environment: [
            "BLAU_DRONE_ROOT": workerRoot.path,
            "BLAU_DRONE_LABEL": "app.blau.drone.bootstrap-test",
            "BLAU_DRONE_LOG_LIMIT": "1024",
        ])
    }

    func installExecutable(
        named name: String,
        directory: URL? = nil,
        mode: mode_t = 0o755
    ) throws -> URL {
        let targetDir = directory ?? binDir
        let url = targetDir.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try DroneFileSystem.setMode(mode, for: url)
        return url
    }

    @discardableResult
    func installFakeBrew() throws -> URL {
        try installExecutable(named: "brew")
    }

    @discardableResult
    func installAllHarnessBinaries(excluding excludedBinaries: Set<String> = []) throws -> [String: URL] {
        var installed: [String: URL] = [:]
        for entry in DroneBootstrapManifest.entries {
            for binary in entry.binaryNames where !excludedBinaries.contains(binary) {
                installed[binary] = try installExecutable(named: binary)
            }
        }
        return installed
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}
