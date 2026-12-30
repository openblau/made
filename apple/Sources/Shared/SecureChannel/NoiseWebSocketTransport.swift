import CryptoKit
import Foundation
import Network
import os

private let noiseWSLog = Logger(subsystem: "app.blau.securechannel", category: "NoiseWebSocket")

enum NoiseWebSocketTransportLimits {
    static let maxFrameBytes = 1_048_576
    static let maxPlaintextBytes = maxFrameBytes - PacketCodec.headerLength - PacketCodec.tagLength
    static let maxHandshakeFrameBytes = 16 * 1_024
    static let maxRelayControlBytes = 4 * 1_024
}

enum NoiseWebSocketMode: Equatable, Sendable {
    /// Direct Cloudflare Tunnel (`cloudflared`) or loopback WebSocket: ONLY binary
    /// Noise IK / `PacketCodec` frames are accepted.
    case directTunnel
    /// Fallback `workers/rendezvous` `/room/:code` relay: ignores bounded relay
    /// JSON control text frames (`peer-joined`/`peer_joined`/`backpressure`),
    /// treats `peer-left`/`peer_left` as disconnect, and routes all binary frames
    /// strictly into Noise IK / `PacketCodec`.
    case rendezvousRelay
}

enum NoiseWebSocketError: Error, Equatable, LocalizedError, Sendable {
    case insecureOrInvalidURL
    case invalidFrameSize(Int)
    case handshakeFailed
    case unauthorizedPeer
    case handshakeTimedOut
    case unexpectedTextFrame
    case replayedFrame(UInt64)
    case decryptionFailed
    case counterExhausted
    case closed
    case listenerFailed(String)
    case invalidBindPort

    var errorDescription: String? {
        switch self {
        case .insecureOrInvalidURL:
            return "WebSocket endpoint must use wss:// with no credentials."
        case .invalidFrameSize(let size):
            return "WebSocket frame size \(size) violates transport bounds."
        case .handshakeFailed:
            return "Noise IK WebSocket handshake failed."
        case .unauthorizedPeer:
            return "Remote peer public key is not in the pinned allow-list."
        case .handshakeTimedOut:
            return "Noise IK WebSocket handshake timed out."
        case .unexpectedTextFrame:
            return "Unexpected text frame on encrypted binary WebSocket."
        case .replayedFrame(let counter):
            return "Rejected replayed AEAD packet counter \(counter)."
        case .decryptionFailed:
            return "Encrypted WebSocket frame failed AEAD authentication."
        case .counterExhausted:
            return "Transport AEAD counter exhausted."
        case .closed:
            return "Encrypted WebSocket transport is closed."
        case .listenerFailed(let reason):
            return "Loopback WebSocket listener failed: \(reason)"
        case .invalidBindPort:
            return "Invalid loopback bind port."
        }
    }
}

enum WebSocketWireFrame: Equatable, Sendable {
    case binary(Data)
    case text(String)
}

/// Transport-agnostic WebSocket frame seam for production (`URLSessionWebSocketTask`,
/// `NWProtocolWebSocket`) and deterministic unit tests.
protocol WebSocketFrameChannel: Sendable {
    func send(_ frame: WebSocketWireFrame) async throws
    func receive() async throws -> WebSocketWireFrame
    func close(code: UInt16, reason: String?) async
}

/// Production client-side WebSocket channel backed by `URLSessionWebSocketTask`.
final class URLSessionWebSocketChannel: WebSocketFrameChannel, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let maxFrameBytes: Int
    private let closed = OSAllocatedUnfairLock(initialState: false)

    init(
        task: URLSessionWebSocketTask,
        maxFrameBytes: Int = NoiseWebSocketTransportLimits.maxFrameBytes
    ) {
        self.task = task
        self.maxFrameBytes = maxFrameBytes
        task.maximumMessageSize = maxFrameBytes
        task.resume()
    }

    func send(_ frame: WebSocketWireFrame) async throws {
        guard !closed.withLock({ $0 }) else { throw NoiseWebSocketError.closed }
        switch frame {
        case .binary(let data):
            guard data.count <= maxFrameBytes else {
                throw NoiseWebSocketError.invalidFrameSize(data.count)
            }
            try await task.send(.data(data))
        case .text(let string):
            let count = string.utf8.count
            guard count <= NoiseWebSocketTransportLimits.maxRelayControlBytes else {
                throw NoiseWebSocketError.invalidFrameSize(count)
            }
            try await task.send(.string(string))
        }
    }

    func receive() async throws -> WebSocketWireFrame {
        guard !closed.withLock({ $0 }) else { throw NoiseWebSocketError.closed }
        let message: URLSessionWebSocketTask.Message
        do {
            message = try await task.receive()
        } catch {
            throw NoiseWebSocketError.closed
        }
        switch message {
        case .data(let data):
            guard data.count <= maxFrameBytes else {
                await close(code: 1009, reason: "frame too large")
                throw NoiseWebSocketError.invalidFrameSize(data.count)
            }
            return .binary(data)
        case .string(let string):
            let count = string.utf8.count
            guard count <= NoiseWebSocketTransportLimits.maxRelayControlBytes else {
                await close(code: 1009, reason: "text frame too large")
                throw NoiseWebSocketError.invalidFrameSize(count)
            }
            return .text(string)
        @unknown default:
            throw NoiseWebSocketError.closed
        }
    }

    func close(code: UInt16 = 1000, reason: String? = nil) async {
        let shouldClose = closed.withLock { isClosed -> Bool in
            if isClosed { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: Int(code)) ?? .normalClosure
        task.cancel(with: closeCode, reason: reason.map { Data($0.utf8) })
    }
}

/// Host-side WebSocket channel backed by an accepted `NWConnection` running `NWProtocolWebSocket`.
final class NWWebSocketChannel: WebSocketFrameChannel, @unchecked Sendable {
    private struct ReadyState {
        var ready = false
        var failedError: Error?
        var waiters: [CheckedContinuation<Void, Error>] = []
        var closed = false
    }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let maxFrameBytes: Int
    private let state = OSAllocatedUnfairLock(initialState: ReadyState())

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        maxFrameBytes: Int = NoiseWebSocketTransportLimits.maxFrameBytes
    ) {
        self.connection = connection
        self.queue = queue
        self.maxFrameBytes = maxFrameBytes
        connection.stateUpdateHandler = { [weak self] newState in
            self?.handleConnectionState(newState)
        }
        connection.start(queue: queue)
    }

    func waitUntilReady(timeout: Duration) async throws {
        let immediate: Result<Void, Error>? = state.withLock { current in
            if current.ready { return .success(()) }
            if let error = current.failedError { return .failure(error) }
            if current.closed { return .failure(NoiseWebSocketError.closed) }
            return nil
        }
        if let immediate {
            try immediate.get()
            return
        }

        try await runBoundedTimeout(timeout: timeout, timeoutError: NoiseWebSocketError.handshakeTimedOut) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resolved: Result<Void, Error>? = self.state.withLock { current in
                    if current.ready { return .success(()) }
                    if let error = current.failedError { return .failure(error) }
                    if current.closed { return .failure(NoiseWebSocketError.closed) }
                    current.waiters.append(continuation)
                    return nil
                }
                if let resolved {
                    continuation.resume(with: resolved)
                }
            }
        }
    }

    func send(_ frame: WebSocketWireFrame) async throws {
        guard !state.withLock({ $0.closed }) else { throw NoiseWebSocketError.closed }
        let payload: Data
        let opcode: NWProtocolWebSocket.Opcode
        switch frame {
        case .binary(let data):
            guard data.count <= maxFrameBytes else {
                throw NoiseWebSocketError.invalidFrameSize(data.count)
            }
            payload = data
            opcode = .binary
        case .text(let string):
            let data = Data(string.utf8)
            guard data.count <= NoiseWebSocketTransportLimits.maxRelayControlBytes else {
                throw NoiseWebSocketError.invalidFrameSize(data.count)
            }
            payload = data
            opcode = .text
        }

        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(
            identifier: "noise-ws-send",
            metadata: [metadata]
        )
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: payload,
                contentContext: context,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            )
        }
    }

    func receive() async throws -> WebSocketWireFrame {
        while true {
            guard !state.withLock({ $0.closed }) else { throw NoiseWebSocketError.closed }
            let next: WebSocketWireFrame? = try await withCheckedThrowingContinuation { continuation in
                connection.receiveMessage { [maxFrameBytes] content, context, _, error in
                    if error != nil {
                        continuation.resume(throwing: NoiseWebSocketError.closed)
                        return
                    }
                    let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                        as? NWProtocolWebSocket.Metadata
                    let opcode = metadata?.opcode ?? .binary
                    switch opcode {
                    case .binary:
                        let data = content ?? Data()
                        if data.count > maxFrameBytes {
                            continuation.resume(throwing: NoiseWebSocketError.invalidFrameSize(data.count))
                        } else {
                            continuation.resume(returning: .binary(data))
                        }
                    case .text:
                        let data = content ?? Data()
                        if data.count > NoiseWebSocketTransportLimits.maxRelayControlBytes {
                            continuation.resume(throwing: NoiseWebSocketError.invalidFrameSize(data.count))
                        } else if let text = String(data: data, encoding: .utf8) {
                            continuation.resume(returning: .text(text))
                        } else {
                            continuation.resume(throwing: NoiseWebSocketError.unexpectedTextFrame)
                        }
                    case .close:
                        continuation.resume(throwing: NoiseWebSocketError.closed)
                    case .ping, .pong, .cont:
                        continuation.resume(returning: nil)
                    @unknown default:
                        continuation.resume(throwing: NoiseWebSocketError.closed)
                    }
                }
            }
            if let next { return next }
        }
    }

    func close(code: UInt16 = 1000, reason: String? = nil) async {
        let waiters = state.withLock { current -> [CheckedContinuation<Void, Error>] in
            guard !current.closed else { return [] }
            current.closed = true
            let pending = current.waiters
            current.waiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.resume(throwing: NoiseWebSocketError.closed)
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        if let defined = NWProtocolWebSocket.CloseCode.Defined(rawValue: code) {
            metadata.closeCode = .protocolCode(defined)
        }
        let context = NWConnection.ContentContext(
            identifier: "noise-ws-close",
            metadata: [metadata]
        )
        let payload = reason.map { Data($0.utf8) }
        connection.send(content: payload, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        connection.cancel()
    }

    private func handleConnectionState(_ newState: NWConnection.State) {
        let outcome: Result<Void, Error>?
        switch newState {
        case .ready:
            outcome = .success(())
        case .failed(let error):
            outcome = .failure(error)
        case .cancelled:
            outcome = .failure(NoiseWebSocketError.closed)
        default:
            return
        }
        let waiters = state.withLock { current -> [CheckedContinuation<Void, Error>] in
            switch outcome {
            case .success:
                current.ready = true
            case .failure(let error):
                current.failedError = error
                current.closed = true
            case nil:
                break
            }
            let pending = current.waiters
            current.waiters.removeAll()
            return pending
        }
        guard let outcome else { return }
        for waiter in waiters {
            waiter.resume(with: outcome)
        }
    }
}

/// Mutually authenticated, Noise IK + `PacketCodec` ChaCha20-Poly1305 session over WebSocket.
actor NoiseWebSocketSession {
    enum Role: Equatable, Sendable {
        case initiator
        case responder

        var sendDirection: CryptoCore.Direction {
            self == .initiator ? .initiatorToResponder : .responderToInitiator
        }

        var receiveDirection: CryptoCore.Direction {
            sendDirection.opposite
        }
    }

    struct InboundMessage: Equatable, Sendable {
        let type: PacketCodec.PacketType
        let counter: UInt64
        let plaintext: Data
    }

    let role: Role
    let peerPublicKey: Curve25519.KeyAgreement.PublicKey
    let peerPublicKeyBase64: String
    let mode: NoiseWebSocketMode
    let maxFrameBytes: Int

    private let channel: any WebSocketFrameChannel
    private let rekeyAfterFrames: UInt64?
    private var sendKey: SymmetricKey
    private var sendBaseNonce: BaseNonce
    private var sendCounter: UInt64 = 0
    private var sendEpoch: UInt64 = 0

    private var receiveKey: SymmetricKey
    private var receiveBaseNonce: BaseNonce
    private var receiveReplay = ReplayWindow()
    private var receiveEpoch: UInt64 = 0
    private var closed = false

    init(
        role: Role,
        peerPublicKey: Curve25519.KeyAgreement.PublicKey,
        keys: TransportKeys,
        channel: any WebSocketFrameChannel,
        mode: NoiseWebSocketMode = .directTunnel,
        maxFrameBytes: Int = NoiseWebSocketTransportLimits.maxFrameBytes,
        rekeyAfterFrames: UInt64? = nil
    ) {
        self.role = role
        self.peerPublicKey = peerPublicKey
        self.peerPublicKeyBase64 = peerPublicKey.rawRepresentation.base64EncodedString()
        self.mode = mode
        self.maxFrameBytes = min(maxFrameBytes, NoiseWebSocketTransportLimits.maxFrameBytes)
        self.channel = channel
        self.rekeyAfterFrames = rekeyAfterFrames.map { max(1, $0) }
        switch role {
        case .initiator:
            self.sendKey = keys.initiatorToResponderKey
            self.sendBaseNonce = keys.initiatorToResponderBaseNonce
            self.receiveKey = keys.responderToInitiatorKey
            self.receiveBaseNonce = keys.responderToInitiatorBaseNonce
        case .responder:
            self.sendKey = keys.responderToInitiatorKey
            self.sendBaseNonce = keys.responderToInitiatorBaseNonce
            self.receiveKey = keys.initiatorToResponderKey
            self.receiveBaseNonce = keys.initiatorToResponderBaseNonce
        }
    }

    var currentSendEpoch: UInt64 { sendEpoch }
    var currentReceiveEpoch: UInt64 { receiveEpoch }

    func send(_ plaintext: Data, type: PacketCodec.PacketType = .reliableControl) async throws {
        guard !closed else { throw NoiseWebSocketError.closed }
        guard type != .handshake else { throw NoiseWebSocketError.handshakeFailed }
        let wireCount = plaintext.count + PacketCodec.headerLength + PacketCodec.tagLength
        guard wireCount <= maxFrameBytes else {
            throw NoiseWebSocketError.invalidFrameSize(wireCount)
        }
        if let threshold = rekeyAfterFrames, sendCounter >= threshold {
            try await rekey()
        }
        guard sendCounter < UInt64.max else {
            throw NoiseWebSocketError.counterExhausted
        }
        let counter = sendCounter
        sendCounter += 1
        let sealed = try PacketCodec.seal(
            type: type,
            counter: counter,
            plaintext: plaintext,
            key: sendKey,
            baseNonce: sendBaseNonce
        )
        try await channel.send(.binary(sealed))
    }

    /// Ratchets the outbound directional transport key via `CryptoCore.rekey`,
    /// authenticating the epoch transition under the outgoing key with `PhaseHeader`.
    func rekey() async throws {
        guard !closed else { throw NoiseWebSocketError.closed }
        guard sendCounter < UInt64.max else { throw NoiseWebSocketError.counterExhausted }
        let counter = sendCounter
        let phase = UInt8(sendEpoch & 1)
        let header = PacketCodec.PhaseHeader(phase: phase, update: true, counter: counter)
        let controlPacket = try PacketCodec.seal(
            type: .reliableControl,
            counter: counter,
            plaintext: Data(),
            key: sendKey,
            baseNonce: sendBaseNonce,
            phaseHeader: header
        )
        try await channel.send(.binary(controlPacket))
        sendEpoch &+= 1
        let (nextKey, nextNonce) = CryptoCore.rekey(
            key: sendKey,
            baseNonce: sendBaseNonce,
            epoch: sendEpoch,
            direction: role.sendDirection
        )
        sendKey = nextKey
        sendBaseNonce = nextNonce
        sendCounter = 0
    }

    func receive() async throws -> InboundMessage {
        while true {
            guard !closed else { throw NoiseWebSocketError.closed }
            let frame = try await channel.receive()
            switch frame {
            case .text(let text):
                try handleControlTextFrame(text)
            case .binary(let raw):
                guard raw.count <= maxFrameBytes else {
                    await close()
                    throw NoiseWebSocketError.invalidFrameSize(raw.count)
                }
                if raw.first == 2 {
                    try applyInboundRekey(raw)
                    continue
                }
                let header: (type: PacketCodec.PacketType, counter: UInt64)
                do {
                    header = try PacketCodec.parseHeader(raw)
                } catch {
                    throw NoiseWebSocketError.decryptionFailed
                }
                guard header.type != .handshake else {
                    throw NoiseWebSocketError.decryptionFailed
                }
                guard receiveReplay.canAccept(header.counter) else {
                    throw NoiseWebSocketError.replayedFrame(header.counter)
                }
                let plaintext: Data
                do {
                    plaintext = try PacketCodec.openParsed(
                        raw,
                        counter: header.counter,
                        key: receiveKey,
                        baseNonce: receiveBaseNonce
                    )
                } catch {
                    throw NoiseWebSocketError.decryptionFailed
                }
                guard receiveReplay.accept(header.counter) else {
                    throw NoiseWebSocketError.replayedFrame(header.counter)
                }
                return InboundMessage(
                    type: header.type,
                    counter: header.counter,
                    plaintext: plaintext
                )
            }
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        await channel.close(code: 1000, reason: nil)
    }

    private func applyInboundRekey(_ raw: Data) throws {
        let phaseHeader: PacketCodec.PhaseHeader
        do {
            phaseHeader = try PacketCodec.PhaseHeader.parse(raw)
        } catch {
            throw NoiseWebSocketError.decryptionFailed
        }
        guard phaseHeader.update,
              phaseHeader.phase == UInt8(receiveEpoch & 1),
              receiveReplay.canAccept(phaseHeader.counter)
        else {
            throw NoiseWebSocketError.decryptionFailed
        }
        do {
            _ = try PacketCodec.openParsed(
                raw,
                counter: phaseHeader.counter,
                key: receiveKey,
                baseNonce: receiveBaseNonce
            )
        } catch {
            throw NoiseWebSocketError.decryptionFailed
        }
        guard receiveReplay.accept(phaseHeader.counter) else {
            throw NoiseWebSocketError.replayedFrame(phaseHeader.counter)
        }
        receiveEpoch &+= 1
        let (nextKey, nextNonce) = CryptoCore.rekey(
            key: receiveKey,
            baseNonce: receiveBaseNonce,
            epoch: receiveEpoch,
            direction: role.receiveDirection
        )
        receiveKey = nextKey
        receiveBaseNonce = nextNonce
        receiveReplay.reset()
    }

    private func handleControlTextFrame(_ text: String) throws {
        switch NoiseWebSocketRelayControl.classify(text, mode: mode) {
        case .ignore:
            return
        case .peerLeft:
            closed = true
            throw NoiseWebSocketError.closed
        case .reject:
            throw NoiseWebSocketError.unexpectedTextFrame
        }
    }
}

private enum NoiseWebSocketRelayControl {
    enum Action {
        case ignore
        case peerLeft
        case reject
    }

    static func classify(_ text: String, mode: NoiseWebSocketMode) -> Action {
        guard mode == .rendezvousRelay else { return .reject }
        let data = Data(text.utf8)
        guard !data.isEmpty,
              data.count <= NoiseWebSocketTransportLimits.maxRelayControlBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else {
            return .reject
        }
        switch type {
        case "peer-joined", "peer_joined", "backpressure":
            return .ignore
        case "peer-left", "peer_left":
            return .peerLeft
        default:
            return .reject
        }
    }
}

/// Client connector executing pinned Noise IK over `wss://` (or loopback `ws://` when opted in).
enum NoiseWebSocketClient {
    static func validateEndpointURL(_ url: URL, allowInsecureLocalhost: Bool = false) throws -> URL {
        let raw = url.absoluteString
        guard !raw.isEmpty,
              raw.utf8.count <= 1_024,
              !raw.contains("@"),
              !raw.contains("#"),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            throw NoiseWebSocketError.insecureOrInvalidURL
        }
        if scheme == "wss" {
            return url
        }
        let localHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
        if allowInsecureLocalhost && scheme == "ws" && localHosts.contains(host) {
            return url
        }
        throw NoiseWebSocketError.insecureOrInvalidURL
    }

    static func connect(
        url: URL,
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        responderStatic: Curve25519.KeyAgreement.PublicKey,
        session: URLSession = .shared,
        headers: [String: String] = [:],
        allowInsecureLocalhost: Bool = false,
        mode: NoiseWebSocketMode = .directTunnel,
        maxFrameBytes: Int = NoiseWebSocketTransportLimits.maxFrameBytes,
        handshakeTimeout: Duration = .seconds(8),
        rekeyAfterFrames: UInt64? = nil
    ) async throws -> NoiseWebSocketSession {
        let validatedURL = try validateEndpointURL(url, allowInsecureLocalhost: allowInsecureLocalhost)
        var request = URLRequest(url: validatedURL)
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let task = session.webSocketTask(with: request)
        let channel = URLSessionWebSocketChannel(task: task, maxFrameBytes: maxFrameBytes)
        return try await connect(
            channel: channel,
            staticKey: staticKey,
            responderStatic: responderStatic,
            mode: mode,
            maxFrameBytes: maxFrameBytes,
            handshakeTimeout: handshakeTimeout,
            rekeyAfterFrames: rekeyAfterFrames
        )
    }

    static func connect(
        channel: any WebSocketFrameChannel,
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        responderStatic: Curve25519.KeyAgreement.PublicKey,
        mode: NoiseWebSocketMode = .directTunnel,
        maxFrameBytes: Int = NoiseWebSocketTransportLimits.maxFrameBytes,
        handshakeTimeout: Duration = .seconds(8),
        rekeyAfterFrames: UInt64? = nil
    ) async throws -> NoiseWebSocketSession {
        do {
            return try await runBoundedTimeout(
                timeout: handshakeTimeout,
                timeoutError: NoiseWebSocketError.handshakeTimedOut
            ) {
                let started = try NoiseIK.Initiator.start(
                    staticKey: staticKey,
                    responderStatic: responderStatic
                )
                let msg1Body = started.message
                let initiatorState = started.takeState()

                var msg1Packet = Data(capacity: PacketCodec.headerLength + msg1Body.count)
                msg1Packet.append(PacketCodec.encodeHeader(type: .handshake, counter: 0))
                msg1Packet.append(msg1Body)
                try await channel.send(.binary(msg1Packet))

                let msg2Packet = try await readNextBinaryFrame(
                    from: channel,
                    mode: mode,
                    maxBytes: NoiseWebSocketTransportLimits.maxHandshakeFrameBytes
                )
                let parsed = try PacketCodec.parse(msg2Packet)
                guard parsed.type == .handshake, parsed.counter == 0 else {
                    throw NoiseWebSocketError.handshakeFailed
                }
                let keys: TransportKeys
                do {
                    keys = try initiatorState.receive(parsed.ciphertextAndTag).keys
                } catch {
                    throw NoiseWebSocketError.handshakeFailed
                }
                return NoiseWebSocketSession(
                    role: .initiator,
                    peerPublicKey: responderStatic,
                    keys: keys,
                    channel: channel,
                    mode: mode,
                    maxFrameBytes: maxFrameBytes,
                    rekeyAfterFrames: rekeyAfterFrames
                )
            }
        } catch {
            await channel.close(code: 1008, reason: "handshake failed")
            throw error
        }
    }
}

/// Loopback-only (`127.0.0.1` or `::1`) WebSocket responder listening for tunneled
/// connections from `cloudflared` (or loopback tests). Every connection MUST pass
/// pinned Noise IK mutual authentication before any session is yielded; plaintext
/// is never emitted or accepted outside Noise IK.
actor NoiseWebSocketListener {
    enum LoopbackHost: String, Equatable, Sendable {
        case ipv4 = "127.0.0.1"
        case ipv6 = "::1"

        var nwHost: NWEndpoint.Host {
            switch self {
            case .ipv4: return .ipv4(.loopback)
            case .ipv6: return .ipv6(.loopback)
            }
        }

        func formatOrigin(port: UInt16) -> String {
            switch self {
            case .ipv4: return "http://127.0.0.1:\(port)"
            case .ipv6: return "http://[::1]:\(port)"
            }
        }

        func formatWebSocket(port: UInt16) -> String {
            switch self {
            case .ipv4: return "ws://127.0.0.1:\(port)"
            case .ipv6: return "ws://[::1]:\(port)"
            }
        }
    }

    private final class ListenerBox: @unchecked Sendable {
        private let listener = OSAllocatedUnfairLock<NWListener?>(initialState: nil)

        func set(_ newListener: NWListener?) {
            listener.withLock { $0 = newListener }
        }

        func cancelAndClear() {
            let existing = listener.withLock { current -> NWListener? in
                let value = current
                current = nil
                return value
            }
            existing?.cancel()
        }
    }

    private final class SessionBroker: @unchecked Sendable {
        private struct State {
            var buffered: [NoiseWebSocketSession] = []
            var continuations: [UUID: AsyncStream<NoiseWebSocketSession>.Continuation] = [:]
            var finished = false
        }

        private static let maxBufferedSessions = 32
        private let state = OSAllocatedUnfairLock(initialState: State())

        func makeStream() -> AsyncStream<NoiseWebSocketSession> {
            let id = UUID()
            let (stream, continuation) = AsyncStream<NoiseWebSocketSession>.makeStream(
                bufferingPolicy: .bufferingNewest(Self.maxBufferedSessions)
            )
            let (backlog, isFinished) = state.withLock { current -> ([NoiseWebSocketSession], Bool) in
                let pending = current.buffered
                current.buffered.removeAll()
                if current.finished {
                    return (pending, true)
                }
                current.continuations[id] = continuation
                return (pending, false)
            }
            for session in backlog {
                continuation.yield(session)
            }
            if isFinished {
                continuation.finish()
            } else {
                continuation.onTermination = { [weak self] _ in
                    self?.state.withLock { _ = $0.continuations.removeValue(forKey: id) }
                }
            }
            return stream
        }

        func yield(_ session: NoiseWebSocketSession) {
            let targets = state.withLock { current -> [AsyncStream<NoiseWebSocketSession>.Continuation] in
                guard !current.finished else { return [] }
                if current.continuations.isEmpty {
                    current.buffered.append(session)
                    if current.buffered.count > Self.maxBufferedSessions {
                        current.buffered.removeFirst(current.buffered.count - Self.maxBufferedSessions)
                    }
                    return []
                }
                return Array(current.continuations.values)
            }
            for target in targets {
                target.yield(session)
            }
        }

        func finish() {
            let targets = state.withLock { current -> [AsyncStream<NoiseWebSocketSession>.Continuation] in
                guard !current.finished else { return [] }
                current.finished = true
                current.buffered.removeAll()
                let pending = Array(current.continuations.values)
                current.continuations.removeAll()
                return pending
            }
            for target in targets {
                target.finish()
            }
        }
    }

    static let maxPendingHandshakes = 16

    let bindHost: LoopbackHost
    let requestedPort: UInt16
    let mode: NoiseWebSocketMode
    let maxFrameBytes: Int
    let handshakeTimeout: Duration

    private let staticKey: Curve25519.KeyAgreement.PrivateKey
    private let allowedPeersProvider: @Sendable () -> [Curve25519.KeyAgreement.PublicKey]
    private let rekeyAfterFrames: UInt64?
    private let onHandshakeRejected: (@Sendable (NoiseWebSocketError) -> Void)?
    private let sessionBroker = SessionBroker()
    private let queue = DispatchQueue(label: "app.blau.noise-ws.listener", qos: .userInitiated)
    private let listenerBox = ListenerBox()
    private var boundPortValue: UInt16?
    private var pendingHandshakes: [UUID: Task<Void, Never>] = [:]
    private var started = false

    init(
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        allowedPeers: [Curve25519.KeyAgreement.PublicKey],
        bindHost: LoopbackHost = .ipv4,
        port: UInt16 = 0,
        mode: NoiseWebSocketMode = .directTunnel,
        maxFrameBytes: Int = NoiseWebSocketTransportLimits.maxFrameBytes,
        handshakeTimeout: Duration = .seconds(8),
        rekeyAfterFrames: UInt64? = nil,
        onHandshakeRejected: (@Sendable (NoiseWebSocketError) -> Void)? = nil
    ) {
        self.init(
            staticKey: staticKey,
            allowedPeersProvider: { allowedPeers },
            bindHost: bindHost,
            port: port,
            mode: mode,
            maxFrameBytes: maxFrameBytes,
            handshakeTimeout: handshakeTimeout,
            rekeyAfterFrames: rekeyAfterFrames,
            onHandshakeRejected: onHandshakeRejected
        )
    }

    init(
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        allowedPeersProvider: @escaping @Sendable () -> [Curve25519.KeyAgreement.PublicKey],
        bindHost: LoopbackHost = .ipv4,
        port: UInt16 = 0,
        mode: NoiseWebSocketMode = .directTunnel,
        maxFrameBytes: Int = NoiseWebSocketTransportLimits.maxFrameBytes,
        handshakeTimeout: Duration = .seconds(8),
        rekeyAfterFrames: UInt64? = nil,
        onHandshakeRejected: (@Sendable (NoiseWebSocketError) -> Void)? = nil
    ) {
        self.staticKey = staticKey
        self.allowedPeersProvider = allowedPeersProvider
        self.bindHost = bindHost
        self.requestedPort = port
        self.mode = mode
        self.maxFrameBytes = min(maxFrameBytes, NoiseWebSocketTransportLimits.maxFrameBytes)
        self.handshakeTimeout = handshakeTimeout
        self.rekeyAfterFrames = rekeyAfterFrames
        self.onHandshakeRejected = onHandshakeRejected
    }

    deinit {
        listenerBox.cancelAndClear()
        sessionBroker.finish()
    }

    /// Returns a Swift-6-safe `AsyncStream` yielding authenticated E2EE sessions.
    nonisolated func makeSessionStream() -> AsyncStream<NoiseWebSocketSession> {
        sessionBroker.makeStream()
    }

    var boundPort: UInt16? { boundPortValue }

    func originURL() -> URL? {
        guard let port = boundPortValue else { return nil }
        return URL(string: bindHost.formatOrigin(port: port))
    }

    func localWebSocketURL() -> URL? {
        guard let port = boundPortValue else { return nil }
        return URL(string: bindHost.formatWebSocket(port: port))
    }

    @discardableResult
    func start() async throws -> UInt16 {
        if let existing = boundPortValue { return existing }
        guard !started else {
            throw NoiseWebSocketError.listenerFailed("listener already started")
        }
        started = true

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = maxFrameBytes

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        parameters.allowLocalEndpointReuse = true

        let nwPort: NWEndpoint.Port
        if requestedPort == 0 {
            nwPort = .any
        } else if let explicit = NWEndpoint.Port(rawValue: requestedPort) {
            nwPort = explicit
        } else {
            started = false
            throw NoiseWebSocketError.invalidBindPort
        }
        parameters.requiredLocalEndpoint = .hostPort(host: bindHost.nwHost, port: nwPort)

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            started = false
            throw NoiseWebSocketError.listenerFailed(error.localizedDescription)
        }
        listenerBox.set(listener)

        let port = try await waitForListenerReady(listener)
        boundPortValue = port
        return port
    }

    func stop() {
        listenerBox.cancelAndClear()
        boundPortValue = nil
        started = false
        for task in pendingHandshakes.values {
            task.cancel()
        }
        pendingHandshakes.removeAll()
        sessionBroker.finish()
    }

    private func waitForListenerReady(_ listener: NWListener) async throws -> UInt16 {
        let readyLock = OSAllocatedUnfairLock(initialState: false)
        return try await withCheckedThrowingContinuation { continuation in
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                Task { await self.acceptConnection(connection) }
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let shouldResume = readyLock.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    guard shouldResume else { return }
                    if let port = listener.port?.rawValue, port > 0 {
                        continuation.resume(returning: port)
                    } else {
                        continuation.resume(throwing: NoiseWebSocketError.listenerFailed("no bound port"))
                    }
                case .failed(let error):
                    let shouldResume = readyLock.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: NoiseWebSocketError.listenerFailed(error.localizedDescription))
                    }
                case .cancelled:
                    let shouldResume = readyLock.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: NoiseWebSocketError.closed)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func acceptConnection(_ connection: NWConnection) {
        guard pendingHandshakes.count < Self.maxPendingHandshakes else {
            connection.cancel()
            return
        }
        let id = UUID()
        let allowedPeers = allowedPeersProvider()
        let localKey = staticKey
        let mode = self.mode
        let maxFrameBytes = self.maxFrameBytes
        let timeout = self.handshakeTimeout
        let rekeyAfterFrames = self.rekeyAfterFrames
        let onRejected = self.onHandshakeRejected
        let connectionQueue = self.queue

        let task = Task { [weak self] in
            let channel = NWWebSocketChannel(
                connection: connection,
                queue: connectionQueue,
                maxFrameBytes: maxFrameBytes
            )
            do {
                let session = try await Self.performResponderHandshake(
                    channel: channel,
                    staticKey: localKey,
                    allowedPeers: allowedPeers,
                    mode: mode,
                    maxFrameBytes: maxFrameBytes,
                    handshakeTimeout: timeout,
                    rekeyAfterFrames: rekeyAfterFrames
                )
                await self?.yieldAuthenticatedSession(session)
            } catch let error as NoiseWebSocketError {
                noiseWSLog.debug("Rejected inbound WebSocket handshake: \(error.localizedDescription, privacy: .public)")
                onRejected?(error)
                await channel.close(code: 1008, reason: "handshake rejected")
            } catch {
                onRejected?(.handshakeFailed)
                await channel.close(code: 1008, reason: "handshake rejected")
            }
            await self?.finishPendingHandshake(id: id)
        }
        pendingHandshakes[id] = task
    }

    private func finishPendingHandshake(id: UUID) {
        pendingHandshakes.removeValue(forKey: id)
    }

    private func yieldAuthenticatedSession(_ session: NoiseWebSocketSession) {
        sessionBroker.yield(session)
    }

    /// Executes the fail-closed Noise IK responder handshake on any `WebSocketFrameChannel`.
    static func performResponderHandshake(
        channel: any WebSocketFrameChannel,
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        allowedPeers: [Curve25519.KeyAgreement.PublicKey],
        mode: NoiseWebSocketMode = .directTunnel,
        maxFrameBytes: Int = NoiseWebSocketTransportLimits.maxFrameBytes,
        handshakeTimeout: Duration = .seconds(8),
        rekeyAfterFrames: UInt64? = nil
    ) async throws -> NoiseWebSocketSession {
        guard !allowedPeers.isEmpty else {
            throw NoiseWebSocketError.unauthorizedPeer
        }
        return try await runBoundedTimeout(
            timeout: handshakeTimeout,
            timeoutError: NoiseWebSocketError.handshakeTimedOut
        ) {
            if let nwChannel = channel as? NWWebSocketChannel {
                try await nwChannel.waitUntilReady(timeout: handshakeTimeout)
            }
            let msg1Packet = try await readNextBinaryFrame(
                from: channel,
                mode: mode,
                maxBytes: NoiseWebSocketTransportLimits.maxHandshakeFrameBytes
            )
            let parsed = try PacketCodec.parse(msg1Packet)
            guard parsed.type == .handshake, parsed.counter == 0 else {
                throw NoiseWebSocketError.handshakeFailed
            }

            let responder: NoiseIK.Responder
            do {
                responder = try NoiseIK.Responder.receive(
                    staticKey: staticKey,
                    message: parsed.ciphertextAndTag,
                    allowedInitiators: allowedPeers
                )
            } catch NoiseIK.HandshakeError.unauthorizedPeer {
                throw NoiseWebSocketError.unauthorizedPeer
            } catch {
                throw NoiseWebSocketError.handshakeFailed
            }

            let peerPublicKey = responder.initiatorStatic
            let (keys, msg2Body) = try responder.respond()
            var msg2Packet = Data(capacity: PacketCodec.headerLength + msg2Body.count)
            msg2Packet.append(PacketCodec.encodeHeader(type: .handshake, counter: 0))
            msg2Packet.append(msg2Body)
            try await channel.send(.binary(msg2Packet))

            return NoiseWebSocketSession(
                role: .responder,
                peerPublicKey: peerPublicKey,
                keys: keys,
                channel: channel,
                mode: mode,
                maxFrameBytes: maxFrameBytes,
                rekeyAfterFrames: rekeyAfterFrames
            )
        }
    }
}

// MARK: - Shared Private Helpers

private func readNextBinaryFrame(
    from channel: any WebSocketFrameChannel,
    mode: NoiseWebSocketMode,
    maxBytes: Int
) async throws -> Data {
    while true {
        try Task.checkCancellation()
        let frame = try await channel.receive()
        switch frame {
        case .binary(let data):
            guard !data.isEmpty, data.count <= maxBytes else {
                throw NoiseWebSocketError.invalidFrameSize(data.count)
            }
            return data
        case .text(let text):
            switch NoiseWebSocketRelayControl.classify(text, mode: mode) {
            case .ignore:
                continue
            case .peerLeft:
                throw NoiseWebSocketError.closed
            case .reject:
                throw NoiseWebSocketError.unexpectedTextFrame
            }
        }
    }
}

private func runBoundedTimeout<T: Sendable>(
    timeout: Duration,
    timeoutError: NoiseWebSocketError,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw timeoutError
        }
        guard let result = try await group.next() else {
            throw CancellationError()
        }
        group.cancelAll()
        return result
    }
}
