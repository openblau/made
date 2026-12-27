import CryptoKit
import Foundation
import Network

/// Non-`@MainActor` secure-channel engine owning all UDP socket I/O, Noise IK
/// handshake state, AEAD crypto, monotonic replay window, reliable delivery
/// bookkeeping, and timers on a private serial `DispatchQueue`.
final class SecureChannelEngine: @unchecked Sendable {
    enum Event: Sendable {
        case stateChanged(ConnectionState)
        case log(String)
    }

    private struct TextEnvelope: Codable {
        let msgID: UInt64
        let text: String
    }

    /// Checked non-wrapping ceiling for AEAD packet counters (fail-closed before
    /// `UInt64.max` so `(key, nonce)` pairs can never repeat).
    static let maxSendCounter: UInt64 = UInt64.max

    private let role: SecureChannelCore.Role
    private let signaling: SignalingClient
    private let token: String
    private let staticKey: Curve25519.KeyAgreement.PrivateKey
    private let peerStatic: Curve25519.KeyAgreement.PublicKey
    private let localPort: UInt16
    private let socketReadinessTimeout: Duration
    private let handshakeSchedule: HandshakeRetrySchedule
    private let suite: NoiseSuite
    private let psk: SymmetricKey?
    private let usesPacketV2: Bool
    private let rekeyPolicy: TransportRekeyPolicy
    private let queue = DispatchQueue(label: "app.blau.secure-channel.engine", qos: .userInitiated)
    private let onEvent: @Sendable (Event) -> Void

    private var stateMachine = ConnectionStateMachine()
    private var generation: UInt64 = 0
    private var lifecycleTask: Task<Void, Never>?
    private var connection: NWConnection?
    private var socketReady: CheckedContinuation<Void, any Error>?
    private var socketReadinessTimer: DispatchSourceTimer?
    private var initiatorHandshake: NoiseIK.Initiator?
    private var handshakePacket: Data?
    private var handshakeRetryTimer: DispatchSourceTimer?
    private var handshakeDeadlineTimer: DispatchSourceTimer?
    private var handshakeRetryIndex = 0
    private var handshakeDeadlineInstant: ContinuousClock.Instant?
    private var handshakeResponseCache = HandshakeResponseCache()
    private var transportKeys: TransportKeys?
    private var rekeyState: TransportRekeyState?

    private var messenger = ReliableMessenger()
    private var ackTracker = AckTracker()
    private var retransmitTimer: DispatchSourceTimer?
    private var retransmitArmedFor: TimeInterval?
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()

    private let clockOrigin = ContinuousClock.now
    private var nowSeconds: Double {
        clockOrigin.duration(to: ContinuousClock.now).seconds
    }

    init(
        role: SecureChannelCore.Role,
        signaling: SignalingClient,
        token: String,
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        peerStatic: Curve25519.KeyAgreement.PublicKey,
        localPort: UInt16,
        socketReadinessTimeout: Duration,
        handshakeSchedule: HandshakeRetrySchedule,
        suite: NoiseSuite = .ik25519,
        psk: SymmetricKey? = nil,
        usesPacketV2: Bool = false,
        rekeyPolicy: TransportRekeyPolicy = .default,
        onEvent: @escaping @Sendable (Event) -> Void
    ) {
        self.role = role
        self.signaling = signaling
        self.token = token
        self.staticKey = staticKey
        self.peerStatic = peerStatic
        self.localPort = localPort
        self.socketReadinessTimeout = socketReadinessTimeout
        self.handshakeSchedule = handshakeSchedule
        self.suite = suite
        self.psk = psk
        self.usesPacketV2 = usesPacketV2 || suite != .ik25519
        self.rekeyPolicy = rekeyPolicy
        self.onEvent = onEvent
    }

    deinit {
        lifecycleTask?.cancel()
        socketReadinessTimer?.cancel()
        handshakeRetryTimer?.cancel()
        handshakeDeadlineTimer?.cancel()
        retransmitTimer?.cancel()
        connection?.cancel()
    }

    /// Selects a dual-stack-safe local bind endpoint matching `peerIP`'s address
    /// family instead of hardcoding IPv4 `"0.0.0.0"`.
    static func localBindEndpoint(
        forPeerIP peerIP: String,
        localPort: NWEndpoint.Port
    ) -> NWEndpoint? {
        var trimmed = peerIP.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        if IPv6Address(trimmed) != nil {
            return .hostPort(host: .ipv6(.any), port: localPort)
        }
        if IPv4Address(trimmed) != nil {
            return .hostPort(host: .ipv4(.any), port: localPort)
        }
        return nil
    }

    /// Checked non-wrapping counter increment helper (also used directly in unit tests).
    static func nextSendCounter(_ counter: inout UInt64) -> UInt64? {
        guard counter < maxSendCounter else { return nil }
        let current = counter
        counter += 1
        return current
    }

    func connect() {
        queue.async { [weak self] in
            guard let self, self.lifecycleTask == nil else { return }
            self.generation &+= 1
            let activeGeneration = self.generation
            self.stateMachine = ConnectionStateMachine(state: .signaling)
            self.emit(.log("Connecting (local UDP port \(self.localPort))…"))
            self.lifecycleTask = Task { [weak self] in
                await self?.runSignaling(generation: activeGeneration)
            }
        }
    }

    func disconnect(emitDisconnectedLog: Bool = true) {
        queue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            self.teardownLocked()
            self.stateMachine = ConnectionStateMachine(state: .signaling)
            self.emit(.stateChanged(.signaling))
            if emitDisconnectedLog {
                self.emit(.log("Disconnected."))
            }
        }
    }

    func retire(reason: String) {
        queue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            self.teardownLocked()
            self.stateMachine = ConnectionStateMachine(state: .failed(reason: reason))
            self.emit(.stateChanged(.failed(reason: reason)))
            self.emit(.log("Failed: \(reason)"))
        }
    }

    func sendText(_ text: String) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.stateMachine.state.isConnected, self.transportKeys != nil else {
                self.emit(.log("Not connected; can't send."))
                return
            }
            let now = self.nowSeconds
            guard let reserved = self.messenger.enqueue(Data(), now: now) else {
                self.emit(.log("Reliable send window full; message not queued."))
                return
            }
            let envelope = TextEnvelope(msgID: reserved.id, text: text)
            guard let json = try? self.jsonEncoder.encode(envelope) else {
                self.messenger.discard(reserved.id)
                return
            }
            self.messenger.replacePayload(id: reserved.id, payload: json)
            self.emit(.log("→ text #\(reserved.id): \(text)"))
            self.pumpRetransmitLocked(now: now, skipRetransmitLogForID: reserved.id)
        }
    }

    func sendTestBlob() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.stateMachine.state.isConnected, let keys = self.transportKeys else {
                self.emit(.log("Not connected; can't send blob."))
                return
            }
            let blob = Data((0..<256).map { UInt8($0 & 0xFF) })
            self.emit(.log("→ best-effort blob (\(blob.count) bytes)"))
            self.transmitLocked(type: .bestEffortBlob, plaintext: blob, keys: keys)
        }
    }

    // MARK: - Signaling & Socket Lifecycle

    private func runSignaling(generation activeGeneration: UInt64) async {
        do {
            let myKey = staticKey.publicKey.rawRepresentation.base64EncodedString()
            emit(.log("Registering with rendezvous…"))
            var peer = try await signaling.register(
                token: token,
                publicKeyBase64: myKey,
                port: localPort
            )
            if peer == nil {
                emit(.log("Waiting for peer to register…"))
                peer = try await signaling.waitForPeer(token: token, publicKeyBase64: myKey)
            }
            try Task.checkCancellation()
            guard let peer else {
                failOnQueue("Peer never registered.", generation: activeGeneration)
                return
            }
            emit(.log("Peer endpoint: \(peer.ip):\(peer.port)"))

            try await openSocket(to: peer, generation: activeGeneration)
        } catch is CancellationError {
            // Explicit disconnect or retirement owns state reset.
        } catch {
            failOnQueue(error.localizedDescription, generation: activeGeneration)
        }
    }

    private func openSocket(
        to peer: SignalingClient.PeerEndpoint,
        generation activeGeneration: UInt64
    ) async throws {
        let host = NWEndpoint.Host(peer.ip)
        guard let port = NWEndpoint.Port(rawValue: peer.port) else {
            throw SignalingClient.SignalingError.decode
        }

        let parameters = NWParameters.udp
        if let bindPort = NWEndpoint.Port(rawValue: localPort),
           let localEndpoint = Self.localBindEndpoint(forPeerIP: peer.ip, localPort: bindPort) {
            parameters.requiredLocalEndpoint = localEndpoint
        }
        parameters.allowLocalEndpointReuse = true

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async { [weak self] in
                    guard let self, self.generation == activeGeneration else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.transitionLocked(to: .holePunching)
                    let connection = NWConnection(host: host, port: port, using: parameters)
                    self.connection = connection
                    self.socketReady = continuation
                    self.armSocketReadinessTimerLocked(generation: activeGeneration)
                    connection.stateUpdateHandler = { [weak self, weak connection] networkState in
                        guard let self, let connection, connection === self.connection,
                              self.generation == activeGeneration
                        else { return }
                        self.handleSocketStateLocked(networkState)
                    }
                    connection.start(queue: self.queue)
                }
            }
        } onCancel: {
            queue.async { [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                self.socketReadinessTimer?.cancel()
                self.socketReadinessTimer = nil
                self.connection?.cancel()
                self.resolveSocketReadyLocked(with: .failure(CancellationError()))
            }
        }
    }

    private func armSocketReadinessTimerLocked(generation activeGeneration: UInt64) {
        socketReadinessTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + socketReadinessTimeout.seconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == activeGeneration else { return }
            self.socketReadinessTimer?.cancel()
            self.socketReadinessTimer = nil
            self.connection?.cancel()
            self.resolveSocketReadyLocked(with: .failure(SecureChannelAttemptError.socketReadinessTimedOut))
        }
        socketReadinessTimer = timer
        timer.resume()
    }

    private func resolveSocketReadyLocked(with result: Result<Void, any Error>) {
        socketReadinessTimer?.cancel()
        socketReadinessTimer = nil
        guard let continuation = socketReady else { return }
        socketReady = nil
        switch result {
        case .success:
            continuation.resume()
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }

    private func handleSocketStateLocked(_ networkState: NWConnection.State) {
        switch networkState {
        case .ready:
            resolveSocketReadyLocked(with: .success(()))
            beginHandshakeLocked()
        case .failed(let error):
            if socketReady != nil {
                resolveSocketReadyLocked(with: .failure(error))
            } else {
                failLocked("Socket failed: \(error.localizedDescription)")
            }
        case .cancelled:
            resolveSocketReadyLocked(with: .failure(CancellationError()))
        default:
            break
        }
    }

    private func startReceiveLoopLocked(on connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, connection === self.connection else { return }
            if let data, !data.isEmpty {
                self.handleInboundLocked(data)
            }
            guard connection === self.connection else { return }
            if error == nil {
                self.startReceiveLoopLocked(on: connection)
            } else {
                self.failLocked("Receive failed: \(error?.localizedDescription ?? "unknown error")")
            }
        }
    }

    private func sendRawLocked(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    // MARK: - Handshake (Zero Blind Sleep, Exponential Retries)

    private func beginHandshakeLocked() {
        guard let connection, stateMachine.state == .holePunching else { return }
        // Send a single immediate NAT punch packet on responder (no 750ms blind
        // sleep) and enter `.handshake` immediately so msg1 is sent/accepted in 1-RTT.
        if role == .responder {
            sendRawLocked(Data([0x00]))
        }
        transitionLocked(to: .handshake)
        startReceiveLoopLocked(on: connection)
        switch role {
        case .initiator:
            do {
                try startInitiatorHandshakeLocked()
            } catch {
                failLocked(error.localizedDescription)
            }
        case .responder:
            emit(.log("Waiting for handshake from initiator…"))
            armResponderHandshakeDeadlineLocked()
        }
    }

    private func startInitiatorHandshakeLocked() throws {
        let started = try NoiseIK.Initiator.start(
            staticKey: staticKey,
            responderStatic: peerStatic,
            suite: suite,
            psk: psk
        )
        initiatorHandshake = consume started.state
        emit(.log("→ handshake msg1 (\(started.message.count) bytes)"))
        var packet = Data(capacity: PacketCodec.headerLength + started.message.count)
        packet.append(PacketCodec.encodeHeader(type: .handshake, counter: 0))
        packet.append(started.message)
        handshakePacket = packet
        handshakeRetryIndex = 0
        handshakeDeadlineInstant = ContinuousClock.now.advanced(by: handshakeSchedule.timeout)
        sendRawLocked(packet)
        scheduleNextInitiatorRetryLocked()
    }

    private func scheduleNextInitiatorRetryLocked() {
        handshakeRetryTimer?.cancel()
        handshakeRetryTimer = nil
        guard transportKeys == nil, let deadline = handshakeDeadlineInstant else { return }
        let now = ContinuousClock.now
        guard now < deadline else {
            failLocked(SecureChannelAttemptError.handshakeTimedOut.localizedDescription)
            return
        }
        let stepDelay = handshakeSchedule.delay(forRetry: handshakeRetryIndex)
        let remaining = now.duration(to: deadline)
        let waitDuration = min(stepDelay, remaining)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + waitDuration.seconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.transportKeys == nil else { return }
            self.handshakeRetryTimer?.cancel()
            self.handshakeRetryTimer = nil
            guard let deadline = self.handshakeDeadlineInstant, ContinuousClock.now < deadline else {
                self.failLocked(SecureChannelAttemptError.handshakeTimedOut.localizedDescription)
                return
            }
            guard let packet = self.handshakePacket else { return }
            self.handshakeRetryIndex += 1
            self.emit(.log("↻ handshake msg1"))
            self.sendRawLocked(packet)
            self.scheduleNextInitiatorRetryLocked()
        }
        handshakeRetryTimer = timer
        timer.resume()
    }

    private func armResponderHandshakeDeadlineLocked() {
        handshakeDeadlineTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + handshakeSchedule.timeout.seconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.transportKeys == nil else { return }
            self.handshakeDeadlineTimer?.cancel()
            self.handshakeDeadlineTimer = nil
            self.failLocked(SecureChannelAttemptError.handshakeTimedOut.localizedDescription)
        }
        handshakeDeadlineTimer = timer
        timer.resume()
    }

    private func handleHandshakeLocked(_ body: Data) {
        switch role {
        case .initiator:
            handleInitiatorHandshakeReplyLocked(body)
        case .responder:
            handleResponderHandshakeInitLocked(body)
        }
    }

    private func handleInitiatorHandshakeReplyLocked(_ body: Data) {
        guard stateMachine.state == .handshake,
              transportKeys == nil,
              let handshake = initiatorHandshake.take()
        else { return }
        do {
            let keys = try handshake.receive(body).keys
            installTransportKeysLocked(keys)
            handshakePacket = nil
            handshakeDeadlineInstant = nil
            handshakeRetryTimer?.cancel()
            handshakeRetryTimer = nil
            transitionLocked(to: .connected)
            emit(.log("Handshake complete — channel encrypted."))
        } catch {
            failLocked("Handshake failed: \(error)")
        }
    }

    private func handleResponderHandshakeInitLocked(_ body: Data) {
        if transportKeys != nil {
            if stateMachine.state.isConnected, let response = handshakeResponseCache.response(for: body) {
                emit(.log("↻ duplicate handshake msg1; re-sending msg2"))
                sendRawLocked(response)
            }
            return
        }
        guard stateMachine.state == .handshake else {
            emit(.log("Ignored handshake msg1 outside the handshake state."))
            return
        }
        do {
            let responder = try NoiseIK.Responder.receive(
                staticKey: staticKey,
                message: body,
                expectedInitiator: peerStatic,
                suite: suite,
                psk: psk
            )
            let (keys, message) = try responder.respond()
            var packet = PacketCodec.encodeHeader(type: .handshake, counter: 0)
            packet.append(message)
            installTransportKeysLocked(keys)
            handshakeResponseCache.record(request: body, response: packet)
            emit(.log("← handshake msg1 (\(body.count) bytes); peer authenticated."))
            sendRawLocked(packet)
            emit(.log("→ handshake msg2 (\(message.count) bytes)"))
            handshakeDeadlineTimer?.cancel()
            handshakeDeadlineTimer = nil
            transitionLocked(to: .connected)
            emit(.log("Handshake complete — channel encrypted."))
        } catch NoiseIK.HandshakeError.unauthorizedPeer {
            failLocked("Handshake rejected: initiator key does not match the pinned peer key.")
        } catch {
            failLocked("Handshake failed: \(error)")
        }
    }

    private func installTransportKeysLocked(_ keys: TransportKeys) {
        transportKeys = keys
        let sendDir: TransportDirection = role == .initiator ? .initiatorToResponder : .responderToInitiator
        let recvDir: TransportDirection = role == .initiator ? .responderToInitiator : .initiatorToResponder
        let send = role.sendKey(from: keys)
        let receive = role.receiveKey(from: keys)
        rekeyState = TransportRekeyState(
            sendKey: send.key,
            sendBaseNonce: PacketCodec.BaseNonce(send.nonce),
            receiveKey: receive.key,
            receiveBaseNonce: PacketCodec.BaseNonce(receive.nonce),
            sendDirection: sendDir,
            receiveDirection: recvDir,
            usesPacketV2: usesPacketV2,
            suiteBits: usesPacketV2 ? suite.rawValue : 0,
            replayWindowSize: ReplayWindow.defaultSize,
            policy: rekeyPolicy,
            now: nowSeconds
        )
    }

    // MARK: - Inbound / Outbound Data Plane

    private func handleInboundLocked(_ data: Data) {
        if data.count == 1 { return }
        guard let header = try? PacketCodec.parseHeader(data) else { return }

        switch header.type {
        case .handshake:
            handleHandshakeLocked(data[(data.startIndex + header.headerLength)...])
        case .reliableControl, .ack, .bestEffortBlob, .keyUpdate:
            guard stateMachine.state.isConnected,
                  let keys = transportKeys,
                  rekeyState != nil
            else { return }
            let opened: TransportRekeyState.OpenedPacket
            do {
                opened = try rekeyState!.openPacket(
                    data,
                    now: nowSeconds,
                    allowCrossVersionV1: true
                )
            } catch TransportRekeyError.replayedPacket {
                emit(.log("Dropped replayed packet (counter \(header.counter))."))
                return
            } catch {
                emit(.log("Dropped undecryptable packet."))
                return
            }
            // First authenticated transport packet proves the peer received msg2;
            // expire the cached handshake response so replayed msg1s cannot pin it.
            if !handshakeResponseCache.isEmpty {
                handshakeResponseCache.reset()
            }
            if opened.type == .keyUpdate {
                emit(.log("↻ peer rotated transport keys (epoch \(opened.epoch))."))
                if opened.reciprocalRekeyNeeded {
                    sendKeyUpdateLocked()
                }
                return
            }
            if opened.reciprocalRekeyNeeded {
                sendKeyUpdateLocked()
            }
            dispatchLocked(type: opened.type, plaintext: opened.plaintext, keys: keys)
        }
    }

    private func dispatchLocked(type: PacketCodec.PacketType, plaintext: Data, keys: TransportKeys) {
        switch type {
        case .reliableControl:
            guard let envelope = try? jsonDecoder.decode(TextEnvelope.self, from: plaintext) else {
                return
            }
            switch ackTracker.receive(envelope.msgID) {
            case .accepted:
                sendAckLocked(msgID: envelope.msgID, keys: keys)
                emit(.log("← text #\(envelope.msgID): \(envelope.text)"))
            case .duplicate:
                sendAckLocked(msgID: envelope.msgID, keys: keys)
                emit(.log("← duplicate text #\(envelope.msgID) (re-ACK'd)."))
            case .belowWindow:
                emit(.log("Dropped stale text #\(envelope.msgID) below ACK window."))
            }
        case .ack:
            guard plaintext.count == 8 else { return }
            var id: UInt64 = 0
            for byte in plaintext { id = (id << 8) | UInt64(byte) }
            if messenger.acknowledge(id) {
                emit(.log("✓ ACK #\(id)"))
                rearmRetransmitTimerLocked(nextDeadline: messenger.nextDeadline, now: nowSeconds)
            }
        case .bestEffortBlob:
            emit(.log("← best-effort blob (\(plaintext.count) bytes)"))
        case .handshake, .keyUpdate:
            break
        }
    }

    private func sendKeyUpdateLocked() {
        guard rekeyState?.usesPacketV2 == true else { return }
        do {
            if let packet = try rekeyState?.sealKeyUpdatePacket(now: nowSeconds) {
                sendRawLocked(packet)
            }
        } catch TransportRekeyError.hardLimitExhausted {
            failLocked("Transport packet counter exhausted; reconnect to rekey.")
        } catch {}
    }

    private func transmitLocked(
        type: PacketCodec.PacketType,
        plaintext: Data,
        keys: TransportKeys
    ) {
        _ = keys
        guard rekeyState != nil else { return }
        let now = nowSeconds
        if rekeyState?.shouldSoftRekey(now: now) == true {
            sendKeyUpdateLocked()
            guard rekeyState != nil else { return }
        }
        do {
            if let packet = try rekeyState?.sealPacket(type: type, plaintext: plaintext, now: now) {
                sendRawLocked(packet)
            }
        } catch TransportRekeyError.hardLimitExhausted {
            failLocked("Transport packet counter exhausted; reconnect to rekey.")
        } catch {}
    }

    private func sendAckLocked(msgID: UInt64, keys: TransportKeys) {
        var payload = Data(capacity: 8)
        var bigEndian = msgID.bigEndian
        withUnsafeBytes(of: &bigEndian) { payload.append(contentsOf: $0) }
        transmitLocked(type: .ack, plaintext: payload, keys: keys)
    }

    private func pumpRetransmitLocked(now: TimeInterval, skipRetransmitLogForID: UInt64? = nil) {
        guard let keys = transportKeys else {
            cancelRetransmitTimerLocked()
            return
        }
        let result = messenger.due(now: now)
        for message in result.toSend {
            if message.id != skipRetransmitLogForID {
                emit(.log("↻ retransmit #\(message.id)"))
            }
            transmitLocked(type: .reliableControl, plaintext: message.payload, keys: keys)
            guard transportKeys != nil else { return }
        }
        if let firstAbandoned = result.abandoned.first {
            failLocked("Reliable message #\(firstAbandoned) abandoned after max retries.")
            return
        }
        rearmRetransmitTimerLocked(nextDeadline: result.nextDeadline, now: now)
    }

    private func rearmRetransmitTimerLocked(nextDeadline: TimeInterval?, now: TimeInterval) {
        guard let nextDeadline else {
            cancelRetransmitTimerLocked()
            return
        }
        if let armed = retransmitArmedFor, armed <= nextDeadline, retransmitTimer != nil {
            return
        }
        cancelRetransmitTimerLocked()
        retransmitArmedFor = nextDeadline
        let delay = max(0, nextDeadline - now)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.cancelRetransmitTimerLocked()
            self.pumpRetransmitLocked(now: self.nowSeconds)
        }
        retransmitTimer = timer
        timer.resume()
    }

    private func cancelRetransmitTimerLocked() {
        retransmitTimer?.cancel()
        retransmitTimer = nil
        retransmitArmedFor = nil
    }

    // MARK: - State & Teardown

    private func transitionLocked(to next: ConnectionState) {
        guard stateMachine.transition(to: next) else { return }
        emit(.stateChanged(next))
        emit(.log("State → \(next.secureChannelLabel)"))
    }

    private func failOnQueue(_ reason: String, generation activeGeneration: UInt64) {
        queue.async { [weak self] in
            guard let self, self.generation == activeGeneration else { return }
            self.failLocked(reason)
        }
    }

    private func failLocked(_ reason: String) {
        guard !stateMachine.state.isFailed else { return }
        teardownLocked()
        stateMachine.fail(reason)
        emit(.stateChanged(stateMachine.state))
        emit(.log("Failed: \(reason)"))
    }

    /// Full resource & cryptographic key teardown shared identically by
    /// `disconnect()`, `fail(_:)`, and `retire(reason:)`.
    private func teardownLocked() {
        lifecycleTask?.cancel()
        lifecycleTask = nil
        resolveSocketReadyLocked(with: .failure(CancellationError()))
        handshakeRetryTimer?.cancel()
        handshakeRetryTimer = nil
        handshakeDeadlineTimer?.cancel()
        handshakeDeadlineTimer = nil
        handshakeDeadlineInstant = nil
        handshakeRetryIndex = 0
        cancelRetransmitTimerLocked()
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        initiatorHandshake = nil
        handshakePacket = nil
        handshakeResponseCache.reset()
        transportKeys = nil
        rekeyState = nil
        messenger = ReliableMessenger()
        ackTracker = AckTracker()
    }

    private func emit(_ event: Event) {
        onEvent(event)
    }
}

private extension Duration {
    var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}

private extension ConnectionState {
    var secureChannelLabel: String {
        switch self {
        case .signaling: "signaling"
        case .holePunching: "hole punching"
        case .handshake: "handshake"
        case .connected: "connected"
        case .failed(let reason): "failed (\(reason))"
        }
    }
}
