import Foundation

/// Deterministic route identity derived from `NWPath`'s `DroneTransportRouteSnapshot`
/// (`DRONE-REX-01`). Same-route transient reconnects preserve cached benchmark
/// classifications while path switches (e.g. Wi-Fi <-> Tailscale, direct <-> DERP,
/// constrained/expensive shifts) cleanly separate cache keys.
struct DroneRouteFingerprint: Codable, Equatable, Hashable, Sendable {
    let interfaceType: DroneRouteInterfaceType
    let interfaceName: String?
    let isConstrained: Bool
    let isExpensive: Bool
    let usedPeerToPeer: Bool
    let remoteIPFamily: DroneIPFamily
    let tailscalePathKind: DroneTailscalePathKind?
    let tailscaleRelayCode: String?

    static let unknown = DroneRouteFingerprint(
        interfaceType: .unknown,
        interfaceName: nil,
        isConstrained: false,
        isExpensive: false,
        usedPeerToPeer: false,
        remoteIPFamily: .unknown,
        tailscalePathKind: nil,
        tailscaleRelayCode: nil
    )

    init(
        interfaceType: DroneRouteInterfaceType,
        interfaceName: String? = nil,
        isConstrained: Bool = false,
        isExpensive: Bool = false,
        usedPeerToPeer: Bool = false,
        remoteIPFamily: DroneIPFamily = .unknown,
        tailscalePathKind: DroneTailscalePathKind? = nil,
        tailscaleRelayCode: String? = nil
    ) {
        self.interfaceType = interfaceType
        self.interfaceName = interfaceName.flatMap(DroneTransportRouteSnapshot.sanitizeInterfaceName)
        self.isConstrained = isConstrained
        self.isExpensive = isExpensive
        self.usedPeerToPeer = usedPeerToPeer
        self.remoteIPFamily = remoteIPFamily
        self.tailscalePathKind = tailscalePathKind
        self.tailscaleRelayCode = tailscaleRelayCode.flatMap(DroneTailscalePathHint.sanitizeRelayCode)
    }

    init(snapshot: DroneTransportRouteSnapshot) {
        self.init(
            interfaceType: snapshot.interfaceType,
            interfaceName: snapshot.interfaceName,
            isConstrained: snapshot.isConstrained,
            isExpensive: snapshot.isExpensive,
            usedPeerToPeer: snapshot.usedPeerToPeer,
            remoteIPFamily: snapshot.remoteIPFamily,
            tailscalePathKind: snapshot.tailscalePathHint?.kind,
            tailscaleRelayCode: snapshot.tailscalePathHint?.relayCode
        )
    }

    /// True when the route metadata itself signals metered/constrained/DERP
    /// transport where running an active bulk probe would waste bandwidth.
    var avoidsActiveBulkProbe: Bool {
        isConstrained || isExpensive || tailscalePathKind == .derp
    }
}

/// Passive EWMA RTT & transfer throughput tracker fed by keepalive echoes
/// (`DRONE-REX-07`) and real `DronePipeFlow` / `toolSync` / harvest transfers.
struct DronePassiveRTTTracker: Equatable, Sendable {
    static let defaultAlpha = 0.25
    static let maxAcceptableRTTMs = 60_000.0

    let alpha: Double
    private(set) var ewmaLatencyMs: Double?
    private(set) var minLatencyMs: Double?
    private(set) var sampleCount = 0
    private(set) var ewmaThroughputMbps: Double?
    private(set) var throughputSampleCount = 0
    private(set) var lastObservedAt: Date?

    init(alpha: Double = DronePassiveRTTTracker.defaultAlpha) {
        self.alpha = (alpha.isFinite && alpha > 0 && alpha <= 1) ? alpha : Self.defaultAlpha
    }

    var isDecisivelyNonLocal: Bool {
        guard let ewmaLatencyMs else { return false }
        return ewmaLatencyMs >= DroneLinkClassifier.localLatencyCeilingMs
    }

    @discardableResult
    mutating func recordRTT(_ rttMs: Double, at date: Date = Date()) -> Double? {
        guard rttMs.isFinite, rttMs >= 0, rttMs <= Self.maxAcceptableRTTMs else {
            return ewmaLatencyMs
        }
        if let existing = ewmaLatencyMs {
            ewmaLatencyMs = alpha * rttMs + (1.0 - alpha) * existing
        } else {
            ewmaLatencyMs = rttMs
        }
        minLatencyMs = min(minLatencyMs ?? rttMs, rttMs)
        sampleCount += 1
        lastObservedAt = date
        return ewmaLatencyMs
    }

    @discardableResult
    mutating func recordThroughput(_ throughputMbps: Double, at date: Date = Date()) -> Double? {
        guard throughputMbps.isFinite, throughputMbps > 0 else { return ewmaThroughputMbps }
        if let existing = ewmaThroughputMbps {
            ewmaThroughputMbps = alpha * throughputMbps + (1.0 - alpha) * existing
        } else {
            ewmaThroughputMbps = throughputMbps
        }
        throughputSampleCount += 1
        lastObservedAt = date
        return ewmaThroughputMbps
    }
}

/// Observable per-drone benchmark lifecycle state surfaced by `DroneStore`
/// (consumable by `DRONE-REX-21` diagnostics/UI).
enum DroneBenchmarkStatus: Equatable, Sendable {
    case idle
    case running(generation: UInt64, startedAt: Date)
    case completed(DroneThroughputBenchmarkResult)
    case cancelled
    case failed(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// Per-drone, route-keyed throughput benchmark cache (`(droneID, routeFingerprint)`)
/// with 24-hour TTL, passive keepalive EWMA RTT & real transfer throughput refinement,
/// and route-change isolation (never blindly wiping on same-route reconnects).
actor DroneBenchmarkCache {
    static let resultTTLSeconds: TimeInterval = DroneThroughputBenchmarker.resultTTLSeconds
    static let defaultMaxEntries = 128

    private struct CacheKey: Hashable {
        let droneId: String
        let route: DroneRouteFingerprint
    }

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    let ttlSeconds: TimeInterval
    let maxEntries: Int
    private let dateProvider: DroneThroughputBenchmarker.DateProvider
    private var entries: [CacheKey: DroneThroughputBenchmarkResult] = [:]
    private var activeRoutes: [String: DroneRouteFingerprint] = [:]
    private var passiveTrackers: [CacheKey: DronePassiveRTTTracker] = [:]

    init(
        ttlSeconds: TimeInterval = resultTTLSeconds,
        maxEntries: Int = defaultMaxEntries,
        dateProvider: @escaping DroneThroughputBenchmarker.DateProvider = Date.init
    ) {
        self.ttlSeconds = ttlSeconds.isFinite && ttlSeconds > 0 ? ttlSeconds : Self.resultTTLSeconds
        self.maxEntries = max(1, min(maxEntries, 1_024))
        self.dateProvider = dateProvider
    }

    /// Updates the active route fingerprint for `droneId` without wiping cached
    /// results when reconnecting over the same route. Returns `true` if the
    /// route fingerprint changed from the previous active route.
    @discardableResult
    func updateActiveRoute(
        _ route: DroneRouteFingerprint,
        for droneId: String
    ) -> Bool {
        let previous = activeRoutes[droneId]
        activeRoutes[droneId] = route
        guard let previous else { return false }
        return previous != route
    }

    @discardableResult
    func updateActiveRoute(
        _ route: DroneRouteFingerprint,
        for droneId: UUID
    ) -> Bool {
        updateActiveRoute(route, for: droneId.uuidString)
    }

    func activeRoute(for droneId: String) -> DroneRouteFingerprint {
        activeRoutes[droneId] ?? .unknown
    }

    func activeRoute(for droneId: UUID) -> DroneRouteFingerprint {
        activeRoute(for: droneId.uuidString)
    }

    /// Stores a validated benchmark result keyed by `(droneId, route)`,
    /// enforcing the 24-hour TTL ceiling.
    func store(
        _ result: DroneThroughputBenchmarkResult,
        for droneId: String,
        route: DroneRouteFingerprint? = nil,
        now: Date? = nil
    ) throws {
        try Self.validateDroneId(droneId)
        try result.validate()

        let effectiveRoute = resolveRoute(route, for: droneId, recordAsActive: route != nil)
        let key = CacheKey(droneId: droneId, route: effectiveRoute)
        let referenceNow = now ?? dateProvider()
        let maxExpiry = result.measuredAt.addingTimeInterval(ttlSeconds)
        let effectiveExpiry = min(result.expiresAt, maxExpiry)
        let normalized = DroneThroughputBenchmarkResult(
            latencyMs: result.latencyMs,
            throughputMbps: result.throughputMbps,
            linkClass: result.linkClass,
            measuredAt: result.measuredAt,
            expiresAt: effectiveExpiry
        )

        guard referenceNow < effectiveExpiry else {
            entries.removeValue(forKey: key)
            return
        }

        if entries[key] == nil && entries.count >= maxEntries {
            pruneExpired(now: referenceNow)
            if entries.count >= maxEntries, let oldestKey = oldestEntryKey() {
                entries.removeValue(forKey: oldestKey)
                passiveTrackers.removeValue(forKey: oldestKey)
            }
        }
        entries[key] = normalized
    }

    func store(
        _ result: DroneThroughputBenchmarkResult,
        for droneId: UUID,
        route: DroneRouteFingerprint? = nil,
        now: Date? = nil
    ) throws {
        try store(result, for: droneId.uuidString, route: route, now: now)
    }

    /// Continuously refines cached `(droneId, route)` link classification from
    /// passive keepalive EWMA RTT (`DRONE-REX-07`) and real transfer throughput
    /// (`DronePipeFlow`, `toolSync`, harvest).
    ///
    /// Synthesizes a valid non-expired classification immediately when passive
    /// EWMA RTT >= 5.0ms (decisively `.tailnet` / `.remote` -> `.zstd`) or when
    /// both RTT and real transfer throughput have been observed, while preserving
    /// `.zstd` fail-safe defaults until `.local` is actually proven.
    @discardableResult
    func recordPassiveObservation(
        for droneId: String,
        route: DroneRouteFingerprint? = nil,
        latencyMs: Double? = nil,
        throughputMbps: Double? = nil,
        now: Date? = nil
    ) -> DroneThroughputBenchmarkResult? {
        guard (try? Self.validateDroneId(droneId)) != nil else { return nil }
        let referenceNow = now ?? dateProvider()
        let effectiveRoute = resolveRoute(route, for: droneId, recordAsActive: route != nil)
        let key = CacheKey(droneId: droneId, route: effectiveRoute)

        var tracker = passiveTrackers[key] ?? DronePassiveRTTTracker()
        if let latencyMs {
            tracker.recordRTT(latencyMs, at: referenceNow)
        }
        if let throughputMbps {
            tracker.recordThroughput(throughputMbps, at: referenceNow)
        }
        passiveTrackers[key] = tracker

        let existing = validEntry(for: key, now: referenceNow)
        let effectiveLatency = tracker.ewmaLatencyMs ?? existing?.latencyMs
        let effectiveThroughput = tracker.ewmaThroughputMbps ?? existing?.throughputMbps

        guard let resolvedLatency = effectiveLatency else { return existing }

        let canClassify: Bool
        if resolvedLatency >= DroneLinkClassifier.localLatencyCeilingMs {
            // >= 5.0ms is decisively `.tailnet` or `.remote` regardless of throughput.
            canClassify = true
        } else if effectiveThroughput != nil {
            // Both RTT (<5ms) and measured throughput are known.
            canClassify = true
        } else {
            // Low RTT without throughput measurement yet: keep fail-safe nil so
            // `.zstd` stays default until active/transfer throughput proves `.local`.
            canClassify = false
        }

        guard canClassify else { return existing }
        let resolvedThroughput = effectiveThroughput ?? 0
        let refined = DroneThroughputBenchmarkResult(
            latencyMs: resolvedLatency,
            throughputMbps: resolvedThroughput,
            measuredAt: referenceNow,
            expiresAt: referenceNow.addingTimeInterval(ttlSeconds)
        )
        if entries[key] == nil && entries.count >= maxEntries {
            pruneExpired(now: referenceNow)
            if entries.count >= maxEntries, let oldestKey = oldestEntryKey() {
                entries.removeValue(forKey: oldestKey)
                passiveTrackers.removeValue(forKey: oldestKey)
            }
        }
        entries[key] = refined
        return refined
    }

    @discardableResult
    func recordPassiveObservation(
        for droneId: UUID,
        route: DroneRouteFingerprint? = nil,
        latencyMs: Double? = nil,
        throughputMbps: Double? = nil,
        now: Date? = nil
    ) -> DroneThroughputBenchmarkResult? {
        recordPassiveObservation(
            for: droneId.uuidString,
            route: route,
            latencyMs: latencyMs,
            throughputMbps: throughputMbps,
            now: now
        )
    }

    /// Direct EWMA RTT ingestion hook for keepalive round-trip echoes (`DRONE-REX-07`).
    @discardableResult
    func recordPassiveRTT(
        _ rttMs: Double,
        for droneId: String,
        route: DroneRouteFingerprint? = nil,
        now: Date? = nil
    ) -> DroneThroughputBenchmarkResult? {
        recordPassiveObservation(
            for: droneId,
            route: route,
            latencyMs: rttMs,
            throughputMbps: nil,
            now: now
        )
    }

    @discardableResult
    func recordPassiveRTT(
        _ rttMs: Double,
        for droneId: UUID,
        route: DroneRouteFingerprint? = nil,
        now: Date? = nil
    ) -> DroneThroughputBenchmarkResult? {
        recordPassiveRTT(rttMs, for: droneId.uuidString, route: route, now: now)
    }

    func passiveTracker(
        for droneId: String,
        route: DroneRouteFingerprint? = nil
    ) -> DronePassiveRTTTracker? {
        let effectiveRoute = route ?? activeRoutes[droneId] ?? .unknown
        return passiveTrackers[CacheKey(droneId: droneId, route: effectiveRoute)]
    }

    func passiveTracker(
        for droneId: UUID,
        route: DroneRouteFingerprint? = nil
    ) -> DronePassiveRTTTracker? {
        passiveTracker(for: droneId.uuidString, route: route)
    }

    func passiveRTTMs(
        for droneId: String,
        route: DroneRouteFingerprint? = nil
    ) -> Double? {
        passiveTracker(for: droneId, route: route)?.ewmaLatencyMs
    }

    func passiveRTTMs(
        for droneId: UUID,
        route: DroneRouteFingerprint? = nil
    ) -> Double? {
        passiveRTTMs(for: droneId.uuidString, route: route)
    }

    /// Returns the cached benchmark result for `(droneId, route)` if present and unexpired.
    func result(
        for droneId: String,
        route: DroneRouteFingerprint? = nil,
        now: Date? = nil
    ) -> DroneThroughputBenchmarkResult? {
        let referenceNow = now ?? dateProvider()
        let effectiveRoute = route ?? activeRoutes[droneId] ?? .unknown
        return validEntry(for: CacheKey(droneId: droneId, route: effectiveRoute), now: referenceNow)
    }

    func result(
        for droneId: UUID,
        route: DroneRouteFingerprint? = nil,
        now: Date? = nil
    ) -> DroneThroughputBenchmarkResult? {
        result(for: droneId.uuidString, route: route, now: now)
    }

    /// Explicitly expires cached benchmark entries for `droneId` (optionally scoped
    /// to a single `route`, or all routes for `droneId` when `route == nil`).
    func invalidateOnReconnect(droneId: String, route: DroneRouteFingerprint? = nil) {
        if let route {
            let key = CacheKey(droneId: droneId, route: route)
            entries.removeValue(forKey: key)
            passiveTrackers.removeValue(forKey: key)
            return
        }
        entries = entries.filter { $0.key.droneId != droneId }
        passiveTrackers = passiveTrackers.filter { $0.key.droneId != droneId }
        activeRoutes.removeValue(forKey: droneId)
    }

    func invalidateOnReconnect(droneId: UUID, route: DroneRouteFingerprint? = nil) {
        invalidateOnReconnect(droneId: droneId.uuidString, route: route)
    }

    func invalidateAll() {
        entries.removeAll()
        passiveTrackers.removeAll()
        activeRoutes.removeAll()
    }

    @discardableResult
    func pruneExpired(now: Date? = nil) -> Int {
        let referenceNow = now ?? dateProvider()
        let expiredKeys = entries.compactMap { key, entry -> CacheKey? in
            isExpired(entry, now: referenceNow) ? key : nil
        }
        for key in expiredKeys {
            entries.removeValue(forKey: key)
        }
        return expiredKeys.count
    }

    func validResults(now: Date? = nil) -> [String: DroneThroughputBenchmarkResult] {
        pruneExpired(now: now)
        var out: [String: DroneThroughputBenchmarkResult] = [:]
        for (key, value) in entries {
            let active = activeRoutes[key.droneId] ?? .unknown
            if key.route == active || out[key.droneId] == nil {
                out[key.droneId] = value
            }
        }
        return out
    }

    func count(now: Date? = nil) -> Int {
        pruneExpired(now: now)
        return entries.count
    }

    /// Best-effort bulk hydration (for example from `state/benchmark.json`),
    /// silently skipping invalid or already-expired entries.
    func load(_ snapshot: [String: DroneThroughputBenchmarkResult], now: Date? = nil) {
        let referenceNow = now ?? dateProvider()
        for droneId in snapshot.keys.sorted() {
            guard let result = snapshot[droneId] else { continue }
            try? store(result, for: droneId, now: referenceNow)
        }
    }

    /// Resolves git-bundle compression for `(droneId, route)` using the cached link
    /// classification, defaulting conservatively to `.zstd` when unmeasured or expired.
    func bundleCompression(
        for droneId: String,
        route: DroneRouteFingerprint? = nil,
        droneAdvertisedCompression: DroneBundleCompression? = nil,
        now: Date? = nil
    ) -> DroneBundleCompression {
        let referenceNow = now ?? dateProvider()
        return DroneLinkClassifier.bundleCompression(
            for: result(for: droneId, route: route, now: referenceNow),
            droneAdvertisedCompression: droneAdvertisedCompression,
            now: referenceNow
        )
    }

    func bundleCompression(
        for droneId: UUID,
        route: DroneRouteFingerprint? = nil,
        droneAdvertisedCompression: DroneBundleCompression? = nil,
        now: Date? = nil
    ) -> DroneBundleCompression {
        bundleCompression(
            for: droneId.uuidString,
            route: route,
            droneAdvertisedCompression: droneAdvertisedCompression,
            now: now
        )
    }

    /// Formats cached benchmark output for `drone doctor --bench`, or returns `nil`
    /// when `droneId` has no non-expired measurement on its active route.
    func formatDoctorOutput(
        for droneId: String,
        route: DroneRouteFingerprint? = nil,
        droneAdvertisedCompression: DroneBundleCompression? = nil,
        now: Date? = nil
    ) -> String? {
        guard let cached = result(for: droneId, route: route, now: now) else { return nil }
        return Self.formatDoctorOutput(
            for: cached,
            droneId: droneId,
            droneAdvertisedCompression: droneAdvertisedCompression
        )
    }

    func formatDoctorOutput(
        for droneId: UUID,
        route: DroneRouteFingerprint? = nil,
        droneAdvertisedCompression: DroneBundleCompression? = nil,
        now: Date? = nil
    ) -> String? {
        formatDoctorOutput(
            for: droneId.uuidString,
            route: route,
            droneAdvertisedCompression: droneAdvertisedCompression,
            now: now
        )
    }

    /// Formats a benchmark result for `drone doctor --bench` using the CLI's
    /// `key=value` convention (`latency_ms`, `throughput_mbps`, `link_class`, `bundle_compression`).
    nonisolated static func formatDoctorOutput(
        for result: DroneThroughputBenchmarkResult,
        droneId: String? = nil,
        droneAdvertisedCompression: DroneBundleCompression? = nil
    ) -> String {
        let compression = DroneLinkClassifier.bundleCompression(
            for: result.linkClass,
            droneAdvertisedCompression: droneAdvertisedCompression
        )
        var lines: [String] = []
        if let droneId {
            let sanitized = sanitizeLabel(droneId)
            if !sanitized.isEmpty {
                lines.append("drone=\(sanitized)")
            }
        }
        lines.append("latency_ms=\(formatDecimal(result.latencyMs))")
        lines.append("throughput_mbps=\(formatDecimal(result.throughputMbps))")
        lines.append("link_class=\(result.linkClass.rawValue)")
        lines.append("bundle_compression=\(compression.rawValue)")
        return lines.joined(separator: "\n")
    }

    private func resolveRoute(
        _ explicit: DroneRouteFingerprint?,
        for droneId: String,
        recordAsActive: Bool
    ) -> DroneRouteFingerprint {
        if let explicit {
            if recordAsActive {
                activeRoutes[droneId] = explicit
            }
            return explicit
        }
        return activeRoutes[droneId] ?? .unknown
    }

    private func validEntry(
        for key: CacheKey,
        now: Date
    ) -> DroneThroughputBenchmarkResult? {
        guard let entry = entries[key] else { return nil }
        if isExpired(entry, now: now) {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry
    }

    private func isExpired(_ result: DroneThroughputBenchmarkResult, now: Date) -> Bool {
        let maxExpiry = result.measuredAt.addingTimeInterval(ttlSeconds)
        let effectiveExpiry = min(result.expiresAt, maxExpiry)
        return now >= effectiveExpiry
    }

    private func oldestEntryKey() -> CacheKey? {
        entries.min { lhs, rhs in
            if lhs.value.measuredAt != rhs.value.measuredAt {
                return lhs.value.measuredAt < rhs.value.measuredAt
            }
            return lhs.key.droneId < rhs.key.droneId
        }?.key
    }

    private static func validateDroneId(_ droneId: String) throws {
        guard !droneId.isEmpty,
              droneId.utf8.count <= 253,
              !droneId.utf8.contains(0),
              !droneId.contains(where: { $0.isNewline })
        else { throw DroneProtocolError.invalidIdentifier }
    }

    private nonisolated static func formatDecimal(_ value: Double) -> String {
        let safeValue = value.isFinite && value >= 0 ? value : 0
        return String(format: "%.2f", locale: posixLocale, safeValue)
    }

    private nonisolated static func sanitizeLabel(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
    }
}
