import CryptoKit
import Foundation

struct DronePendingInitiator: ~Copyable {
    private let state: NoiseIK.Initiator
    private let offeredHello: DroneHello
    let suite: NoiseSuite
    let usesPreSharedKey: Bool
    private let usesSuitePrefix: Bool
    private let rekeyPolicy: TransportRekeyPolicy

    fileprivate init(
        state: consuming NoiseIK.Initiator,
        offeredHello: DroneHello,
        suite: NoiseSuite,
        usesPreSharedKey: Bool,
        usesSuitePrefix: Bool,
        rekeyPolicy: TransportRekeyPolicy
    ) {
        self.state = state
        self.offeredHello = offeredHello
        self.suite = suite
        self.usesPreSharedKey = usesPreSharedKey
        self.usesSuitePrefix = usesSuitePrefix
        self.rekeyPolicy = rekeyPolicy
    }

    consuming func receive(_ message: Data) throws -> (channel: DroneSecureChannel, peerHello: DroneHello) {
        guard !message.isEmpty, message.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.malformedMessage
        }
        let unwrapped = try NoiseSuiteWire.unwrap(message)
        guard unwrapped.isPrefixed == usesSuitePrefix,
              unwrapped.suite == suite,
              unwrapped.hasPSK == usesPreSharedKey
        else {
            throw suite.isPostQuantum
                ? NoiseIK.HandshakeError.postQuantumRequired
                : DroneProtocolError.malformedMessage
        }
        let opened = try state.receive(unwrapped.payload)
        let hello = try DroneProtocolCodec.decodeHello(opened.payload)
        guard hello.selectedVersion == DroneLimits.protocolVersion,
              offeredHello.supportedVersions.contains(DroneLimits.protocolVersion)
        else { throw DroneProtocolError.negotiationFailed }

        let expectedKex = suite.kexIdentifier(hasPSK: usesPreSharedKey)
        if let reportedKex = hello.negotiatedKex {
            guard reportedKex == expectedKex else {
                throw NoiseIK.HandshakeError.postQuantumRequired
            }
        }
        if let reportedPQC = hello.postQuantum {
            guard reportedPQC == suite.isPostQuantum else {
                throw NoiseIK.HandshakeError.postQuantumRequired
            }
        }
        let annotatedHello = hello.withSecurityStatus(
            kex: expectedKex,
            postQuantum: suite.isPostQuantum
        )

        let usesBinary = offeredHello.capabilities.contains("binary.v1")
            && hello.capabilities.contains("binary.v1")
        let usesBinaryV2 = offeredHello.capabilities.contains(DroneProtocol.binaryV2Capability)
            && hello.capabilities.contains(DroneProtocol.binaryV2Capability)
        let usesMux = offeredHello.capabilities.contains(DroneProtocol.muxCapability)
            && hello.capabilities.contains(DroneProtocol.muxCapability)
        let usesFlow = offeredHello.capabilities.contains(DroneProtocol.flowCapability)
            && hello.capabilities.contains(DroneProtocol.flowCapability)
        let usesPacketV2 = (suite != .ik25519)
            || (offeredHello.capabilities.contains(DroneProtocol.rekeyCapability)
                && hello.capabilities.contains(DroneProtocol.rekeyCapability))

        return (
            DroneSecureChannel(
                sendKey: opened.keys.initiatorToResponderKey,
                sendNonce: opened.keys.initiatorToResponderBaseNonce,
                receiveKey: opened.keys.responderToInitiatorKey,
                receiveNonce: opened.keys.responderToInitiatorBaseNonce,
                sendDirection: .initiatorToResponder,
                receiveDirection: .responderToInitiator,
                suite: suite,
                usesPreSharedKey: usesPreSharedKey,
                usesPacketV2: usesPacketV2,
                rekeyPolicy: rekeyPolicy,
                usesBinaryFraming: usesBinary,
                usesBinaryV2Framing: usesBinaryV2,
                usesMux: usesMux,
                usesFlowControl: usesFlow
            ),
            annotatedHello
        )
    }
}

struct DroneStartedHandshake: ~Copyable {
    let pending: DronePendingInitiator
    let message: Data

    var suite: NoiseSuite { pending.suite }
    var usesPreSharedKey: Bool { pending.usesPreSharedKey }

    consuming func receive(_ response: Data) throws -> (channel: DroneSecureChannel, peerHello: DroneHello) {
        try pending.receive(response)
    }
}

enum DroneHandshake {
    static func start(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedWorkerKey: Curve25519.KeyAgreement.PublicKey,
        hello: DroneHello = DroneHello(),
        suite explicitSuite: NoiseSuite? = nil,
        psk: SymmetricKey? = nil,
        requirePostQuantum: Bool = false,
        forceSuitePrefix: Bool = false,
        rekeyPolicy: TransportRekeyPolicy = .default
    ) throws -> DroneStartedHandshake {
        try hello.validate()
        guard hello.selectedVersion == nil else { throw DroneProtocolError.negotiationFailed }

        let policy = DronePostQuantumPolicy(
            requirePostQuantum: requirePostQuantum,
            preferredSuite: explicitSuite
        )
        let suite = try policy.resolveOutboundSuite(hasPSK: psk != nil)
        let effectivePSK: SymmetricKey? = suite == .ik25519 ? nil : psk
        let hasPSK = effectivePSK != nil
        let usesSuitePrefix = forceSuitePrefix || suite != .ik25519
        let outerHeader = usesSuitePrefix
            ? try NoiseSuiteWire.encodeHeader(suite: suite, hasPSK: hasPSK)
            : Data()

        let started = try NoiseIK.Initiator.start(
            staticKey: localKey,
            responderStatic: pinnedWorkerKey,
            payload: DroneProtocolCodec.encodeHello(hello),
            suite: suite,
            psk: effectivePSK,
            outerHeader: outerHeader
        )
        let wireMessage: Data
        if usesSuitePrefix {
            var framed = Data(capacity: outerHeader.count + started.message.count)
            framed.append(outerHeader)
            framed.append(started.message)
            wireMessage = framed
        } else {
            wireMessage = started.message
        }
        guard wireMessage.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return DroneStartedHandshake(
            pending: DronePendingInitiator(
                state: started.state,
                offeredHello: hello,
                suite: suite,
                usesPreSharedKey: hasPSK,
                usesSuitePrefix: usesSuitePrefix,
                rekeyPolicy: rekeyPolicy
            ),
            message: wireMessage
        )
    }

    static func accept(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedControllerKey: Curve25519.KeyAgreement.PublicKey,
        message: Data,
        hello: DroneHello = DroneHello(),
        psk: SymmetricKey? = nil,
        requirePostQuantum: Bool = false,
        rekeyPolicy: TransportRekeyPolicy = .default
    ) throws -> (channel: DroneSecureChannel, response: Data, peerHello: DroneHello) {
        let accepted = try accept(
            localKey: localKey,
            pinnedControllerKeys: [pinnedControllerKey],
            message: message,
            hello: hello,
            pskProvider: psk.map { fixed in { _ in fixed } },
            requirePostQuantum: requirePostQuantum,
            rekeyPolicy: rekeyPolicy
        )
        return (accepted.channel, accepted.response, accepted.peerHello)
    }

    static func accept(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedControllerKeys: [Curve25519.KeyAgreement.PublicKey],
        message: Data,
        hello: DroneHello = DroneHello(),
        pskProvider: ((Curve25519.KeyAgreement.PublicKey) -> SymmetricKey?)? = nil,
        requirePostQuantum: Bool = false,
        rekeyPolicy: TransportRekeyPolicy = .default,
        prepareResponseHello: ((DroneHello, DroneHello, Curve25519.KeyAgreement.PublicKey) -> DroneHello)? = nil
    ) throws -> (
        channel: DroneSecureChannel,
        response: Data,
        peerHello: DroneHello,
        controllerKey: Curve25519.KeyAgreement.PublicKey
    ) {
        guard !message.isEmpty, message.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.malformedMessage
        }
        let unwrapped = try NoiseSuiteWire.unwrap(message)
        let policy = DronePostQuantumPolicy(requirePostQuantum: requirePostQuantum)
        try policy.validateInboundSuite(unwrapped.suite, hasPSK: unwrapped.hasPSK)

        // Single-pass fail-closed pinning inside NoiseIK.Responder.receive:
        // verifies s_I against `pinnedControllerKeys` in constant time before
        // performing DH(s_R, s_I), opening the payload, or encapsulating ML-KEM.
        let responder = try NoiseIK.Responder.receive(
            staticKey: localKey,
            message: unwrapped.payload,
            allowedInitiators: pinnedControllerKeys,
            suite: unwrapped.suite,
            pskProvider: pskProvider,
            expectPSK: unwrapped.hasPSK,
            outerHeader: unwrapped.outerHeader
        )
        let matchedKey = responder.initiatorStatic
        let peerHello = try DroneProtocolCodec.decodeHello(responder.initiatorPayload)
        let responseHello = try peerHello.response()
        var commonCapabilities = Set(hello.capabilities).intersection(responseHello.capabilities)
        if commonCapabilities.contains(DroneProtocol.fleetCapability) {
            for capability in hello.capabilities
            where DroneProtocol.isWorkerAdvertisedCapability(capability)
                && commonCapabilities.count < DroneLimits.maxCapabilities {
                commonCapabilities.insert(capability)
            }
        }
        let negotiatedCapabilities = commonCapabilities.sorted()
        let negotiatedKex = unwrapped.suite.kexIdentifier(hasPSK: unwrapped.hasPSK)
        let baseNegotiatedHello = DroneHello(
            supportedVersions: responseHello.supportedVersions,
            capabilities: negotiatedCapabilities,
            selectedVersion: responseHello.selectedVersion,
            displayName: hello.displayName,
            hostName: hello.hostName,
            hardwareModel: hello.hardwareModel,
            processor: hello.processor,
            negotiatedKex: negotiatedKex,
            postQuantum: unwrapped.suite.isPostQuantum
        )
        let preparedHello = prepareResponseHello?(peerHello, baseNegotiatedHello, matchedKey) ?? baseNegotiatedHello
        let negotiatedHello = preparedHello.withSecurityStatus(
            kex: negotiatedKex,
            postQuantum: unwrapped.suite.isPostQuantum
        )
        try negotiatedHello.validate()
        let responded = try responder.respond(
            payload: DroneProtocolCodec.encodeHello(negotiatedHello)
        )
        let wireResponse: Data
        if unwrapped.isPrefixed {
            wireResponse = try NoiseSuiteWire.wrap(
                responded.message,
                suite: unwrapped.suite,
                hasPSK: unwrapped.hasPSK
            )
        } else {
            wireResponse = responded.message
        }
        guard wireResponse.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        let usesPacketV2 = (unwrapped.suite != .ik25519)
            || negotiatedCapabilities.contains(DroneProtocol.rekeyCapability)
        return (
            DroneSecureChannel(
                sendKey: responded.keys.responderToInitiatorKey,
                sendNonce: responded.keys.responderToInitiatorBaseNonce,
                receiveKey: responded.keys.initiatorToResponderKey,
                receiveNonce: responded.keys.initiatorToResponderBaseNonce,
                sendDirection: .responderToInitiator,
                receiveDirection: .initiatorToResponder,
                suite: unwrapped.suite,
                usesPreSharedKey: unwrapped.hasPSK,
                usesPacketV2: usesPacketV2,
                rekeyPolicy: rekeyPolicy,
                usesBinaryFraming: negotiatedCapabilities.contains("binary.v1"),
                usesBinaryV2Framing: negotiatedCapabilities.contains(DroneProtocol.binaryV2Capability),
                usesMux: negotiatedCapabilities.contains(DroneProtocol.muxCapability),
                usesFlowControl: negotiatedCapabilities.contains(DroneProtocol.flowCapability)
            ),
            wireResponse,
            peerHello,
            matchedKey
        )
    }
}

struct DroneSecureChannel {
    enum InboundFrame: Equatable, Sendable {
        case envelope(DroneEnvelope)
        case keyUpdate(epoch: UInt64, reciprocalRekeyNeeded: Bool)
    }

    private var rekeyState: TransportRekeyState
    let negotiatedSuite: NoiseSuite
    let usesPreSharedKey: Bool
    let usesBinaryFraming: Bool
    let usesBinaryV2Framing: Bool
    let usesMux: Bool
    let usesFlowControl: Bool
    private let coder = DroneProtocolCoder()

    var usesPacketV2: Bool { rekeyState.usesPacketV2 }
    var sendEpoch: UInt64 { rekeyState.sendEpoch }
    var receiveEpoch: UInt64 { rekeyState.receiveEpoch }
    var previousReceiveEpoch: UInt64? { rekeyState.previousReceiveEpoch }
    var rekeyCount: UInt64 { rekeyState.rekeyCount }

    var securitySnapshot: DroneTransportSecuritySnapshot {
        DroneTransportSecuritySnapshot(
            kex: negotiatedSuite.kexIdentifier(hasPSK: usesPreSharedKey),
            postQuantum: negotiatedSuite.isPostQuantum,
            usesPreSharedKey: usesPreSharedKey,
            usesPacketV2: rekeyState.usesPacketV2,
            sendEpoch: rekeyState.sendEpoch,
            receiveEpoch: rekeyState.receiveEpoch,
            rekeyCount: rekeyState.rekeyCount
        )
    }

    fileprivate init(
        sendKey: SymmetricKey,
        sendNonce: Data,
        receiveKey: SymmetricKey,
        receiveNonce: Data,
        sendDirection: TransportDirection,
        receiveDirection: TransportDirection,
        suite: NoiseSuite,
        usesPreSharedKey: Bool,
        usesPacketV2: Bool,
        rekeyPolicy: TransportRekeyPolicy = .default,
        usesBinaryFraming: Bool = false,
        usesBinaryV2Framing: Bool = false,
        usesMux: Bool = false,
        usesFlowControl: Bool = false
    ) {
        self.rekeyState = TransportRekeyState(
            sendKey: sendKey,
            sendBaseNonce: PacketCodec.BaseNonce(sendNonce),
            receiveKey: receiveKey,
            receiveBaseNonce: PacketCodec.BaseNonce(receiveNonce),
            sendDirection: sendDirection,
            receiveDirection: receiveDirection,
            usesPacketV2: usesPacketV2,
            suiteBits: usesPacketV2 ? suite.rawValue : 0,
            replayWindowSize: 4_096,
            policy: rekeyPolicy
        )
        self.negotiatedSuite = suite
        self.usesPreSharedKey = usesPreSharedKey
        self.usesBinaryFraming = usesBinaryFraming
        self.usesBinaryV2Framing = usesBinaryV2Framing
        self.usesMux = usesMux
        self.usesFlowControl = usesFlowControl
    }

    func shouldSoftRekey(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        rekeyState.shouldSoftRekey(now: now)
    }

    mutating func sealKeyUpdate(now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws -> Data {
        do {
            let packet = try rekeyState.sealKeyUpdatePacket(now: now)
            guard packet.count <= DroneLimits.maxFrameBytes else {
                throw DroneProtocolError.messageTooLarge
            }
            return packet
        } catch let error as DroneProtocolError {
            throw error
        } catch {
            throw DroneProtocolError.rejectedRecord
        }
    }

    mutating func sealKeyUpdateFramed(now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws -> Data {
        do {
            guard let framed = try rekeyState.sealKeyUpdateLengthPrefixed(
                maxFrameBytes: DroneLimits.maxFrameBytes,
                now: now
            ) else {
                throw DroneProtocolError.messageTooLarge
            }
            return framed
        } catch let error as DroneProtocolError {
            throw error
        } catch {
            throw DroneProtocolError.rejectedRecord
        }
    }

    mutating func seal(
        _ envelope: DroneEnvelope,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws -> Data {
        let plaintext = try coder.encodeNegotiated(
            envelope,
            allowBinary: usesBinaryFraming,
            allowBinaryV2: usesBinaryV2Framing
        )
        let packet: Data
        do {
            packet = try rekeyState.sealPacket(
                type: .reliableControl,
                plaintext: plaintext,
                now: now
            )
        } catch TransportRekeyError.hardLimitExhausted {
            throw DroneProtocolError.rejectedRecord
        }
        guard packet.count <= DroneLimits.maxFrameBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return packet
    }

    /// Seals `envelope` directly into a 4-byte length-prefixed wire frame in
    /// one pre-sized allocation, rotating keys in-band when soft thresholds fire.
    mutating func sealFramed(
        _ envelope: DroneEnvelope,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws -> Data {
        let plaintext = try coder.encodeNegotiated(
            envelope,
            allowBinary: usesBinaryFraming,
            allowBinaryV2: usesBinaryV2Framing
        )
        let framed: Data?
        do {
            framed = try rekeyState.sealLengthPrefixed(
                type: .reliableControl,
                plaintext: plaintext,
                maxFrameBytes: DroneLimits.maxFrameBytes,
                now: now
            )
        } catch TransportRekeyError.hardLimitExhausted {
            throw DroneProtocolError.rejectedRecord
        }
        guard let framed else {
            throw DroneProtocolError.messageTooLarge
        }
        return framed
    }

    mutating func openInbound(
        _ packet: Data,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws -> InboundFrame {
        guard packet.count <= DroneLimits.maxFrameBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        let opened: TransportRekeyState.OpenedPacket
        do {
            opened = try rekeyState.openPacket(packet, now: now, allowCrossVersionV1: false)
        } catch {
            throw DroneProtocolError.rejectedRecord
        }
        switch opened.type {
        case .reliableControl:
            let envelope = try coder.decodeNegotiated(
                opened.plaintext,
                allowBinary: usesBinaryFraming,
                allowBinaryV2: usesBinaryV2Framing
            )
            return .envelope(envelope)
        case .keyUpdate:
            return .keyUpdate(
                epoch: opened.epoch,
                reciprocalRekeyNeeded: opened.reciprocalRekeyNeeded
            )
        case .handshake, .ack, .bestEffortBlob:
            throw DroneProtocolError.rejectedRecord
        }
    }

    mutating func open(
        _ packet: Data,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws -> DroneEnvelope {
        switch try openInbound(packet, now: now) {
        case .envelope(let envelope):
            return envelope
        case .keyUpdate:
            throw DroneProtocolError.rejectedRecord
        }
    }

    /// Test helper advancing outbound counters to validate hard-cap fail-closed behavior.
    mutating func advanceCountersForTesting(outboundCounter: UInt64, totalPacketsSent: UInt64) {
        rekeyState.advanceCountersForTesting(
            outboundCounter: outboundCounter,
            totalPacketsSent: totalPacketsSent
        )
    }
}
