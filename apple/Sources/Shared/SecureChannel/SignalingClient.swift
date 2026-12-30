import CryptoKit
import Foundation

/// HTTPS and push-WebSocket client for the rendezvous worker. Pairing material
/// is always sent in bounded JSON POST bodies or upgrade headers, never in URLs
/// or error descriptions.
struct SignalingClient: Sendable {
    static let maxWaitMs = 25_000
    static let maxDirectEndpoints = 8
    static let maxSignalWebSocketMessageBytes = 8 * 1_024
    static let maxSignalOutgoingMessageBytes = 4 * 1_024

    struct PeerEndpoint: Equatable, Sendable {
        let publicKey: String
        let ip: String
        let port: UInt16
        let directEndpoints: [String]
        let directEndpointsSignature: String?
        let relayHint: String?

        init(
            publicKey: String,
            ip: String,
            port: UInt16,
            directEndpoints: [String] = [],
            directEndpointsSignature: String? = nil,
            relayHint: String? = nil
        ) {
            self.publicKey = publicKey
            self.ip = ip
            self.port = port
            self.directEndpoints = directEndpoints
            self.directEndpointsSignature = directEndpointsSignature
            self.relayHint = relayHint
        }

        /// Verifies the peer-authenticated reachability advertisement carried
        /// alongside this endpoint using the pinned Curve25519 keys.
        func verifiedReachabilityHint(
            localKey: Curve25519.KeyAgreement.PrivateKey,
            pinnedPeerKey: Curve25519.KeyAgreement.PublicKey,
            now: Date = Date()
        ) throws -> SignedReachabilityHint {
            try SignedReachabilityHint.verifyFromSignaling(
                peerPublicKey: publicKey,
                directEndpoints: directEndpoints,
                signature: directEndpointsSignature,
                relayHint: relayHint,
                localKey: localKey,
                pinnedPeerKey: pinnedPeerKey,
                now: now
            )
        }
    }

    enum SignalPushMessage: Equatable, Sendable {
        case peer(PeerEndpoint)
        case registered(waiting: Bool)
        case watching(waiting: Bool)
        case error(code: Int, message: String)
    }

    enum SignalingError: Error, Equatable, LocalizedError {
        case badURL
        case http(Int)
        case decode
        case pairFull
        case invalidRequest
        case messageTooLarge
        case webSocketFailed

        var errorDescription: String? {
            switch self {
            case .badURL: return "Use an HTTPS rendezvous URL."
            case .http(let code): return "Rendezvous server returned HTTP \(code)."
            case .decode: return "Could not parse the rendezvous response."
            case .pairFull: return "This pairing token already has two devices."
            case .invalidRequest: return "Invalid rendezvous signaling parameters."
            case .messageTooLarge: return "Signaling message exceeded size limit."
            case .webSocketFailed: return "Rendezvous signaling WebSocket connection failed."
            }
        }
    }

    private struct SignalBody: Encodable {
        let token: String
        let publicKey: String
        let port: UInt16?
        let directEndpoints: [String]?
        let directEndpointsSignature: String?
        let relayHint: String?
        let waitMs: Int?
    }

    private struct SignalWSOutgoingMessage: Encodable {
        let type: String
        let publicKey: String
        let port: UInt16?
        let directEndpoints: [String]?
        let directEndpointsSignature: String?
        let relayHint: String?
    }

    private static let productionURL = URL(string: "https://rendezvous.blau.app")!

    let baseURL: URL
    private let session: URLSession

    init(
        baseURL: URL = productionURL,
        session: URLSession = .shared,
        allowInsecureLocalhost: Bool = false
    ) throws {
        guard Self.isAllowed(baseURL, allowInsecureLocalhost: allowInsecureLocalhost) else {
            throw SignalingError.badURL
        }
        self.baseURL = baseURL
        self.session = session
    }

    init(
        baseURLString: String?,
        session: URLSession = .shared,
        allowInsecureLocalhost: Bool = false
    ) throws {
        let trimmed = baseURLString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmed.isEmpty || URL(string: trimmed) != nil else { throw SignalingError.badURL }
        try self.init(
            baseURL: trimmed.isEmpty ? Self.productionURL : URL(string: trimmed)!,
            session: session,
            allowInsecureLocalhost: allowInsecureLocalhost
        )
    }

    func register(
        token: String,
        publicKeyBase64: String,
        port: UInt16,
        directEndpoints: [String]? = nil,
        directEndpointsSignature: String? = nil,
        relayHint: String? = nil,
        waitMs: Int? = nil
    ) async throws -> PeerEndpoint? {
        try Self.validateOptionalWaitMs(waitMs)
        try Self.validateOptionalHints(
            directEndpoints: directEndpoints,
            signature: directEndpointsSignature,
            relayHint: relayHint
        )
        let request = try makeRequest(
            path: "register",
            body: SignalBody(
                token: token,
                publicKey: publicKeyBase64,
                port: port,
                directEndpoints: directEndpoints,
                directEndpointsSignature: directEndpointsSignature,
                relayHint: relayHint,
                waitMs: waitMs
            )
        )
        return try await perform(request, pairCanBeFull: true)
    }

    func getPeer(
        token: String,
        publicKeyBase64: String,
        waitMs: Int? = nil
    ) async throws -> PeerEndpoint? {
        try Self.validateOptionalWaitMs(waitMs)
        let request = try makeRequest(
            path: "get-peer",
            body: SignalBody(
                token: token,
                publicKey: publicKeyBase64,
                port: nil,
                directEndpoints: nil,
                directEndpointsSignature: nil,
                relayHint: nil,
                waitMs: waitMs
            )
        )
        return try await perform(request, pairCanBeFull: false)
    }

    func waitForPeer(
        token: String,
        publicKeyBase64: String,
        pollInterval: Duration = .seconds(1),
        timeout: Duration = .seconds(30)
    ) async throws -> PeerEndpoint {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let remainingMs = Self.milliseconds(ContinuousClock.now.duration(to: deadline))
            let longPollMs = remainingMs > 0 ? min(Self.maxWaitMs, remainingMs) : nil
            if let peer = try await getPeer(
                token: token,
                publicKeyBase64: publicKeyBase64,
                waitMs: longPollMs
            ) {
                return peer
            }
            if ContinuousClock.now >= deadline { break }
            let remainingAfter = ContinuousClock.now.duration(to: deadline)
            try await Task.sleep(for: min(pollInterval, remainingAfter))
        }
        throw SignalingError.http(408)
    }

    // MARK: - Push WebSocket (/signal/ws)

    /// Builds the `/signal/ws` WebSocket URL (`wss://` or localhost `ws://`),
    /// never placing tokens or public keys in the URL.
    func signalWebSocketURL() throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased()
        else {
            throw SignalingError.badURL
        }
        switch scheme {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        default: throw SignalingError.badURL
        }
        components.path = "/signal/ws"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { throw SignalingError.badURL }
        return url
    }

    /// Builds the `/signal/ws` upgrade request with the pairing token strictly in
    /// the `Authorization` header (never in URL query parameters).
    func makeSignalWebSocketRequest(
        token: String,
        publicKeyBase64: String? = nil,
        port: UInt16? = nil
    ) throws -> URLRequest {
        guard SecurePairingStore.isValidIdentifier(token) else {
            throw SignalingError.invalidRequest
        }
        if let publicKeyBase64, DeviceIdentity.parsePeerPublicKey(publicKeyBase64) == nil {
            throw SignalingError.invalidRequest
        }
        if let port, port == 0 {
            throw SignalingError.invalidRequest
        }
        var request = URLRequest(url: try signalWebSocketURL())
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let publicKeyBase64 {
            request.setValue(publicKeyBase64, forHTTPHeaderField: "X-Signal-Public-Key")
        }
        if let port {
            request.setValue(String(port), forHTTPHeaderField: "X-Signal-Port")
        }
        return request
    }

    static func encodeSignalRegisterMessage(
        publicKeyBase64: String,
        port: UInt16?,
        directEndpoints: [String]? = nil,
        signature: String? = nil,
        relayHint: String? = nil
    ) throws -> String {
        guard DeviceIdentity.parsePeerPublicKey(publicKeyBase64) != nil else {
            throw SignalingError.invalidRequest
        }
        try validateOptionalHints(
            directEndpoints: directEndpoints,
            signature: signature,
            relayHint: relayHint
        )
        let message: SignalWSOutgoingMessage
        if let port {
            guard port > 0 else { throw SignalingError.invalidRequest }
            message = SignalWSOutgoingMessage(
                type: "register",
                publicKey: publicKeyBase64,
                port: port,
                directEndpoints: directEndpoints,
                directEndpointsSignature: signature,
                relayHint: relayHint
            )
        } else {
            message = SignalWSOutgoingMessage(
                type: "watch",
                publicKey: publicKeyBase64,
                port: nil,
                directEndpoints: nil,
                directEndpointsSignature: nil,
                relayHint: nil
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(message)
        guard data.count <= maxSignalOutgoingMessageBytes,
              let text = String(data: data, encoding: .utf8)
        else {
            throw SignalingError.messageTooLarge
        }
        return text
    }

    /// Parses a server push frame from `/signal/ws`, enforcing the 8 KiB ceiling
    /// before JSON decoding.
    static func decodeSignalPushMessage(_ text: String) throws -> SignalPushMessage {
        let data = Data(text.utf8)
        guard !data.isEmpty else { throw SignalingError.decode }
        guard data.count <= maxSignalWebSocketMessageBytes else {
            throw SignalingError.messageTooLarge
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else {
            throw SignalingError.decode
        }
        switch type {
        case "peer":
            guard let peerObject = object["peer"] as? [String: Any],
                  let peer = parsePeerObject(peerObject)
            else {
                throw SignalingError.decode
            }
            return .peer(peer)
        case "registered":
            return .registered(waiting: object["waiting"] as? Bool ?? true)
        case "watching":
            return .watching(waiting: object["waiting"] as? Bool ?? true)
        case "error":
            let code = (object["code"] as? Int) ?? 400
            let message = (object["error"] as? String) ?? "signaling error"
            return .error(code: code, message: message)
        default:
            throw SignalingError.decode
        }
    }

    /// Connects to `/signal/ws` for instant 1-RTT push peer discovery, falling back
    /// cleanly to `waitMs` long-polling if the WebSocket upgrade or transport fails.
    func connectSignalWebSocket(
        token: String,
        publicKeyBase64: String,
        port: UInt16? = nil,
        directEndpoints: [String]? = nil,
        signature: String? = nil,
        relayHint: String? = nil,
        timeout: Duration = .seconds(25)
    ) async throws -> PeerEndpoint {
        try Self.validateOptionalHints(
            directEndpoints: directEndpoints,
            signature: signature,
            relayHint: relayHint
        )
        let wsRequest = try makeSignalWebSocketRequest(token: token)
        let registerPayload = try Self.encodeSignalRegisterMessage(
            publicKeyBase64: publicKeyBase64,
            port: port,
            directEndpoints: directEndpoints,
            signature: signature,
            relayHint: relayHint
        )
        let deadline = ContinuousClock.now.advanced(by: timeout)

        do {
            return try await receivePeerOverWebSocket(
                request: wsRequest,
                registerPayload: registerPayload,
                timeout: timeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch SignalingError.pairFull {
            throw SignalingError.pairFull
        } catch SignalingError.http(let code) where code == 400 || code == 401 || code == 403 || code == 409 {
            throw SignalingError.http(code)
        } catch {
            // Fall back cleanly to 1-RTT long-poll `waitMs` when WebSocket upgrade/transport fails.
            let remainingMs = Self.milliseconds(ContinuousClock.now.duration(to: deadline))
            guard remainingMs > 0 else { throw SignalingError.http(408) }
            let waitMs = min(Self.maxWaitMs, remainingMs)
            if let port {
                if let peer = try await register(
                    token: token,
                    publicKeyBase64: publicKeyBase64,
                    port: port,
                    directEndpoints: directEndpoints,
                    directEndpointsSignature: signature,
                    relayHint: relayHint,
                    waitMs: waitMs
                ) {
                    return peer
                }
            } else if let peer = try await getPeer(
                token: token,
                publicKeyBase64: publicKeyBase64,
                waitMs: waitMs
            ) {
                return peer
            }
            let remainingDuration = ContinuousClock.now.duration(to: deadline)
            guard remainingDuration > .zero else { throw SignalingError.http(408) }
            return try await waitForPeer(
                token: token,
                publicKeyBase64: publicKeyBase64,
                timeout: remainingDuration
            )
        }
    }

    private func receivePeerOverWebSocket(
        request: URLRequest,
        registerPayload: String,
        timeout: Duration
    ) async throws -> PeerEndpoint {
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = Self.maxSignalWebSocketMessageBytes
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        return try await withThrowingTaskGroup(of: PeerEndpoint.self) { group in
            group.addTask {
                try await task.send(.string(registerPayload))
                while true {
                    try Task.checkCancellation()
                    let frame = try await task.receive()
                    let text: String
                    switch frame {
                    case .string(let value):
                        text = value
                    case .data(let raw):
                        guard raw.count <= Self.maxSignalWebSocketMessageBytes,
                              let decoded = String(data: raw, encoding: .utf8)
                        else {
                            throw SignalingError.messageTooLarge
                        }
                        text = decoded
                    @unknown default:
                        throw SignalingError.webSocketFailed
                    }

                    switch try Self.decodeSignalPushMessage(text) {
                    case .peer(let endpoint):
                        return endpoint
                    case .registered, .watching:
                        continue
                    case .error(let code, _):
                        if code == 409 { throw SignalingError.pairFull }
                        throw SignalingError.http(code)
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw SignalingError.http(408)
            }
            guard let peer = try await group.next() else {
                throw SignalingError.webSocketFailed
            }
            group.cancelAll()
            return peer
        }
    }

    // MARK: - Helpers

    private func makeRequest(path: String, body: SignalBody) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func perform(_ request: URLRequest, pairCanBeFull: Bool) async throws -> PeerEndpoint? {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SignalingError.decode }
        if http.statusCode == 204 { return nil }
        if pairCanBeFull && http.statusCode == 409 { throw SignalingError.pairFull }
        guard (200..<300).contains(http.statusCode) else {
            throw SignalingError.http(http.statusCode)
        }
        guard let peer = Self.parsePeer(data) else { throw SignalingError.decode }
        return peer
    }

    private static func validateOptionalWaitMs(_ waitMs: Int?) throws {
        guard let waitMs else { return }
        guard (0...maxWaitMs).contains(waitMs) else {
            throw SignalingError.invalidRequest
        }
    }

    private static func validateOptionalHints(
        directEndpoints: [String]?,
        signature: String?,
        relayHint: String?
    ) throws {
        if let directEndpoints {
            guard directEndpoints.count <= maxDirectEndpoints else {
                throw SignalingError.invalidRequest
            }
            for endpoint in directEndpoints {
                guard !endpoint.isEmpty,
                      endpoint.utf8.count <= SignedReachabilityHint.maxEndpointLength,
                      endpoint.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E })
                else {
                    throw SignalingError.invalidRequest
                }
            }
        }
        if let signature {
            guard !signature.isEmpty,
                  signature.utf8.count <= 256,
                  signature.unicodeScalars.allSatisfy({ scalar in
                      let v = scalar.value
                      return (48...57).contains(v)
                          || (65...90).contains(v)
                          || (97...122).contains(v)
                          || v == 43
                          || v == 47
                          || v == 95
                          || v == 45
                          || v == 61
                  })
            else {
                throw SignalingError.invalidRequest
            }
        }
        if let relayHint {
            guard !relayHint.isEmpty,
                  relayHint.utf8.count <= SignedReachabilityHint.maxRelayRoomHintLength,
                  relayHint.unicodeScalars.allSatisfy({ scalar in
                      let v = scalar.value
                      return (48...57).contains(v)
                          || (65...90).contains(v)
                          || (97...122).contains(v)
                          || v == 95
                          || v == 46
                          || v == 58
                          || v == 47
                          || v == 45
                  })
            else {
                throw SignalingError.invalidRequest
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let total = Double(seconds) * 1_000 + Double(attoseconds) / 1e15
        guard total > 0 else { return 0 }
        return Int(min(total, Double(Int.max)))
    }

    private static func isAllowed(_ url: URL, allowInsecureLocalhost: Bool) -> Bool {
        guard url.user == nil,
              url.password == nil,
              url.query == nil,
              url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased()
        else { return false }
        if scheme == "https" { return true }
        let localHosts = ["localhost", "127.0.0.1", "::1"]
        return allowInsecureLocalhost && scheme == "http" && localHosts.contains(host)
    }

    static func parsePeer(_ data: Data) -> PeerEndpoint? {
        guard !data.isEmpty,
              data.count <= maxSignalWebSocketMessageBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return parsePeerObject(object)
    }

    private static func parsePeerObject(_ object: [String: Any]) -> PeerEndpoint? {
        guard let publicKey = object["publicKey"] as? String,
              DeviceIdentity.parsePeerPublicKey(publicKey) != nil,
              let ip = object["ip"] as? String,
              !ip.isEmpty
        else { return nil }
        let portValue: UInt16?
        if let port = object["port"] as? Int {
            portValue = UInt16(exactly: port)
        } else if let port = object["port"] as? Double {
            portValue = UInt16(exactly: port)
        } else {
            portValue = nil
        }
        guard let port = portValue else { return nil }

        var directEndpoints: [String] = []
        if let rawEndpoints = object["directEndpoints"] {
            guard let list = rawEndpoints as? [String],
                  list.count <= maxDirectEndpoints,
                  list.allSatisfy({ !$0.isEmpty && $0.utf8.count <= SignedReachabilityHint.maxEndpointLength })
            else { return nil }
            directEndpoints = list
        }

        var signature: String?
        if let rawSig = object["directEndpointsSignature"] {
            guard let sig = rawSig as? String, !sig.isEmpty, sig.utf8.count <= 256 else {
                return nil
            }
            signature = sig
        }

        var relayHint: String?
        if let rawHint = object["relayHint"] {
            guard let hint = rawHint as? String,
                  !hint.isEmpty,
                  hint.utf8.count <= SignedReachabilityHint.maxRelayRoomHintLength
            else { return nil }
            relayHint = hint
        }

        return PeerEndpoint(
            publicKey: publicKey,
            ip: ip,
            port: port,
            directEndpoints: directEndpoints,
            directEndpointsSignature: signature,
            relayHint: relayHint
        )
    }
}
