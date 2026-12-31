import CryptoKit
import Foundation

extension DroneProtocol {
    private static let legacyCapabilitySet: Set<String> = [
        "terminal.v1", "terminal.v2", terminalCompressionCapability, terminalAttachSnapshotCapability,
        "status.v1", "softClose.v1", "programResume.v1", toolsV1Capability, toolsV2Capability,
        "binary.v1", "fleet.v1", "leases.v1", keepaliveCapability, sessionResumeCapability,
        muxCapability, rekeyCapability, "pqc.v1", eventsCapability, "ports.v1", "portForward.v1",
        "flow.v1", "binary.v2", "pipe.v1", "pipe.v2", pipeHalfCloseCapability,
        syncWindowCapability, syncLZFSECapability, transferCapability, "mlkem768.v1",
    ]

    /// Capabilities understood by peers enforcing the legacy 32-capability
    /// `DroneHello` validation ceiling (`DroneLimits.legacyMaxCapabilities`),
    /// i.e., `droned` builds prior to the v2 `maxCapabilities = 64` increase.
    static var legacyCompatibleCapabilities: [String] {
        supportedCapabilities.filter { legacyCapabilitySet.contains($0) }
    }
}

extension DroneHello {
    /// Returns a copy trimmed to legacy-compatible capabilities (`<= 32`) when
    /// `capabilities.count` exceeds `DroneLimits.legacyMaxCapabilities` so older
    /// `droned` hosts that enforce the 32-capability ceiling can complete the
    /// Noise handshake without downgrading modern hosts.
    func legacyCapabilityFallback() -> DroneHello? {
        guard capabilities.count > DroneLimits.legacyMaxCapabilities else { return nil }
        let legacySet = Set(DroneProtocol.legacyCompatibleCapabilities)
        let filtered = capabilities.filter { legacySet.contains($0) }
        let capped = Array(
            (filtered.isEmpty ? capabilities : filtered).prefix(DroneLimits.legacyMaxCapabilities)
        )
        guard !capped.isEmpty, capped.count < capabilities.count else { return nil }
        var copy = DroneHello(
            supportedVersions: supportedVersions,
            capabilities: capped,
            selectedVersion: selectedVersion,
            displayName: displayName,
            hostName: hostName,
            hardwareModel: hardwareModel,
            processor: processor,
            workerProfile: workerProfile
        )
        copy.resumeToken = capped.contains(DroneProtocol.sessionResumeCapability) ? resumeToken : nil
        copy.keyExchange = keyExchange
        copy.pqc = pqc
        copy.managedBy = managedBy
        copy.policyDigest = policyDigest
        return copy
    }
}

enum DroneNoiseSuite: UInt8, Sendable {
    case ik25519 = 0
    case ik25519Psk2 = 1
    case ik25519MLKEM768 = 2

    static let prefix = Data("BLAUDRONEPQ1".utf8)
    var label: String {
        switch self {
        case .ik25519: NoiseIK.protocolLabel
        case .ik25519Psk2: "Noise_IKpsk2_25519_ChaChaPoly_SHA256/blau-p2p-v2"
        case .ik25519MLKEM768: "Noise_IKpsk2_25519+MLKEM768_ChaChaPoly_SHA256/blau-p2p-v2"
        }
    }

    struct Flight {
        let suite: DroneNoiseSuite
        let header: Data
        let kem: Data
        let message: Data
    }

    static func header(_ suite: Self, kem: Data) -> Data {
        if suite == .ik25519 { return Data() }
        return prefix + Data([suite.rawValue]) + kem
    }

    static func parse(_ record: Data, initiator: Bool) throws -> Flight {
        guard record.count <= DroneLimits.maxHandshakeBytes else { throw DroneProtocolError.messageTooLarge }
        guard record.starts(with: prefix) else { return Flight(suite: .ik25519, header: Data(), kem: Data(), message: record) }
        let tag = record.index(record.startIndex, offsetBy: prefix.count)
        guard tag < record.endIndex, let suite = Self(rawValue: record[tag]), suite != .ik25519 else { throw DroneProtocolError.negotiationFailed }
        let length = suite == .ik25519MLKEM768 ? (initiator ? 1184 : 1088) : 0
        let payload = record.index(after: tag)
        guard record.distance(from: payload, to: record.endIndex) >= length + NoiseIK.keyLength + PacketCodec.tagLength else { throw DroneProtocolError.malformedMessage }
        let end = record.index(payload, offsetBy: length)
        return Flight(suite: suite, header: record[..<end], kem: record[payload..<end], message: record[end...])
    }

    /// A pinned PSK handshake carries its suite in the unused high bit of the
    /// four-byte handshake length. Both peers authenticate the expanded
    /// canonical BLAUDRONEPQ1 header. Application record lengths stay unchanged.
    static func compactPSKFrame(_ record: Data) throws -> Data {
        let canonical = header(.ik25519Psk2, kem: Data())
        guard record.starts(with: canonical), record.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.malformedMessage
        }
        var framed = try DroneWire.frame(Data(record.dropFirst(canonical.count)))
        framed[framed.startIndex] |= 0x80
        return framed
    }

    static func handshakeLength(_ prefix: Data) throws -> (bytes: Int, compactPSK: Bool) {
        guard prefix.count == DroneWire.headerSize else { throw DroneProtocolError.malformedMessage }
        var length = prefix
        let compact = length[length.startIndex] & 0x80 != 0
        length[length.startIndex] &= 0x7f
        let bytes = try DroneWire.payloadLength(length)
        let extra = compact ? header(.ik25519Psk2, kem: Data()).count : 0
        guard bytes <= DroneLimits.maxHandshakeBytes - extra else { throw DroneProtocolError.messageTooLarge }
        return (bytes, compact)
    }

    static func preferred(knownModern: Bool, knownHybrid: Bool, hasPairKey: Bool, required: Bool) throws -> Self {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *), knownHybrid || (required && !hasPairKey) {
            return .ik25519MLKEM768
        }
        if hasPairKey && (knownModern || required) { return .ik25519Psk2 }
        guard !required else { throw DroneProtocolError.negotiationFailed }
        return .ik25519
    }

    static func pairKey(enrollmentSecret: Data, initiator: Curve25519.KeyAgreement.PublicKey,
                        responder: Curve25519.KeyAgreement.PublicKey) throws -> SymmetricKey {
        guard enrollmentSecret.count == 32 else { throw DroneProtocolError.negotiationFailed }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: enrollmentSecret), salt: Data("blau-drone-enroll-v2:".utf8),
                                      info: initiator.rawRepresentation + responder.rawRepresentation, outputByteCount: 32)
    }
}

final class DronePendingInitiator {
    private let lock = NSLock()
    private var state: NoiseIK.Initiator?
    private let offeredHello: DroneHello
    private let suite: DroneNoiseSuite
    private var supplemental: ((Data) throws -> [SymmetricKey])?

    fileprivate init(state: consuming NoiseIK.Initiator, offeredHello: DroneHello, suite: DroneNoiseSuite,
                     supplemental: ((Data) throws -> [SymmetricKey])?) {
        self.suite = suite
        self.supplemental = supplemental
        self.state = consume state
        self.offeredHello = offeredHello
    }

    func receive(_ message: Data) throws -> (channel: DroneSecureChannel, peerHello: DroneHello) {
        guard !message.isEmpty, message.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.malformedMessage
        }
        lock.lock()
        let pending = state.take()
        let derive = supplemental
        supplemental = nil
        lock.unlock()
        guard let pending = consume pending else { throw DroneProtocolError.invalidState }
        let flight = try DroneNoiseSuite.parse(message, initiator: false)
        guard flight.suite == suite else { throw DroneProtocolError.negotiationFailed }
        let extra = try derive.map { try NoiseIK.SupplementalKeys(responseHeader: flight.header, material: $0(flight.kem)) }
        let opened = try pending.receive(flight.message, extra: extra)
        var hello = try DroneProtocolCodec.decodeHello(opened.payload)
        if let reported = hello.keyExchange, reported != suite.label { throw DroneProtocolError.negotiationFailed }
        if let pqc = hello.pqc, pqc != (suite != .ik25519) { throw DroneProtocolError.negotiationFailed }
        hello.keyExchange = suite == .ik25519 ? nil : suite.label
        hello.pqc = suite == .ik25519 ? nil : true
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
                usesBinaryFraming: usesBinary,
                compressTerminal: offeredHello.capabilities.contains(DroneProtocol.terminalCompressionCapability) && hello.capabilities.contains(DroneProtocol.terminalCompressionCapability),
                usesBinaryControl: offeredHello.capabilities.contains("binary.v2") && hello.capabilities.contains("binary.v2"),
                usesBinaryTransferRead: offeredHello.capabilities.contains(DroneProtocol.transferV2Capability) && hello.capabilities.contains(DroneProtocol.transferV2Capability),
                usesMux: offeredHello.capabilities.contains(DroneProtocol.muxCapability) && hello.capabilities.contains(DroneProtocol.muxCapability),
                rekeyDirection: offeredHello.capabilities.contains(DroneProtocol.rekeyCapability) && hello.capabilities.contains(DroneProtocol.rekeyCapability) ? .initiatorToResponder : nil
            ),
            hello
        )
    }
}

enum DroneHandshake {
    static func start(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedWorkerKey: Curve25519.KeyAgreement.PublicKey,
        hello: DroneHello = DroneHello(), suite: DroneNoiseSuite = .ik25519, enrollmentSecret: Data? = nil, pairedKey: SymmetricKey? = nil
    ) throws -> (pending: DronePendingInitiator, message: Data) {
        try hello.validate()
        guard hello.selectedVersion == nil else { throw DroneProtocolError.negotiationFailed }
        let header: Data
        let derive: ((Data) throws -> [SymmetricKey])?
        switch suite {
        case .ik25519:
            header = Data()
            derive = nil
        case .ik25519Psk2:
            guard let key = try pairedKey ?? enrollmentSecret.map({ try DroneNoiseSuite.pairKey(enrollmentSecret: $0, initiator: localKey.publicKey, responder: pinnedWorkerKey) })
            else { throw DroneProtocolError.negotiationFailed }
            header = DroneNoiseSuite.header(suite, kem: Data())
            derive = { _ in [key] }
        case .ik25519MLKEM768:
            guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { throw DroneProtocolError.negotiationFailed }
            let key = try MLKEM768.PrivateKey.generate()
            header = DroneNoiseSuite.header(suite, kem: key.publicKey.rawRepresentation)
            let psk = try pairedKey ?? enrollmentSecret.map {
                try DroneNoiseSuite.pairKey(enrollmentSecret: $0, initiator: localKey.publicKey, responder: pinnedWorkerKey)
            }
            derive = { ciphertext in
                let kem = try key.decapsulate(ciphertext)
                return psk.map { [kem, $0] } ?? [kem]
            }
        }
        let prologue = suite == .ik25519 ? nil : NoiseIK.Prologue(label: suite.label, outerHeader: header)
        let started = try NoiseIK.Initiator.start(staticKey: localKey, responderStatic: pinnedWorkerKey,
                                                  payload: DroneProtocolCodec.encodeHello(hello), prologue: prologue)
        let wire = header + started.message
        guard wire.count <= DroneLimits.maxHandshakeBytes else { throw DroneProtocolError.messageTooLarge }
        return (DronePendingInitiator(state: started.state, offeredHello: hello, suite: suite, supplemental: derive), wire)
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
        requirePostQuantum: Bool = false, enrollmentSecret: (Curve25519.KeyAgreement.PublicKey) throws -> Data? = { _ in nil },
        pairedKey: (Curve25519.KeyAgreement.PublicKey) throws -> SymmetricKey? = { _ in nil },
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

        let flight = try DroneNoiseSuite.parse(message, initiator: true)
        guard !requirePostQuantum || flight.suite != .ik25519 else { throw DroneProtocolError.negotiationFailed }
        let prologue = flight.suite == .ik25519 ? nil : NoiseIK.Prologue(label: flight.suite.label, outerHeader: flight.header)
        let responder = try NoiseIK.Responder.receive(staticKey: localKey, message: flight.message, allowedInitiators: pinnedControllerKeys, prologue: prologue)
        let matchedKey = responder.initiatorStatic
        let extra: NoiseIK.SupplementalKeys?
        switch flight.suite {
        case .ik25519: extra = nil
        case .ik25519Psk2:
            guard let key = try pairedKey(matchedKey) ?? enrollmentSecret(matchedKey).map({
                try DroneNoiseSuite.pairKey(enrollmentSecret: $0, initiator: matchedKey, responder: localKey.publicKey)
            }) else { throw DroneProtocolError.negotiationFailed }
            extra = .init(responseHeader: DroneNoiseSuite.header(flight.suite, kem: Data()), material: [key])
        case .ik25519MLKEM768:
            guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { throw DroneProtocolError.negotiationFailed }
            let result = try MLKEM768.PublicKey(rawRepresentation: flight.kem).encapsulate()
            let psk = try pairedKey(matchedKey) ?? enrollmentSecret(matchedKey).map {
                try DroneNoiseSuite.pairKey(enrollmentSecret: $0, initiator: matchedKey, responder: localKey.publicKey)
            }
            extra = .init(responseHeader: DroneNoiseSuite.header(flight.suite, kem: result.encapsulated),
                          material: psk.map { [result.sharedSecret, $0] } ?? [result.sharedSecret])
        }
        var peerHello = try DroneProtocolCodec.decodeHello(responder.initiatorPayload)
        peerHello.keyExchange = flight.suite == .ik25519 ? nil : flight.suite.label
        peerHello.pqc = flight.suite == .ik25519 ? nil : true
        let responseHello = try peerHello.response()
        let offersPostLegacyCapabilities = peerHello.capabilities.count > DroneLimits.legacyMaxCapabilities
            || peerHello.capabilities.contains(DroneProtocol.execV1Capability)
            || peerHello.capabilities.contains(DroneProtocol.syncCleanCapability)
            || peerHello.capabilities.contains(DroneProtocol.flowV2Capability)
            || peerHello.capabilities.contains(DroneProtocol.transferV2Capability)
            || peerHello.capabilities.contains(DroneProtocol.displayV1Capability)
        let replyCapabilityLimit = offersPostLegacyCapabilities
            ? DroneLimits.maxCapabilities
            : DroneLimits.legacyMaxCapabilities
        var commonCapabilities = Set(hello.capabilities).intersection(responseHello.capabilities)
        if commonCapabilities.contains(DroneProtocol.fleetCapability) {
            for capability in hello.capabilities
            where DroneProtocol.isWorkerAdvertisedCapability(capability)
                && commonCapabilities.count < replyCapabilityLimit {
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
            processor: hello.processor,
            workerProfile: commonCapabilities.contains(DroneProtocol.fleetCapability) ? hello.workerProfile : nil
        )
        negotiatedHello.pqc = peerHello.pqc
        negotiatedHello.keyExchange = peerHello.keyExchange
        negotiatedHello.managedBy = hello.managedBy
        negotiatedHello.policyDigest = hello.policyDigest
        try prepareReply(matchedKey, peerHello, &negotiatedHello)
        // Peers derive these audit fields from the authenticated suite. Sending
        // them again would make the PSK reply larger than the classical reply.
        if flight.suite == .ik25519Psk2 {
            negotiatedHello.keyExchange = nil
            negotiatedHello.pqc = nil
        }
        let responded = try responder.respond(
            payload: DroneProtocolCodec.encodeHello(negotiatedHello), extra: extra
        )
        let wire = (extra?.responseHeader ?? Data()) + responded.message
        guard wire.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return (
            DroneSecureChannel(
                sendKey: responded.keys.responderToInitiatorKey,
                sendNonce: responded.keys.responderToInitiatorBaseNonce,
                receiveKey: responded.keys.initiatorToResponderKey,
                receiveNonce: responded.keys.initiatorToResponderBaseNonce,
                usesBinaryFraming: negotiatedCapabilities.contains("binary.v1"),
                compressTerminal: negotiatedCapabilities.contains(DroneProtocol.terminalCompressionCapability),
                usesBinaryControl: negotiatedCapabilities.contains("binary.v2"),
                usesBinaryTransferRead: negotiatedCapabilities.contains(DroneProtocol.transferV2Capability),
                usesMux: negotiatedCapabilities.contains(DroneProtocol.muxCapability),
                rekeyDirection: negotiatedCapabilities.contains(DroneProtocol.rekeyCapability) ? .responderToInitiator : nil
            ),
            wire,
            peerHello,
            matchedKey
        )
    }
}

struct DroneSecureChannel {
    struct RekeyThresholds: Sendable {
        var packets: UInt64 = 1 << 30
        var bytes: UInt64 = 1 << 30
        var age: Duration = .seconds(120)
    }

    private struct Epoch {
        let key: SymmetricKey
        let nonce: BaseNonce
        let number: UInt64
        let firstCounter: UInt64
        var phase: UInt8 { UInt8(number & 1) }

        func next(starting counter: UInt64, direction: CryptoCore.Direction) -> Self {
            let next = CryptoCore.rekey(key: key, baseNonce: nonce, epoch: number + 1, direction: direction)
            return Self(key: next.0, nonce: next.1, number: number + 1, firstCounter: counter)
        }
    }

    private var sendingEpoch: Epoch
    private var receivingEpoch: Epoch
    private var previousEpoch: Epoch?
    private let rekeyDirection: CryptoCore.Direction?
    private var epochStarted = ContinuousClock.now
    private var epochBytes: UInt64 = 0
    var rekeyThresholds = RekeyThresholds()
    private static let hardCounterLimit: UInt64 = 1 << 48
    private let coders = DroneProtocolCodec.LockedCoders()
    fileprivate let usesMux: Bool
    private let compressTerminal: Bool
    private let usesBinaryControl: Bool
    private let usesBinaryTransferRead: Bool
    private let usesBinaryFraming: Bool
    private var outboundCounter: UInt64 = 0
    private var replay = ReplayWindow(size: 4_096)

    fileprivate init(
        sendKey: SymmetricKey,
        sendNonce: BaseNonce,
        receiveKey: SymmetricKey,
        receiveNonce: BaseNonce,
        usesBinaryFraming: Bool = false,
        compressTerminal: Bool = false,
        usesBinaryControl: Bool = false,
        usesBinaryTransferRead: Bool = false,
        usesMux: Bool = false,
        rekeyDirection: CryptoCore.Direction? = nil
    ) {
        sendingEpoch = Epoch(key: sendKey, nonce: sendNonce, number: 0, firstCounter: 0)
        receivingEpoch = Epoch(key: receiveKey, nonce: receiveNonce, number: 0, firstCounter: 0)
        self.rekeyDirection = rekeyDirection
        self.compressTerminal = compressTerminal
        self.usesBinaryControl = usesBinaryControl
        self.usesBinaryTransferRead = usesBinaryTransferRead
        self.usesBinaryFraming = usesBinaryFraming
        self.usesMux = usesMux
    }

    struct EncodingProfile: Sendable {
        let usesBinaryFraming: Bool
        let usesBinaryControl: Bool
        let compressTerminal: Bool
        let usesBinaryTransferRead: Bool

        func encode(_ envelope: DroneEnvelope, coders: DroneProtocolCodec.LockedCoders) throws -> Data {
            try DroneProtocolCodec.encodeNegotiated(
                envelope,
                allowBinary: usesBinaryFraming,
                allowControl: usesBinaryControl,
                compressTerminal: compressTerminal,
                allowTransferReadBinary: usesBinaryTransferRead,
                coders: coders
            )
        }
    }

    fileprivate var encodingProfile: EncodingProfile {
        EncodingProfile(
            usesBinaryFraming: usesBinaryFraming,
            usesBinaryControl: usesBinaryControl,
            compressTerminal: compressTerminal,
            usesBinaryTransferRead: usesBinaryTransferRead
        )
    }

    mutating func seal(_ envelope: DroneEnvelope) throws -> Data {
        try sealPayload(encode(envelope))
    }

    fileprivate func encode(_ envelope: DroneEnvelope) throws -> Data {
        try encodingProfile.encode(envelope, coders: coders)
    }

    private func prepareSendEpoch(for payloadCount: Int, now: ContinuousClock.Instant) throws -> (epoch: Epoch, changed: Bool, phase: PacketCodec.PhaseHeader?) {
        guard payloadCount <= DroneLimits.maxEnvelopeBytes else { throw DroneProtocolError.messageTooLarge }
        guard outboundCounter < Self.hardCounterLimit else { throw DroneProtocolError.rejectedRecord }
        let shouldRotate = outboundCounter > sendingEpoch.firstCounter &&
            (outboundCounter - sendingEpoch.firstCounter >= rekeyThresholds.packets ||
             epochBytes + UInt64(payloadCount) > rekeyThresholds.bytes || now - epochStarted >= rekeyThresholds.age)
        let epoch = rekeyDirection.flatMap { shouldRotate ? sendingEpoch.next(starting: outboundCounter, direction: $0) : nil } ?? sendingEpoch
        let changed = epoch.number != sendingEpoch.number
        let phase = rekeyDirection.map { _ in PacketCodec.PhaseHeader(phase: epoch.phase, update: changed, counter: outboundCounter) }
        return (epoch, changed, phase)
    }

    private mutating func commitSendEpoch(_ epoch: Epoch, changed: Bool, payloadCount: Int, now: ContinuousClock.Instant) {
        if changed {
            sendingEpoch = epoch
            epochStarted = now
            epochBytes = 0
        }
        if rekeyDirection != nil { epochBytes += UInt64(payloadCount) }
        outboundCounter += 1
    }

    fileprivate mutating func sealPayload(_ plaintext: Data) throws -> Data {
        let now = ContinuousClock.now
        let prepared = try prepareSendEpoch(for: plaintext.count, now: now)
        let packet = try PacketCodec.seal(
            type: .reliableControl,
            counter: outboundCounter,
            plaintext: plaintext,
            key: prepared.epoch.key,
            baseNonce: prepared.epoch.nonce,
            phaseHeader: prepared.phase
        )
        commitSendEpoch(prepared.epoch, changed: prepared.changed, payloadCount: plaintext.count, now: now)
        return packet
    }

    fileprivate mutating func sealPayloadParts(_ plaintext: Data) throws -> (header: Data, ciphertext: Data, tag: Data) {
        let now = ContinuousClock.now
        let prepared = try prepareSendEpoch(for: plaintext.count, now: now)
        let parts = try PacketCodec.sealParts(
            type: .reliableControl,
            counter: outboundCounter,
            plaintext: plaintext,
            key: prepared.epoch.key,
            baseNonce: prepared.epoch.nonce,
            phaseHeader: prepared.phase
        )
        commitSendEpoch(prepared.epoch, changed: prepared.changed, payloadCount: plaintext.count, now: now)
        return parts
    }

    mutating func open(_ packet: Data) throws -> DroneEnvelope {
        try decode(openPayload(packet))
    }

    fileprivate func decode(_ plaintext: Data) throws -> DroneEnvelope {
        try DroneProtocolCodec.decodeNegotiated(
            plaintext,
            allowBinary: usesBinaryFraming,
            allowControl: usesBinaryControl,
            compressTerminal: compressTerminal,
            allowTransferReadBinary: usesBinaryTransferRead,
            coders: coders
        )
    }

    fileprivate mutating func openPayload(_ packet: Data) throws -> Data {
        guard packet.count <= DroneLimits.maxFrameBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        if let direction = rekeyDirection {
            let header = try PacketCodec.PhaseHeader.parse(packet)
            guard header.counter < Self.hardCounterLimit, replay.canAccept(header.counter) else { throw DroneProtocolError.rejectedRecord }
            let epoch: Epoch
            if header.update {
                guard header.phase != receivingEpoch.phase, header.counter > receivingEpoch.firstCounter else { throw DroneProtocolError.rejectedRecord }
                epoch = receivingEpoch.next(starting: header.counter, direction: direction.opposite)
            } else if header.phase == receivingEpoch.phase && header.counter >= receivingEpoch.firstCounter {
                epoch = receivingEpoch
            } else if let previousEpoch, header.phase == previousEpoch.phase,
                      header.counter >= previousEpoch.firstCounter && header.counter < receivingEpoch.firstCounter {
                epoch = previousEpoch
            } else { throw DroneProtocolError.rejectedRecord }
            let plaintext = try PacketCodec.openParsed(packet, counter: header.counter, key: epoch.key, baseNonce: epoch.nonce)
            guard replay.accept(header.counter) else { throw DroneProtocolError.rejectedRecord }
            if header.update { previousEpoch = receivingEpoch; receivingEpoch = epoch }
            return plaintext
        }
        let header = try PacketCodec.parseHeader(packet)
        guard header.type == .reliableControl, header.counter < Self.hardCounterLimit, replay.canAccept(header.counter) else {
            throw DroneProtocolError.rejectedRecord
        }
        let plaintext = try PacketCodec.openParsed(packet, counter: header.counter, key: receivingEpoch.key, baseNonce: receivingEpoch.nonce)
        guard replay.accept(header.counter) else { throw DroneProtocolError.rejectedRecord }
        return plaintext
    }
}

/// The serial queue owns both directional counters and the channel's codecs.
/// Completions are delivered in submission order to the transport lifecycle queue.
final class DroneRecordProcessor: @unchecked Sendable {
    struct SealedRecord: Sendable {
        let header: Data
        let ciphertext: Data
        let tag: Data
        let isFinal: Bool
        let onComplete: (@Sendable () -> Void)?

        var wirePayloadBytes: Int { header.count + ciphertext.count + tag.count }
    }

    typealias BatchDelivery = @Sendable (Result<[SealedRecord], any Error>, @escaping @Sendable () -> Void) -> Void

    static let maxInFlightBytes = 256 * 1_024
    static let maxBurstBytes = 32 * 1_024
    static let maxInFlightRecords = 32
    static let maxBurstRecords = 8

    private var channel: DroneSecureChannel
    private let bulkEncodingProfile: DroneSecureChannel.EncodingProfile
    private let bulkCoders = DroneProtocolCodec.LockedCoders()
    private let bulkEncodeQueue = DispatchQueue(label: "app.blau.drone.bulk-encode", qos: .utility)
    private let queue = DispatchQueue(label: "app.blau.drone.records", qos: .userInitiated)
    private let lifecycle: DispatchQueue
    private let deliverBatch: BatchDelivery
    private var scheduler = DroneMuxScheduler()
    private var assembler = DroneMuxAssembler()
    private var inFlightBytes = 0
    private var inFlightRecords = 0
    private var drainScheduled = false

    init(
        _ channel: DroneSecureChannel,
        lifecycle: DispatchQueue,
        deliverBatch: @escaping BatchDelivery = { _, done in done() }
    ) {
        self.channel = channel
        self.bulkEncodingProfile = channel.encodingProfile
        self.lifecycle = lifecycle
        self.deliverBatch = deliverBatch
    }

    func seal(_ envelope: DroneEnvelope, completion: @escaping @Sendable (Result<Data, any Error>) -> Void) {
        queue.async {
            let result = Result { try self.channel.seal(envelope) }
            self.lifecycle.async { completion(result) }
        }
    }

    func enqueue(_ envelope: DroneEnvelope, onComplete: (@Sendable () -> Void)? = nil) {
        let shouldOffload = DroneMuxScheduler.priority(for: envelope) >= 3 || envelope.kind == .transferFinish
        if shouldOffload {
            bulkEncodeQueue.async {
                do {
                    let encoded = try self.bulkEncodingProfile.encode(envelope, coders: self.bulkCoders)
                    self.queue.async {
                        do {
                            try self.scheduler.enqueue(envelope, bytes: encoded, onComplete: onComplete)
                            self.sendNext()
                        } catch {
                            self.lifecycle.async { self.deliverBatch(.failure(error), {}) }
                        }
                    }
                } catch {
                    self.lifecycle.async { self.deliverBatch(.failure(error), {}) }
                }
            }
            return
        }
        queue.async {
            do {
                try self.scheduler.enqueue(envelope, bytes: self.channel.encode(envelope), onComplete: onComplete)
                self.sendNext()
            } catch {
                self.lifecycle.async { self.deliverBatch(.failure(error), {}) }
            }
        }
    }

    private func sendNext() {
        drainScheduled = false
        var batch: [SealedRecord] = []
        var batchBytes = 0
        var batchContainsHighPriority = false
        while let nextTier = scheduler.peekTier() {
            let isHighPriority = nextTier <= 1
            if batchContainsHighPriority && !isHighPriority { break }
            if !isHighPriority {
                guard inFlightBytes < Self.maxInFlightBytes, inFlightRecords < Self.maxInFlightRecords else { break }
            }
            if !batch.isEmpty, batchBytes >= Self.maxBurstBytes || batch.count >= Self.maxBurstRecords { break }
            guard let next = scheduler.next(fragment: channel.usesMux) else { break }
            do {
                let parts = try channel.sealPayloadParts(next.bytes)
                let record = SealedRecord(
                    header: parts.header,
                    ciphertext: parts.ciphertext,
                    tag: parts.tag,
                    isFinal: next.final,
                    onComplete: next.onComplete
                )
                batch.append(record)
                if isHighPriority { batchContainsHighPriority = true }
                batchBytes += record.wirePayloadBytes
                inFlightBytes += record.wirePayloadBytes
                inFlightRecords += 1
            } catch {
                lifecycle.async { self.deliverBatch(.failure(error), {}) }
                return
            }
        }
        guard !batch.isEmpty else { return }
        let sealedBatch = batch
        let completedBytes = batchBytes
        let completedRecords = sealedBatch.count
        lifecycle.async { [weak self] in
            guard let self else { return }
            self.deliverBatch(.success(sealedBatch)) { [weak self] in
                guard let self else { return }
                self.queue.async {
                    self.inFlightBytes = max(0, self.inFlightBytes - completedBytes)
                    self.inFlightRecords = max(0, self.inFlightRecords - completedRecords)
                    self.sendNext()
                }
            }
        }
        if let nextTier = scheduler.peekTier(),
           nextTier <= 1 || (inFlightBytes < Self.maxInFlightBytes && inFlightRecords < Self.maxInFlightRecords),
           !drainScheduled {
            drainScheduled = true
            queue.async { [weak self] in self?.sendNext() }
        }
    }

    func open(_ records: [Data], completion: @escaping @Sendable (Result<[DroneEnvelope], any Error>) -> Void) {
        queue.async {
            let result = Result { try records.compactMap { record -> DroneEnvelope? in
                let bytes = try self.channel.openPayload(record)
                if self.channel.usesMux, bytes.first == DroneMuxScheduler.marker {
                    guard let assembled = try self.assembler.append(bytes) else { return nil }
                    return try self.channel.decode(assembled)
                }
                return try self.channel.decode(bytes)
            } }
            self.lifecycle.async { completion(result) }
        }
    }
}

/// Each stream exposes only its oldest message to priority selection.
/// A wire credit returns after Network.framework processes the current batch.
struct DroneMuxScheduler {
    static let marker: UInt8 = 0xD3
    static let quantum = 16 * 1_024
    static let maximumBufferedBytes = 16 * 1_024 * 1_024
    static let metadataBytes = 25

    typealias Delivery = @Sendable (Result<Data, any Error>, Bool, @escaping @Sendable () -> Void) -> Void
    struct Piece {
        let bytes: Data
        let final: Bool
        let deliver: Delivery
        let onComplete: (@Sendable () -> Void)?
    }

    static func priority(for envelope: DroneEnvelope) -> UInt8 {
        switch envelope.kind {
        case .heartbeat, .sessionEnd, .windowUpdate, .cancel, .close,
             .toolCancel, .execCancel, .execClose, .transferCancel,
             .acknowledge, .ack, .toolSyncChunkAck:
            return 0
        case .resize, .fastCommand, .execInput, .execResize, .displayResize:
            return 1
        case .input:
            if case .input(let input) = envelope.body, input.offset != nil { return 3 }
            return 1
        case .transferChunk, .toolReadResult, .toolSync, .benchmarkProbe:
            return 3
        case .transferAck:
            if case .transfer(.readData) = envelope.body { return 3 }
            return 2
        default:
            return 2
        }
    }

    private final class Message {
        let id = UUID()
        let stream: UUID
        let tier: UInt8
        let bytes: Data
        let deliver: Delivery
        let onComplete: (@Sendable () -> Void)?
        var offset = 0

        init(_ envelope: DroneEnvelope, bytes: Data, deliver: @escaping Delivery, onComplete: (@Sendable () -> Void)?) {
            stream = envelope.schedulingStream ?? id
            tier = DroneMuxScheduler.priority(for: envelope)
            self.bytes = bytes
            self.deliver = deliver
            self.onComplete = onComplete
        }
    }

    private var streams: [UUID: [Message]] = [:]
    private var order: [UUID] = []
    private var bufferedBytes = 0

    func peekTier() -> UInt8? {
        order.compactMap { streams[$0]?.first?.tier }.min()
    }

    mutating func enqueue(_ envelope: DroneEnvelope, bytes: Data, deliver: @escaping Delivery) throws {
        try enqueue(envelope, bytes: bytes, deliver: deliver, onComplete: nil)
    }

    mutating func enqueue(_ envelope: DroneEnvelope, bytes: Data, onComplete: (@Sendable () -> Void)?) throws {
        try enqueue(envelope, bytes: bytes, deliver: { _, _, _ in }, onComplete: onComplete)
    }

    private mutating func enqueue(
        _ envelope: DroneEnvelope,
        bytes: Data,
        deliver: @escaping Delivery,
        onComplete: (@Sendable () -> Void)?
    ) throws {
        guard bytes.count <= DroneLimits.maxEnvelopeBytes, bufferedBytes + bytes.count <= Self.maximumBufferedBytes else {
            throw DroneProtocolError.resourceLimit
        }
        let message = Message(envelope, bytes: bytes, deliver: deliver, onComplete: onComplete)
        if streams[message.stream] == nil { order.append(message.stream) }
        streams[message.stream, default: []].append(message)
        bufferedBytes += bytes.count
    }

    mutating func next(fragment: Bool) -> Piece? {
        guard let index = order.indices.min(by: {
            (streams[order[$0]]?.first?.tier ?? .max) < (streams[order[$1]]?.first?.tier ?? .max)
        }) else { return nil }
        let stream = order.remove(at: index)
        guard let message = streams[stream]?.first else { return nil }
        let bytes: Data
        if fragment, message.bytes.count > Self.quantum {
            let end = min(message.bytes.count, message.offset + Self.quantum)
            var packet = Data(capacity: Self.metadataBytes + end - message.offset)
            packet.append(Self.marker)
            withUnsafeBytes(of: message.id.uuid) { packet.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(message.bytes.count).bigEndian) { packet.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(message.offset).bigEndian) { packet.append(contentsOf: $0) }
            packet.append(message.bytes[message.offset ..< end])
            message.offset = end
            bytes = packet
        } else {
            bytes = message.bytes
            message.offset = bytes.count
        }
        let final = message.offset == message.bytes.count
        if final {
            streams[stream]?.removeFirst()
            bufferedBytes -= message.bytes.count
        }
        if streams[stream]?.isEmpty == false {
            order.append(stream)
        } else {
            streams.removeValue(forKey: stream)
        }
        return Piece(bytes: bytes, final: final, deliver: message.deliver, onComplete: message.onComplete)
    }
}

private struct DroneMuxAssembler {
    private final class Partial {
        let total: Int
        var bytes: Data
        init(total: Int) { self.total = total; bytes = Data(capacity: total) }
    }

    private var messages: [UUID: Partial] = [:]
    private var reservedBytes = 0

    mutating func append(_ frame: Data) throws -> Data? {
        let header = DroneMuxScheduler.metadataBytes
        guard frame.count > header, frame.count <= header + DroneMuxScheduler.quantum else { throw DroneProtocolError.malformedMessage }
        let (id, total, offset) = frame.withUnsafeBytes { bytes in
            (UUID(uuid: bytes.loadUnaligned(fromByteOffset: 1, as: uuid_t.self)),
             Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 17, as: UInt32.self))),
             Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 21, as: UInt32.self))))
        }
        guard total > DroneMuxScheduler.quantum, total <= DroneLimits.maxEnvelopeBytes,
              offset + frame.count - header <= total else { throw DroneProtocolError.malformedMessage }
        let partial: Partial
        if let existing = messages[id] {
            partial = existing
        } else {
            guard offset == 0, messages.count < 256,
                  reservedBytes + total <= DroneMuxScheduler.maximumBufferedBytes else { throw DroneProtocolError.resourceLimit }
            partial = Partial(total: total)
            messages[id] = partial
            reservedBytes += total
        }
        guard partial.total == total, partial.bytes.count == offset else { throw DroneProtocolError.malformedMessage }
        partial.bytes.append(frame.dropFirst(header))
        guard partial.bytes.count == total else { return nil }
        messages.removeValue(forKey: id)
        reservedBytes -= total
        return partial.bytes
    }
}
