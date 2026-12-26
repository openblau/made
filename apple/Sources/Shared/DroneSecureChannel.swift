import CryptoKit
import Foundation

final class DronePendingInitiator {
    private let lock = NSLock()
    private var state: NoiseIK.Initiator?
    private let offeredHello: DroneHello

    fileprivate init(state: consuming NoiseIK.Initiator, offeredHello: DroneHello) {
        self.state = consume state
        self.offeredHello = offeredHello
    }

    func receive(_ message: Data) throws -> (channel: DroneSecureChannel, peerHello: DroneHello) {
        guard !message.isEmpty, message.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.malformedMessage
        }
        lock.lock()
        let pending = state.take()
        lock.unlock()
        guard let pending = consume pending else { throw DroneProtocolError.invalidState }
        let opened = try pending.receive(message)
        let hello = try DroneProtocolCodec.decodeHello(opened.payload)
        guard hello.selectedVersion == DroneLimits.protocolVersion,
              offeredHello.supportedVersions.contains(DroneLimits.protocolVersion)
        else { throw DroneProtocolError.negotiationFailed }
        let usesBinary = offeredHello.capabilities.contains("binary.v1")
            && hello.capabilities.contains("binary.v1")
        return (
            DroneSecureChannel(
                sendKey: opened.keys.initiatorToResponderKey,
                sendNonce: opened.keys.initiatorToResponderBaseNonce,
                receiveKey: opened.keys.responderToInitiatorKey,
                receiveNonce: opened.keys.responderToInitiatorBaseNonce,
                usesBinaryFraming: usesBinary
            ),
            hello
        )
    }
}

enum DroneHandshake {
    static func start(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedWorkerKey: Curve25519.KeyAgreement.PublicKey,
        hello: DroneHello = DroneHello()
    ) throws -> (pending: DronePendingInitiator, message: Data) {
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
        return (
            DronePendingInitiator(state: started.state, offeredHello: hello),
            started.message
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
        prepareReply: (Curve25519.KeyAgreement.PublicKey, DroneHello, inout DroneHello) throws -> Void = { _, _, _ in }
    ) throws -> (
        channel: DroneSecureChannel,
        response: Data,
        peerHello: DroneHello,
        controllerKey: Curve25519.KeyAgreement.PublicKey
    ) {
        guard !message.isEmpty, message.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.malformedMessage
        }
        guard !pinnedControllerKeys.isEmpty else {
            throw NoiseIK.HandshakeError.unauthorizedPeer
        }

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
        var negotiatedHello = DroneHello(
            supportedVersions: responseHello.supportedVersions,
            capabilities: negotiatedCapabilities,
            selectedVersion: responseHello.selectedVersion,
            displayName: hello.displayName,
            hostName: hello.hostName,
            hardwareModel: hello.hardwareModel,
            processor: hello.processor
        )
        try prepareReply(matchedKey, peerHello, &negotiatedHello)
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
                usesBinaryFraming: negotiatedCapabilities.contains("binary.v1")
            ),
            responded.message,
            peerHello,
            matchedKey
        )
    }
}

struct DroneSecureChannel {
    private let sendKey: SymmetricKey
    private let sendNonce: BaseNonce
    private let receiveKey: SymmetricKey
    private let receiveNonce: BaseNonce
    private let coders = DroneProtocolCodec.LockedCoders()
    private let usesBinaryFraming: Bool
    private var outboundCounter: UInt64 = 0
    private var replay = ReplayWindow(size: 4_096)

    fileprivate init(
        sendKey: SymmetricKey,
        sendNonce: BaseNonce,
        receiveKey: SymmetricKey,
        receiveNonce: BaseNonce,
        usesBinaryFraming: Bool = false
    ) {
        self.sendKey = sendKey
        self.sendNonce = sendNonce
        self.receiveKey = receiveKey
        self.receiveNonce = receiveNonce
        self.usesBinaryFraming = usesBinaryFraming
    }

    mutating func seal(_ envelope: DroneEnvelope) throws -> Data {
        guard outboundCounter != UInt64.max else { throw DroneProtocolError.rejectedRecord }
        let plaintext = try DroneProtocolCodec.encodeNegotiated(envelope, allowBinary: usesBinaryFraming, coders: coders)
        let packet = try PacketCodec.seal(
            type: .reliableControl,
            counter: outboundCounter,
            plaintext: plaintext,
            key: sendKey,
            baseNonce: sendNonce
        )
        guard packet.count <= DroneLimits.maxFrameBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        outboundCounter += 1
        return packet
    }

    mutating func open(_ packet: Data) throws -> DroneEnvelope {
        guard packet.count <= DroneLimits.maxFrameBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        let header = try PacketCodec.parseHeader(packet)
        guard header.type == .reliableControl, replay.canAccept(header.counter) else {
            throw DroneProtocolError.rejectedRecord
        }
        let plaintext = try PacketCodec.openParsed(packet, counter: header.counter, key: receiveKey, baseNonce: receiveNonce)
        guard replay.accept(header.counter) else { throw DroneProtocolError.rejectedRecord }
        return try DroneProtocolCodec.decodeNegotiated(plaintext, allowBinary: usesBinaryFraming, coders: coders)
    }
}

/// The serial queue owns both directional counters and the channel's codecs.
/// Completions are delivered in submission order to the transport lifecycle queue.
final class DroneRecordProcessor: @unchecked Sendable {
    private var channel: DroneSecureChannel
    private let queue = DispatchQueue(label: "app.blau.drone.records", qos: .userInitiated)
    private let lifecycle: DispatchQueue

    init(_ channel: DroneSecureChannel, lifecycle: DispatchQueue) {
        self.channel = channel
        self.lifecycle = lifecycle
    }

    func seal(_ envelope: DroneEnvelope, completion: @escaping @Sendable (Result<Data, any Error>) -> Void) {
        queue.async {
            let result = Result { try self.channel.seal(envelope) }
            self.lifecycle.async { completion(result) }
        }
    }

    func open(_ records: [Data], completion: @escaping @Sendable (Result<[DroneEnvelope], any Error>) -> Void) {
        queue.async {
            let result = Result { try records.map { try self.channel.open($0) } }
            self.lifecycle.async { completion(result) }
        }
    }
}
