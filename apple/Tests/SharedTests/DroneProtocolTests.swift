import CryptoKit
import Foundation
import XCTest

@testable import Walkie

final class DroneProtocolTests: XCTestCase {
    func testCompactControlRoundTripsNegotiatedFields() throws {
        let request = UUID(), session = DroneSessionID()
        let controls = [
            DroneEnvelope(kind: .heartbeat, requestID: request),
            DroneEnvelope(kind: .ack, requestID: request, sessionID: session),
            DroneEnvelope(kind: .acknowledge, requestID: request, sessionID: session, body: .attach(DroneAttachBody(afterSequence: 99, afterOffset: 8192))),
            DroneEnvelope(kind: .resize, requestID: request, sessionID: session, body: .resize(DroneResizeBody(columns: 132, rows: 43))),
            DroneEnvelope(kind: .windowUpdate, requestID: request, body: .windowUpdate(65_536)),
        ]
        for control in controls {
            let bytes = try DroneProtocolCodec.encodeNegotiated(control, allowBinary: true, allowControl: true)
            XCTAssertEqual(bytes.first, DroneBinaryControl.marker)
            XCTAssertEqual(try DroneProtocolCodec.decodeNegotiated(bytes, allowBinary: true, allowControl: true), control)
            XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(bytes, allowBinary: true))
            for end in 0..<bytes.count {
                XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(bytes.prefix(end), allowBinary: true, allowControl: true))
            }
        }
    }

    func testStreamCreditIsBoundedAndDoesNotBlockSiblings() {
        var window = DroneStreamCreditWindow()
        let blocked = UUID(), sibling = UUID()
        XCTAssertTrue(window.reserve(stream: blocked, bytes: DroneStreamCreditWindow.streamLimit))
        XCTAssertFalse(window.reserve(stream: blocked, bytes: 1))
        XCTAssertTrue(window.reserve(stream: sibling, bytes: 65_536))
        XCTAssertFalse(window.release(stream: sibling, bytes: 65_537))
        XCTAssertTrue(window.release(stream: sibling, bytes: 65_536))
        XCTAssertTrue(window.release(stream: blocked, bytes: 1))
        XCTAssertTrue(window.reserve(stream: blocked, bytes: 1))
    }

    func testInteractiveQueueLatencyOnShapedFiveLaneTransfer() throws {
        let callback: DroneMuxScheduler.Delivery = { _, _, _ in }
        var scheduler = DroneMuxScheduler()
        let bulk = Data(repeating: 7, count: 524_288)
        for _ in 0..<5 {
            let transfer = UUID()
            for _ in 0..<4 {
                try scheduler.enqueue(DroneEnvelope(kind: .toolSync, requestID: transfer), bytes: bulk, deliver: callback)
            }
        }
        let interactive = Data([65])
        var delays: [Double] = []
        for _ in 0..<100 {
            let active = try XCTUnwrap(scheduler.next(fragment: true))
            // The control arrives immediately after a bulk fragment starts on a 20 Mbps, 40 ms RTT link.
            var queued = 40.0 + Double(active.bytes.count + 30) * 8 / 20_000
            try scheduler.enqueue(DroneEnvelope(kind: .resize, sessionID: DroneSessionID()), bytes: interactive, deliver: callback)
            while let sent = scheduler.next(fragment: true) {
                if sent.bytes == interactive { delays.append(queued); break }
                queued += Double(sent.bytes.count + 30) * 8 / 20_000
            }
        }
        XCTAssertEqual(delays.count, 100)
        XCTAssertLessThan(delays.sorted()[98], 50)
    }

    func testTransportResumeTicketRequiresLostGenerationAndMatchingPins() throws {
        let now = ContinuousClock.now
        var tickets = DroneResumeTickets()
        let owner = DroneResumeTickets.Owner(controller: DronePeerID(rawValue: UUID()), worker: DronePeerID(rawValue: UUID()),
                                             controllerPin: Data(repeating: 1, count: 32), workerPin: Data(repeating: 2, count: 32))
        let other = DroneResumeTickets.Owner(controller: owner.controller, worker: owner.worker,
                                             controllerPin: Data(repeating: 3, count: 32), workerPin: owner.workerPin)
        let first = DroneConnectionID()
        let issued = try tickets.issue(for: first, owner: owner, presenting: nil, now: now)
        XCTAssertEqual(issued.secret.count, 32)
        XCTAssertNil(try tickets.issue(for: DroneConnectionID(), owner: owner, presenting: issued.secret, now: now).previous)
        tickets.end(first, lost: true, now: now)
        XCTAssertNil(try tickets.issue(for: DroneConnectionID(), owner: other, presenting: issued.secret, now: now).previous)
        let second = DroneConnectionID()
        let rotated = try tickets.issue(for: second, owner: owner, presenting: issued.secret, now: now)
        XCTAssertEqual(rotated.previous, first)
        XCTAssertNotEqual(rotated.secret, issued.secret)
        XCTAssertNil(try tickets.issue(for: DroneConnectionID(), owner: owner, presenting: issued.secret, now: now).previous)
        tickets.end(second, lost: true, now: now)
        XCTAssertNil(try tickets.issue(for: DroneConnectionID(), owner: owner, presenting: rotated.secret, now: now + .seconds(60)).previous)
        let third = DroneConnectionID()
        let last = try tickets.issue(for: third, owner: owner, presenting: nil, now: now)
        tickets.end(third, lost: true, now: now)
        tickets.revoke(owner.controller)
        XCTAssertNil(try tickets.issue(for: DroneConnectionID(), owner: owner, presenting: last.secret, now: now).previous)
    }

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
        let received = try started.pending.receive(accepted.response)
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
        let received = try richStart.pending.receive(richAccepted.response)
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
