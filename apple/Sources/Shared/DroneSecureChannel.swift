import CryptoKit
import Foundation

struct DronePendingInitiator: ~Copyable {
    private let state: NoiseIK.Initiator
    private let offeredHello: DroneHello

    fileprivate init(state: consuming NoiseIK.Initiator, offeredHello: DroneHello) {
        self.state = state
        self.offeredHello = offeredHello
    }

    consuming func receive(_ message: Data) throws -> (channel: DroneSecureChannel, peerHello: DroneHello) {
        guard !message.isEmpty, message.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.malformedMessage
        }
        let opened = try state.receive(message)
        let hello = try DroneProtocolCodec.decodeHello(opened.payload)
        guard hello.selectedVersion == DroneLimits.protocolVersion,
              offeredHello.supportedVersions.contains(DroneLimits.protocolVersion)
        else { throw DroneProtocolError.negotiationFailed }
        let usesBinary = offeredHello.capabilities.contains("binary.v1")
            && hello.capabilities.contains("binary.v1")
        let usesBinaryV2 = offeredHello.capabilities.contains(DroneProtocol.binaryV2Capability)
            && hello.capabilities.contains(DroneProtocol.binaryV2Capability)
        let usesMux = offeredHello.capabilities.contains(DroneProtocol.muxCapability)
            && hello.capabilities.contains(DroneProtocol.muxCapability)
        let usesFlow = offeredHello.capabilities.contains(DroneProtocol.flowCapability)
            && hello.capabilities.contains(DroneProtocol.flowCapability)
        return (
            DroneSecureChannel(
                sendKey: opened.keys.initiatorToResponderKey,
                sendNonce: opened.keys.initiatorToResponderBaseNonce,
                receiveKey: opened.keys.responderToInitiatorKey,
                receiveNonce: opened.keys.responderToInitiatorBaseNonce,
                usesBinaryFraming: usesBinary,
                usesBinaryV2Framing: usesBinaryV2,
                usesMux: usesMux,
                usesFlowControl: usesFlow
            ),
            hello
        )
    }
}

struct DroneStartedHandshake: ~Copyable {
    let pending: DronePendingInitiator
    let message: Data

    consuming func receive(_ response: Data) throws -> (channel: DroneSecureChannel, peerHello: DroneHello) {
        try pending.receive(response)
    }
}

enum DroneHandshake {
    static func start(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedWorkerKey: Curve25519.KeyAgreement.PublicKey,
        hello: DroneHello = DroneHello()
    ) throws -> DroneStartedHandshake {
        try hello.validate()
        guard hello.selectedVersion == nil else { throw DroneProtocolError.negotiationFailed }
        let started = try NoiseIK.Initiator.start(
            staticKey: localKey,
            responderStatic: pinnedWorkerKey,
            payload: DroneProtocolCodec.encodeHello(hello)
        )
        guard started.message.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return DroneStartedHandshake(
            pending: DronePendingInitiator(state: started.state, offeredHello: hello),
            message: started.message
        )
    }

    static func accept(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedControllerKey: Curve25519.KeyAgreement.PublicKey,
        message: Data,
        hello: DroneHello = DroneHello()
    ) throws -> (channel: DroneSecureChannel, response: Data, peerHello: DroneHello) {
        let accepted = try accept(
            localKey: localKey,
            pinnedControllerKeys: [pinnedControllerKey],
            message: message,
            hello: hello
        )
        return (accepted.channel, accepted.response, accepted.peerHello)
    }

    static func accept(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedControllerKeys: [Curve25519.KeyAgreement.PublicKey],
        message: Data,
        hello: DroneHello = DroneHello(),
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
        // Single-pass fail-closed pinning inside NoiseIK.Responder.receive:
        // verifies s_I against `pinnedControllerKeys` in constant time before
        // performing DH(s_R, s_I) or opening the handshake payload.
        let responder = try NoiseIK.Responder.receive(
            staticKey: localKey,
            message: message,
            allowedInitiators: pinnedControllerKeys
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
        let baseNegotiatedHello = DroneHello(
            supportedVersions: responseHello.supportedVersions,
            capabilities: negotiatedCapabilities,
            selectedVersion: responseHello.selectedVersion,
            displayName: hello.displayName,
            hostName: hello.hostName,
            hardwareModel: hello.hardwareModel,
            processor: hello.processor
        )
        let negotiatedHello = prepareResponseHello?(peerHello, baseNegotiatedHello, matchedKey) ?? baseNegotiatedHello
        try negotiatedHello.validate()
        let responded = try responder.respond(
            payload: DroneProtocolCodec.encodeHello(negotiatedHello)
        )
        guard responded.message.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return (
            DroneSecureChannel(
                sendKey: responded.keys.responderToInitiatorKey,
                sendNonce: responded.keys.responderToInitiatorBaseNonce,
                receiveKey: responded.keys.initiatorToResponderKey,
                receiveNonce: responded.keys.initiatorToResponderBaseNonce,
                usesBinaryFraming: negotiatedCapabilities.contains("binary.v1"),
                usesBinaryV2Framing: negotiatedCapabilities.contains(DroneProtocol.binaryV2Capability),
                usesMux: negotiatedCapabilities.contains(DroneProtocol.muxCapability),
                usesFlowControl: negotiatedCapabilities.contains(DroneProtocol.flowCapability)
            ),
            responded.message,
            peerHello,
            matchedKey
        )
    }
}

struct DroneSecureChannel {
    private let sendKey: SymmetricKey
    private let sendBaseNonce: PacketCodec.BaseNonce
    private let receiveKey: SymmetricKey
    private let receiveBaseNonce: PacketCodec.BaseNonce
    let usesBinaryFraming: Bool
    let usesBinaryV2Framing: Bool
    let usesMux: Bool
    let usesFlowControl: Bool
    private let coder = DroneProtocolCoder()
    private var outboundCounter: UInt64 = 0
    private var replay = ReplayWindow(size: 4_096, mode: .monotonicAEAD)

    fileprivate init(
        sendKey: SymmetricKey,
        sendNonce: Data,
        receiveKey: SymmetricKey,
        receiveNonce: Data,
        usesBinaryFraming: Bool = false,
        usesBinaryV2Framing: Bool = false,
        usesMux: Bool = false,
        usesFlowControl: Bool = false
    ) {
        self.sendKey = sendKey
        self.sendBaseNonce = PacketCodec.BaseNonce(sendNonce)
        self.receiveKey = receiveKey
        self.receiveBaseNonce = PacketCodec.BaseNonce(receiveNonce)
        self.usesBinaryFraming = usesBinaryFraming
        self.usesBinaryV2Framing = usesBinaryV2Framing
        self.usesMux = usesMux
        self.usesFlowControl = usesFlowControl
    }

    mutating func seal(_ envelope: DroneEnvelope) throws -> Data {
        guard outboundCounter != UInt64.max else { throw DroneProtocolError.rejectedRecord }
        let plaintext = try coder.encodeNegotiated(
            envelope,
            allowBinary: usesBinaryFraming,
            allowBinaryV2: usesBinaryV2Framing
        )
        let packet = try PacketCodec.seal(
            type: .reliableControl,
            counter: outboundCounter,
            plaintext: plaintext,
            key: sendKey,
            baseNonce: sendBaseNonce
        )
        guard packet.count <= DroneLimits.maxFrameBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        outboundCounter += 1
        return packet
    }

    /// Seals `envelope` directly into a 4-byte length-prefixed wire frame in
    /// one pre-sized allocation, eliminating the extra outbound frame copy.
    mutating func sealFramed(_ envelope: DroneEnvelope) throws -> Data {
        guard outboundCounter != UInt64.max else { throw DroneProtocolError.rejectedRecord }
        let plaintext = try coder.encodeNegotiated(
            envelope,
            allowBinary: usesBinaryFraming,
            allowBinaryV2: usesBinaryV2Framing
        )
        guard let framed = try PacketCodec.sealLengthPrefixed(
            type: .reliableControl,
            counter: outboundCounter,
            plaintext: plaintext,
            key: sendKey,
            baseNonce: sendBaseNonce,
            maxFrameBytes: DroneLimits.maxFrameBytes
        ) else {
            throw DroneProtocolError.messageTooLarge
        }
        outboundCounter += 1
        return framed
    }

    mutating func open(_ packet: Data) throws -> DroneEnvelope {
        guard packet.count <= DroneLimits.maxFrameBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        let header = try PacketCodec.parseHeader(packet)
        guard header.type == .reliableControl, replay.canAccept(header.counter) else {
            throw DroneProtocolError.rejectedRecord
        }
        let plaintext = try PacketCodec.openParsed(
            packet,
            counter: header.counter,
            key: receiveKey,
            baseNonce: receiveBaseNonce
        )
        guard replay.accept(header.counter) else {
            throw DroneProtocolError.rejectedRecord
        }
        return try coder.decodeNegotiated(
            plaintext,
            allowBinary: usesBinaryFraming,
            allowBinaryV2: usesBinaryV2Framing
        )
    }
}
