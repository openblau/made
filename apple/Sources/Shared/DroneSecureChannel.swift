import CryptoKit
import Foundation

struct DronePendingInitiator {
    private let state: NoiseIK.Initiator
    private let offeredHello: DroneHello

    fileprivate init(state: NoiseIK.Initiator, offeredHello: DroneHello) {
        self.state = state
        self.offeredHello = offeredHello
    }

    func receive(_ message: Data) throws -> (channel: DroneSecureChannel, peerHello: DroneHello) {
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
    private static let zeroNonceBytes = Data(repeating: 0, count: 12)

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
        hello: DroneHello = DroneHello()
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

        let matchedKey: Curve25519.KeyAgreement.PublicKey
        if pinnedControllerKeys.count == 1 {
            matchedKey = pinnedControllerKeys[0]
        } else {
            // Recover initiator static key s_I once instead of repeating
            // DH(s_R, e_I) + HKDF + ChaChaPoly up to 32 times across pinned keys.
            let recoveredStatic = try recoverInitiatorStaticKey(localKey: localKey, message: message)
            guard let found = constantTimeMatch(recoveredStatic, in: pinnedControllerKeys) else {
                throw NoiseIK.HandshakeError.unauthorizedPeer
            }
            matchedKey = found
        }

        let responder = try NoiseIK.Responder.receive(
            staticKey: localKey,
            message: message,
            expectedInitiator: matchedKey
        )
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
        negotiatedHello.managedBy = hello.managedBy
        negotiatedHello.policyDigest = hello.policyDigest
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

    private static func recoverInitiatorStaticKey(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        message: Data
    ) throws -> Data {
        let keyLength = NoiseIK.keyLength
        let tagLength = PacketCodec.tagLength
        let sealedStaticLen = keyLength + tagLength
        guard message.count >= keyLength + sealedStaticLen + tagLength else {
            throw NoiseIK.HandshakeError.malformedMessage
        }
        let base = message.startIndex
        let eIBytes = Data(message[base ..< (base + keyLength)])
        guard let eI = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: eIBytes) else {
            throw NoiseIK.HandshakeError.malformedMessage
        }
        var transcript = CryptoCore.Transcript(protocolLabel: NoiseIK.protocolLabel)
        let ck = transcript.hash
        transcript.mix(localKey.publicKey.rawRepresentation)
        transcript.mix(eIBytes)
        let es = try CryptoCore.dh(localKey, eI)
        let mixed = CryptoCore.mixKey(chainingKey: ck, input: es, transcript: transcript.hash)
        let staticStart = base + keyLength
        let ctEnd = staticStart + keyLength
        let tagEnd = staticStart + sealedStaticLen
        do {
            let nonce = try ChaChaPoly.Nonce(data: zeroNonceBytes)
            let box = try ChaChaPoly.SealedBox(
                nonce: nonce,
                ciphertext: message[staticStart ..< ctEnd],
                tag: message[ctEnd ..< tagEnd]
            )
            let sIBytes = try ChaChaPoly.open(box, using: mixed.messageKey)
            guard (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: sIBytes)) != nil else {
                throw NoiseIK.HandshakeError.malformedMessage
            }
            return sIBytes
        } catch let error as NoiseIK.HandshakeError {
            throw error
        } catch {
            throw NoiseIK.HandshakeError.decryptFailed
        }
    }

    private static func constantTimeMatch(
        _ candidate: Data,
        in pinnedKeys: [Curve25519.KeyAgreement.PublicKey]
    ) -> Curve25519.KeyAgreement.PublicKey? {
        var matched: Curve25519.KeyAgreement.PublicKey?
        candidate.withUnsafeBytes { candidateRaw in
            let cBytes = candidateRaw.bindMemory(to: UInt8.self)
            for key in pinnedKeys {
                let raw = key.rawRepresentation
                guard raw.count == cBytes.count else { continue }
                let equal: Bool = raw.withUnsafeBytes { keyRaw in
                    let kBytes = keyRaw.bindMemory(to: UInt8.self)
                    var diff: UInt8 = 0
                    for index in 0 ..< cBytes.count {
                        diff |= cBytes[index] ^ kBytes[index]
                    }
                    return diff == 0
                }
                if equal && matched == nil {
                    matched = key
                }
            }
        }
        return matched
    }
}

struct DroneSecureChannel {
    private let sendKey: SymmetricKey
    private let sendNonce: Data
    private let receiveKey: SymmetricKey
    private let receiveNonce: Data
    private let usesBinaryFraming: Bool
    private var outboundCounter: UInt64 = 0
    private var replay = ReplayWindow(size: 4_096)

    fileprivate init(
        sendKey: SymmetricKey,
        sendNonce: Data,
        receiveKey: SymmetricKey,
        receiveNonce: Data,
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
        let plaintext = try DroneProtocolCodec.encodeNegotiated(envelope, allowBinary: usesBinaryFraming)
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
        let opened = try PacketCodec.open(packet, key: receiveKey, baseNonce: receiveNonce)
        guard opened.type == .reliableControl, replay.accept(opened.counter) else {
            throw DroneProtocolError.rejectedRecord
        }
        return try DroneProtocolCodec.decodeNegotiated(opened.plaintext, allowBinary: usesBinaryFraming)
    }
}
