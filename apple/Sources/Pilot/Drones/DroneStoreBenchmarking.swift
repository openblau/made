import Foundation

// MARK: - §6 Coalesced Cancellable Benchmarking, Route-Keyed Cache & Passive Refinement

extension DroneStore {
    final class ActiveBenchmarkRun {
        let id = UUID()
        let generation: UInt64
        let route: DroneRouteFingerprint
        let task: Task<DroneThroughputBenchmarkResult, any Error>
        var waiterIDs: Set<UUID> = []

        init(
            generation: UInt64,
            route: DroneRouteFingerprint,
            task: Task<DroneThroughputBenchmarkResult, any Error>
        ) {
            self.generation = generation
            self.route = route
            self.task = task
        }
    }

    /// Resolves the live route fingerprint for `droneID` from `DRONE-REX-01`'s
    /// `NWPath` route snapshot, falling back to the last known route or `.unknown`.
    func currentRouteFingerprint(for droneID: UUID) -> DroneRouteFingerprint {
        if let snapshot = diagnostics[droneID]?.routeSnapshot ?? supervisors[droneID]?.connection?.routeSnapshot {
            return DroneRouteFingerprint(snapshot: snapshot)
        }
        return lastRouteFingerprints[droneID] ?? .unknown
    }

    /// Runs a fast 300–500ms pipelined throughput benchmark over Tier 3 bulk
    /// priority (512 KiB chunks on `binary.v1`, 256 KiB fallback on JSON-only,
    /// short-circuiting with 0 bulk bytes when RTT >= 5.0ms).
    ///
    /// Concurrent callers for the same `(droneID, supervisor.currentGeneration)`
    /// coalesce onto a single tracked, cancellable `Task` rather than spawning
    /// overlapping probes.
    @discardableResult
    func runBenchmark(
        for droneID: UUID,
        probeBytes: Int? = nil,
        chunkBytes: Int? = nil
    ) async throws -> DroneThroughputBenchmarkResult {
        guard let supervisor = supervisors[droneID],
              case .connected(let peer) = states[droneID]
        else {
            throw DroneFleetOffloadError.droneNotConnected(droneID)
        }
        let startGeneration = supervisor.currentGeneration
        let route = currentRouteFingerprint(for: droneID)
        let supportsBinary = peer.hello.capabilities.contains("binary.v1")
        await flushPendingBenchmarkInvalidation(for: droneID)

        // Coalesce concurrent requests on the same `(droneID, generation, route)`.
        let run: ActiveBenchmarkRun
        if let existing = activeBenchmarkTasks[droneID],
           existing.generation == startGeneration,
           existing.route == route,
           !existing.task.isCancelled {
            run = existing
        } else {
            cancelBenchmark(for: droneID)
            let startedAt = date()
            setBenchmarkStatus(.running(generation: startGeneration, startedAt: startedAt), for: droneID)
            let benchmarker = self.benchmarker
            let task = Task<DroneThroughputBenchmarkResult, any Error> { [weak self] in
                guard let self else { throw CancellationError() }
                let result = try await benchmarker.runOverPipelinedEnvelope(
                    supportsBinary: supportsBinary,
                    probeBytes: probeBytes,
                    chunkBytes: chunkBytes
                ) { envelope in
                    try await supervisor.startEnvelopeRequest(envelope)
                }
                guard self.supervisors[droneID]?.currentGeneration == startGeneration,
                      self.states[droneID]?.isConnected == true,
                      self.currentRouteFingerprint(for: droneID) == route
                else {
                    throw DroneTransportError.disconnected
                }
                try await self.storeBenchmarkResult(
                    result,
                    for: droneID,
                    route: route,
                    generation: startGeneration,
                    now: self.date()
                )
                let formattedThroughput = String(format: "%.1f", result.throughputMbps)
                let formattedLatency = String(format: "%.1f", result.latencyMs)
                supervisor.recordDiagnostic(
                    "benchmark: \(result.linkClass.rawValue) \(formattedThroughput) Mbps, \(formattedLatency) ms"
                )
                return result
            }
            let created = ActiveBenchmarkRun(generation: startGeneration, route: route, task: task)
            activeBenchmarkTasks[droneID] = created
            run = created
        }

        let waiterID = UUID()
        let runID = run.id
        run.waiterIDs.insert(waiterID)
        let sharedTask = run.task
        do {
            let result = try await withTaskCancellationHandler {
                try await sharedTask.value
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.releaseBenchmarkWaiter(
                        runID: runID,
                        waiterID: waiterID,
                        for: droneID,
                        cancelled: true
                    )
                }
            }
            finishBenchmarkRun(
                runID: runID,
                waiterID: waiterID,
                for: droneID,
                outcome: .completed(result)
            )
            return result
        } catch is CancellationError {
            releaseBenchmarkWaiter(
                runID: runID,
                waiterID: waiterID,
                for: droneID,
                cancelled: true
            )
            throw CancellationError()
        } catch {
            finishBenchmarkRun(
                runID: runID,
                waiterID: waiterID,
                for: droneID,
                outcome: .failed(String(describing: error))
            )
            throw error
        }
    }

    /// Explicitly cancels any in-flight benchmark task for `droneID`, cleanly
    /// aborting pending probes without leaking `PendingEnvelopeRequests`.
    func cancelBenchmark(for droneID: UUID) {
        guard let existing = activeBenchmarkTasks.removeValue(forKey: droneID) else { return }
        existing.task.cancel()
        setBenchmarkStatus(.cancelled, for: droneID)
    }

    /// Cancels all in-flight per-drone benchmark tasks (e.g., on store stop).
    func cancelAllBenchmarks() {
        let active = activeBenchmarkTasks
        activeBenchmarkTasks.removeAll()
        for (droneID, run) in active {
            run.task.cancel()
            setBenchmarkStatus(.cancelled, for: droneID)
        }
    }

    /// Returns the non-expired cached benchmark for `(droneID, currentRoute)`.
    func cachedBenchmark(
        for droneID: UUID,
        now: Date? = nil
    ) async -> DroneThroughputBenchmarkResult? {
        await flushPendingBenchmarkInvalidation(for: droneID)
        let referenceNow = now ?? date()
        let route = currentRouteFingerprint(for: droneID)
        let cached = await benchmarkCache.result(for: droneID, route: route, now: referenceNow)
        if cached == nil, benchmarks[droneID] != nil {
            setBenchmark(nil, for: droneID)
            benchmarkGenerations.removeValue(forKey: droneID)
            supervisors[droneID]?.updateBenchmarkDiagnostics(nil)
            fleetScheduler.invalidateBenchmark(droneId: droneID)
        }
        return cached
    }

    /// Returns the cached benchmark when fresh on the current route, or runs a
    /// new coalesced pipelined probe when missing or expired (>24 h).
    func validBenchmarkOrRefresh(
        for droneID: UUID,
        probeBytes: Int? = nil,
        chunkBytes: Int? = nil,
        now: Date? = nil
    ) async throws -> DroneThroughputBenchmarkResult {
        if let cached = await cachedBenchmark(for: droneID, now: now) {
            return cached
        }
        return try await runBenchmark(for: droneID, probeBytes: probeBytes, chunkBytes: chunkBytes)
    }

    /// Records an externally measured benchmark into the route-keyed cache,
    /// diagnostics, and scheduler.
    func recordBenchmark(
        _ result: DroneThroughputBenchmarkResult,
        for droneID: UUID,
        now: Date? = nil
    ) async throws {
        await flushPendingBenchmarkInvalidation(for: droneID)
        let generation = supervisors[droneID]?.currentGeneration ?? 0
        let route = currentRouteFingerprint(for: droneID)
        try await storeBenchmarkResult(
            result,
            for: droneID,
            route: route,
            generation: generation,
            now: now ?? date()
        )
    }

    /// Passive RTT ingestion hook for keepalive echoes (`DRONE-REX-07`) and pipe
    /// delivery ACKs, continuously refining `(droneID, currentRoute)` classification.
    func recordPassiveRTT(
        _ rttMs: Double,
        for droneID: UUID,
        at timestamp: Date? = nil
    ) async {
        guard rttMs.isFinite, rttMs >= 0 else { return }
        await flushPendingBenchmarkInvalidation(for: droneID)
        let route = currentRouteFingerprint(for: droneID)
        let now = timestamp ?? date()
        if let refined = await benchmarkCache.recordPassiveRTT(
            rttMs,
            for: droneID,
            route: route,
            now: now
        ) {
            applyCachedBenchmarkSnapshot(refined, for: droneID)
        }
    }

    /// Passive throughput observation from real `toolSync`, `fetchHarvestArchive`,
    /// or `DronePipeFlow` transfers (ignores small transfers < 256 KiB).
    func recordPassiveTransfer(
        bytes: Int,
        elapsedSeconds: TimeInterval,
        for droneID: UUID,
        latencyMs: Double? = nil,
        at timestamp: Date? = nil
    ) async {
        guard bytes >= 256 * 1_024, elapsedSeconds.isFinite, elapsedSeconds > 0.001 else { return }
        let throughputMbps = (Double(bytes) * 8.0) / (elapsedSeconds * 1_000_000.0)
        await handlePassivePipeObservation(
            for: droneID,
            latencyMs: latencyMs,
            throughputMbps: throughputMbps,
            at: timestamp
        )
    }

    func handlePassivePipeObservation(
        for droneID: UUID,
        latencyMs: Double?,
        throughputMbps: Double?,
        at timestamp: Date? = nil
    ) async {
        guard latencyMs != nil || throughputMbps != nil else { return }
        await flushPendingBenchmarkInvalidation(for: droneID)
        let route = currentRouteFingerprint(for: droneID)
        let now = timestamp ?? date()
        if let refined = await benchmarkCache.recordPassiveObservation(
            for: droneID,
            route: route,
            latencyMs: latencyMs,
            throughputMbps: throughputMbps,
            now: now
        ) {
            applyCachedBenchmarkSnapshot(refined, for: droneID)
        }
    }

    /// Immediately invalidates all cached throughput measurements for `droneID`
    /// (e.g., on explicit forget or manual reset).
    func invalidateBenchmark(for droneID: UUID) async {
        cancelBenchmark(for: droneID)
        markBenchmarkExplicitlyInvalidated(for: droneID)
        await flushPendingBenchmarkInvalidation(for: droneID)
    }

    /// Resolves effective git-bundle compression for `droneID` (§6): `.none` only for non-expired
    /// `.local` links, and `.zstd` for `.tailnet`, `.remote`, unmeasured, or expired links.
    func bundleCompression(
        for droneID: UUID,
        droneAdvertisedCompression: DroneBundleCompression = .none,
        now: Date? = nil
    ) async -> DroneBundleCompression {
        await flushPendingBenchmarkInvalidation(for: droneID)
        let route = currentRouteFingerprint(for: droneID)
        return await benchmarkCache.bundleCompression(
            for: droneID,
            route: route,
            droneAdvertisedCompression: droneAdvertisedCompression,
            now: now ?? date()
        )
    }

    func formatBenchmarkDoctorOutput(
        for droneID: UUID,
        droneAdvertisedCompression: DroneBundleCompression? = nil,
        now: Date? = nil
    ) async -> String? {
        await flushPendingBenchmarkInvalidation(for: droneID)
        let route = currentRouteFingerprint(for: droneID)
        return await benchmarkCache.formatDoctorOutput(
            for: droneID,
            route: route,
            droneAdvertisedCompression: droneAdvertisedCompression,
            now: now ?? date()
        )
    }

    /// Resolves benchmark classification for `syncWorkspace` without ever blocking
    /// when a same-route cached classification, passive RTT >= 5.0ms, or metered/DERP
    /// route hint is already decisive.
    func resolveBenchmarkForSync(
        droneID: UUID,
        refreshIfNeeded: Bool,
        probeBytes: Int?
    ) async throws -> DroneThroughputBenchmarkResult? {
        if let cached = await cachedBenchmark(for: droneID) {
            return cached
        }
        let route = currentRouteFingerprint(for: droneID)
        if let passiveRTT = await benchmarkCache.passiveRTTMs(for: droneID, route: route),
           passiveRTT >= DroneLinkClassifier.localLatencyCeilingMs {
            // Passive keepalive/pipe RTT already proves the link cannot be `.local`.
            let synthesized = await benchmarkCache.recordPassiveRTT(
                passiveRTT,
                for: droneID,
                route: route,
                now: date()
            )
            if let synthesized {
                applyCachedBenchmarkSnapshot(synthesized, for: droneID)
            }
            return synthesized
        }
        if route.avoidsActiveBulkProbe {
            // Constrained, expensive, or DERP-relayed routes always use `.zstd`
            // without wasting bandwidth on an active bulk probe.
            return nil
        }
        guard refreshIfNeeded,
              supervisors[droneID]?.connection != nil,
              states[droneID]?.isConnected == true
        else { return nil }
        do {
            return try await runBenchmark(for: droneID, probeBytes: probeBytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Fall back conservatively to `.zstd` if the remote does not support benchmark probes.
            return nil
        }
    }

    /// Handles a live `NWPath` route snapshot update: preserves warm cache on
    /// same-route updates and switches/re-hydrates cleanly when the route changes.
    func handleRouteUpdate(_ snapshot: DroneTransportRouteSnapshot, for droneID: UUID) {
        let newRoute = DroneRouteFingerprint(snapshot: snapshot)
        let previousRoute = lastRouteFingerprints[droneID]
        lastRouteFingerprints[droneID] = newRoute
        if let previousRoute, previousRoute != newRoute {
            if let active = activeBenchmarkTasks[droneID], active.route != newRoute {
                cancelBenchmark(for: droneID)
            }
            setBenchmark(nil, for: droneID)
            supervisors[droneID]?.updateBenchmarkDiagnostics(nil)
            fleetScheduler.invalidateBenchmark(droneId: droneID)
        }
        Task { [weak self] in
            await self?.syncRouteWithBenchmarkCache(newRoute, for: droneID)
        }
    }

    /// Re-attaches route-keyed cache state on connect/reconnect without wiping
    /// warm same-route measurements.
    func handleBenchmarkOnConnect(for droneID: UUID, generation: UInt64) {
        if let active = activeBenchmarkTasks[droneID], active.generation != generation {
            cancelBenchmark(for: droneID)
        }
        let route = currentRouteFingerprint(for: droneID)
        let previousRoute = lastRouteFingerprints[droneID]
        if route != .unknown {
            lastRouteFingerprints[droneID] = route
        }
        if let previousRoute, route != .unknown, previousRoute != route {
            setBenchmark(nil, for: droneID)
            supervisors[droneID]?.updateBenchmarkDiagnostics(nil)
            fleetScheduler.invalidateBenchmark(droneId: droneID)
        }
        let effectiveRoute = route != .unknown ? route : (previousRoute ?? .unknown)
        Task { [weak self] in
            await self?.syncRouteWithBenchmarkCache(effectiveRoute, for: droneID)
        }
    }

    func handleBenchmarkOnDisconnect(for droneID: UUID) {
        // Cancel any in-flight benchmark probe, but preserve route-keyed cache
        // entries across transient same-route reconnects!
        cancelBenchmark(for: droneID)
    }

    private func syncRouteWithBenchmarkCache(_ route: DroneRouteFingerprint, for droneID: UUID) async {
        await flushPendingBenchmarkInvalidation(for: droneID)
        _ = await benchmarkCache.updateActiveRoute(route, for: droneID)
        let cached = await benchmarkCache.result(for: droneID, route: route, now: date())
        guard currentRouteFingerprint(for: droneID) == route || lastRouteFingerprints[droneID] == route else {
            return
        }
        if let cached {
            applyCachedBenchmarkSnapshot(cached, for: droneID)
        } else if benchmarks[droneID] != nil {
            setBenchmark(nil, for: droneID)
            supervisors[droneID]?.updateBenchmarkDiagnostics(nil)
            fleetScheduler.invalidateBenchmark(droneId: droneID)
        }
    }

    private func storeBenchmarkResult(
        _ result: DroneThroughputBenchmarkResult,
        for droneID: UUID,
        route: DroneRouteFingerprint,
        generation: UInt64,
        now: Date
    ) async throws {
        lastRouteFingerprints[droneID] = route
        try await benchmarkCache.store(result, for: droneID, route: route, now: now)
        let stored = await benchmarkCache.result(for: droneID, route: route, now: now)
        applyCachedBenchmarkSnapshot(stored, for: droneID)
        if stored != nil {
            benchmarkGenerations[droneID] = generation
        } else {
            benchmarkGenerations.removeValue(forKey: droneID)
        }
    }

    private func applyCachedBenchmarkSnapshot(
        _ result: DroneThroughputBenchmarkResult?,
        for droneID: UUID
    ) {
        setBenchmark(result, for: droneID)
        supervisors[droneID]?.updateBenchmarkDiagnostics(result)
        try? fleetScheduler.updateBenchmark(droneId: droneID, result: result)
    }

    private func releaseBenchmarkWaiter(
        runID: UUID,
        waiterID: UUID,
        for droneID: UUID,
        cancelled: Bool
    ) {
        guard let run = activeBenchmarkTasks[droneID], run.id == runID else { return }
        guard run.waiterIDs.remove(waiterID) != nil else { return }
        if cancelled && run.waiterIDs.isEmpty {
            activeBenchmarkTasks.removeValue(forKey: droneID)
            run.task.cancel()
            setBenchmarkStatus(.cancelled, for: droneID)
        }
    }

    private func finishBenchmarkRun(
        runID: UUID,
        waiterID: UUID,
        for droneID: UUID,
        outcome: DroneBenchmarkStatus
    ) {
        guard let run = activeBenchmarkTasks[droneID], run.id == runID else { return }
        run.waiterIDs.remove(waiterID)
        if run.waiterIDs.isEmpty {
            activeBenchmarkTasks.removeValue(forKey: droneID)
        }
        setBenchmarkStatus(outcome, for: droneID)
    }

    private func markBenchmarkExplicitlyInvalidated(for droneID: UUID) {
        invalidationEpochs[droneID, default: 0] &+= 1
        setBenchmark(nil, for: droneID)
        benchmarkGenerations.removeValue(forKey: droneID)
        supervisors[droneID]?.updateBenchmarkDiagnostics(nil)
        fleetScheduler.invalidateBenchmark(droneId: droneID)
        Task { [weak self] in
            await self?.flushPendingBenchmarkInvalidation(for: droneID)
        }
    }

    private func flushPendingBenchmarkInvalidation(for droneID: UUID) async {
        let targetEpoch = invalidationEpochs[droneID] ?? 0
        guard (appliedInvalidationEpochs[droneID] ?? 0) < targetEpoch else { return }
        await benchmarkCache.invalidateOnReconnect(droneId: droneID)
        appliedInvalidationEpochs[droneID] = max(appliedInvalidationEpochs[droneID] ?? 0, targetEpoch)
    }
}
