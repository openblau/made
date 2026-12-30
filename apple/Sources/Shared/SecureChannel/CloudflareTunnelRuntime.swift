import Foundation
import os
#if os(macOS)
import Darwin
#endif

private let tunnelLog = Logger(subsystem: "app.blau.securechannel", category: "CloudflareTunnel")

/// Edge transport protocol used by `cloudflared` between the host and Cloudflare's edge.
enum CloudflareTunnelProtocol: String, Codable, Equatable, Hashable, Sendable {
    case quic
    case http2
}

enum CloudflareTunnelError: Error, Equatable, LocalizedError, Sendable {
    case invalidOriginURL(String)
    case invalidExecutablePath
    case invalidTunnelToken
    case unsupportedPlatform
    case launchFailed(String)
    case readinessTimedOut(protocolUsed: CloudflareTunnelProtocol)
    case udpBlocked
    case tunnelRejected(String)
    case invalidMetricsAddress

    var errorDescription: String? {
        switch self {
        case .invalidOriginURL(let reason):
            return "Invalid Cloudflare Tunnel origin URL: \(reason)"
        case .invalidExecutablePath:
            return "Invalid cloudflared executable path."
        case .invalidTunnelToken:
            return "Invalid Cloudflare Tunnel connector token."
        case .unsupportedPlatform:
            return "Cloudflare Tunnel process supervision is only supported on macOS."
        case .launchFailed(let reason):
            return "Failed to launch cloudflared: \(reason)"
        case .readinessTimedOut(let proto):
            return "cloudflared did not reach /ready using \(proto.rawValue)."
        case .udpBlocked:
            return "cloudflared QUIC transport failed (UDP appears blocked)."
        case .tunnelRejected(let detail):
            return "Cloudflare edge rejected the tunnel: \(detail)"
        case .invalidMetricsAddress:
            return "cloudflared reported an invalid or non-loopback metrics address."
        }
    }
}

/// Fail-closed ingress URL validation: `cloudflared` may ONLY proxy to a strict
/// local loopback listener (`http://127.0.0.1:<port>` or `http://[::1]:<port>`).
/// Hostnames (including `localhost`), wildcard addresses (`0.0.0.0`, `::`), LAN/public
/// IPs, credentials, queries, fragments, and non-root paths are rejected.
enum CloudflareTunnelIngressValidator {
    static func validateLoopbackOrigin(_ rawString: String) throws -> URL {
        guard !rawString.isEmpty,
              rawString.utf8.count <= 256,
              rawString.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }),
              !rawString.contains("@"),
              !rawString.contains("?"),
              !rawString.contains("#"),
              let url = URL(string: rawString)
        else {
            throw CloudflareTunnelError.invalidOriginURL("malformed URL")
        }
        return try validateLoopbackOrigin(url)
    }

    static func validateLoopbackOrigin(_ url: URL) throws -> URL {
        let raw = url.absoluteString
        guard !raw.isEmpty,
              raw.utf8.count <= 256,
              !raw.contains("@"),
              !raw.contains("?"),
              !raw.contains("#"),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            throw CloudflareTunnelError.invalidOriginURL("malformed URL components")
        }
        guard components.scheme?.lowercased() == "http" else {
            throw CloudflareTunnelError.invalidOriginURL("origin scheme must be http")
        }
        guard components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil
        else {
            throw CloudflareTunnelError.invalidOriginURL("credentials, query, and fragment are forbidden")
        }
        guard components.path.isEmpty || components.path == "/" else {
            throw CloudflareTunnelError.invalidOriginURL("origin path must be empty")
        }
        guard let port = components.port, (1...65_535).contains(port) else {
            throw CloudflareTunnelError.invalidOriginURL("origin port must be in 1...65535")
        }
        guard let host = components.host else {
            throw CloudflareTunnelError.invalidOriginURL("missing origin host")
        }
        let canonicalString: String
        switch host {
        case "127.0.0.1":
            canonicalString = "http://127.0.0.1:\(port)"
        case "::1", "[::1]":
            canonicalString = "http://[::1]:\(port)"
        default:
            throw CloudflareTunnelError.invalidOriginURL("host must be strictly 127.0.0.1 or [::1]")
        }
        guard let canonical = URL(string: canonicalString) else {
            throw CloudflareTunnelError.invalidOriginURL("failed to canonicalize origin URL")
        }
        return canonical
    }

    /// Validates an ephemeral loopback metrics host:port reported by `cloudflared`.
    static func validateLoopbackMetricsAddress(_ address: String) throws -> URL {
        guard !address.isEmpty, address.utf8.count <= 64 else {
            throw CloudflareTunnelError.invalidMetricsAddress
        }
        let origin = try validateLoopbackOrigin("http://\(address)")
        return origin.appendingPathComponent("ready")
    }
}

/// Parsed response from `cloudflared`'s loopback `/ready` metrics endpoint.
struct CloudflareTunnelReadyStatus: Equatable, Sendable {
    static let maxResponseBytes = 16 * 1_024

    let statusCode: Int
    let readyConnections: Int

    var isReady: Bool {
        statusCode == 200 && readyConnections > 0
    }

    private struct ReadyBody: Decodable {
        let readyConnections: Int
    }

    static func parse(statusCode: Int, body: Data) -> CloudflareTunnelReadyStatus? {
        guard (100...599).contains(statusCode),
              !body.isEmpty,
              body.count <= maxResponseBytes,
              let decoded = try? JSONDecoder().decode(ReadyBody.self, from: body),
              decoded.readyConnections >= 0
        else {
            return nil
        }
        return CloudflareTunnelReadyStatus(
            statusCode: statusCode,
            readyConnections: decoded.readyConnections
        )
    }

    /// Extracts the ephemeral loopback metrics address from `cloudflared` stderr/stdout logs.
    static func parseMetricsAddress(fromLogLine line: String) -> String? {
        guard let range = line.range(of: "Starting metrics server on ") else { return nil }
        let suffix = line[range.upperBound...]
        guard let metricsEnd = suffix.range(of: "/metrics") else { return nil }
        let candidate = String(suffix[..<metricsEnd.lowerBound])
        guard (try? CloudflareTunnelIngressValidator.validateLoopbackMetricsAddress(candidate)) != nil else {
            return nil
        }
        return candidate
    }

    /// Detects QUIC UDP-block / registration timeout failures emitted by `cloudflared`.
    static func isQUICFailureLogLine(_ line: String) -> Bool {
        let lowered = line.lowercased()
        if lowered.contains("timeout: no recent network activity")
            || lowered.contains("timeout: handshake did not complete in time") {
            return true
        }
        if lowered.contains("initial tunnel connection failed")
            && (lowered.contains("context deadline exceeded") || lowered.contains("rpc: connection closed")) {
            return true
        }
        if lowered.contains("failed to dial a quic connection")
            || lowered.contains("unable to establish connection with cloudflare edge") && lowered.contains("quic") {
            return true
        }
        return false
    }

    /// Detects permanent edge rejection of the tunnel token/record (not fixable by HTTP/2 fallback).
    static func isTunnelRejectedLogLine(_ line: String) -> Bool {
        let lowered = line.lowercased()
        if lowered.contains("/v1/bootstrap returned http 401") {
            return true
        }
        return lowered.contains("register tunnel error from server side")
            && (lowered.contains("unauthorized:")
                || lowered.contains("tunnel not found")
                || lowered.contains("invalid tunnel secret"))
    }
}

/// Persisted preference forcing HTTP/2 after a QUIC/UDP failure. Never renewed on reuse,
/// so the host automatically retries QUIC once the 24-hour TTL expires.
struct CloudflareTunnelHTTP2FallbackRecord: Codable, Equatable, Sendable {
    static let defaultTTL: TimeInterval = 24 * 60 * 60

    let fellBackAt: Date
    let reason: String

    func isActive(at now: Date, ttl: TimeInterval = Self.defaultTTL) -> Bool {
        guard ttl > 0 else { return false }
        let age = now.timeIntervalSince(fellBackAt)
        return age >= 0 && age < ttl
    }
}

protocol CloudflareTunnelPreferenceStoring: Sendable {
    func loadHTTP2Fallback() -> CloudflareTunnelHTTP2FallbackRecord?
    func saveHTTP2Fallback(_ record: CloudflareTunnelHTTP2FallbackRecord?)
}

final class InMemoryCloudflareTunnelPreferenceStore: CloudflareTunnelPreferenceStoring, @unchecked Sendable {
    private let storage = OSAllocatedUnfairLock<CloudflareTunnelHTTP2FallbackRecord?>(initialState: nil)

    init(initialRecord: CloudflareTunnelHTTP2FallbackRecord? = nil) {
        storage.withLock { $0 = initialRecord }
    }

    func loadHTTP2Fallback() -> CloudflareTunnelHTTP2FallbackRecord? {
        storage.withLock { $0 }
    }

    func saveHTTP2Fallback(_ record: CloudflareTunnelHTTP2FallbackRecord?) {
        storage.withLock { $0 = record }
    }
}

final class UserDefaultsCloudflareTunnelPreferenceStore: CloudflareTunnelPreferenceStoring, @unchecked Sendable {
    private static let storageKey = "app.blau.cloudflare-tunnel.http2-fallback.v1"
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = UserDefaultsCloudflareTunnelPreferenceStore.storageKey) {
        self.defaults = defaults
        self.key = key
    }

    func loadHTTP2Fallback() -> CloudflareTunnelHTTP2FallbackRecord? {
        guard let data = defaults.data(forKey: key), data.count <= 4 * 1_024 else {
            return nil
        }
        return try? JSONDecoder().decode(CloudflareTunnelHTTP2FallbackRecord.self, from: data)
    }

    func saveHTTP2Fallback(_ record: CloudflareTunnelHTTP2FallbackRecord?) {
        guard let record else {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: key)
        }
    }
}

/// Deterministic specification of the `cloudflared` subprocess invocation.
struct CloudflareTunnelLaunchSpec: Equatable, Sendable {
    let executablePath: String
    let arguments: [String]
    let environment: [String: String]
    let originURL: URL
    let transportProtocol: CloudflareTunnelProtocol
}

struct CloudflareTunnelConfiguration: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        /// Connector token is delivered via `TUNNEL_TOKEN` in child environment (never argv).
        case namedTunnel(token: String)
        /// Local ingress mode passing `--url <loopbackOrigin>`.
        case quickTunnel
    }

    static let defaultExecutablePath = "/opt/homebrew/bin/cloudflared"
    static let maxTokenBytes = 4 * 1_024

    let executablePath: String
    let originURL: URL
    let mode: Mode
    let preferredProtocol: CloudflareTunnelProtocol
    let readinessTimeout: Duration
    let initialReadinessBackoff: Duration
    let maxReadinessBackoff: Duration
    let http2FallbackTTL: TimeInterval
    let terminationGracePeriod: Duration

    init(
        executablePath: String = CloudflareTunnelConfiguration.defaultExecutablePath,
        originURL: URL,
        mode: Mode,
        preferredProtocol: CloudflareTunnelProtocol = .quic,
        readinessTimeout: Duration = .seconds(20),
        initialReadinessBackoff: Duration = .milliseconds(100),
        maxReadinessBackoff: Duration = .seconds(2),
        http2FallbackTTL: TimeInterval = CloudflareTunnelHTTP2FallbackRecord.defaultTTL,
        terminationGracePeriod: Duration = .seconds(5)
    ) {
        self.executablePath = executablePath
        self.originURL = originURL
        self.mode = mode
        self.preferredProtocol = preferredProtocol
        self.readinessTimeout = readinessTimeout
        self.initialReadinessBackoff = initialReadinessBackoff
        self.maxReadinessBackoff = maxReadinessBackoff
        self.http2FallbackTTL = http2FallbackTTL
        self.terminationGracePeriod = terminationGracePeriod
    }

    func buildLaunchSpec(
        transportProtocol: CloudflareTunnelProtocol,
        baseEnvironment: [String: String] = [:]
    ) throws -> CloudflareTunnelLaunchSpec {
        guard executablePath.hasPrefix("/"),
              executablePath.utf8.count <= 1_024,
              !executablePath.utf8.contains(0)
        else {
            throw CloudflareTunnelError.invalidExecutablePath
        }
        let validatedOrigin = try CloudflareTunnelIngressValidator.validateLoopbackOrigin(originURL)

        var arguments = [
            "tunnel",
            "--no-autoupdate",
            "--loglevel",
            "info",
            "--output",
            "default",
            "--metrics",
            "127.0.0.1:0",
            "--protocol",
            transportProtocol.rawValue,
        ]

        var environment = baseEnvironment
        environment["TUNNEL_POST_QUANTUM"] = "true"
        environment["GODEBUG"] = ""

        switch mode {
        case .namedTunnel(let rawToken):
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty,
                  token.utf8.count <= Self.maxTokenBytes,
                  token.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E })
            else {
                throw CloudflareTunnelError.invalidTunnelToken
            }
            arguments.append("run")
            environment["TUNNEL_TOKEN"] = token
        case .quickTunnel:
            arguments.append(contentsOf: ["--url", validatedOrigin.absoluteString])
            environment.removeValue(forKey: "TUNNEL_TOKEN")
        }

        return CloudflareTunnelLaunchSpec(
            executablePath: executablePath,
            arguments: arguments,
            environment: environment,
            originURL: validatedOrigin,
            transportProtocol: transportProtocol
        )
    }
}

protocol CloudflareTunnelReadinessProbing: Sendable {
    func probeReady(metricsAddress: String) async throws -> CloudflareTunnelReadyStatus
}

struct URLSessionCloudflareTunnelReadinessProbe: CloudflareTunnelReadinessProbing {
    private let session: URLSession
    private let requestTimeout: TimeInterval

    init(session: URLSession = .shared, requestTimeout: TimeInterval = 5) {
        self.session = session
        self.requestTimeout = max(0.5, requestTimeout)
    }

    func probeReady(metricsAddress: String) async throws -> CloudflareTunnelReadyStatus {
        let readyURL = try CloudflareTunnelIngressValidator.validateLoopbackMetricsAddress(metricsAddress)
        var request = URLRequest(url: readyURL)
        request.httpMethod = "GET"
        request.timeoutInterval = requestTimeout
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              let parsed = CloudflareTunnelReadyStatus.parse(statusCode: http.statusCode, body: data)
        else {
            throw CloudflareTunnelError.invalidMetricsAddress
        }
        return parsed
    }
}

protocol CloudflareTunnelProcessHandle: Sendable {
    var processIdentifier: Int32 { get }
    var isRunning: Bool { get }
    func waitForMetricsAddress(timeout: Duration) async throws -> String
    func checkFatalFailure() -> CloudflareTunnelError?
    func terminate(gracePeriod: Duration) async
    func terminateSynchronously()
}

protocol CloudflareTunnelProcessLaunching: Sendable {
    func launch(spec: CloudflareTunnelLaunchSpec) throws -> any CloudflareTunnelProcessHandle
}

#if os(macOS)
private final class MacOSCloudflareTunnelProcessHandle: CloudflareTunnelProcessHandle, @unchecked Sendable {
    private struct State {
        var lineBuffer = Data()
        var metricsAddress: String?
        var metricsWaiters: [CheckedContinuation<String, Error>] = []
        var fatalError: CloudflareTunnelError?
        var exited = false
    }

    private static let maxBufferedLineBytes = 16 * 1_024

    private let process: Process
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private let state = OSAllocatedUnfairLock(initialState: State())
    let processIdentifier: Int32

    var isRunning: Bool {
        process.isRunning
    }

    init(process: Process, stdoutPipe: Pipe, stderrPipe: Pipe) {
        self.process = process
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.processIdentifier = process.processIdentifier

        // Place child in its own process group when permitted so teardown kills any helpers too.
        if processIdentifier > 0 {
            _ = Darwin.setpgid(processIdentifier, processIdentifier)
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.consumeOutputChunk(chunk)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.consumeOutputChunk(chunk)
        }
        process.terminationHandler = { [weak self] proc in
            self?.handleTermination(status: proc.terminationStatus)
        }
    }

    deinit {
        terminateSynchronously()
    }

    func waitForMetricsAddress(timeout: Duration) async throws -> String {
        if let existing = state.withLock({ $0.metricsAddress }) {
            return existing
        }
        if let failure = state.withLock({ $0.fatalError }) {
            throw failure
        }

        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { continuation in
                    let immediate: Result<String, Error>? = self.state.withLock { current in
                        if let address = current.metricsAddress {
                            return .success(address)
                        }
                        if let failure = current.fatalError {
                            return .failure(failure)
                        }
                        if current.exited {
                            return .failure(CloudflareTunnelError.launchFailed("cloudflared exited before metrics server started"))
                        }
                        current.metricsWaiters.append(continuation)
                        return nil
                    }
                    if let immediate {
                        continuation.resume(with: immediate)
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw CloudflareTunnelError.readinessTimedOut(protocolUsed: .quic)
            }
            guard let address = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return address
        }
    }

    func checkFatalFailure() -> CloudflareTunnelError? {
        state.withLock { $0.fatalError }
    }

    func terminate(gracePeriod: Duration) async {
        stopPipeHandlers()
        let pid = processIdentifier
        guard pid > 0, process.isRunning else { return }

        signalProcessGroup(pid: pid, signal: SIGTERM)
        process.terminate()

        let deadline = ContinuousClock.now.advanced(by: gracePeriod)
        while process.isRunning && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        if process.isRunning {
            signalProcessGroup(pid: pid, signal: SIGKILL)
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    func terminateSynchronously() {
        stopPipeHandlers()
        let pid = processIdentifier
        guard pid > 0, process.isRunning else { return }
        signalProcessGroup(pid: pid, signal: SIGTERM)
        process.terminate()
        for _ in 0..<5 {
            if !process.isRunning { return }
            Darwin.usleep(10_000)
        }
        if process.isRunning {
            signalProcessGroup(pid: pid, signal: SIGKILL)
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    private func stopPipeHandlers() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
    }

    private func signalProcessGroup(pid: Int32, signal: Int32) {
        let pgid = Darwin.getpgid(pid)
        if pgid == pid {
            _ = Darwin.kill(-pgid, signal)
        }
        _ = Darwin.kill(pid, signal)
    }

    private func consumeOutputChunk(_ chunk: Data) {
        let outcome = state.withLock { current -> (address: String?, error: CloudflareTunnelError?, waiters: [CheckedContinuation<String, Error>]) in
            var resolvedAddress: String?
            var resolvedError: CloudflareTunnelError?
            var waitersToResume: [CheckedContinuation<String, Error>] = []

            current.lineBuffer.append(chunk)
            if current.lineBuffer.count > Self.maxBufferedLineBytes {
                current.lineBuffer.removeFirst(current.lineBuffer.count - Self.maxBufferedLineBytes)
            }
            while let newline = current.lineBuffer.firstIndex(of: 0x0A) {
                let lineData = current.lineBuffer[..<newline]
                current.lineBuffer.removeSubrange(...newline)
                let line = String(decoding: lineData, as: UTF8.self)
                if current.metricsAddress == nil,
                   let address = CloudflareTunnelReadyStatus.parseMetricsAddress(fromLogLine: line) {
                    current.metricsAddress = address
                    resolvedAddress = address
                    waitersToResume.append(contentsOf: current.metricsWaiters)
                    current.metricsWaiters.removeAll()
                }
                if CloudflareTunnelReadyStatus.isTunnelRejectedLogLine(line) {
                    let error = CloudflareTunnelError.tunnelRejected("edge rejected connector")
                    current.fatalError = error
                    resolvedError = error
                    waitersToResume.append(contentsOf: current.metricsWaiters)
                    current.metricsWaiters.removeAll()
                } else if current.fatalError == nil,
                          CloudflareTunnelReadyStatus.isQUICFailureLogLine(line) {
                    current.fatalError = .udpBlocked
                }
            }
            return (resolvedAddress, resolvedError, waitersToResume)
        }

        if let resolvedAddress = outcome.address {
            for waiter in outcome.waiters {
                waiter.resume(returning: resolvedAddress)
            }
        } else if let resolvedError = outcome.error {
            for waiter in outcome.waiters {
                waiter.resume(throwing: resolvedError)
            }
        }
    }

    private func handleTermination(status: Int32) {
        stopPipeHandlers()
        let (waiters, failure) = state.withLock { current -> ([CheckedContinuation<String, Error>], CloudflareTunnelError) in
            current.exited = true
            let error = current.fatalError ?? .launchFailed("cloudflared exited with status \(status)")
            current.fatalError = error
            let pending = current.metricsWaiters
            current.metricsWaiters.removeAll()
            return (pending, error)
        }
        for waiter in waiters {
            waiter.resume(throwing: failure)
        }
    }
}

struct MacOSCloudflareTunnelProcessLauncher: CloudflareTunnelProcessLaunching {
    func launch(spec: CloudflareTunnelLaunchSpec) throws -> any CloudflareTunnelProcessHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: spec.executablePath)
        process.arguments = spec.arguments
        process.environment = spec.environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw CloudflareTunnelError.launchFailed(error.localizedDescription)
        }
        return MacOSCloudflareTunnelProcessHandle(
            process: process,
            stdoutPipe: stdoutPipe,
            stderrPipe: stderrPipe
        )
    }
}
#endif

/// Host-side `cloudflared` supervisor actor. Enforces loopback-only ingress,
/// post-quantum edge TLS (`TUNNEL_POST_QUANTUM=true`), bounded `/ready` polling
/// with exponential backoff, automatic QUIC -> HTTP/2 fallback persisted with
/// a 24-hour TTL, and clean process-group teardown on `stop()` / `deinit`.
actor CloudflareTunnelRuntime {
    enum State: Equatable, Sendable {
        case stopped
        case starting(protocolUsed: CloudflareTunnelProtocol)
        case ready(protocolUsed: CloudflareTunnelProtocol, metricsAddress: String, readyConnections: Int)
        case failed(String)
    }

    struct StartResult: Equatable, Sendable {
        let protocolUsed: CloudflareTunnelProtocol
        let metricsAddress: String
        let readyConnections: Int
        let fellBackToHTTP2: Bool
    }

    private final class ActiveHandleBox: @unchecked Sendable {
        private let handle = OSAllocatedUnfairLock<(any CloudflareTunnelProcessHandle)?>(initialState: nil)

        func set(_ newHandle: (any CloudflareTunnelProcessHandle)?) {
            handle.withLock { $0 = newHandle }
        }

        func take() -> (any CloudflareTunnelProcessHandle)? {
            handle.withLock { current in
                let existing = current
                current = nil
                return existing
            }
        }

        func terminateOnDeinit() {
            take()?.terminateSynchronously()
        }
    }

    let configuration: CloudflareTunnelConfiguration
    private let preferenceStore: any CloudflareTunnelPreferenceStoring
    private let readinessProbe: any CloudflareTunnelReadinessProbing
    private let launcher: (any CloudflareTunnelProcessLaunching)?
    private let baseEnvironment: [String: String]
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let activeHandleBox = ActiveHandleBox()
    private(set) var state: State = .stopped
    private var activeProcess: (any CloudflareTunnelProcessHandle)?

    init(
        configuration: CloudflareTunnelConfiguration,
        preferenceStore: any CloudflareTunnelPreferenceStoring = UserDefaultsCloudflareTunnelPreferenceStore(),
        readinessProbe: any CloudflareTunnelReadinessProbing = URLSessionCloudflareTunnelReadinessProbe(),
        launcher: (any CloudflareTunnelProcessLaunching)? = nil,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        }
    ) {
        self.configuration = configuration
        self.preferenceStore = preferenceStore
        self.readinessProbe = readinessProbe
        #if os(macOS)
        self.launcher = launcher ?? MacOSCloudflareTunnelProcessLauncher()
        #else
        self.launcher = launcher
        #endif
        self.baseEnvironment = baseEnvironment
        self.now = now
        self.sleep = sleep
    }

    deinit {
        activeHandleBox.terminateOnDeinit()
    }

    /// Resolves which protocol should be attempted next, honoring any active 24h
    /// HTTP/2 fallback preference and clearing expired fallback entries so QUIC
    /// is retried after the TTL expires.
    func activeTransportProtocol() -> CloudflareTunnelProtocol {
        if let record = preferenceStore.loadHTTP2Fallback() {
            if record.isActive(at: now(), ttl: configuration.http2FallbackTTL) {
                return .http2
            }
            preferenceStore.saveHTTP2Fallback(nil)
        }
        return configuration.preferredProtocol
    }

    func buildNextLaunchSpec() throws -> CloudflareTunnelLaunchSpec {
        try configuration.buildLaunchSpec(
            transportProtocol: activeTransportProtocol(),
            baseEnvironment: baseEnvironment
        )
    }

    func start() async throws -> StartResult {
        _ = try CloudflareTunnelIngressValidator.validateLoopbackOrigin(configuration.originURL)
        guard let launcher else {
            state = .failed(CloudflareTunnelError.unsupportedPlatform.localizedDescription)
            throw CloudflareTunnelError.unsupportedPlatform
        }

        await stop()

        let initialProtocol = activeTransportProtocol()
        do {
            let outcome = try await startAttempt(
                transportProtocol: initialProtocol,
                launcher: launcher
            )
            return StartResult(
                protocolUsed: initialProtocol,
                metricsAddress: outcome.metricsAddress,
                readyConnections: outcome.readyConnections,
                fellBackToHTTP2: false
            )
        } catch let error as CloudflareTunnelError where initialProtocol == .quic && shouldFallbackToHTTP2(for: error) {
            tunnelLog.notice("QUIC tunnel startup failed (\(error.localizedDescription, privacy: .public)); falling back to HTTP/2 for 24h")
            await stop()
            let fallbackRecord = CloudflareTunnelHTTP2FallbackRecord(
                fellBackAt: now(),
                reason: error.localizedDescription
            )
            preferenceStore.saveHTTP2Fallback(fallbackRecord)

            do {
                let outcome = try await startAttempt(
                    transportProtocol: .http2,
                    launcher: launcher
                )
                return StartResult(
                    protocolUsed: .http2,
                    metricsAddress: outcome.metricsAddress,
                    readyConnections: outcome.readyConnections,
                    fellBackToHTTP2: true
                )
            } catch {
                // Roll back the persisted preference when HTTP/2 also fails to start
                // (e.g. host is offline) so QUIC is tried first when network returns.
                preferenceStore.saveHTTP2Fallback(nil)
                await stop()
                state = .failed(error.localizedDescription)
                throw error
            }
        } catch {
            await stop()
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    func stop() async {
        let handle = activeProcess ?? activeHandleBox.take()
        activeProcess = nil
        activeHandleBox.set(nil)
        if let handle {
            await handle.terminate(gracePeriod: configuration.terminationGracePeriod)
        }
        state = .stopped
    }

    private func shouldFallbackToHTTP2(for error: CloudflareTunnelError) -> Bool {
        switch error {
        case .readinessTimedOut(.quic), .udpBlocked:
            return true
        default:
            return false
        }
    }

    private func startAttempt(
        transportProtocol: CloudflareTunnelProtocol,
        launcher: any CloudflareTunnelProcessLaunching
    ) async throws -> (metricsAddress: String, readyConnections: Int) {
        state = .starting(protocolUsed: transportProtocol)
        let spec = try configuration.buildLaunchSpec(
            transportProtocol: transportProtocol,
            baseEnvironment: baseEnvironment
        )
        let handle = try launcher.launch(spec: spec)
        activeProcess = handle
        activeHandleBox.set(handle)

        let metricsAddress: String
        do {
            metricsAddress = try await handle.waitForMetricsAddress(timeout: configuration.readinessTimeout)
        } catch CloudflareTunnelError.readinessTimedOut {
            throw CloudflareTunnelError.readinessTimedOut(protocolUsed: transportProtocol)
        }
        _ = try CloudflareTunnelIngressValidator.validateLoopbackMetricsAddress(metricsAddress)

        let status = try await pollReadiness(
            handle: handle,
            metricsAddress: metricsAddress,
            transportProtocol: transportProtocol
        )
        state = .ready(
            protocolUsed: transportProtocol,
            metricsAddress: metricsAddress,
            readyConnections: status.readyConnections
        )
        return (metricsAddress, status.readyConnections)
    }

    private func pollReadiness(
        handle: any CloudflareTunnelProcessHandle,
        metricsAddress: String,
        transportProtocol: CloudflareTunnelProtocol
    ) async throws -> CloudflareTunnelReadyStatus {
        let timeoutSeconds = durationSeconds(configuration.readinessTimeout)
        let deadline = now().addingTimeInterval(max(0.01, timeoutSeconds))
        var backoff = maxDuration(configuration.initialReadinessBackoff, .milliseconds(1))
        let maxBackoff = maxDuration(configuration.maxReadinessBackoff, backoff)

        while true {
            try Task.checkCancellation()
            if let fatal = handle.checkFatalFailure() {
                throw fatal
            }
            if !handle.isRunning {
                throw handle.checkFatalFailure()
                    ?? CloudflareTunnelError.readinessTimedOut(protocolUsed: transportProtocol)
            }
            if let status = try? await readinessProbe.probeReady(metricsAddress: metricsAddress),
               status.isReady {
                return status
            }
            let remaining = deadline.timeIntervalSince(now())
            if remaining <= 0 {
                throw CloudflareTunnelError.readinessTimedOut(protocolUsed: transportProtocol)
            }
            let sleepDuration = minDuration(backoff, .seconds(remaining))
            try await sleep(sleepDuration)
            backoff = minDuration(doubleDuration(backoff), maxBackoff)
        }
    }

    private func durationSeconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }

    private func doubleDuration(_ duration: Duration) -> Duration {
        let doubled = durationSeconds(duration) * 2
        return .seconds(doubled)
    }

    private func minDuration(_ lhs: Duration, _ rhs: Duration) -> Duration {
        lhs < rhs ? lhs : rhs
    }

    private func maxDuration(_ lhs: Duration, _ rhs: Duration) -> Duration {
        lhs > rhs ? lhs : rhs
    }
}
