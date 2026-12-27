import CryptoKit
import Foundation
import XCTest

@testable import Walkie

final class DroneProtocolTests: XCTestCase {
    func testCreateAndOutputRoundtripWithTypedIdentifiers() throws {
        let request = makeCreate(idempotencyKey: "create-request-0001")
        XCTAssertEqual(try DroneProtocolCodec.decode(DroneProtocolCodec.encode(request)), request)

        let session = DroneSessionID()
        let output = DroneEnvelope(
            kind: .output,
            sessionID: session,
            body: .output(DroneOutputBody(
                sequence: 8,
                offset: 4_096,
                data: Data("bounded output".utf8),
                isFinal: false
            ))
        )
        XCTAssertEqual(try DroneProtocolCodec.decode(DroneProtocolCodec.encode(output)), output)
        XCTAssertNotEqual(DroneSessionID(rawValue: session.rawValue), DroneSessionID())
        XCTAssertEqual(DroneJobID(rawValue: session.rawValue).rawValue, session.rawValue)
    }

    func testMalformedUnknownVersionKindAndOversizeInputAreRejected() throws {
        let request = makeCreate(idempotencyKey: "create-request-0002")
        let unsupported = DroneEnvelope(
            version: 2,
            kind: request.kind,
            requestID: request.requestID,
            idempotencyKey: request.idempotencyKey,
            body: request.body
        )
        XCTAssertThrowsError(try DroneProtocolCodec.encode(unsupported)) {
            XCTAssertEqual($0 as? DroneProtocolError, .unsupportedVersion)
        }

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: DroneProtocolCodec.encode(request)) as? [String: Any]
        )
        object["kind"] = "futureExecution"
        XCTAssertThrowsError(try DroneProtocolCodec.decode(JSONSerialization.data(withJSONObject: object)))

        let oversized = DroneEnvelope(
            kind: .output,
            sessionID: DroneSessionID(),
            body: .output(DroneOutputBody(
                sequence: 0,
                offset: 0,
                data: Data(repeating: 1, count: DroneLimits.maxOutputChunkBytes + 1),
                isFinal: false
            ))
        )
        XCTAssertThrowsError(try DroneProtocolCodec.encode(oversized))
        XCTAssertThrowsError(try DroneProtocolCodec.decode(Data()))
    }

    func testLengthPrefixAndIncrementalDecoderFailBeforeLargeAllocation() throws {
        XCTAssertThrowsError(try DroneWire.payloadLength(Data([0, 0, 0, 0])))
        XCTAssertThrowsError(try DroneWire.payloadLength(Data([0xFF, 0xFF, 0xFF, 0xFF])))

        let record = Data("abc".utf8)
        let framed = try DroneWire.frame(record)
        var decoder = DroneWire.StreamDecoder()
        XCTAssertEqual(try decoder.append(framed.prefix(2)).get(), [])
        XCTAssertEqual(try decoder.append(framed.dropFirst(2)).get(), [record])

        let violation = decoder.append(Data([0x7F, 0xFF, 0xFF, 0xFF]))
        guard case .failure(.messageTooLarge) = violation else {
            return XCTFail("expected an over-budget prefix to poison the stream")
        }
        XCTAssertTrue(decoder.buffer.isEmpty)
    }

    func testEverySessionTransitionAndDisconnectRetainExecutionUntilClose() throws {
        var machine = DroneSessionStateMachine()
        XCTAssertEqual(machine.state, .detached)
        try machine.apply(.attach)
        XCTAssertEqual(machine.state, .attached)
        try machine.apply(.input)
        try machine.apply(.resize)
        try machine.apply(.cancel)
        XCTAssertEqual(machine.state, .attached)
        try machine.apply(.disconnect)
        XCTAssertEqual(machine.state, .detached)
        try machine.apply(.reconnect)
        try machine.apply(.detach)
        XCTAssertEqual(machine.state, .detached)
        try machine.apply(.cancel)
        try machine.apply(.close)
        try machine.apply(.close)
        XCTAssertEqual(machine.state, .closed)
        XCTAssertThrowsError(try machine.apply(.attach))
        XCTAssertThrowsError(try machine.apply(.input))
        XCTAssertThrowsError(try machine.apply(.cancel))
    }

    func testIdempotentCreateRetryAndConflictingReuse() throws {
        let request = makeCreate(idempotencyKey: "create-request-0003")
        let response = createdResponse(for: request)
        var ledger = DroneIdempotencyLedger(maximumEntries: 1)

        try ledger.store(request: request, response: response, now: 100)
        XCTAssertEqual(try ledger.response(for: request, now: 101), response)
        try ledger.store(request: request, response: response, now: 101)
        XCTAssertEqual(ledger.count, 1)

        let conflicting = makeCreate(idempotencyKey: "create-request-0003")
        XCTAssertThrowsError(try ledger.response(for: conflicting, now: 101)) {
            XCTAssertEqual($0 as? DroneProtocolError, .idempotencyConflict)
        }
        let second = makeCreate(idempotencyKey: "create-request-0004")
        XCTAssertThrowsError(
            try ledger.store(request: second, response: createdResponse(for: second), now: 102)
        ) { XCTAssertEqual($0 as? DroneProtocolError, .resourceLimit) }

        XCTAssertNil(try ledger.response(
            for: request,
            now: 100 + DroneLimits.idempotencyLifetime
        ))
        try ledger.store(request: second, response: createdResponse(for: second), now: 102)
        XCTAssertEqual(ledger.count, 1)
    }

    func testWorkspaceAndEnvironmentAuthorizationAreProtocolChecks() throws {
        let workspace = UUID()
        let create = DroneCreateBody(
            workspaceID: workspace,
            environment: ["TERM": "xterm-256color", "API_TOKEN": "must-not-cross"],
            columns: 80,
            rows: 24
        )
        XCTAssertThrowsError(try DroneAuthorization.authorize(
            create: create,
            registeredWorkspaces: [workspace]
        )) { XCTAssertEqual($0 as? DroneProtocolError, .unauthorized) }

        let allowed = DroneCreateBody(
            workspaceID: workspace,
            environment: ["TERM": "xterm-256color"],
            columns: 80,
            rows: 24
        )
        XCTAssertNoThrow(try DroneAuthorization.authorize(
            create: allowed,
            registeredWorkspaces: [workspace]
        ))
        XCTAssertThrowsError(try DroneAuthorization.authorize(
            create: allowed,
            registeredWorkspaces: []
        ))
    }

    func testUnifiedEnvironmentPolicyRejectsForbiddenSecretTargets() throws {
        let workspace = UUID()
        let forbiddenNames = [
            "MALLOC_INSERT_LIBRARIES",
            "DYLD_INSERT_LIBRARIES",
            "LD_PRELOAD",
            "BASH_FUNC_evil",
            "SHELLOPTS",
            "PS4",
            "GIT_EXTERNAL_DIFF",
            "PYTHONHOME",
            "RUBYLIB",
            "PERL5LIB",
            "JAVA_TOOL_OPTIONS",
            "_JAVA_OPTIONS",
            "OPENSSL_CONF",
            "GCONV_PATH",
            "OSC7577_TOKEN",
            "PATH",
            "HOME",
        ]
        for name in forbiddenNames {
            XCTAssertFalse(
                DroneAuthorization.isValidSecretEnvironmentName(name),
                "Expected DroneAuthorization to reject forbidden env name \(name)"
            )
            XCTAssertFalse(
                DroneEnvironmentPolicy.isValidSecretEnvironmentVariableName(name),
                "Expected DroneEnvironmentPolicy to reject forbidden env name \(name)"
            )
            let create = DroneCreateBody(
                workspaceID: workspace,
                environment: [:],
                columns: 80,
                rows: 24,
                envReferences: [name: "secret-ref"]
            )
            XCTAssertThrowsError(try DroneAuthorization.authorize(
                create: create,
                registeredWorkspaces: [workspace]
            )) { XCTAssertEqual($0 as? DroneProtocolError, .unauthorized) }
        }
        XCTAssertTrue(DroneAuthorization.isValidSecretEnvironmentName("ANTHROPIC_API_KEY"))
        XCTAssertEqual(
            DroneAuthorization.forbiddenSecretEnvironmentNames,
            DroneEnvironmentPolicy.forbiddenSecretEnvironmentNames
        )
    }

    func testAuthenticatedChannelsNegotiateAndRejectReplayAndPriorSessionRecords() throws {
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let started = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey
        )
        let accepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: started.message
        )
        let received = try started.receive(accepted.response)
        var controller = received.channel
        var worker = accepted.channel
        XCTAssertEqual(received.peerHello.selectedVersion, DroneLimits.protocolVersion)
        XCTAssertEqual(received.peerHello.capabilities, ["terminal.v1"])

        let request = makeCreate(idempotencyKey: "create-request-0005")
        let record = try controller.seal(request)
        XCTAssertEqual(try worker.open(record), request)
        XCTAssertThrowsError(try worker.open(record)) {
            XCTAssertEqual($0 as? DroneProtocolError, .rejectedRecord)
        }

        let oldRecord = try controller.seal(request)
        let newStarted = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey
        )
        let newAccepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: newStarted.message
        )
        var newWorker = newAccepted.channel
        XCTAssertThrowsError(try newWorker.open(oldRecord))
    }

    func testWrongControllerAndWrongWorkerPinsCannotAuthenticate() throws {
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let rogueKey = Curve25519.KeyAgreement.PrivateKey()
        let rogueStart = try DroneHandshake.start(
            localKey: rogueKey,
            pinnedWorkerKey: workerKey.publicKey
        )
        XCTAssertThrowsError(try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: rogueStart.message
        ))

        let wrongWorker = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: rogueKey.publicKey
        )
        XCTAssertThrowsError(try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: wrongWorker.message
        ))
    }

    func testCapabilityAndHelloBoundsAreEnforced() throws {
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let noCommonVersion = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello(supportedVersions: [2])
        )
        XCTAssertThrowsError(try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: noCommonVersion.message
        )) { XCTAssertEqual($0 as? DroneProtocolError, .negotiationFailed) }

        let validStart = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey
        )
        XCTAssertThrowsError(try DroneHello(supportedVersions: []).validate())
        XCTAssertThrowsError(try DroneHello(
            supportedVersions: [1],
            capabilities: Array(repeating: "terminal.v1", count: 2)
        ).validate())
        XCTAssertNoThrow(try DroneProtocolCodec.decodeHello(
            DroneProtocolCodec.encodeHello(DroneHello())
        ))
        XCTAssertNoThrow(try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: validStart.message
        ))

        let richWorkerHello = DroneHello(
            capabilities: DroneProtocol.supportedCapabilities,
            displayName: "Mini 1",
            hostName: "mini-1.local",
            hardwareModel: "Mac mini (2024)",
            processor: "Apple M4 Pro"
        )
        let richStart = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities)
        )
        let richAccepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: richStart.message,
            hello: richWorkerHello
        )
        let received = try richStart.receive(richAccepted.response)
        XCTAssertEqual(received.peerHello.displayName, "Mini 1")
        XCTAssertEqual(received.peerHello.hostName, "mini-1.local")
        XCTAssertEqual(received.peerHello.hardwareModel, "Mac mini (2024)")
        XCTAssertEqual(received.peerHello.processor, "Apple M4 Pro")

        XCTAssertThrowsError(try DroneHello(displayName: "bad\nname").validate())
        XCTAssertThrowsError(try DroneHello(displayName: String(repeating: "a", count: 81)).validate())

        let metadata = DroneBonjourMetadata(
            displayName: "  💻\tMini\n1  ",
            hostName: "mini-1.local",
            hardwareModel: "Mac mini (2024)",
            processor: "Apple M4 Pro"
        )
        XCTAssertEqual(metadata.txtDictionary(), [
            "version": "1",
            "name": "💻 Mini 1",
            "host": "mini-1.local",
            "model": "Mac mini (2024)",
            "chip": "Apple M4 Pro",
        ])
    }

    func testPipeInputKeepsItsOffsetAndTerminalInputHasNone() throws {
        for offset in [nil, 0, 1, UInt64.max] as [UInt64?] {
            let input = DroneEnvelope(
                kind: .input, requestID: UUID(), sessionID: DroneSessionID(),
                body: .input(DroneInputBody(data: Data([0, 1, 0xFF]), offset: offset))
            )
            let bytes = try DroneProtocolCodec.encode(input)
            XCTAssertEqual(try DroneProtocolCodec.decode(bytes), input)
            for count in 0 ..< bytes.count {
                // A frame cut anywhere is refused or shorter, never read past its end.
                if let cut = try? DroneProtocolCodec.decode(bytes.prefix(count)) { XCTAssertNotEqual(cut, input) }
            }
        }
    }

    func testPipeCreateCarriesOnlyItsCommand() throws {
        func create(
            _ pipe: String, environment: [String: String] = [:], workspaceKey: String? = nil,
            envReferences: [String: String]? = nil, harness: String? = nil, commandTemplate: [String]? = nil
        ) -> DroneEnvelope {
            DroneEnvelope(
                kind: .create, requestID: UUID(), idempotencyKey: "create-request-pipe",
                body: .create(DroneCreateBody(
                    workspaceID: UUID(), environment: environment, columns: 80, rows: 24, workspaceKey: workspaceKey,
                    envReferences: envReferences, harness: harness, commandTemplate: commandTemplate, pipe: pipe
                ))
            )
        }
        let limit = DroneLimits.maxCommandTemplateTotalBytes
        for accepted in [create("cat"), create(String(repeating: "a", count: limit))] {
            XCTAssertEqual(try DroneProtocolCodec.decode(DroneProtocolCodec.encode(accepted)), accepted)
        }
        for refused in [
            create(""), create("cat\0"), create(String(repeating: "a", count: limit + 1)),
            create("cat", environment: ["TERM": "dumb"]), create("cat", workspaceKey: "made"),
            create("cat", envReferences: ["TOKEN": "token"]), create("cat", harness: "claude"),
            create("cat", commandTemplate: ["echo"]),
        ] {
            XCTAssertThrowsError(try DroneProtocolCodec.encode(refused))
        }
    }

    func testLeaseBrokerEnvelopesNegotiateRoundTripAndRejectMalformedInputs() throws {
        XCTAssertTrue(DroneProtocol.supportedCapabilities.contains(DroneProtocol.leasesCapability))
        let requestID = UUID()
        let workspaceID = DroneWorkspaceIDs.default
        let leaseRequest = DroneEnvelope(
            kind: .requestToolLease,
            requestID: requestID,
            body: .requestToolLease(DroneToolLeaseRequestBody(
                workspaceID: workspaceID,
                permissions: ["files", "jobs"],
                lifetimeSeconds: 300
            ))
        )
        XCTAssertEqual(
            try DroneProtocolCodec.decode(DroneProtocolCodec.encode(leaseRequest)),
            leaseRequest
        )

        let mintedLease = DroneToolLease(
            id: UUID(),
            controllerID: UUID(),
            droneID: UUID(),
            jobID: DroneJobID(),
            workspaceID: workspaceID,
            expiresAt: 1_750_000_300
        )
        let leaseGranted = DroneEnvelope(
            kind: .toolLeaseGranted,
            requestID: requestID,
            body: .toolLeaseGranted(DroneToolLeaseGrantedBody(
                lease: mintedLease,
                permissions: ["files", "jobs"],
                ttlSeconds: 300
            ))
        )
        XCTAssertEqual(
            try DroneProtocolCodec.decode(DroneProtocolCodec.encode(leaseGranted)),
            leaseGranted
        )

        let revokeRequest = DroneEnvelope(
            kind: .revokeLease,
            requestID: UUID(),
            body: .revokeLease(DroneToolLeaseRevokeBody(leaseID: mintedLease.id))
        )
        XCTAssertEqual(
            try DroneProtocolCodec.decode(DroneProtocolCodec.encode(revokeRequest)),
            revokeRequest
        )
        let leaseRevoked = DroneEnvelope(kind: .leaseRevoked, requestID: revokeRequest.requestID)
        XCTAssertEqual(
            try DroneProtocolCodec.decode(DroneProtocolCodec.encode(leaseRevoked)),
            leaseRevoked
        )

        // Caller-forged input `lease` on `requestToolLease` is rejected.
        let forgedInputLease = DroneEnvelope(
            kind: .requestToolLease,
            requestID: UUID(),
            lease: mintedLease,
            body: .requestToolLease(DroneToolLeaseRequestBody(
                workspaceID: workspaceID,
                permissions: ["files"]
            ))
        )
        XCTAssertThrowsError(try DroneProtocolCodec.encode(forgedInputLease))

        // Standard toolLeaseGranted with ttlSeconds > 900 without agent fails validation.
        let overCapGranted = DroneEnvelope(
            kind: .toolLeaseGranted,
            requestID: UUID(),
            body: .toolLeaseGranted(DroneToolLeaseGrantedBody(
                lease: mintedLease,
                permissions: ["files"],
                ttlSeconds: 901
            ))
        )
        XCTAssertThrowsError(try DroneProtocolCodec.encode(overCapGranted))
    }

    func testCoalescedStreamDecoderPreAEADReplayAndStrikeRegister() async throws {
        // 1. Coalesced 256 KiB StreamDecoder drains multiple frames and guards pre-auth handshake cap.
        var decoder = DroneWire.StreamDecoder(
            maxBufferedBytes: DroneLimits.maxFrameBytes + 262_144 + DroneWire.headerSize
        )
        let f1 = try DroneWire.frame(Data("first-frame".utf8))
        let f2 = try DroneWire.frame(Data(repeating: 0x5A, count: 4_096))
        var coalesced = Data()
        coalesced.append(f1)
        coalesced.append(f2)
        try decoder.enqueue(coalesced).get()
        XCTAssertEqual(try decoder.nextRecord(maxFrameLength: DroneLimits.maxFrameBytes).get(), Data("first-frame".utf8))
        XCTAssertEqual(try decoder.nextRecord(maxFrameLength: DroneLimits.maxFrameBytes).get(), Data(repeating: 0x5A, count: 4_096))
        XCTAssertNil(try decoder.nextRecord(maxFrameLength: DroneLimits.maxFrameBytes).get())
        XCTAssertEqual(decoder.bufferedByteCount, 0)

        let oversizedHandshake = try DroneWire.frame(Data(repeating: 0xAA, count: DroneLimits.maxHandshakeBytes + 1))
        try decoder.enqueue(oversizedHandshake).get()
        switch decoder.nextRecord(maxFrameLength: DroneLimits.maxHandshakeBytes) {
        case .failure(let error):
            XCTAssertEqual(error, .messageTooLarge)
        case .success:
            XCTFail("Expected oversized handshake frame to be rejected")
        }

        // 2. Single-pass DroneHandshake.accept across 32 pinned controllers, sealFramed parity,
        // and pre-AEAD replay check without poisoning replay state on tampered ciphertexts.
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let initiatorKey = Curve25519.KeyAgreement.PrivateKey()
        var allowed: [Curve25519.KeyAgreement.PublicKey] = (0..<31).map { _ in
            Curve25519.KeyAgreement.PrivateKey().publicKey
        }
        allowed.insert(initiatorKey.publicKey, at: 17)

        let started = try DroneHandshake.start(
            localKey: initiatorKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello()
        )
        let accepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKeys: allowed,
            message: started.message,
            hello: DroneHello()
        )
        XCTAssertEqual(accepted.controllerKey.rawRepresentation, initiatorKey.publicKey.rawRepresentation)
        var initiatorChannel = try started.receive(accepted.response).channel
        var responderChannel = accepted.channel

        let heartbeat = DroneEnvelope(kind: .heartbeat)
        let framed = try initiatorChannel.sealFramed(heartbeat)
        var rxDecoder = DroneWire.StreamDecoder()
        try rxDecoder.enqueue(framed).get()
        let wirePacket = try XCTUnwrap(try rxDecoder.nextRecord(maxFrameLength: DroneLimits.maxFrameBytes).get())

        // Tamper the ciphertext/tag with a valid unused counter (0): must fail AEAD without poisoning counter 0.
        var tampered = wirePacket
        tampered[tampered.count - 1] ^= 0xFF
        XCTAssertThrowsError(try responderChannel.open(tampered))

        // Authentic packet with counter 0 still succeeds after tampered attempt.
        let decoded = try responderChannel.open(wirePacket)
        XCTAssertEqual(decoded.kind, .heartbeat)

        // Exact replay of counter 0 is rejected by pre-AEAD replay check.
        XCTAssertThrowsError(try responderChannel.open(wirePacket)) { error in
            XCTAssertEqual(error as? DroneProtocolError, .rejectedRecord)
        }

        // 3. DroneHandshakeStrikeRegister bounded LRU + TTL eviction.
        var strikes = DroneHandshakeStrikeRegister(capacity: 2, ttl: 10)
        let k1 = Data(repeating: 1, count: 32)
        let k2 = Data(repeating: 2, count: 32)
        let k3 = Data(repeating: 3, count: 32)
        XCTAssertFalse(strikes.contains(k1, now: 100))
        strikes.record(k1, now: 100)
        XCTAssertTrue(strikes.contains(k1, now: 105))
        strikes.record(k2, now: 101)
        // Inserting k3 evicts oldest (k1).
        strikes.record(k3, now: 102)
        XCTAssertFalse(strikes.contains(k1, now: 105))
        XCTAssertTrue(strikes.contains(k2, now: 105))
        XCTAssertTrue(strikes.contains(k3, now: 105))
        // After TTL expires, k2 and k3 are pruned.
        XCTAssertFalse(strikes.contains(k2, now: 112))
        XCTAssertFalse(strikes.contains(k3, now: 113))

        // 4. Per-connection lock-free DroneProtocolCoder works cleanly across concurrent tasks.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<8 {
                group.addTask {
                    let coder = DroneProtocolCoder()
                    for seq in 0..<32 {
                        let env = DroneEnvelope(
                            kind: .output,
                            sessionID: DroneSessionID(),
                            body: .output(DroneOutputBody(
                                sequence: UInt64(seq),
                                offset: UInt64(seq),
                                data: Data("worker-\(idx)-\(seq)".utf8),
                                isFinal: false
                            ))
                        )
                        let wire = try coder.encode(env)
                        let roundTrip = try coder.decode(wire)
                        XCTAssertEqual(roundTrip, env)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    func testDroneHelloSecurityValidationAndRequirePostQuantumAntiDowngrade() throws {
        // Unnegotiated hello must not carry negotiated KEX / postQuantum fields.
        XCTAssertThrowsError(try DroneHello(negotiatedKex: "x25519+mlkem768").validate())
        XCTAssertThrowsError(try DroneHello(postQuantum: true).validate())
        // Inconsistent KEX / postQuantum combination must fail closed.
        XCTAssertThrowsError(try DroneHello(
            selectedVersion: 1,
            negotiatedKex: "x25519",
            postQuantum: true
        ).validate())
        XCTAssertThrowsError(try DroneHello(
            selectedVersion: 1,
            negotiatedKex: "x25519+mlkem768",
            postQuantum: false
        ).validate())
        XCTAssertNoThrow(try DroneHello(
            selectedVersion: 1,
            negotiatedKex: "x25519+mlkem768",
            postQuantum: true
        ).validate())

        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()

        // Classical v1 handshake succeeds when requirePostQuantum is false, and fails when true.
        let v1Start = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            suite: .ik25519
        )
        XCTAssertFalse(NoiseSuiteWire.isPrefixed(v1Start.message))
        XCTAssertThrowsError(try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: v1Start.message,
            requirePostQuantum: true
        )) { XCTAssertEqual($0 as? NoiseIK.HandshakeError, .postQuantumRequired) }

        let v1Accepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: v1Start.message,
            requirePostQuantum: false
        )
        let v1Received = try v1Start.receive(v1Accepted.response)
        XCTAssertEqual(v1Received.peerHello.negotiatedKex, "x25519")
        XCTAssertEqual(v1Received.peerHello.postQuantum, false)

        // In-band rekey + hard cap fail-closed on DroneSecureChannel.
        let psk = SymmetricKey(size: .bits256)
        let tightPolicy = TransportRekeyPolicy(
            softMaxAgeSeconds: 120,
            softMaxPackets: 2,
            softMaxBytes: 1 << 20,
            hardMaxPacketsPerEpoch: 4,
            hardMaxSessionPackets: 6
        )
        let pskStart = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
            suite: .ik25519Psk2,
            psk: psk,
            rekeyPolicy: tightPolicy
        )
        let pskAccepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: pskStart.message,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
            psk: psk,
            requirePostQuantum: true,
            rekeyPolicy: tightPolicy
        )
        var (clientChannel, pskHello) = try pskStart.receive(pskAccepted.response)
        var workerChannel = pskAccepted.channel
        XCTAssertEqual(pskHello.negotiatedKex, "x25519-psk2")
        XCTAssertEqual(pskHello.postQuantum, true)
        XCTAssertTrue(clientChannel.usesPacketV2)

        for seq in 0..<6 {
            let env = DroneEnvelope(
                kind: .output,
                sessionID: DroneSessionID(),
                body: .output(DroneOutputBody(
                    sequence: UInt64(seq),
                    offset: UInt64(seq),
                    data: Data("msg-\(seq)".utf8),
                    isFinal: false
                ))
            )
            let packet = try clientChannel.seal(env, now: 100)
            XCTAssertEqual(try workerChannel.open(packet, now: 100), env)
        }
        XCTAssertGreaterThanOrEqual(clientChannel.sendEpoch, 2)
        XCTAssertEqual(workerChannel.receiveEpoch, clientChannel.sendEpoch)
        // 7th packet exceeds hardMaxSessionPackets (6) -> fail closed!
        XCTAssertThrowsError(try clientChannel.seal(DroneEnvelope(kind: .heartbeat), now: 100)) {
            XCTAssertEqual($0 as? DroneProtocolError, .rejectedRecord)
        }
    }

    private func makeCreate(idempotencyKey: String) -> DroneEnvelope {
        DroneEnvelope(
            kind: .create,
            requestID: UUID(),
            idempotencyKey: idempotencyKey,
            body: .create(DroneCreateBody(
                workspaceID: UUID(),
                environment: ["TERM": "xterm-256color"],
                columns: 80,
                rows: 24
            ))
        )
    }

    private func createdResponse(for request: DroneEnvelope) -> DroneEnvelope {
        DroneEnvelope(
            kind: .created,
            requestID: request.requestID,
            sessionID: DroneSessionID(),
            idempotencyKey: request.idempotencyKey
        )
    }
}
