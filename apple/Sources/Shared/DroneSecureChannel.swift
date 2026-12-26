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
                usesBinaryFraming: usesBinary,
                usesBinaryControl: offeredHello.capabilities.contains("binary.v2") && hello.capabilities.contains("binary.v2"),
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
            processor: hello.processor,
            workerProfile: commonCapabilities.contains(DroneProtocol.fleetCapability) ? hello.workerProfile : nil
        )
        negotiatedHello.managedBy = hello.managedBy
        negotiatedHello.policyDigest = hello.policyDigest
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
                usesBinaryFraming: negotiatedCapabilities.contains("binary.v1"),
                usesBinaryControl: negotiatedCapabilities.contains("binary.v2"),
                usesMux: negotiatedCapabilities.contains(DroneProtocol.muxCapability),
                rekeyDirection: negotiatedCapabilities.contains(DroneProtocol.rekeyCapability) ? .responderToInitiator : nil
            ),
            responded.message,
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
    private let usesBinaryControl: Bool
    private let usesBinaryFraming: Bool
    private var outboundCounter: UInt64 = 0
    private var replay = ReplayWindow(size: 4_096)

    fileprivate init(
        sendKey: SymmetricKey,
        sendNonce: BaseNonce,
        receiveKey: SymmetricKey,
        receiveNonce: BaseNonce,
        usesBinaryFraming: Bool = false,
        usesBinaryControl: Bool = false,
        usesMux: Bool = false,
        rekeyDirection: CryptoCore.Direction? = nil
    ) {
        sendingEpoch = Epoch(key: sendKey, nonce: sendNonce, number: 0, firstCounter: 0)
        receivingEpoch = Epoch(key: receiveKey, nonce: receiveNonce, number: 0, firstCounter: 0)
        self.rekeyDirection = rekeyDirection
        self.usesBinaryControl = usesBinaryControl
        self.usesBinaryFraming = usesBinaryFraming
        self.usesMux = usesMux
    }

    mutating func seal(_ envelope: DroneEnvelope) throws -> Data {
        try sealPayload(encode(envelope))
    }

    fileprivate func encode(_ envelope: DroneEnvelope) throws -> Data {
        try DroneProtocolCodec.encodeNegotiated(envelope, allowBinary: usesBinaryFraming, allowControl: usesBinaryControl, coders: coders)
    }

    fileprivate mutating func sealPayload(_ plaintext: Data) throws -> Data {
        guard plaintext.count <= DroneLimits.maxEnvelopeBytes else { throw DroneProtocolError.messageTooLarge }
        guard outboundCounter < Self.hardCounterLimit else { throw DroneProtocolError.rejectedRecord }
        let now = ContinuousClock.now
        let shouldRotate = outboundCounter > sendingEpoch.firstCounter &&
            (outboundCounter - sendingEpoch.firstCounter >= rekeyThresholds.packets ||
             epochBytes + UInt64(plaintext.count) > rekeyThresholds.bytes || now - epochStarted >= rekeyThresholds.age)
        let epoch = rekeyDirection.flatMap { shouldRotate ? sendingEpoch.next(starting: outboundCounter, direction: $0) : nil } ?? sendingEpoch
        let changed = epoch.number != sendingEpoch.number
        let phase = rekeyDirection.map { _ in PacketCodec.PhaseHeader(phase: epoch.phase, update: changed, counter: outboundCounter) }
        let packet = try PacketCodec.seal(type: .reliableControl, counter: outboundCounter, plaintext: plaintext,
                                          key: epoch.key, baseNonce: epoch.nonce, phaseHeader: phase)
        if changed {
            sendingEpoch = epoch
            epochStarted = now
            epochBytes = 0
        }
        if rekeyDirection != nil { epochBytes += UInt64(plaintext.count) }
        outboundCounter += 1
        return packet
    }

    mutating func open(_ packet: Data) throws -> DroneEnvelope {
        try decode(openPayload(packet))
    }

    fileprivate func decode(_ plaintext: Data) throws -> DroneEnvelope {
        try DroneProtocolCodec.decodeNegotiated(plaintext, allowBinary: usesBinaryFraming, allowControl: usesBinaryControl, coders: coders)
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
    private var channel: DroneSecureChannel
    private let queue = DispatchQueue(label: "app.blau.drone.records", qos: .userInitiated)
    private let lifecycle: DispatchQueue
    private var scheduler = DroneMuxScheduler()
    private var assembler = DroneMuxAssembler()
    private var sending = false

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

    func enqueue(_ envelope: DroneEnvelope, deliver: @escaping DroneMuxScheduler.Delivery) {
        queue.async {
            do {
                try self.scheduler.enqueue(envelope, bytes: self.channel.encode(envelope), deliver: deliver)
                self.sendNext()
            } catch {
                self.lifecycle.async { deliver(.failure(error), true, {}) }
            }
        }
    }

    private func sendNext() {
        guard !sending, let next = scheduler.next(fragment: channel.usesMux) else { return }
        sending = true
        let record = Result { try channel.sealPayload(next.bytes) }
        lifecycle.async { [weak self] in
            next.deliver(record, next.final) { [weak self] in
                guard let self else { return }
                self.queue.async { self.sending = false; self.sendNext() }
            }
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
/// A wire credit returns after Network.framework processes the current record.
struct DroneMuxScheduler {
    static let marker: UInt8 = 0xD3
    static let quantum = 16 * 1_024
    static let maximumBufferedBytes = 16 * 1_024 * 1_024
    static let metadataBytes = 25

    typealias Delivery = @Sendable (Result<Data, any Error>, Bool, @escaping @Sendable () -> Void) -> Void
    struct Piece { let bytes: Data; let final: Bool; let deliver: Delivery }

    private final class Message {
        let id = UUID()
        let stream: UUID
        let tier: UInt8
        let bytes: Data
        let deliver: Delivery
        var offset = 0

        init(_ envelope: DroneEnvelope, bytes: Data, deliver: @escaping Delivery) {
            stream = envelope.schedulingStream ?? id
            switch envelope.kind {
            case .heartbeat, .sessionEnd, .windowUpdate, .cancel, .close, .toolCancel, .acknowledge, .ack, .toolSyncChunkAck: tier = 0
            case .resize, .fastCommand: tier = 1
            case .input: if case .input(let input) = envelope.body, input.offset != nil { tier = 3 } else { tier = 1 }
            case .toolReadResult, .toolSync, .benchmarkProbe: tier = 3
            default: tier = 2
            }
            self.bytes = bytes
            self.deliver = deliver
        }
    }

    private var streams: [UUID: [Message]] = [:]
    private var order: [UUID] = []
    private var bufferedBytes = 0

    mutating func enqueue(_ envelope: DroneEnvelope, bytes: Data, deliver: @escaping Delivery) throws {
        guard bytes.count <= DroneLimits.maxEnvelopeBytes, bufferedBytes + bytes.count <= Self.maximumBufferedBytes else {
            throw DroneProtocolError.resourceLimit
        }
        let message = Message(envelope, bytes: bytes, deliver: deliver)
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
        return Piece(bytes: bytes, final: final, deliver: message.deliver)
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
