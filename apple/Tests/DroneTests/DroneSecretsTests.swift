import Darwin
import Foundation
import Synchronization
import Testing

@Suite("Keychain Secret Store")
struct DroneKeychainSecretsTests {
    @Test func addSecretInvokesSecurityWithACLVerifiesRoundTripAndStoresOnlyReferenceName() throws {
        #expect(DefaultSecurityToolRunner.securityToolURL.path == "/usr/bin/security")

        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            let dronedBinaryPath = "/Users/drone/Library/Application Support/app.blau.drone/current/droned"
            let secretValue = "sk-ant-api03-Zx9/a+b=c_test-secret-0123456789"
            let store = DroneKeychainSecretStore(paths: paths, runner: runner)

            let verification = try store.addSecret(
                name: "anthropic-api-key",
                value: secretValue,
                dronedBinaryPath: dronedBinaryPath,
                verifyRoundTrip: true
            )

            #expect(verification == DroneSecretVerificationResult(
                name: "anthropic-api-key",
                verified: true,
                keychainService: DroneKeychainSecretStore.defaultService,
                aclBinaryPath: dronedBinaryPath
            ))

            let invocations = runner.recordedInvocations()
            #expect(invocations.count == 2)
            #expect(invocations[0].arguments == [
                "add-generic-password",
                "-U",
                "-s", DroneKeychainSecretStore.defaultService,
                "-a", "anthropic-api-key",
                "-w", secretValue,
                "-T", dronedBinaryPath,
            ])
            #expect(!invocations[0].arguments.contains("-A"))
            #expect(invocations[1].arguments == [
                "find-generic-password",
                "-s", DroneKeychainSecretStore.defaultService,
                "-a", "anthropic-api-key",
                "-w",
            ])

            let storedItem = try #require(runner.storedItem(
                service: DroneKeychainSecretStore.defaultService,
                account: "anthropic-api-key"
            ))
            #expect(storedItem.value == secretValue)
            #expect(storedItem.aclBinaryPaths == [dronedBinaryPath])

            // Verify secret-refs.json permissions, schema, and zero plaintext secret persistence on disk.
            let indexURL = paths.secretReferencesIndex
            #expect(FileManager.default.fileExists(atPath: indexURL.path))
            #expect(DroneFileSystem.hasMode(indexURL, mode: 0o600))

            let rawDiskBytes = try Data(contentsOf: indexURL)
            #expect(!rawDiskBytes.isEmpty)
            #expect(rawDiskBytes.range(of: Data(secretValue.utf8)) == nil)
            #expect(DroneSecretScrubber.assertNoSecretsInSerializedPayload(
                rawDiskBytes,
                secretValues: [secretValue]
            ))

            let decodedIndex = try JSONDecoder().decode(DroneSecretReferenceIndex.self, from: rawDiskBytes)
            #expect(decodedIndex.schemaVersion == DroneSecretReferenceIndex.currentSchemaVersion)
            #expect(decodedIndex.references.count == 1)
            #expect(decodedIndex.references[0].name == "anthropic-api-key")
            #expect(decodedIndex.references[0].keychainService == DroneKeychainSecretStore.defaultService)
            #expect(decodedIndex.references[0].verifiedAt != nil)

            // Verify no file anywhere under the isolated root contains the secret value.
            try assertNoSecretBytesUnderDirectory(tempRoot, secrets: [secretValue])

            // Verify DroneKeychainCommandOutput redacts stdout/stderr from logging & reflection.
            let output = DroneKeychainCommandOutput(
                exitCode: 0,
                standardOutput: Data("\(secretValue)\n".utf8),
                standardError: Data("stderr-\(secretValue)".utf8)
            )
            #expect(!output.description.contains(secretValue))
            #expect(!output.debugDescription.contains(secretValue))
            #expect(!String(reflecting: output).contains(secretValue))
        }
    }

    @Test func addSecretFailsWhenRoundTripReadBackMismatchesWithoutPersistingReference() throws {
        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            let secretValue = "sk-proj-expected-value-987654321"
            runner.setTamperedReadBack(account: "openai-key", value: "sk-proj-corrupted-readback-000000")

            let store = DroneKeychainSecretStore(paths: paths, runner: runner)
            #expect(throws: DroneKeychainSecretError.roundTripVerificationFailed(name: "openai-key")) {
                try store.addSecret(
                    name: "openai-key",
                    value: secretValue,
                    dronedBinaryPath: "/usr/local/bin/droned"
                )
            }

            #expect(try store.listSecretReferences().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: paths.secretReferencesIndex.path))
            try assertNoSecretBytesUnderDirectory(tempRoot, secrets: [secretValue])
        }
    }

    @Test func addSecretSupportsCRLFOutputAndCustomKeychainPath() throws {
        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            runner.setTrailingNewline("\r\n")
            let customKeychain = "/Users/drone/Library/Keychains/login.keychain-db"
            let secretValue = "ghp_CustomKeychainCRLFSecretValue123456"
            let store = DroneKeychainSecretStore(
                paths: paths,
                keychainPath: customKeychain,
                runner: runner
            )

            _ = try store.addSecret(
                name: "github-token",
                value: secretValue,
                dronedBinaryPath: "/usr/local/bin/droned"
            )
            let readBack = try store.readSecret(name: "github-token")
            #expect(readBack == secretValue)

            let invocations = runner.recordedInvocations()
            #expect(invocations.count == 3)
            #expect(invocations[0].arguments.last == customKeychain)
            #expect(invocations[1].arguments.last == customKeychain)
            #expect(invocations[2].arguments.last == customKeychain)
        }
    }

    @Test func addSecretValidatesInputsAndRejectsUnsafeIndexFile() throws {
        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            let store = DroneKeychainSecretStore(paths: paths, runner: runner)

            for invalidName in ["", "-leading-dash", "../escape", "bad space", "name/slash", "has..dots"] {
                #expect(throws: DroneKeychainSecretError.invalidSecretName) {
                    try store.addSecret(
                        name: invalidName,
                        value: "valid-secret-value-1234",
                        dronedBinaryPath: "/usr/local/bin/droned"
                    )
                }
            }

            for invalidValue in ["", "   \n\t  ", "contains\0nul"] {
                #expect(throws: DroneKeychainSecretError.invalidSecretValue) {
                    try store.addSecret(
                        name: "valid-key",
                        value: invalidValue,
                        dronedBinaryPath: "/usr/local/bin/droned"
                    )
                }
            }

            for invalidBinary in ["", "relative/droned", "/usr/../bin/droned", "/usr/./bin/droned", "/bin/a\nb"] {
                #expect(throws: DroneKeychainSecretError.invalidBinaryPath) {
                    try store.addSecret(
                        name: "valid-key",
                        value: "valid-secret-value-1234",
                        dronedBinaryPath: invalidBinary
                    )
                }
            }

            // Input validation must reject before touching /usr/bin/security.
            #expect(runner.recordedInvocations().isEmpty)

            // Reject world-readable secret-refs.json.
            let indexURL = paths.secretReferencesIndex
            let encoded = try JSONEncoder().encode(DroneSecretReferenceIndex())
            try encoded.write(to: indexURL)
            try DroneFileSystem.setMode(0o644, for: indexURL)
            #expect(throws: DroneKeychainSecretError.unsafeIndexFile) {
                try store.listSecretReferences()
            }

            // Reject symlinked secret-refs.json.
            try FileManager.default.removeItem(at: indexURL)
            let target = tempRoot.appendingPathComponent("symlink-target.json")
            try encoded.write(to: target)
            try DroneFileSystem.setMode(0o600, for: target)
            #expect(symlink(target.path, indexURL.path) == 0)
            #expect(throws: DroneKeychainSecretError.unsafeIndexFile) {
                try store.listSecretReferences()
            }
        }
    }

    @Test func revokeAllSecretsDeletesEveryTrackedReferenceAndClearsIndex() throws {
        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            let store = DroneKeychainSecretStore(paths: paths, runner: runner)
            let secrets: [(name: String, value: String)] = [
                ("anthropic-api-key", "sk-ant-revoke-test-value-alpha-1111"),
                ("github-token", "ghp_RevokeTestValueBravo22223333"),
                ("openai-api-key", "sk-proj-revoke-test-value-charlie-4444"),
            ]

            for entry in secrets {
                _ = try store.addSecret(
                    name: entry.name,
                    value: entry.value,
                    dronedBinaryPath: "/usr/local/bin/droned"
                )
            }
            #expect(try store.listSecretReferences() == ["anthropic-api-key", "github-token", "openai-api-key"])

            runner.clearRecordedInvocations()
            let revoked = try store.revokeAllSecrets()

            #expect(revoked == ["anthropic-api-key", "github-token", "openai-api-key"])

            let deleteInvocations = runner.recordedInvocations()
            #expect(deleteInvocations.count == 3)
            #expect(deleteInvocations.map(\.arguments) == [
                ["delete-generic-password", "-s", store.service, "-a", "anthropic-api-key"],
                ["delete-generic-password", "-s", store.service, "-a", "github-token"],
                ["delete-generic-password", "-s", store.service, "-a", "openai-api-key"],
            ])

            // Every item was deleted from the Keychain mock.
            for entry in secrets {
                #expect(runner.storedItem(service: store.service, account: entry.name) == nil)
                #expect(throws: DroneKeychainSecretError.secretNotFound(name: entry.name)) {
                    try store.readSecret(name: entry.name)
                }
            }

            // secret-refs.json is cleared and remains strictly 0o600 with zero secret bytes.
            #expect(try store.listSecretReferences().isEmpty)
            #expect(DroneFileSystem.hasMode(paths.secretReferencesIndex, mode: 0o600))
            let clearedIndex = try JSONDecoder().decode(
                DroneSecretReferenceIndex.self,
                from: Data(contentsOf: paths.secretReferencesIndex)
            )
            #expect(clearedIndex.references.isEmpty)
            try assertNoSecretBytesUnderDirectory(tempRoot, secrets: secrets.map(\.value))

            // Second revoke is idempotent and invokes no further security commands.
            runner.clearRecordedInvocations()
            #expect(try store.revokeAllSecrets().isEmpty)
            #expect(runner.recordedInvocations().isEmpty)

            // Owner command parser accepts secrets-revoke cleanly.
            let ownerRequest = try DroneOwnerCommand.parse(["secrets-revoke"])
            #expect(ownerRequest.command == "secrets-revoke")
            #expect(ownerRequest.secretName == nil)
        }
    }

    @Test func revokeAllSecretsIsIdempotentWhenItemAlreadyRemovedFromKeychain() throws {
        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            let store = DroneKeychainSecretStore(paths: paths, runner: runner)
            _ = try store.addSecret(name: "already-gone", value: "secret-already-gone-1234", dronedBinaryPath: "/usr/local/bin/droned")
            _ = try store.addSecret(name: "still-present", value: "secret-still-present-5678", dronedBinaryPath: "/usr/local/bin/droned")

            // Simulate out-of-band Keychain deletion (security returns exit code 44 / errSecItemNotFound).
            runner.removeItemDirectly(service: store.service, account: "already-gone")
            runner.clearRecordedInvocations()

            let revoked = try store.revokeAllSecrets()
            #expect(revoked == ["already-gone", "still-present"])
            #expect(try store.listSecretReferences().isEmpty)
            #expect(runner.storedItem(service: store.service, account: "still-present") == nil)
            #expect(runner.recordedInvocations().count == 2)
        }
    }

    struct LockedKeychainSignal: CustomTestStringConvertible, Sendable {
        let label: String
        let exitCode: Int32
        let stderr: String

        var testDescription: String { label }
    }

    @Test(arguments: [
        LockedKeychainSignal(
            label: "exit code 36 (errSecInteractionNotAllowed)",
            exitCode: 36,
            stderr: "security: SecKeychainItemCopyContent: User interaction is not allowed.\n"
        ),
        LockedKeychainSignal(
            label: "stderr errSecInteractionNotAllowed code -25308",
            exitCode: 1,
            stderr: "security: errSecInteractionNotAllowed (-25308)\n"
        ),
        LockedKeychainSignal(
            label: "stderr keychain is locked",
            exitCode: 1,
            stderr: "The login keychain is locked and cannot be accessed.\n"
        ),
    ])
    func lockedKeychainProducesActionableHeadlessAutoLoginDiagnostic(
        signal: LockedKeychainSignal
    ) throws {
        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            let store = DroneKeychainSecretStore(paths: paths, runner: runner)
            let secretValue = "sk-locked-keychain-secret-99999"

            // Seed a tracked reference so readSecret, deleteSecret, and verifyAllSecrets can be tested too.
            _ = try store.addSecret(
                name: "claude-key",
                value: secretValue,
                dronedBinaryPath: "/usr/local/bin/droned"
            )

            runner.setLockedError(DroneKeychainCommandOutput(
                exitCode: signal.exitCode,
                standardError: Data(signal.stderr.utf8)
            ))

            for operation in [
                { _ = try store.addSecret(name: "new-key", value: secretValue, dronedBinaryPath: "/usr/local/bin/droned") },
                { _ = try store.readSecret(name: "claude-key") },
                { try store.deleteSecret(name: "claude-key") },
                { _ = try store.verifyAllSecrets() },
                { _ = try store.revokeAllSecrets() },
            ] {
                do {
                    try operation()
                    Issue.record("Expected DroneKeychainSecretError.keychainLocked for \(signal.label)")
                } catch let error as DroneKeychainSecretError {
                    #expect(error == .keychainLocked)
                    let diagnostic = try #require(error.errorDescription)
                    let lowered = diagnostic.lowercased()
                    #expect(lowered.contains("locked"))
                    #expect(diagnostic.contains("errSecInteractionNotAllowed"))
                    #expect(lowered.contains("headless"))
                    #expect(lowered.contains("auto-login"))
                    #expect(lowered.contains("unlock"))
                    #expect(!diagnostic.contains(secretValue))
                    #expect(error.localizedDescription == diagnostic)
                }
            }

            // Failed locked-Keychain revocation must preserve tracked reference so a later retry can clean it up.
            #expect(try store.listSecretReferences() == ["claude-key"])
        }
    }
}

@Suite("Spawn Environment Builder")
struct DroneSpawnEnvironmentBuilderTests {
    @Test func builderResolvesEnvReferencesInMemoryWithoutWritingSecretsToDisk() throws {
        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            let store = DroneKeychainSecretStore(paths: paths, runner: runner)
            let anthropicSecret = "sk-ant-spawn-mem-only-alpha-11223344"
            let githubSecret = "ghp_SpawnMemOnlyBravo5566778899"

            _ = try store.addSecret(name: "anthropic-key", value: anthropicSecret, dronedBinaryPath: "/usr/local/bin/droned")
            _ = try store.addSecret(name: "github-pat", value: githubSecret, dronedBinaryPath: "/usr/local/bin/droned")

            let baseEnv = [
                "PATH": "/usr/bin:/bin",
                "TERM": "xterm-256color",
            ]
            let builder = DroneSpawnEnvironmentBuilder()
            let spawnEnv = try builder.build(
                baseEnvironment: baseEnv,
                environmentReferences: [
                    "ANTHROPIC_API_KEY": "anthropic-key",
                    "GITHUB_TOKEN": "github-pat",
                ],
                secretLookup: store.readSecret
            )

            #expect(spawnEnv.environment["PATH"] == "/usr/bin:/bin")
            #expect(spawnEnv.environment["TERM"] == "xterm-256color")
            #expect(spawnEnv.environment["ANTHROPIC_API_KEY"] == anthropicSecret)
            #expect(spawnEnv.environment["GITHUB_TOKEN"] == githubSecret)
            #expect(spawnEnv.injectedVariableNames == ["ANTHROPIC_API_KEY", "GITHUB_TOKEN"])

            // Paired scrubber catches both resolved secrets.
            #expect(spawnEnv.scrubber.containsSecret(in: "leaked \(anthropicSecret)"))
            #expect(spawnEnv.scrubber.containsSecret(in: "leaked \(githubSecret)"))

            // In-memory DroneSpawnEnvironment redacts values across formatting and reflection.
            for rendered in [spawnEnv.description, spawnEnv.debugDescription, String(reflecting: spawnEnv)] {
                #expect(!rendered.contains(anthropicSecret))
                #expect(!rendered.contains(githubSecret))
            }

            // Zero resolved secret bytes exist anywhere on disk.
            try assertNoSecretBytesUnderDirectory(tempRoot, secrets: [anthropicSecret, githubSecret])
        }
    }

    @Test func asyncBuilderResolvesEnvReferencesInMemoryAndPairsMatchingScrubber() async throws {
        let secretValue = "sk-async-secret-value-88776655"
        let builder = DroneSpawnEnvironmentBuilder()

        let spawnEnv = try await builder.build(
            baseEnvironment: ["PATH": "/usr/bin:/bin"],
            environmentReferences: ["OPENAI_API_KEY": "openai-prod"],
            secretLookup: { reference in
                await Task.yield()
                #expect(reference == "openai-prod")
                return secretValue
            }
        )

        #expect(spawnEnv.environment["OPENAI_API_KEY"] == secretValue)
        #expect(spawnEnv.injectedVariableNames == ["OPENAI_API_KEY"])
        #expect(spawnEnv.scrubber.scrubText("ok\ntoken=\(secretValue)\ndone\n") == "ok\ndone\n")
    }

    @Test(arguments: [
        "DYLD_INSERT_LIBRARIES",
        "DYLD_LIBRARY_PATH",
        "DYLD_FRAMEWORK_PATH",
        "dyld_insert_libraries",
        "LD_PRELOAD",
        "LD_LIBRARY_PATH",
        "BASH_FUNC_evil",
        "MALLOC_INSERT_LIBRARIES",
        "HOME",
        "USER",
        "SHELL",
        "TMPDIR",
        "IFS",
        "BASH_ENV",
        "GIT_SSH_COMMAND",
        "GIT_ASKPASS",
        "NODE_OPTIONS",
        "PYTHONSTARTUP",
        "PYTHONPATH",
        "RUBYOPT",
        "PERL5OPT",
        "JAVA_TOOL_OPTIONS",
        "OPENSSL_CONF",
    ])
    func builderRejectsDangerousLoaderAndRuntimeEnvVarNames(forbiddenName: String) {
        // Even if explicitly placed in permittedOverrides, always-forbidden variables must be rejected.
        let builder = DroneSpawnEnvironmentBuilder(permittedOverrides: [forbiddenName])
        var lookupInvoked = false

        #expect(throws: DroneSpawnEnvironmentError.forbiddenEnvironmentVariableName(forbiddenName)) {
            _ = try builder.build(
                baseEnvironment: ["PATH": "/usr/bin:/bin"],
                environmentReferences: [forbiddenName: "anthropic-key"],
                secretLookup: { _ in
                    lookupInvoked = true
                    return "should-never-be-read"
                }
            )
        }
        #expect(!lookupInvoked)
    }

    struct InvalidEnvVarCase: CustomTestStringConvertible, Sendable {
        let label: String
        let name: String

        var testDescription: String { label }
    }

    @Test(arguments: [
        InvalidEnvVarCase(label: "empty string", name: ""),
        InvalidEnvVarCase(label: "leading digit", name: "1LEADING_DIGIT"),
        InvalidEnvVarCase(label: "hyphen", name: "BAD-DASH"),
        InvalidEnvVarCase(label: "space", name: "HAS SPACE"),
        InvalidEnvVarCase(label: "equals sign", name: "EQUALS=SIGN"),
        InvalidEnvVarCase(label: "dot", name: "DOT.NAME"),
        InvalidEnvVarCase(label: "dollar sign", name: "$DOLLAR"),
        InvalidEnvVarCase(label: "slash", name: "SLASH/NAME"),
        InvalidEnvVarCase(label: "non-ASCII", name: "NON_ASCII_É"),
        InvalidEnvVarCase(label: "embedded NUL byte", name: "CONTAINS\0NUL"),
        InvalidEnvVarCase(
            label: "exceeds max length",
            name: String(repeating: "A", count: DroneSpawnEnvironmentBuilder.defaultMaxEnvironmentNameBytes + 1)
        ),
    ])
    func builderRejectsInvalidEnvVarIdentifiersBeforeLookup(testCase: InvalidEnvVarCase) {
        let invalidName = testCase.name
        let builder = DroneSpawnEnvironmentBuilder()
        var lookupInvoked = false

        #expect(throws: DroneSpawnEnvironmentError.invalidEnvironmentVariableName(invalidName)) {
            _ = try builder.build(
                baseEnvironment: ["PATH": "/usr/bin:/bin"],
                environmentReferences: [invalidName: "anthropic-key"],
                secretLookup: { _ in
                    lookupInvoked = true
                    return "should-never-be-read"
                }
            )
        }
        #expect(!lookupInvoked)
        #expect(!DroneKeychainSecretValidation.isValidEnvironmentVariableName(invalidName))
        #expect(!DroneAuthorization.isValidSecretEnvironmentName(invalidName))
    }

    @Test func builderProtectsBaseEnvironmentVariablesAndEnforcesReferenceLimits() throws {
        let builder = DroneSpawnEnvironmentBuilder()

        // Protected base env var cannot be overridden without explicit opt-in.
        for protectedName in ["PATH", "LANG", "LC_ALL", "TERM", "COLORTERM"] {
            #expect(throws: DroneSpawnEnvironmentError.baseEnvironmentOverrideNotPermitted(protectedName)) {
                _ = try builder.build(
                    baseEnvironment: ["PATH": "/usr/bin:/bin"],
                    environmentReferences: [protectedName: "some-ref"],
                    secretLookup: { _ in "unused-secret" }
                )
            }
        }

        // Colliding with an existing base environment variable is rejected by default.
        #expect(throws: DroneSpawnEnvironmentError.baseEnvironmentOverrideNotPermitted("CUSTOM_VAR")) {
            _ = try builder.build(
                baseEnvironment: ["CUSTOM_VAR": "base-value"],
                environmentReferences: ["CUSTOM_VAR": "some-ref"],
                secretLookup: { _ in "override-secret" }
            )
        }

        // Explicit permittedOverrides allows overriding non-forbidden custom base variables.
        let overrideBuilder = DroneSpawnEnvironmentBuilder(permittedOverrides: ["CUSTOM_VAR"])
        let resolved = try overrideBuilder.build(
            baseEnvironment: ["CUSTOM_VAR": "base-value"],
            environmentReferences: ["CUSTOM_VAR": "some-ref"],
            secretLookup: { _ in "override-secret-1234" }
        )
        #expect(resolved.environment["CUSTOM_VAR"] == "override-secret-1234")

        // Exceeding maxEnvironmentReferences fails prior to any Keychain lookup.
        var tooMany: [String: String] = [:]
        for index in 0 ... DroneSpawnEnvironmentBuilder.defaultMaxEnvironmentReferences {
            tooMany["SECRET_VAR_\(index)"] = "secret-ref-\(index)"
        }
        #expect(throws: DroneSpawnEnvironmentError.tooManyReferences(
            count: DroneSpawnEnvironmentBuilder.defaultMaxEnvironmentReferences + 1,
            maximum: DroneSpawnEnvironmentBuilder.defaultMaxEnvironmentReferences
        )) {
            _ = try builder.build(
                baseEnvironment: [:],
                environmentReferences: tooMany,
                secretLookup: { _ in "unused" }
            )
        }
    }

    @Test func builderRejectsInvalidSecretReferencesAndRedactsLookupErrors() {
        let builder = DroneSpawnEnvironmentBuilder()

        for invalidRef in ["", "../traversal", "-leading-dash", "has space", "a..b"] {
            #expect(throws: DroneSpawnEnvironmentError.invalidSecretReferenceName(invalidRef)) {
                _ = try builder.build(
                    baseEnvironment: [:],
                    environmentReferences: ["API_KEY": invalidRef],
                    secretLookup: { _ in "unused" }
                )
            }
        }

        do {
            _ = try builder.build(
                baseEnvironment: [:],
                environmentReferences: ["API_KEY": "missing-key"],
                secretLookup: { _ in throw DroneKeychainSecretError.secretNotFound(name: "missing-key") }
            )
            Issue.record("Expected secretLookupFailed")
        } catch let error as DroneSpawnEnvironmentError {
            #expect(error == .secretLookupFailed(reference: "missing-key"))
            #expect(error.description.contains("missing-key"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(throws: DroneSpawnEnvironmentError.invalidSecretValue(reference: "nul-key")) {
            _ = try builder.build(
                baseEnvironment: [:],
                environmentReferences: ["API_KEY": "nul-key"],
                secretLookup: { _ in "bad\0value" }
            )
        }
    }

    @Test func resolveEnvironmentDeduplicatesSecretValuesAndCachesRepeatedReads() throws {
        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            let store = DroneKeychainSecretStore(paths: paths, runner: runner)
            let sharedSecret = "sk-shared-api-credential-42424242"
            _ = try store.addSecret(name: "shared-key", value: sharedSecret, dronedBinaryPath: "/usr/local/bin/droned")
            runner.clearRecordedInvocations()

            let resolved = try store.resolveEnvironment(references: [
                "PRIMARY_API_KEY": "shared-key",
                "FALLBACK_API_KEY": "shared-key",
            ])

            #expect(resolved.environment == [
                "PRIMARY_API_KEY": sharedSecret,
                "FALLBACK_API_KEY": sharedSecret,
            ])
            #expect(resolved.secretValues == [sharedSecret])
            // Repeated lookup of the same reference hits the in-memory read cache (only 1 Keychain call).
            #expect(runner.recordedInvocations().count == 1)

            // DroneResolvedSecrets redacts values in description, debugDescription, and Mirror.
            #expect(resolved.description == "<redacted>")
            #expect(resolved.debugDescription == "<redacted>")
            #expect(!String(reflecting: resolved).contains(sharedSecret))
            #expect(resolved.customMirror.children.isEmpty)

            // Also verify store.resolveEnvironment rejects dangerous variable names directly.
            #expect(throws: DroneKeychainSecretError.invalidEnvironmentVariableName) {
                try store.resolveEnvironment(references: ["DYLD_INSERT_LIBRARIES": "shared-key"])
            }
        }
    }

    @Test func processRunnerInjectsResolvedSecretAndScrubsLeakedOutputEndToEnd() throws {
        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            let store = DroneKeychainSecretStore(paths: paths, runner: runner)
            let secretValue = "sk-e2e-process-secret-Zx9/a+b=998877"
            _ = try store.addSecret(name: "e2e-key", value: secretValue, dronedBinaryPath: "/usr/local/bin/droned")

            let spawnEnv = try DroneSpawnEnvironmentBuilder().build(
                baseEnvironment: ["PATH": "/usr/bin:/bin"],
                environmentReferences: ["ANTHROPIC_API_KEY": "e2e-key"],
                secretLookup: store.readSecret
            )

            let script = """
            printf 'before-line\\n'
            printf 'secret-len=%d\\n' "${#ANTHROPIC_API_KEY}"
            printf 'raw-leak=%s\\n' "$ANTHROPIC_API_KEY"
            printf 'stderr-leak=%s\\n' "$ANTHROPIC_API_KEY" >&2
            printf 'after-line\\n'
            """
            let operation = DroneProcessOperation(
                executablePath: "/bin/sh",
                arguments: ["-c", script],
                timeoutMilliseconds: 5_000
            )
            let control = DroneProcessGroupControl(gracePeriod: 0.25, exitTimeout: 2)
            var stdoutBytes = Data()
            var stderrBytes = Data()

            let outcome = try DroneProcessRunner.run(
                operation: operation,
                currentDirectory: tempRoot,
                environment: spawnEnv.environment,
                control: control,
                outputScrubber: spawnEnv.scrubber,
                onOutput: { stream, chunk in
                    switch stream {
                    case .standardOutput: stdoutBytes.append(chunk)
                    case .standardError: stderrBytes.append(chunk)
                    }
                },
                onTruncated: { _ in }
            )

            #expect(outcome.exitCode == 0)
            let renderedStdout = String(decoding: stdoutBytes, as: UTF8.self)
            let renderedStderr = String(decoding: stderrBytes, as: UTF8.self)
            #expect(renderedStdout == "before-line\nsecret-len=\(secretValue.count)\nafter-line\n")
            #expect(renderedStderr.isEmpty)
            #expect(!renderedStdout.contains(secretValue))
            #expect(!renderedStderr.contains(secretValue))
        }
    }
}

@Suite("Output Secret Scrubber")
struct DroneSecretScrubberTests {
    private static let complexSecret = "sk-ant-api03-Zx9/a+b=c d&e?f#g!1234567890"

    @Test func scrubberStripsRawBase64AndPercentEncodedLinesWhilePreservingUnrelatedOutput() throws {
        let secret = Self.complexSecret
        let scrubber = DroneSecretScrubber(secretValues: [secret])

        let base64Standard = Data(secret.utf8).base64EncodedString()
        let base64Unpadded = base64Standard.replacingOccurrences(of: "=", with: "")
        let base64URLSafe = base64Unpadded
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        let percentUpper = percentEncodeRFC3986(secret, uppercase: true, spaceAsPlus: false)
        let percentLower = percentEncodeRFC3986(secret, uppercase: false, spaceAsPlus: false)
        let formEncoded = percentEncodeRFC3986(secret, uppercase: true, spaceAsPlus: true)
        let queryEncoded = try #require(secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))

        let input = [
            "build: compiling target DroneTests\n",
            "DEBUG raw token=\(secret)\n",
            "build: step 2 ok\r\n",
            "Authorization: Bearer \(base64Standard)\n",
            "\n",
            "unpadded-b64: \(base64Unpadded)\r\n",
            "urlsafe-b64: \(base64URLSafe)\n",
            "https://api.example.invalid/v1?key=\(percentUpper)\n",
            "https://api.example.invalid/v2?key=\(percentLower)\r\n",
            "body: token=\(formEncoded)\n",
            "query: ?k=\(queryEncoded)\n",
            "summary: 42 tests passed ✓ 🚀\n",
            "final-unterminated-safe-line",
        ].joined()

        let expected = [
            "build: compiling target DroneTests\n",
            "build: step 2 ok\r\n",
            "\n",
            "summary: 42 tests passed ✓ 🚀\n",
            "final-unterminated-safe-line",
        ].joined()

        let scrubbed = scrubber.scrubText(input)
        #expect(scrubbed == expected)
        #expect(scrubber.assertNoSecretsInLog(scrubbed))
        for variant in [
            secret, base64Standard, base64Unpadded, base64URLSafe,
            percentUpper, percentLower, formEncoded, queryEncoded,
        ] {
            #expect(!scrubbed.contains(variant))
        }
    }

    @Test func scrubberStripsShiftedBase64ANSISplitAndJSONEscapedSecretLines() {
        let secret = "sk-ansi/quote\"slash\\secret-987654321"
        let scrubber = DroneSecretScrubber(secretValues: [secret])

        // HTTP Basic auth shifts Base64 alignment by prefixing "user:".
        let basicAuth1 = Data(("a:" + secret).utf8).base64EncodedString()
        let basicAuth2 = Data(("ab:" + secret).utf8).base64EncodedString()
        let ansiSplit = "\u{1B}[31msk-ansi/quote\"\u{1B}[0m\u{1B}[1mslash\\secret-987654321\u{1B}[0m"
        let jsonEscaped = "sk-ansi/quote\\\"slash\\\\secret-987654321"
        let jsonSlashEscaped = "sk-ansi\\/quote\\\"slash\\\\secret-987654321"

        let input = [
            "safe-before\n",
            "Authorization: Basic \(basicAuth1)\n",
            "Authorization: Basic \(basicAuth2)\n",
            "colored: \(ansiSplit)\n",
            "{\"secret\":\"\(jsonEscaped)\"}\n",
            "{\"secret\":\"\(jsonSlashEscaped)\"}\n",
            "safe-after\n",
        ].joined()

        let scrubbed = scrubber.scrubText(input)
        #expect(scrubbed == "safe-before\nsafe-after\n")
    }

    @Test func scrubberReplaceLineModePreservesLineEndingsAndRedactsSecrets() {
        let secret = "sk-replace-mode-secret-55667788"
        let placeholder = "[REDACTED]"
        let scrubber = DroneSecretScrubber(
            secretValues: [secret],
            mode: .replaceLine(placeholder: placeholder)
        )

        let input = "keep-1\nleak=\(secret)\r\nkeep-2\nfinal-leak=\(secret)"
        let scrubbed = scrubber.scrubText(input)

        #expect(scrubbed == "keep-1\n\(placeholder)\r\nkeep-2\n\(placeholder)")
        #expect(!scrubbed.contains(secret))
    }

    @Test func scrubberHandlesMultilineSecretsAndRedactsSelfDescriptions() {
        let multilineSecret = "-----BEGIN FAKE KEY-----\nMIIEowIBAAKCAQEAtokenLineOne\nsecondSecretBodyLine999\n-----END FAKE KEY-----"
        let scrubber = DroneSecretScrubber(secretValues: [multilineSecret])

        let input = [
            "safe-header\n",
            "copied line: MIIEowIBAAKCAQEAtokenLineOne\n",
            "middle-safe\n",
            "copied line 2: secondSecretBodyLine999\n",
            "safe-footer\n",
        ].joined()

        #expect(scrubber.scrubText(input) == "safe-header\nmiddle-safe\nsafe-footer\n")
        #expect(!scrubber.description.contains("MIIEowIBAAKCAQEAtokenLineOne"))
        #expect(!scrubber.debugDescription.contains("secondSecretBodyLine999"))
        #expect(!String(reflecting: scrubber).contains("BEGIN FAKE KEY"))
    }

    @Test(arguments: [1, 2, 3, 5, 7, 13, 19, 64])
    func streamingScrubberHandlesArbitraryFixedChunkBoundaries(chunkSize: Int) {
        let secret = Self.complexSecret
        let base64Secret = Data(secret.utf8).base64EncodedString()
        let percentSecret = percentEncodeRFC3986(secret, uppercase: true, spaceAsPlus: false)

        let fullText = [
            "line-1: starting agent job\n",
            "line-2: RAW=\(secret)\n",
            "line-3: safe CRLF line\r\n",
            "line-4: B64=\(base64Secret)\r\n",
            "line-5: safe utf8 ✓ 🚀\n",
            "line-6: PCT=\(percentSecret)\n",
            "line-7: trailing safe line without newline",
        ].joined()
        let fullData = Data(fullText.utf8)

        let scrubber = DroneSecretScrubber(secretValues: [secret])
        let expected = scrubber.scrubData(fullData)

        var streaming = scrubber.makeStreamingScrubber()
        var reassembled = Data()

        var offset = fullData.startIndex
        while offset < fullData.endIndex {
            let end = min(offset + chunkSize, fullData.endIndex)
            let emitted = streaming.scrub(Data(fullData[offset ..< end]))
            #expect(!scrubber.containsSecret(in: emitted))
            reassembled.append(emitted)
            offset = end
        }
        let trailing = streaming.finish()
        #expect(!scrubber.containsSecret(in: trailing))
        reassembled.append(trailing)

        #expect(reassembled == expected)
        #expect(streaming.strippedLineCount == 3)
        #expect(!streaming.hasPendingData)
    }

    @Test func streamingScrubberHandlesUnevenSplitsAcrossSecretAndNeverLeaksPartialSecretLines() {
        let secret = "sk-split-boundary-secret-ABCDEF123456"
        var streaming = DroneStreamingSecretScrubber(secretValues: [secret])

        // Chunk 1: safe line + start of secret line (before secret even finishes).
        let out1 = streaming.scrubText("safe-1\nAuthorization: Bearer sk-split-")
        // The incomplete line must be held back so zero bytes of the secret line leak.
        #expect(out1 == "safe-1\n")
        #expect(streaming.hasPendingData)

        // Chunk 2: middle fragment of the secret without newline.
        let out2 = streaming.scrubText("boundary-secret-")
        #expect(out2.isEmpty)

        // Chunk 3: end of secret + CRLF + start of next safe line.
        let out3 = streaming.scrubText("ABCDEF123456\r\nsafe-2")
        #expect(out3.isEmpty)
        #expect(streaming.strippedLineCount == 1)

        // Chunk 4: newline finishing safe-2 + an unterminated trailing secret line at EOF.
        let out4 = streaming.scrubText("\nEOF-leak=sk-split-boundary-secret-ABCDEF123456")
        #expect(out4 == "safe-2\n")

        // EOF finish() must drop the unterminated trailing secret line cleanly.
        let out5 = streaming.finishText()
        #expect(out5.isEmpty)
        #expect(streaming.strippedLineCount == 2)
        #expect(!streaming.hasPendingData)

        // Reset clears counters and pending buffers.
        streaming.reset()
        #expect(streaming.strippedLineCount == 0)
        #expect(streaming.bufferedByteCount == 0)
    }

    @Test func streamingScrubberHandlesLongLinesBeyondBufferLimitAndUnterminatedEOF() {
        let secret = "sk-long-line-secret-99887766"
        let scrubber = DroneSecretScrubber(secretValues: [secret], includeEncodedVariants: false)
        // Small buffer forces safe prefix eviction while retaining enough overlap to catch split secrets.
        var streaming = scrubber.makeStreamingScrubber(maxLineBufferBytes: 48)

        let longPrefix = String(repeating: "x", count: 80)
        let splitIndex = secret.index(secret.startIndex, offsetBy: 10)
        let firstHalf = String(secret[..<splitIndex])
        let secondHalf = String(secret[splitIndex...])

        let chunkA = streaming.scrubText("\(longPrefix)\(firstHalf)")
        let chunkB = streaming.scrubText("\(secondHalf) trailing-after-secret\nsafe-next\n")
        let chunkC = streaming.finishText()

        let combined = chunkA + chunkB + chunkC
        #expect(!combined.contains(secret))
        #expect(!combined.contains("trailing-after-secret"))
        #expect(combined.hasSuffix("safe-next\n"))
        #expect(streaming.strippedLineCount == 1)
    }
}

@Suite("Serialized Payload & Wire Frame Secret Hygiene")
struct DroneSecretSerializationTests {
    @Test func requestJSONControlPayloadsAndWireFramesContainZeroPlaintextSecrets() throws {
        try withTemporaryDirectory { tempRoot in
            let paths = makeIsolatedPaths(under: tempRoot)
            try paths.prepareWorkerDirectories()

            let runner = MockKeychainCommandRunner()
            let store = DroneKeychainSecretStore(paths: paths, runner: runner)
            let anthropicSecret = "sk-ant-wire-hygiene-secret-Alpha123456789"
            let githubSecret = "ghp_WireHygieneSecretBravo987654321"

            let addAnthropic = try store.addSecret(
                name: "anthropic-api-key",
                value: anthropicSecret,
                dronedBinaryPath: "/usr/local/bin/droned"
            )
            let addGithub = try store.addSecret(
                name: "github-token",
                value: githubSecret,
                dronedBinaryPath: "/usr/local/bin/droned"
            )

            let spawnEnv = try DroneSpawnEnvironmentBuilder().build(
                baseEnvironment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                environmentReferences: [
                    "ANTHROPIC_API_KEY": "anthropic-api-key",
                    "GITHUB_TOKEN": "github-token",
                ],
                secretLookup: store.readSecret
            )
            let scrubber = spawnEnv.scrubber

            let workspaceID = DroneWorkspaceIDs.default
            let requestID = UUID()
            let sessionID = DroneSessionID()
            let idempotencyKey = "idem-secret-hygiene-0001"
            let lease = DroneToolLease(
                id: UUID(),
                controllerID: UUID(),
                droneID: UUID(),
                jobID: DroneJobID(),
                workspaceID: workspaceID,
                expiresAt: Date().timeIntervalSince1970 + 600
            )

            // 1. Session create envelope (JSON + framed wire record) with envReferences only.
            let createEnvelope = DroneEnvelope(
                kind: .create,
                requestID: requestID,
                idempotencyKey: idempotencyKey,
                body: .create(DroneCreateBody(
                    workspaceID: workspaceID,
                    environment: ["TERM": "xterm-256color"],
                    columns: 120,
                    rows: 40,
                    workspaceKey: "made-main",
                    envReferences: [
                        "ANTHROPIC_API_KEY": "anthropic-api-key",
                        "GITHUB_TOKEN": "github-token",
                    ],
                    harness: "claude-code",
                    commandTemplate: ["claude", "-p", "run tests"]
                ))
            )
            let createJSON = try DroneProtocolCodec.encode(createEnvelope)
            let createFramed = try DroneWire.frame(createJSON)

            // 2. Tool process run envelope with envReferences only.
            let toolRunEnvelope = DroneEnvelope(
                kind: .toolRun,
                requestID: UUID(),
                lease: lease,
                idempotencyKey: "idem-tool-run-secret-0002",
                body: .toolRun(DroneToolProcessRequest(
                    executable: "claude",
                    arguments: ["-p", "fix tests"],
                    environment: ["TERM": "xterm-256color"],
                    envReferences: ["ANTHROPIC_API_KEY": "anthropic-api-key"]
                ))
            )
            let toolRunJSON = try DroneProtocolCodec.encode(toolRunEnvelope)
            let toolRunNegotiated = try DroneProtocolCodec.encodeNegotiated(toolRunEnvelope, allowBinary: true)

            // 3. Durable DroneJobRequest persisted JSON.
            let jobRequest = DroneJobRequest(
                workspaceID: workspaceID,
                operation: .process(DroneProcessOperation(executablePath: "/usr/bin/env")),
                environment: ["TERM": "xterm-256color"],
                workspaceKey: "made-main",
                environmentReferences: [
                    "ANTHROPIC_API_KEY": "anthropic-api-key",
                    "GITHUB_TOKEN": "github-token",
                ]
            )
            let jobRequestJSON = try JSONEncoder().encode(jobRequest)

            // 4. Local control plane request & response (carrying reference metadata only).
            let controlRequestJSON = try DroneControlCodec.encode(
                DroneControlRequest(command: "secrets-verify", secretName: "anthropic-api-key")
            )
            var controlResponse = DroneControlResponse(paths: paths)
            let metadata = try store.listSecretReferenceMetadata()
            controlResponse.secretReferenceCount = metadata.count
            controlResponse.secretReferences = metadata
            let controlResponseJSON = try DroneControlCodec.encode(controlResponse)

            // 5. Verification results & on-disk secret-refs.json.
            let verificationJSON = try JSONEncoder().encode([addAnthropic, addGithub])
            let indexDiskBytes = try Data(contentsOf: paths.secretReferencesIndex)

            // 6. Scrubbed outbound PTY output and toolOutput envelopes (JSON and binary.v1).
            let rawStream = Data("running tests\nsecret=\(anthropicSecret)\ntoken=\(githubSecret)\nall green\n".utf8)
            let scrubbedStream = scrubber.scrubData(rawStream)
            let ptyOutputEnvelope = DroneEnvelope(
                kind: .output,
                sessionID: sessionID,
                body: .output(DroneOutputBody(sequence: 1, offset: 0, data: scrubbedStream, isFinal: false))
            )
            let ptyOutputJSON = try DroneProtocolCodec.encode(ptyOutputEnvelope)
            let ptyOutputBinary = try DroneProtocolCodec.encodeNegotiated(ptyOutputEnvelope, allowBinary: true)

            let toolOutputEnvelope = DroneEnvelope(
                kind: .toolOutput,
                requestID: UUID(),
                lease: lease,
                idempotencyKey: "idem-tool-out-secret-0003",
                body: .toolOutput(DroneToolOutputBody(
                    sequence: 1,
                    offset: 0,
                    stream: .standardOutput,
                    data: scrubbedStream,
                    truncated: false
                ))
            )
            let toolOutputJSON = try DroneProtocolCodec.encode(toolOutputEnvelope)
            let toolOutputBinary = try DroneProtocolCodec.encodeNegotiated(toolOutputEnvelope, allowBinary: true)

            // Every single serialized request, control message, persisted record, and wire frame must be clean.
            let allPayloads: [(name: String, data: Data)] = [
                ("createJSON", createJSON),
                ("createFramed", createFramed),
                ("toolRunJSON", toolRunJSON),
                ("toolRunNegotiated", toolRunNegotiated),
                ("jobRequestJSON", jobRequestJSON),
                ("controlRequestJSON", controlRequestJSON),
                ("controlResponseJSON", controlResponseJSON),
                ("verificationJSON", verificationJSON),
                ("indexDiskBytes", indexDiskBytes),
                ("ptyOutputJSON", ptyOutputJSON),
                ("ptyOutputBinary", ptyOutputBinary),
                ("toolOutputJSON", toolOutputJSON),
                ("toolOutputBinary", toolOutputBinary),
            ]
            for payload in allPayloads {
                #expect(
                    scrubber.assertNoSecretsInSerializedPayload(payload.data),
                    "Secret leaked into serialized payload '\(payload.name)'"
                )
            }

            // Confirm reference names travel over the wire while plaintext values never do.
            let createString = String(decoding: createJSON, as: UTF8.self)
            #expect(createString.contains("anthropic-api-key"))
            #expect(createString.contains("github-token"))
            #expect(!createString.contains(anthropicSecret))
            #expect(!createString.contains(githubSecret))
        }
    }

    @Test func assertNoSecretsDetectsPlaintextUnicodeEscapedAndBase64LeaksInJSONAndLogs() throws {
        let secret = "sk-leak-detector-secret-77889900"
        let scrubber = DroneSecretScrubber(secretValues: [secret])

        // 1. Plaintext JSON string value leak.
        let plaintextJSON = Data("{\"env\":{\"ANTHROPIC_API_KEY\":\"\(secret)\"}}".utf8)
        #expect(!scrubber.assertNoSecretsInSerializedPayload(plaintextJSON))

        // 2. JSON unicode-escaped leak (\u0073 == 's', \u006b == 'k').
        let escapedTail = String(secret.dropFirst(2))
        let unicodeEscapedJSON = Data("{\"payload\":\"\\u0073\\u006b\(escapedTail)\"}".utf8)
        #expect(!scrubber.assertNoSecretsInSerializedPayload(unicodeEscapedJSON))

        // 3. Base64-encoded leak inside a JSON Data field (e.g. an unscrubbed DroneOutputBody).
        let unscrubbedOutput = DroneEnvelope(
            kind: .output,
            sessionID: DroneSessionID(),
            body: .output(DroneOutputBody(
                sequence: 1,
                offset: 0,
                data: Data("unscrubbed: \(secret)\n".utf8),
                isFinal: false
            ))
        )
        let unscrubbedJSON = try DroneProtocolCodec.encode(unscrubbedOutput)
        #expect(!scrubber.assertNoSecretsInSerializedPayload(unscrubbedJSON))

        // 4. Leak inside a JSON dictionary key.
        let keyLeakJSON = Data("{\"\(secret)\":\"ok\"}".utf8)
        #expect(!scrubber.assertNoSecretsInSerializedPayload(keyLeakJSON))

        // 5. Clean JSON and clean vs leaking logs.
        let cleanJSON = Data("{\"envReferences\":{\"ANTHROPIC_API_KEY\":\"anthropic-api-key\"}}".utf8)
        #expect(scrubber.assertNoSecretsInSerializedPayload(cleanJSON))
        #expect(scrubber.assertNoSecretsInLog("resolved reference anthropic-api-key"))
        #expect(!scrubber.assertNoSecretsInLog("error: token \(secret) rejected"))
    }

    @Test func protocolAuthorizationRejectsDangerousEnvReferencesOnTheWire() {
        let dangerousCreate = DroneEnvelope(
            kind: .create,
            requestID: UUID(),
            idempotencyKey: "idem-dangerous-env-ref-0001",
            body: .create(DroneCreateBody(
                workspaceID: DroneWorkspaceIDs.default,
                environment: ["TERM": "xterm-256color"],
                columns: 80,
                rows: 24,
                envReferences: ["DYLD_INSERT_LIBRARIES": "evil-dylib"]
            ))
        )

        #expect(throws: DroneProtocolError.unauthorized) {
            try DroneProtocolCodec.encode(dangerousCreate)
        }
    }
}

// MARK: - Test Support & Injectable Keychain Mock

private final class MockKeychainCommandRunner: DroneKeychainCommandRunner {
    struct Invocation: Equatable, Sendable {
        let arguments: [String]
        let timeout: TimeInterval
    }

    struct StoredItem: Equatable, Sendable {
        var value: String
        var aclBinaryPaths: [String]
    }

    private struct ItemKey: Hashable, Sendable {
        let service: String
        let account: String
        let keychainPath: String?
    }

    private struct State: Sendable {
        var items: [ItemKey: StoredItem] = [:]
        var invocations: [Invocation] = []
        var lockedError: DroneKeychainCommandOutput?
        var tamperedReadBack: [String: String] = [:]
        var trailingNewline: String = "\n"
    }

    private let state = Mutex(State())

    func recordedInvocations() -> [Invocation] {
        state.withLock { $0.invocations }
    }

    func clearRecordedInvocations() {
        state.withLock { $0.invocations.removeAll() }
    }

    func storedItem(service: String, account: String, keychainPath: String? = nil) -> StoredItem? {
        state.withLock {
            $0.items[ItemKey(service: service, account: account, keychainPath: keychainPath)]
        }
    }

    func removeItemDirectly(service: String, account: String, keychainPath: String? = nil) {
        state.withLock {
            _ = $0.items.removeValue(forKey: ItemKey(service: service, account: account, keychainPath: keychainPath))
        }
    }

    func setLockedError(_ output: DroneKeychainCommandOutput?) {
        state.withLock { $0.lockedError = output }
    }

    func setTamperedReadBack(account: String, value: String) {
        state.withLock { $0.tamperedReadBack[account] = value }
    }

    func setTrailingNewline(_ newline: String) {
        state.withLock { $0.trailingNewline = newline }
    }

    func run(arguments: [String], timeout: TimeInterval) throws -> DroneKeychainCommandOutput {
        state.withLock { state in
            state.invocations.append(Invocation(arguments: arguments, timeout: timeout))
            if let lockedError = state.lockedError {
                return lockedError
            }
            guard let subcommand = arguments.first else {
                return DroneKeychainCommandOutput(exitCode: 2, standardError: Data("missing subcommand\n".utf8))
            }
            switch subcommand {
            case "add-generic-password":
                return handleAdd(Array(arguments.dropFirst()), state: &state)
            case "find-generic-password":
                return handleFind(Array(arguments.dropFirst()), state: &state)
            case "delete-generic-password":
                return handleDelete(Array(arguments.dropFirst()), state: &state)
            default:
                return DroneKeychainCommandOutput(
                    exitCode: 2,
                    standardError: Data("unsupported subcommand: \(subcommand)\n".utf8)
                )
            }
        }
    }

    private func handleAdd(_ args: [String], state: inout State) -> DroneKeychainCommandOutput {
        var service: String?
        var account: String?
        var password: String?
        var aclPaths: [String] = []
        var keychainPath: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-U":
                index += 1
            case "-s" where index + 1 < args.count:
                service = args[index + 1]
                index += 2
            case "-a" where index + 1 < args.count:
                account = args[index + 1]
                index += 2
            case "-w" where index + 1 < args.count:
                password = args[index + 1]
                index += 2
            case "-T" where index + 1 < args.count:
                aclPaths.append(args[index + 1])
                index += 2
            default:
                keychainPath = arg
                index += 1
            }
        }
        guard let service, let account, let password else {
            return DroneKeychainCommandOutput(exitCode: 50, standardError: Data("missing required flags\n".utf8))
        }
        let key = ItemKey(service: service, account: account, keychainPath: keychainPath)
        state.items[key] = StoredItem(value: password, aclBinaryPaths: aclPaths)
        return DroneKeychainCommandOutput(exitCode: 0)
    }

    private func handleFind(_ args: [String], state: inout State) -> DroneKeychainCommandOutput {
        var service: String?
        var account: String?
        var keychainPath: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-w":
                index += 1
            case "-s" where index + 1 < args.count:
                service = args[index + 1]
                index += 2
            case "-a" where index + 1 < args.count:
                account = args[index + 1]
                index += 2
            default:
                keychainPath = arg
                index += 1
            }
        }
        guard let service, let account else {
            return DroneKeychainCommandOutput(exitCode: 50, standardError: Data("missing required flags\n".utf8))
        }
        if let tampered = state.tamperedReadBack[account] {
            return DroneKeychainCommandOutput(
                exitCode: 0,
                standardOutput: Data("\(tampered)\(state.trailingNewline)".utf8)
            )
        }
        let key = ItemKey(service: service, account: account, keychainPath: keychainPath)
        guard let item = state.items[key] else {
            return DroneKeychainCommandOutput(
                exitCode: 44,
                standardError: Data("security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain.\n".utf8)
            )
        }
        return DroneKeychainCommandOutput(
            exitCode: 0,
            standardOutput: Data("\(item.value)\(state.trailingNewline)".utf8)
        )
    }

    private func handleDelete(_ args: [String], state: inout State) -> DroneKeychainCommandOutput {
        var service: String?
        var account: String?
        var keychainPath: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-s" where index + 1 < args.count:
                service = args[index + 1]
                index += 2
            case "-a" where index + 1 < args.count:
                account = args[index + 1]
                index += 2
            default:
                keychainPath = arg
                index += 1
            }
        }
        guard let service, let account else {
            return DroneKeychainCommandOutput(exitCode: 50, standardError: Data("missing required flags\n".utf8))
        }
        let key = ItemKey(service: service, account: account, keychainPath: keychainPath)
        guard state.items.removeValue(forKey: key) != nil else {
            return DroneKeychainCommandOutput(
                exitCode: 44,
                standardError: Data("security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain.\n".utf8)
            )
        }
        return DroneKeychainCommandOutput(exitCode: 0)
    }
}

private func withTemporaryDirectory<T>(_ body: (URL) throws -> T) throws -> T {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("drone-secrets-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try DroneFileSystem.setMode(0o700, for: root)
    defer { try? FileManager.default.removeItem(at: root) }
    return try body(root)
}

private func makeIsolatedPaths(under tempRoot: URL) -> DronePaths {
    DronePaths(environment: [
        "BLAU_DRONE_ROOT": tempRoot.appendingPathComponent("worker", isDirectory: true).path,
        "BLAU_DRONE_LABEL": "app.blau.drone.secrets.test",
    ])
}

private func assertNoSecretBytesUnderDirectory(_ directory: URL, secrets: [String]) throws {
    let scrubber = DroneSecretScrubber(secretValues: secrets)
    let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: [.isRegularFileKey]
    )
    while let fileURL = enumerator?.nextObject() as? URL {
        let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { continue }
        let bytes = try Data(contentsOf: fileURL)
        #expect(
            scrubber.assertNoSecretsInSerializedPayload(bytes),
            "Plaintext or encoded secret leaked into file on disk: \(fileURL.path)"
        )
    }
}

private func percentEncodeRFC3986(_ value: String, uppercase: Bool, spaceAsPlus: Bool) -> String {
    let hex = Array((uppercase ? "0123456789ABCDEF" : "0123456789abcdef").utf8)
    var output: [UInt8] = []
    for byte in value.utf8 {
        let isUnreserved = (0x30 ... 0x39).contains(byte)
            || (0x41 ... 0x5A).contains(byte)
            || (0x61 ... 0x7A).contains(byte)
            || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
        if isUnreserved {
            output.append(byte)
        } else if spaceAsPlus && byte == 0x20 {
            output.append(0x2B)
        } else {
            output.append(0x25)
            output.append(hex[Int(byte >> 4)])
            output.append(hex[Int(byte & 0x0F)])
        }
    }
    return String(decoding: output, as: UTF8.self)
}
