import Foundation

/// Caches local CPU and older-Drone CPU readings (for workers that run pipes
/// without heartbeat host counters) so menus open with warm values immediately.
/// Never count a measurement as a job.
@MainActor
final class DroneCPUSamples {
    /// Matches `DroneProtocol.heartbeatTimeoutSeconds` so a 10s background
    /// refresh cadence keeps readings warm across missed samples without
    /// flashing back to unknown.
    static let readingLifetime: Duration = .seconds(30)
    private static let maxLocalDelta: Duration = .seconds(15)
    private static let minLocalInterval: Duration = .milliseconds(500)

    private struct Sample {
        var started: ContinuousClock.Instant
        var task: Task<Void, Never>?
        var reading: (at: ContinuousClock.Instant, percent: Int)?
    }

    private var local = DroneMacUsage()
    private var sampledAt: ContinuousClock.Instant?
    private var localReading: (at: ContinuousClock.Instant, percent: Int)?

    func localPercent(now: ContinuousClock.Instant = .now) -> Int? {
        if let last = sampledAt, now - last > Self.maxLocalDelta {
            // Re-baseline after a long pause so the next sample does not
            // average across sleep, while keeping any still-fresh reading.
            local = DroneMacUsage()
            local.sample()
            sampledAt = now
        } else if sampledAt.map({ now - $0 >= Self.minLocalInterval }) ?? true {
            local.sample()
            sampledAt = now
            if let cpu = local.cpu {
                localReading = (now, Int((cpu * 100).rounded()))
            }
        }
        guard let reading = localReading, now - reading.at < Self.readingLifetime else { return nil }
        return reading.percent
    }

    private var samples: [UUID: Sample] = [:]
    private var monitorTask: Task<Void, Never>?

    func startMonitoring(
        refreshDrones: @escaping @MainActor () -> Void,
        refreshLocalJobs: @escaping @Sendable () async -> Void = { await PersistentTerminalSession.refreshWorkingAgentCount() }
    ) {
        monitorTask?.cancel()
        // Establish the local CPU baseline immediately so the first reading lands within 1 second.
        _ = localPercent()
        refreshDrones()
        monitorTask = Task { [weak self] in
            async let warmJobs: Void = refreshLocalJobs()
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            _ = await warmJobs
            guard !Task.isCancelled, self != nil else { return }
            _ = self?.localPercent()
            refreshDrones()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard !Task.isCancelled, self != nil else { return }
                _ = self?.localPercent()
                refreshDrones()
                await refreshLocalJobs()
            }
        }
    }

    func remove(_ id: UUID) {
        samples.removeValue(forKey: id)?.task?.cancel()
    }

    func stop() {
        monitorTask?.cancel()
        monitorTask = nil
        for sample in samples.values { sample.task?.cancel() }
        samples.removeAll()
        local = DroneMacUsage()
        sampledAt = nil
        localReading = nil
    }

    func percent(on id: UUID, now: ContinuousClock.Instant = .now) -> Int? {
        guard let value = samples[id]?.reading, now - value.at < Self.readingLifetime else { return nil }
        return value.percent
    }

    func request(
        _ id: UUID,
        endpoint: @escaping DronePipe.Endpoint,
        minInterval: Duration = .seconds(5),
        now: ContinuousClock.Instant = .now
    ) {
        if let last = samples[id], last.task != nil || now - last.started < minInterval { return }
        let task = Task { [weak self] in
            let text = try? await DroneShell(endpoint: endpoint).text("LC_ALL=C /usr/sbin/iostat -n 0 -w 1 -c 2", timeout: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.samples[id]?.task = nil
            if let text, let percent = Self.parse(text) { self?.samples[id]?.reading = (.now, percent) }
        }
        samples[id] = Sample(started: now, task: task, reading: samples[id]?.reading)
    }

    /// The first row averages time since boot. The second covers the past second.
    nonisolated static func parse(_ output: String) -> Int? {
        let rows = output.split(whereSeparator: \.isNewline).compactMap { line -> Int? in
            let values = line.split(whereSeparator: \.isWhitespace).prefix(3).compactMap { Int($0) }
            guard values.count == 3, values.allSatisfy({ (0...100).contains($0) }),
                  (99...101).contains(values.reduce(0, +)) else { return nil }
            return 100 - values[2]
        }
        return rows.count == 2 ? rows.last : nil
    }
}
