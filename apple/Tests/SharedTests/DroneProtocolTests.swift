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

    func testMuxPriorityOrderingAndTransferStreamIsolation() throws {
        let session = DroneSessionID()
        let transferID = UUID()

        XCTAssertEqual(DroneMuxScheduler.priority(for: DroneEnvelope(kind: .execCancel, requestID: UUID(), sessionID: session, body: .exec(.empty))), 0)
        XCTAssertEqual(DroneMuxScheduler.priority(for: DroneEnvelope(kind: .close, requestID: UUID(), sessionID: session)), 0)
        XCTAssertEqual(DroneMuxScheduler.priority(for: DroneEnvelope(kind: .cancel, requestID: UUID(), sessionID: session)), 0)
        XCTAssertEqual(DroneMuxScheduler.priority(for: DroneEnvelope(kind: .windowUpdate, requestID: UUID(), body: .windowUpdate(1_024))), 0)

        XCTAssertEqual(DroneMuxScheduler.priority(for: DroneEnvelope(
            kind: .execInput, requestID: UUID(), sessionID: session,
            body: .exec(.input(DroneExecInputBody(data: Data("ls\n".utf8))))
        )), 1)
        XCTAssertEqual(DroneMuxScheduler.priority(for: DroneEnvelope(
            kind: .execResize, requestID: UUID(), sessionID: session,
            body: .exec(.resize(DroneExecResizeBody(columns: 120, rows: 40)))
        )), 1)
        XCTAssertEqual(DroneMuxScheduler.priority(for: DroneEnvelope(
            kind: .input, requestID: UUID(), sessionID: session,
            body: .input(DroneInputBody(data: Data("a".utf8)))
        )), 1)
        XCTAssertEqual(DroneMuxScheduler.priority(for: DroneEnvelope(
            kind: .resize, requestID: UUID(), sessionID: session,
            body: .resize(DroneResizeBody(columns: 120, rows: 40))
        )), 1)

        XCTAssertEqual(DroneMuxScheduler.priority(for: DroneEnvelope(
            kind: .output, sessionID: session,
            body: .output(DroneOutputBody(sequence: 0, offset: 0, data: Data("hi".utf8), isFinal: false))
        )), 2)
        XCTAssertEqual(DroneMuxScheduler.priority(for: DroneEnvelope(
            kind: .transferAck, requestID: UUID(),
            body: .transfer(.ack(id: transferID, offset: 1024, path: nil))
        )), 2)

        let uploadChunk = DroneEnvelope(
            kind: .transferChunk, requestID: UUID(), sessionID: session,
            body: .transfer(.chunk(id: transferID, offset: 0, data: Data(repeating: 1, count: 65_536)))
        )
        let readDataReply = DroneEnvelope(
            kind: .transferAck, requestID: UUID(),
            body: .transfer(.readData(offset: 0, data: Data(repeating: 2, count: 65_536), eof: false))
        )
        XCTAssertEqual(DroneMuxScheduler.priority(for: uploadChunk), 3)
        XCTAssertEqual(DroneMuxScheduler.priority(for: readDataReply), 3)

        // Upload chunks on `session` must use transferID as their schedulingStream so interactive
        // `.input` / `.execCancel` on the same session preempts on the next mux quantum.
        var scheduler = DroneMuxScheduler()
        let bulkPayload = Data(repeating: 0xAA, count: 65_536)
        let keystrokePayload = Data("k".utf8)
        let cancelPayload = Data("c".utf8)
        let noop: DroneMuxScheduler.Delivery = { _, _, _ in }

        try scheduler.enqueue(uploadChunk, bytes: bulkPayload, deliver: noop)
        _ = try XCTUnwrap(scheduler.next(fragment: true)) // 1st 16 KiB bulk quantum starts
        try scheduler.enqueue(
            DroneEnvelope(kind: .input, requestID: UUID(), sessionID: session, body: .input(DroneInputBody(data: keystrokePayload))),
            bytes: keystrokePayload,
            deliver: noop
        )
        try scheduler.enqueue(
            DroneEnvelope(kind: .execCancel, requestID: UUID(), sessionID: session, body: .exec(.empty)),
            bytes: cancelPayload,
            deliver: noop
        )

        XCTAssertEqual(scheduler.next(fragment: true)?.bytes, cancelPayload)
        XCTAssertEqual(scheduler.next(fragment: true)?.bytes, keystrokePayload)

        // Workspace upload chunks (sessionID == nil) share transferID so chunk 0 finishes before chunk 1.
        var uploadScheduler = DroneMuxScheduler()
        let chunk0 = DroneEnvelope(kind: .transferChunk, requestID: UUID(), body: .transfer(.chunk(id: transferID, offset: 0, data: Data(repeating: 1, count: 65_536))))
        let chunk1 = DroneEnvelope(kind: .transferChunk, requestID: UUID(), body: .transfer(.chunk(id: transferID, offset: 65_536, data: Data(repeating: 2, count: 128))))
        XCTAssertEqual(chunk0.schedulingStream, transferID)
        XCTAssertEqual(chunk1.schedulingStream, transferID)
        let smallBytes = Data("chunk1".utf8)
        try uploadScheduler.enqueue(chunk0, bytes: bulkPayload, deliver: noop)
        try uploadScheduler.enqueue(chunk1, bytes: smallBytes, deliver: noop)
        var emittedSmallAt: Int?
        var step = 0
        while let piece = uploadScheduler.next(fragment: true) {
            if piece.bytes == smallBytes { emittedSmallAt = step }
            step += 1
        }
        XCTAssertEqual(emittedSmallAt, step - 1)
    }

    func testStreamCreditWindowCoalescesSmallReturnsAndFlushesOnThresholdOrExhaustion() {
        var window = DroneStreamCreditWindow()
        let stream = UUID()
        var immediateUpdates = 0

        for _ in 0..<100 {
            XCTAssertTrue(window.reserve(stream: stream, bytes: 128))
            let emitted = window.enqueueReturn(stream: stream, bytes: 128)
            XCTAssertNotNil(emitted)
            if (emitted ?? 0) > 0 { immediateUpdates += 1 }
        }
        XCTAssertEqual(immediateUpdates, 0)
        XCTAssertTrue(window.hasPendingReturns)

        let timerFlushed = window.flushPendingReturns()
        XCTAssertEqual(timerFlushed.count, 1)
        XCTAssertEqual(timerFlushed.first?.stream, stream)
        XCTAssertEqual(timerFlushed.first?.bytes, 12_800)
        XCTAssertFalse(window.hasPendingReturns)

        // Reaching >= 25% of streamLimit (512 KiB) flushes immediately.
        XCTAssertTrue(window.reserve(stream: stream, bytes: 256 * 1_024))
        XCTAssertEqual(window.enqueueReturn(stream: stream, bytes: 256 * 1_024), 0)
        XCTAssertTrue(window.reserve(stream: stream, bytes: 256 * 1_024))
        XCTAssertEqual(window.enqueueReturn(stream: stream, bytes: 256 * 1_024), 512 * 1_024)
        XCTAssertFalse(window.hasPendingReturns)

        // Exhausting streamLimit flushes immediately on the very first consumed byte.
        XCTAssertTrue(window.reserve(stream: stream, bytes: DroneStreamCreditWindow.streamLimit))
        XCTAssertEqual(window.enqueueReturn(stream: stream, bytes: 128), 128)

        // Extended flow.v2 credit charges cover transferChunk, transferAck(.readData), and execOutput.
        let transferID = UUID()
        let chunk = DroneEnvelope(kind: .transferChunk, requestID: UUID(), body: .transfer(.chunk(id: transferID, offset: 0, data: Data(repeating: 1, count: 4_096))))
        XCTAssertEqual(chunk.creditCharge(extended: true)?.stream, transferID)
        XCTAssertEqual(chunk.creditCharge(extended: true)?.bytes, 4_096)
        XCTAssertNil(chunk.creditCharge(extended: false))

        let readReply = DroneEnvelope(kind: .transferAck, requestID: UUID(), body: .transfer(.readData(offset: 0, data: Data(repeating: 2, count: 8_192), eof: false)))
        XCTAssertEqual(readReply.creditCharge(extended: true)?.stream, DroneEnvelope.transferReadStreamID)
        XCTAssertEqual(readReply.creditCharge(extended: true)?.bytes, 8_192)
        XCTAssertNil(readReply.creditCharge(extended: false))

        let execSession = DroneSessionID()
        let execOut = DroneEnvelope(kind: .execOutput, sessionID: execSession, body: .exec(.output(DroneExecOutputBody(sequence: 1, stream: .stdout, data: Data(repeating: 3, count: 2_048)))))
        XCTAssertEqual(execOut.creditCharge(extended: true)?.stream, execSession.rawValue)
        XCTAssertEqual(execOut.creditCharge(extended: true)?.bytes, 2_048)
        XCTAssertNil(execOut.creditCharge(extended: false))
    }

    func testTransferV2BinaryReadDataLZFSECompressionBoundsAndLegacyFallback() throws {
        XCTAssertTrue(DroneProtocol.supportedCapabilities.contains(DroneProtocol.transferV2Capability))
        XCTAssertTrue(DroneProtocol.supportedCapabilities.contains(DroneProtocol.flowV2Capability))

        let textPayload = Data(String(repeating: "func benchmark() -> Int { return 42 }\n", count: 6_899).utf8).prefix(256 * 1_024)
        let textEnvelope = DroneEnvelope(
            kind: .transferAck,
            requestID: UUID(),
            body: .transfer(.readData(offset: 512 * 1_024, data: Data(textPayload), eof: true))
        )
        let compressedWire = try DroneProtocolCodec.encodeNegotiated(
            textEnvelope, allowBinary: true, allowTransferReadBinary: true
        )
        XCTAssertEqual(compressedWire.first, DroneProtocolCodec.binaryFrameMagic)
        XCTAssertLessThanOrEqual(compressedWire.count, 1_000)
        XCTAssertEqual(
            try DroneProtocolCodec.decodeNegotiated(compressedWire, allowBinary: true, allowTransferReadBinary: true),
            textEnvelope
        )
        // Legacy peer without transfer.v2 rejects binary transferReadData and encodes JSON instead.
        XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(compressedWire, allowBinary: true, allowTransferReadBinary: false))
        let legacyJSON = try DroneProtocolCodec.encodeNegotiated(textEnvelope, allowBinary: true, allowTransferReadBinary: false)
        XCTAssertNotEqual(legacyJSON.first, DroneProtocolCodec.binaryFrameMagic)
        XCTAssertEqual(try DroneProtocolCodec.decodeNegotiated(legacyJSON, allowBinary: true, allowTransferReadBinary: false), textEnvelope)

        // Incompressible 256 KiB payload stays raw binary at <= 262,300 B.
        var rng: UInt64 = 0x5EED_CAFE_1234_5678
        let randomBytes = Data((0..<(256 * 1_024)).map { _ in
            rng = rng &* 6_364_136_223_846_793_005 &+ 1
            return UInt8(truncatingIfNeeded: rng >> 56)
        })
        let randomEnvelope = DroneEnvelope(
            kind: .transferAck,
            requestID: UUID(),
            body: .transfer(.readData(offset: 0, data: randomBytes, eof: false))
        )
        let rawWire = try DroneProtocolCodec.encodeNegotiated(
            randomEnvelope, allowBinary: true, allowTransferReadBinary: true
        )
        XCTAssertEqual(rawWire.first, DroneProtocolCodec.binaryFrameMagic)
        XCTAssertLessThanOrEqual(rawWire.count, 262_300)
        XCTAssertEqual(
            try DroneProtocolCodec.decodeNegotiated(rawWire, allowBinary: true, allowTransferReadBinary: true),
            randomEnvelope
        )

        // Empty EOF frame round-trips cleanly.
        let emptyEOF = DroneEnvelope(
            kind: .transferAck,
            requestID: UUID(),
            body: .transfer(.readData(offset: 0, data: Data(), eof: true))
        )
        let emptyWire = try DroneProtocolCodec.encodeNegotiated(emptyEOF, allowBinary: true, allowTransferReadBinary: true)
        XCTAssertEqual(emptyWire.count, 28)
        XCTAssertEqual(try DroneProtocolCodec.decodeNegotiated(emptyWire, allowBinary: true, allowTransferReadBinary: true), emptyEOF)

        // Fuzz / truncation / bad flags / corrupted LZFSE bounds checks.
        for cut in 0..<28 {
            XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(compressedWire.prefix(cut), allowBinary: true, allowTransferReadBinary: true))
        }
        var badFlags = rawWire
        badFlags[2] = 0x04
        XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(badFlags, allowBinary: true, allowTransferReadBinary: true))
        var badReserved = rawWire
        badReserved[3] = 0x01
        XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(badReserved, allowBinary: true, allowTransferReadBinary: true))
        var corruptedLZFSE = compressedWire
        corruptedLZFSE[corruptedLZFSE.count - 1] ^= 0xFF
        XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(corruptedLZFSE, allowBinary: true, allowTransferReadBinary: true))

        // Full channel negotiation with transfer.v2 round-trips .readData.
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let fullHello = DroneHello(capabilities: DroneProtocol.supportedCapabilities)
        let started = try DroneHandshake.start(localKey: controllerKey, pinnedWorkerKey: workerKey.publicKey, hello: fullHello)
        let accepted = try DroneHandshake.accept(localKey: workerKey, pinnedControllerKey: controllerKey.publicKey, message: started.message, hello: fullHello)
        var controllerChannel = try started.pending.receive(accepted.response).channel
        var workerChannel = accepted.channel
        let sealed = try workerChannel.seal(textEnvelope)
        XCTAssertLessThan(sealed.count, 1_100)
        XCTAssertEqual(try controllerChannel.open(sealed), textEnvelope)
    }

    func testExecOutputLZ4CompressionRoundTripAndLegacyCompatibility() throws {
        let session = DroneSessionID()
        let text64KiB = Data(String(repeating: "compiling swift target line 0123456789abcdef\n", count: 1_500).utf8).prefix(65_536)
        for stream: DroneExecStream in [.stdout, .stderr] {
            let envelope = DroneEnvelope(
                kind: .execOutput,
                sessionID: session,
                body: .exec(.output(DroneExecOutputBody(sequence: 42, stream: stream, data: Data(text64KiB))))
            )
            let compressed = try DroneProtocolCodec.encodeNegotiated(envelope, allowBinary: true, compressTerminal: true)
            XCTAssertEqual(compressed.first, DroneProtocolCodec.binaryFrameMagic)
            XCTAssertEqual(compressed[3], 1)
            XCTAssertLessThanOrEqual(compressed.count, 1_000)
            XCTAssertEqual(try DroneProtocolCodec.decodeNegotiated(compressed, allowBinary: true, compressTerminal: true), envelope)
            XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(compressed, allowBinary: true, compressTerminal: false))

            // Legacy peer without terminal.compress.v1 sends/receives raw uncompressed binary execOutput.
            let raw = try DroneProtocolCodec.encodeNegotiated(envelope, allowBinary: true, compressTerminal: false)
            XCTAssertEqual(raw[3], 0)
            XCTAssertEqual(try DroneProtocolCodec.decodeNegotiated(raw, allowBinary: true, compressTerminal: false), envelope)
            XCTAssertEqual(try DroneProtocolCodec.decodeNegotiated(raw, allowBinary: true, compressTerminal: true), envelope)

            // Corrupted compressed payload is rejected.
            var tampered = compressed
            tampered[tampered.count - 1] ^= 0xAA
            XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(tampered, allowBinary: true, compressTerminal: true))
        }
    }

    func testBinaryControlResizeEncodesPixelDimensionsAndRejectsInvalidFlags() throws {
        let requestID = UUID()
        let sessionID = DroneSessionID()
        let variants: [DroneResizeBody] = [
            DroneResizeBody(columns: 80, rows: 24),
            DroneResizeBody(columns: 120, rows: 40, pixelWidth: 1920, pixelHeight: nil),
            DroneResizeBody(columns: 120, rows: 40, pixelWidth: nil, pixelHeight: 1080),
            DroneResizeBody(columns: 160, rows: 50, pixelWidth: 2560, pixelHeight: 1440),
        ]
        for body in variants {
            let envelope = DroneEnvelope(kind: .resize, requestID: requestID, sessionID: sessionID, body: .resize(body))
            let wire = try DroneProtocolCodec.encodeNegotiated(envelope, allowBinary: true, allowControl: true)
            XCTAssertEqual(wire.first, DroneBinaryControl.marker)
            XCTAssertEqual(try DroneProtocolCodec.decodeNegotiated(wire, allowBinary: true, allowControl: true), envelope)
            for end in 0..<wire.count {
                XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(wire.prefix(end), allowBinary: true, allowControl: true))
            }
        }

        // Unused high flag bits on .resize (0x40) and pixel bits on non-.resize (.ack) are rejected.
        let resizeWire = try DroneProtocolCodec.encodeNegotiated(
            DroneEnvelope(kind: .resize, requestID: requestID, sessionID: sessionID, body: .resize(DroneResizeBody(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 600))),
            allowBinary: true, allowControl: true
        )
        var badResizeFlags = resizeWire
        badResizeFlags[2] |= 0x40
        XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(badResizeFlags, allowBinary: true, allowControl: true))

        var badAckFlags = try DroneProtocolCodec.encodeNegotiated(
            DroneEnvelope(kind: .ack, requestID: requestID, sessionID: sessionID),
            allowBinary: true, allowControl: true
        )
        badAckFlags[2] |= 0x10
        XCTAssertThrowsError(try DroneProtocolCodec.decodeNegotiated(badAckFlags, allowBinary: true, allowControl: true))
    }

    func testLegacyCapabilityFallbackRespects32CapabilityCeilingAndWorkerReplyLimit() throws {
        let legacy = DroneProtocol.legacyCompatibleCapabilities
        XCTAssertFalse(legacy.isEmpty)
        XCTAssertLessThanOrEqual(legacy.count, DroneLimits.legacyMaxCapabilities)
        XCTAssertEqual(Set(legacy).count, legacy.count)
        XCTAssertTrue(Set(legacy).isSubset(of: Set(DroneProtocol.supportedCapabilities)))

        var modernHello = DroneHello(
            capabilities: DroneProtocol.supportedCapabilities,
            displayName: "Pilot Controller"
        )
        modernHello.pqc = true
        modernHello.resumeToken = Data(repeating: 7, count: 32)
        let fallback = try XCTUnwrap(modernHello.legacyCapabilityFallback())
        XCTAssertLessThanOrEqual(fallback.capabilities.count, DroneLimits.legacyMaxCapabilities)
        XCTAssertTrue(fallback.capabilities.contains("terminal.v1"))
        XCTAssertTrue(fallback.capabilities.contains("binary.v1"))
        XCTAssertTrue(fallback.capabilities.contains("fleet.v1"))
        XCTAssertTrue(fallback.capabilities.contains("pipe.v1"))
        XCTAssertTrue(fallback.capabilities.contains("pipe.v2"))
        XCTAssertTrue(fallback.capabilities.contains("tools.v1"))
        XCTAssertTrue(fallback.capabilities.contains("flow.v1"))
        XCTAssertTrue(fallback.capabilities.contains("transfer.v1"))
        XCTAssertFalse(fallback.capabilities.contains(DroneProtocol.flowV2Capability))
        XCTAssertFalse(fallback.capabilities.contains(DroneProtocol.transferV2Capability))
        XCTAssertFalse(fallback.capabilities.contains(DroneProtocol.displayV1Capability))
        XCTAssertFalse(fallback.capabilities.contains(DroneProtocol.execV1Capability))
        XCTAssertFalse(fallback.capabilities.contains(DroneProtocol.syncCleanCapability))
        XCTAssertEqual(fallback.displayName, "Pilot Controller")
        XCTAssertEqual(fallback.pqc, true)
        XCTAssertEqual(fallback.resumeToken, Data(repeating: 7, count: 32))
        XCTAssertNoThrow(try fallback.validate())

        // Hellos already within the legacy 32-capability ceiling do not produce a fallback.
        XCTAssertNil(DroneHello(capabilities: legacy).legacyCapabilityFallback())
        XCTAssertNil(DroneHello(capabilities: ["terminal.v1", "binary.v1"]).legacyCapabilityFallback())

        // A modern worker replying to a legacy controller caps worker-advertised additions to 32.
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let workerCaps = DroneProtocol.supportedCapabilities + [
            DroneProtocol.agentCapability,
            "harness:claude-code",
            "harness:codex",
            "harness:gemini",
            "harness:opencode",
            "harness:pi",
            "harness:amp",
        ]
        let legacyOffer = DroneHello(capabilities: legacy)
        let legacyStart = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: legacyOffer
        )
        let legacyAccepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: legacyStart.message,
            hello: DroneHello(capabilities: workerCaps)
        )
        let legacyReply = try legacyStart.pending.receive(legacyAccepted.response).peerHello
        XCTAssertLessThanOrEqual(legacyReply.capabilities.count, DroneLimits.legacyMaxCapabilities)

        let modernStart = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities)
        )
        let modernAccepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: modernStart.message,
            hello: DroneHello(capabilities: workerCaps)
        )
        let modernReply = try modernStart.pending.receive(modernAccepted.response).peerHello
        XCTAssertGreaterThan(modernReply.capabilities.count, DroneLimits.legacyMaxCapabilities)
        XCTAssertTrue(modernReply.capabilities.contains(DroneProtocol.flowV2Capability))
        XCTAssertTrue(modernReply.capabilities.contains(DroneProtocol.transferV2Capability))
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
