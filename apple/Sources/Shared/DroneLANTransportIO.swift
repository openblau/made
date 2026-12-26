import CryptoKit
import Foundation
import Network

/// Bounded O(1) LRU + TTL strike register rejecting replayed Noise IK `msg1`
/// initiator ephemerals (`e_I`) before allocating `.ready` worker slots or
/// emitting `DroneHeartbeatBody`.
///
/// Entries are recorded strictly *after* responder authentication succeeds, so
/// unauthenticated attackers cannot flush legitimate `e_I` entries by flooding
/// forged `msg1` packets.
struct DroneHandshakeStrikeRegister: Sendable {
    static let defaultCapacity = 1_024
    static let defaultTTL: TimeInterval = 3_600
    static let minimumMsg1Bytes = NoiseIK.keyLength + NoiseIK.keyLength + 2 * PacketCodec.tagLength

    private struct Node: Sendable {
        let key: Data
        var expiresAt: TimeInterval
        var prev: Int?
        var next: Int?
    }

    let capacity: Int
    let ttl: TimeInterval

    private var indexByKey: [Data: Int] = [:]
    private var nodes: [Node?] = []
    private var freeIndices: [Int] = []
    /// Oldest entry (LRU / earliest expiry).
    private var head: Int?
    /// Newest entry (MRU / latest expiry).
    private var tail: Int?

    var count: Int { indexByKey.count }

    init(
        capacity: Int = DroneHandshakeStrikeRegister.defaultCapacity,
        ttl: TimeInterval = DroneHandshakeStrikeRegister.defaultTTL
    ) {
        precondition(capacity > 0 && ttl > 0)
        self.capacity = capacity
        self.ttl = ttl
        indexByKey.reserveCapacity(min(capacity, 256))
    }

    /// Extracts the clear 32-byte `e_I` prefix from a Noise IK `msg1` record.
    static func initiatorEphemeralKey(fromHandshakeRecord record: Data) -> Data? {
        guard record.count >= minimumMsg1Bytes else { return nil }
        let start = record.startIndex
        return Data(record[start ..< (start + NoiseIK.keyLength)])
    }

    /// Returns `true` if `ephemeralKey` is currently recorded and unexpired.
    mutating func contains(_ ephemeralKey: Data, now: TimeInterval) -> Bool {
        guard let index = indexByKey[ephemeralKey], let node = nodes[index] else {
            return false
        }
        if node.expiresAt <= now {
            removeNode(at: index)
            return false
        }
        return true
    }

    /// Records an authenticated `e_I` ephemeral public key in the strike
    /// register, pruning expired entries and evicting the oldest entry if full.
    mutating func record(_ ephemeralKey: Data, now: TimeInterval) {
        guard !ephemeralKey.isEmpty else { return }
        pruneExpired(now: now)
        let expiresAt = now + ttl
        if let existingIndex = indexByKey[ephemeralKey] {
            removeNode(at: existingIndex)
        }
        while indexByKey.count >= capacity, let oldest = head {
            removeNode(at: oldest)
        }
        insertAtTail(key: ephemeralKey, expiresAt: expiresAt)
    }

    mutating func reset() {
        indexByKey.removeAll(keepingCapacity: true)
        nodes.removeAll(keepingCapacity: true)
        freeIndices.removeAll(keepingCapacity: true)
        head = nil
        tail = nil
    }

    private mutating func pruneExpired(now: TimeInterval) {
        while let oldest = head, let node = nodes[oldest], node.expiresAt <= now {
            removeNode(at: oldest)
        }
    }

    private mutating func insertAtTail(key: Data, expiresAt: TimeInterval) {
        let index: Int
        let node = Node(key: key, expiresAt: expiresAt, prev: tail, next: nil)
        if let reused = freeIndices.popLast() {
            index = reused
            nodes[index] = node
        } else {
            index = nodes.count
            nodes.append(node)
        }
        if let currentTail = tail {
            nodes[currentTail]?.next = index
        } else {
            head = index
        }
        tail = index
        indexByKey[key] = index
    }

    private mutating func removeNode(at index: Int) {
        guard let node = nodes[index] else { return }
        indexByKey.removeValue(forKey: node.key)
        if let prev = node.prev {
            nodes[prev]?.next = node.next
        } else {
            head = node.next
        }
        if let next = node.next {
            nodes[next]?.prev = node.prev
        } else {
            tail = node.prev
        }
        nodes[index] = nil
        freeIndices.append(index)
    }
}

/// One-shot transfer container for handing a freshly negotiated `DroneSecureChannel`
/// from the lifecycle queue to its owning per-connection serial `ioQueue`,
/// guaranteeing unique ownership (`refcount == 1`) with zero CoW clones.
final class DroneSecureChannelTransferBox: @unchecked Sendable {
    private var channel: DroneSecureChannel?

    init(_ channel: DroneSecureChannel) {
        self.channel = channel
    }

    func take() -> DroneSecureChannel? {
        defer { channel = nil }
        return channel
    }
}

extension DroneLANTransport {
    final class ConnectionState: @unchecked Sendable {
        let id: DroneConnectionID
        let endpoint: NWEndpoint?
        let raceToken: UUID?
        let allowsUpgradeOfReadyConnection: Bool
        /// Per-connection serial I/O & crypto queue so concurrent Drones never
        /// contend on a single transport queue while keeping `channel` uniquely
        /// owned at refcount == 1 (zero `ReplayWindow.bits` CoW clones).
        let ioQueue: DispatchQueue
        var connection: NWConnection
        /// Set while a Bonjour `.service` connection over the regular network is still being tried.
        var peerToPeerFallback: DispatchWorkItem?
        var connectDeadline: DispatchWorkItem?
        var connectStage: DroneConnectStage
        var usedPeerToPeer = false
        var phase: Phase
        /// Single-use `~Copyable` initiator handshake state, owned on control `queue`.
        var pendingInitiator: DronePendingInitiator?
        var peerID: DronePeerID?
        let offeredHello: DroneHello
        var handshakeDeadline: DispatchWorkItem?
        var requestedApproval = false
        var handledPairingAnnouncement = false
        var closed = false

        // MARK: - Exclusively owned on `ioQueue`
        var ioConnection: NWConnection?
        var streamDecoder = DroneWire.StreamDecoder(
            maxBufferedBytes: DroneLANTransport.streamDecoderMaxBufferedBytes
        )
        var channel: DroneSecureChannel?
        var readyPeerID: DronePeerID?
        var isReadyIO = false
        var awaitingPreAuthDispatch = false
        var receivedEOFOnIOQueue = false
        var heartbeat: DispatchSourceTimer?
        var lastValidRecord = Date()
        var ioClosed = false

        private let closingLock = NSLock()
        private var closingFlag = false

        init(
            id: DroneConnectionID,
            endpoint: NWEndpoint? = nil,
            raceToken: UUID? = nil,
            allowsUpgradeOfReadyConnection: Bool = false,
            connection: NWConnection,
            phase: Phase,
            peerID: DronePeerID?,
            connectStage: DroneConnectStage = .tcpConnect,
            offeredHello: DroneHello = DroneLANTransport.defaultHello
        ) {
            self.id = id
            self.endpoint = endpoint
            self.raceToken = raceToken
            self.allowsUpgradeOfReadyConnection = allowsUpgradeOfReadyConnection
            self.ioQueue = DispatchQueue(
                label: "app.blau.drone.transport.conn.\(id.rawValue.uuidString.prefix(8))",
                qos: .userInitiated
            )
            self.connection = connection
            self.ioConnection = connection
            self.phase = phase
            self.peerID = peerID
            self.connectStage = connectStage
            self.offeredHello = offeredHello
        }

        func markClosing() {
            closingLock.withLock { closingFlag = true }
        }

        func isClosing() -> Bool {
            closingLock.withLock { closingFlag }
        }

        func teardownOnIOQueue() {
            ioClosed = true
            isReadyIO = false
            awaitingPreAuthDispatch = false
            heartbeat?.cancel()
            heartbeat = nil
            channel = nil
            readyPeerID = nil
            ioConnection = nil
            streamDecoder.reset()
        }
    }

    /// Coalesced socket read chunk size (256 KiB), replacing dual-syscall
    /// per-frame `receivePrefix` / `receivePayload` reads.
    static let readChunkBytes = 262_144

    /// `StreamDecoder` buffer ceiling allowing an in-flight max-size frame plus
    /// one full 256 KiB coalesced read chunk and its 4-byte wire header.
    static let streamDecoderMaxBufferedBytes =
        DroneLimits.maxFrameBytes + readChunkBytes + DroneWire.headerSize

    /// Starts coalesced 256 KiB streaming reads on `state.ioQueue`.
    func startCoalescedReceiveOnIOQueue(_ state: ConnectionState, connection: NWConnection) {
        guard !state.ioClosed, !state.isClosing(), state.ioConnection === connection else { return }
        receiveChunkOnIOQueue(state, connection: connection)
    }

    func receiveChunkOnIOQueue(_ state: ConnectionState, connection: NWConnection) {
        guard !state.ioClosed,
              !state.isClosing(),
              state.ioConnection === connection,
              !state.awaitingPreAuthDispatch
        else { return }

        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: Self.readChunkBytes
        ) { [weak self, weak state, weak connection] content, _, isComplete, error in
            guard let self, let state, let connection,
                  !state.ioClosed, !state.isClosing(), state.ioConnection === connection
            else { return }

            if let content, !content.isEmpty {
                switch state.streamDecoder.enqueue(content) {
                case .success:
                    break
                case .failure:
                    self.abortFromIOQueue(state, failure: .protocolViolation)
                    return
                }
            }

            if error != nil {
                state.receivedEOFOnIOQueue = true
                self.drainDecoderOnIOQueue(state, connection: connection, closeOnError: true)
                return
            }

            if isComplete || content == nil || content?.isEmpty == true {
                state.receivedEOFOnIOQueue = true
            }

            self.drainDecoderOnIOQueue(state, connection: connection, closeOnError: false)
        }
    }

    func resumeReadingOnIOQueue(_ state: ConnectionState) {
        guard !state.ioClosed, !state.isClosing(), let connection = state.ioConnection else { return }
        state.awaitingPreAuthDispatch = false
        drainDecoderOnIOQueue(state, connection: connection, closeOnError: false)
    }

    func drainDecoderOnIOQueue(
        _ state: ConnectionState,
        connection: NWConnection,
        closeOnError: Bool
    ) {
        while !state.ioClosed, !state.isClosing(), state.ioConnection === connection {
            if state.isReadyIO {
                switch state.streamDecoder.nextRecord(maxFrameLength: DroneLimits.maxFrameBytes) {
                case .success(let record?):
                    do {
                        guard let envelope = try state.channel?.open(record),
                              let peerID = state.readyPeerID
                        else {
                            abortFromIOQueue(state, failure: .authentication)
                            return
                        }
                        state.lastValidRecord = Date()
                        if !state.isClosing() {
                            emit(.envelope(id: state.id, peerID: peerID, envelope: envelope))
                        }
                    } catch let failure as DroneTransportFailure {
                        abortFromIOQueue(state, failure: failure)
                        return
                    } catch {
                        abortFromIOQueue(state, failure: .protocolViolation)
                        return
                    }
                case .success(nil):
                    if closeOnError || state.receivedEOFOnIOQueue {
                        abortFromIOQueue(state, failure: .disconnected)
                    } else {
                        receiveChunkOnIOQueue(state, connection: connection)
                    }
                    return
                case .failure:
                    abortFromIOQueue(state, failure: .protocolViolation)
                    return
                }
            } else {
                switch state.streamDecoder.nextRecord(maxFrameLength: DroneLimits.maxHandshakeBytes) {
                case .success(let record?):
                    state.awaitingPreAuthDispatch = true
                    dispatchPreAuthRecordToControlQueue(record, state: state)
                    return
                case .success(nil):
                    if closeOnError || state.receivedEOFOnIOQueue {
                        abortFromIOQueue(state, failure: .disconnected)
                    } else {
                        receiveChunkOnIOQueue(state, connection: connection)
                    }
                    return
                case .failure:
                    abortFromIOQueue(state, failure: .protocolViolation)
                    return
                }
            }
        }
    }

    /// Seals and sends an encrypted `.ready` envelope on `state.ioQueue` using
    /// one pre-sized allocation (`sealFramed`), eliminating the 4-byte copy.
    func sendEnvelopeOnIOQueue(_ envelope: DroneEnvelope, state: ConnectionState) {
        guard !state.ioClosed, !state.isClosing(), state.isReadyIO,
              let connection = state.ioConnection
        else { return }
        do {
            guard let framed = try state.channel?.sealFramed(envelope) else {
                throw DroneProtocolError.unauthorized
            }
            connection.send(content: framed, completion: .contentProcessed {
                [weak self, weak state, weak connection] error in
                guard let self, let state, let connection,
                      error != nil, !state.ioClosed, !state.isClosing(),
                      state.ioConnection === connection
                else { return }
                self.abortFromIOQueue(state, failure: .disconnected)
            })
        } catch {
            abortFromIOQueue(state, failure: .protocolViolation)
        }
    }

    /// Sends a pre-auth pairing/handshake record via `NWConnection.batch`
    /// scatter-gather without copying `record` for the 4-byte length prefix.
    func writePreAuthRecordOnIOQueue(_ record: Data, state: ConnectionState) {
        guard !state.ioClosed, !state.isClosing(), let connection = state.ioConnection else { return }
        guard !record.isEmpty, record.count <= DroneLimits.maxFrameBytes,
              let length = UInt32(exactly: record.count)
        else {
            abortFromIOQueue(state, failure: .protocolViolation)
            return
        }
        var prefixBE = length.bigEndian
        let header = withUnsafeBytes(of: &prefixBE) { Data($0) }
        connection.batch {
            connection.send(content: header, completion: .contentProcessed { _ in })
            connection.send(content: record, completion: .contentProcessed {
                [weak self, weak state, weak connection] error in
                guard let self, let state, let connection,
                      error != nil, !state.ioClosed, !state.isClosing(),
                      state.ioConnection === connection
                else { return }
                self.abortFromIOQueue(state, failure: .disconnected)
            })
        }
    }

    func startHeartbeatOnIOQueue(_ state: ConnectionState) {
        state.heartbeat?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: state.ioQueue)
        timer.schedule(
            deadline: .now() + DroneLimits.heartbeatInterval,
            repeating: DroneLimits.heartbeatInterval
        )
        timer.setEventHandler { [weak self, weak state] in
            guard let self, let state, !state.ioClosed, !state.isClosing() else { return }
            if Date().timeIntervalSince(state.lastValidRecord) >= DroneLimits.heartbeatTimeout {
                self.abortFromIOQueue(state, failure: .disconnected)
                return
            }
            self.sendEnvelopeOnIOQueue(DroneEnvelope(kind: .heartbeat), state: state)
        }
        state.heartbeat = timer
        timer.resume()
    }

    static func allowsPeerToPeerFallback(for endpoint: NWEndpoint) -> Bool {
        DroneTransportPolicy.allowsPeerToPeerFallback(for: endpoint)
    }

    static func shouldSkipPeerToPeerFallback(for error: NWError) -> Bool {
        DroneTransportPolicy.shouldSkipPeerToPeerFallback(for: error)
    }

    static func isUnreachableWaitingError(_ error: NWError) -> Bool {
        DroneTransportPolicy.isUnreachableWaitingError(error)
    }

    static func isTimeoutError(_ error: NWError) -> Bool {
        DroneTransportPolicy.isTimeoutError(error)
    }

    static func isPortConflictError(_ error: NWError) -> Bool {
        DroneTransportPolicy.isPortConflictError(error)
    }

    static func initialConnectStage(for endpoint: NWEndpoint) -> DroneConnectStage {
        DroneTransportPolicy.initialConnectStage(for: endpoint)
    }

    static func connectStage(for error: NWError, current: DroneConnectStage) -> DroneConnectStage {
        DroneTransportPolicy.connectStage(for: error, current: current)
    }

    static func makeTCPParameters(
        peerToPeer: Bool = true,
        connectTimeout: TimeInterval = DroneLANTransport.defaultConnectTimeout,
        allowLocalEndpointReuse: Bool = false
    ) -> NWParameters {
        DroneTransportPolicy.makeTCPParameters(
            peerToPeer: peerToPeer,
            connectTimeout: connectTimeout,
            allowLocalEndpointReuse: allowLocalEndpointReuse
        )
    }

    static func isValidBonjourInstance(_ value: String) -> Bool {
        (16 ... 64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0)
                || (97 ... 122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
