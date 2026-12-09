import Foundation

/// USD rates per million tokens for one model.
///
/// - `cacheRead` defaults to 0.1x input (the Anthropic/Moonshot convention)
///   but can be overridden for models with bespoke cache pricing.
/// - `fastInput`/`fastOutput` are optional fast-tier rates.
struct AgenticModelRate: Sendable, Equatable, Codable {
    struct ContextTier: Sendable, Equatable, Codable {
        let threshold: Int
        var includesThreshold: Bool = false
        let input: Double
        let output: Double
        let cacheRead: Double
        let cacheWrite: Double
    }

    let inputPerMillionUSD: Double
    let outputPerMillionUSD: Double
    let cacheReadPerMillionUSD: Double
    let fastInputPerMillionUSD: Double?
    let fastOutputPerMillionUSD: Double?
    let cacheWritePerMillionUSD: Double
    let contextTiers: [ContextTier]

    init(
        input: Double,
        output: Double,
        cacheRead: Double? = nil,
        fastInput: Double? = nil,
        fastOutput: Double? = nil,
        cacheWrite: Double? = nil,
        contextTiers: [ContextTier] = []
    ) {
        self.inputPerMillionUSD = input
        self.outputPerMillionUSD = output
        self.cacheReadPerMillionUSD = cacheRead ?? input * AgenticUsagePricing.cacheReadMultiplier
        self.fastInputPerMillionUSD = fastInput
        self.fastOutputPerMillionUSD = fastOutput
        self.cacheWritePerMillionUSD = cacheWrite ?? input * AgenticUsagePricing.cacheWrite5mMultiplier
        self.contextTiers = contextTiers.sorted { $0.threshold < $1.threshold }
    }

    /// The input rate for a record, honoring the fast tier when the model
    /// defines one; models without a fast row bill fast calls at standard.
    func inputRate(fast: Bool) -> Double {
        fast ? (fastInputPerMillionUSD ?? inputPerMillionUSD) : inputPerMillionUSD
    }

    func outputRate(fast: Bool) -> Double {
        fast ? (fastOutputPerMillionUSD ?? outputPerMillionUSD) : outputPerMillionUSD
    }
}

/// The authoritative pricing table and cost math for Agentic Use.
///
/// Cost is computed from tokens except when the log itself carries an exact
/// cost (`nativeCostUSD`, Grok), which always wins. A model absent from
/// `rates` yields `nil` (an "unpriced" record) so unknown models surface in
/// the UI instead of silently costing $0.
enum AgenticUsagePricing {
    /// Cache writes bill at 1.25x the model's input rate (5-minute TTL).
    static let cacheWrite5mMultiplier = 1.25
    /// 1h-TTL cache writes bill at 2.0x the model's input rate, matching the
    /// API price sheet and ccusage.
    static let cacheWrite1hMultiplier = 2.0
    /// Default cache-read rate: 0.1x the model's input rate.
    static let cacheReadMultiplier = 0.1

    /// Offline fallback, reviewed 2026-10-01 against provider price sheets:
    /// https://platform.claude.com/docs/en/about-claude/pricing
    /// https://developers.openai.com/api/docs/pricing
    /// https://docs.x.ai/developers/release-notes
    /// https://platform.kimi.ai/docs/pricing/chat
    /// Gemini rows were added 2026-12-03 from the live catalog's Google rows.
    /// The live catalog adds models and updates rates without an app release.
    static let reviewedDate = "2026-10-01"

    private static func openAIRate(
        input: Double, output: Double, cacheRead: Double,
        cacheWriteMultiplier: Double = 1.25, fastMultiplier: Double = 2
    ) -> AgenticModelRate {
        AgenticModelRate(
            input: input, output: output, cacheRead: cacheRead,
            fastInput: input * fastMultiplier, fastOutput: output * fastMultiplier,
            cacheWrite: input * cacheWriteMultiplier,
            contextTiers: [.init(
                threshold: 272_000, input: input * 2, output: output * 1.5,
                cacheRead: cacheRead * 2, cacheWrite: input * 2 * cacheWriteMultiplier
            )]
        )
    }

    private static func grokRate(cacheRead: Double = 0.5) -> AgenticModelRate {
        AgenticModelRate(
            input: 2, output: 6, cacheRead: cacheRead, fastInput: 4, fastOutput: 12,
            contextTiers: [.init(
                threshold: 200_000, includesThreshold: true,
                input: 4, output: 12, cacheRead: cacheRead * 2, cacheWrite: 4
            )]
        )
    }

    static let rates: [String: AgenticModelRate] = [
        // Claude (Anthropic price sheet). Fable 5.1 and Mythos 5.1 bill cache
        // reads at 0.025x input ($0.25/M), not the usual 0.1x.
        "claude-opus-5-5": AgenticModelRate(input: 4, output: 20, cacheRead: 0.20, fastInput: 8, fastOutput: 40),
        "claude-sonnet-5-5": AgenticModelRate(input: 2, output: 10, cacheRead: 0.10),
        "claude-haiku-5-5": AgenticModelRate(
            input: 0.10, output: 0.50, cacheRead: 0.01,
            contextTiers: [.init(threshold: 100_000, input: 0.50, output: 2.50, cacheRead: 0.05, cacheWrite: 0.625)]
        ),
        "claude-opus-5": AgenticModelRate(input: 5.00, output: 25.00, fastInput: 10.00, fastOutput: 50.00),
        "claude-fable-5-1": AgenticModelRate(input: 10.00, output: 50.00, cacheRead: 0.25),
        "claude-mythos-5-1": AgenticModelRate(input: 10.00, output: 50.00, cacheRead: 0.25),
        "claude-fable-5": AgenticModelRate(input: 10.00, output: 50.00),
        "claude-mythos-5": AgenticModelRate(input: 10.00, output: 50.00),
        "claude-opus-4-8": AgenticModelRate(input: 5.00, output: 25.00, fastInput: 10, fastOutput: 50),
        "claude-opus-4-7": AgenticModelRate(input: 5.00, output: 25.00),
        "claude-opus-4-6": AgenticModelRate(input: 5.00, output: 25.00),
        "claude-opus-4-5": AgenticModelRate(input: 5.00, output: 25.00),
        // Sonnet 5's $2/$10 launch pricing became the standard price; the
        // announced $3/$15 increase for 2026-09-01 was cancelled.
        "claude-sonnet-5": AgenticModelRate(input: 2.00, output: 10.00),
        "claude-sonnet-4-6": AgenticModelRate(input: 3.00, output: 15.00),
        "claude-sonnet-4-5": AgenticModelRate(input: 3.00, output: 15.00),
        "claude-haiku-4-5": AgenticModelRate(input: 1.00, output: 5.00),
        // Codex uses published API-equivalent pricing, including the
        // >272K prompt tier. CLI/subscription usage is not an API invoice.
        "gpt-6-astra": openAIRate(input: 10, output: 50, cacheRead: 1),
        "gpt-6.1-sol": openAIRate(input: 2, output: 10, cacheRead: 0.1),
        "gpt-6-sol": openAIRate(input: 2, output: 10, cacheRead: 0.2),
        "gpt-6-luna": openAIRate(input: 0.1, output: 0.5, cacheRead: 0.01),
        "gpt-5.6-sol": openAIRate(input: 4, output: 20, cacheRead: 0.4),
        "gpt-5.5": openAIRate(input: 5, output: 30, cacheRead: 0.5, cacheWriteMultiplier: 1, fastMultiplier: 2.5),
        "gpt-5.4": openAIRate(input: 2.5, output: 15, cacheRead: 0.25, cacheWriteMultiplier: 1),
        "gpt-5.3-codex": AgenticModelRate(input: 1.75, output: 14.00),
        "gpt-5.3-codex-spark": AgenticModelRate(input: 1.75, output: 14.00),
        "gpt-5.2-codex": AgenticModelRate(input: 1.75, output: 14.00),
        "gpt-5.1-codex-mini": AgenticModelRate(input: 0.25, output: 2.00),
        "gpt-5-codex": AgenticModelRate(input: 1.25, output: 10.00),
        "gpt-5": AgenticModelRate(input: 1.25, output: 10.00),
        // Grok (xAI). Normally billed from the log's own costUsdTicks; these
        // rates are the fallback for turns that lack a native cost and the
        // full-rate baseline behind the cache-savings stat.
        "grok-4.7": grokRate(),
        "grok-4.7-build": grokRate(),
        "grok-4.6": grokRate(),
        "grok-4.6-build": grokRate(),
        "grok-4.5": grokRate(cacheRead: 0.3),
        "grok-4.5-build": grokRate(cacheRead: 0.3),
        // Kimi Code routing ids are API-equivalent estimates at the
        // underlying public model's rates, not subscription quota prices.
        "k3": AgenticModelRate(input: 3, output: 15, cacheWrite: 3),
        "k3-256k": AgenticModelRate(input: 3, output: 15, cacheWrite: 3),
        "kimi-k3": AgenticModelRate(input: 3, output: 15, cacheWrite: 3),
        "moonshot-ai/kimi-k3": AgenticModelRate(input: 3, output: 15, cacheWrite: 3),
        "k3.1-pro": AgenticModelRate(input: 2, output: 10, cacheRead: 0.20, cacheWrite: 2),
        "kimi-k3.1-pro": AgenticModelRate(input: 2, output: 10, cacheRead: 0.20, cacheWrite: 2),
        "moonshot-ai/kimi-k3.1-pro": AgenticModelRate(input: 2, output: 10, cacheRead: 0.20, cacheWrite: 2),
        "k3.1-pro-highspeed": AgenticModelRate(input: 4, output: 20, cacheRead: 0.20, cacheWrite: 4),
        "kimi-k3.1-pro-highspeed": AgenticModelRate(input: 4, output: 20, cacheRead: 0.20, cacheWrite: 4),
        "moonshot-ai/kimi-k3.1-pro-highspeed": AgenticModelRate(input: 4, output: 20, cacheRead: 0.20, cacheWrite: 4),
        "kimi-for-coding": AgenticModelRate(input: 0.95, output: 4, cacheRead: 0.16),
        "kimi-k2.6": AgenticModelRate(input: 0.95, output: 4, cacheRead: 0.16),
        "kimi-k2.7-code": AgenticModelRate(input: 0.95, output: 4, cacheRead: 0.19),
        "kimi-for-coding-highspeed": AgenticModelRate(input: 1.9, output: 8, cacheRead: 0.38),
        // Gemini (Antigravity and Gemini CLI) at Gemini API-equivalent
        // rates. Subscription quota is not an API invoice, and neither log
        // reports cache writes.
        "gemini-4-neon": AgenticModelRate(input: 3, output: 15, cacheRead: 0.15),
        "gemini-4-carbon": AgenticModelRate(input: 4, output: 20, cacheRead: 0.20),
        "gemini-4-argon": AgenticModelRate(input: 4, output: 20, cacheRead: 0.20),
        "gemini-4-hydrogen": AgenticModelRate(input: 1.5, output: 7.5, cacheRead: 0.075),
        "gemini-3.8-flash": AgenticModelRate(input: 0.75, output: 3.75),
        "gemini-3.1-pro-preview": AgenticModelRate(
            input: 2, output: 12,
            contextTiers: [.init(threshold: 200_000, input: 4, output: 18, cacheRead: 0.40, cacheWrite: 4)]
        ),
    ]

    static func rate(for model: String) -> AgenticModelRate? {
        rates[model]
    }

    static func isPriced(_ model: String) -> Bool {
        rates[model] != nil
    }

    /// Actual USD cost of one record, or `nil` when the model is unpriced.
    ///
    /// cost = input x inputRate + cacheWrite5m x writeRate + cacheWrite1h x in x 2.0
    ///        + cacheRead x readRate + output x outputRate, per million tokens —
    /// unless the record carries a native cost, which is exact and wins.
    static func cost(of record: AgenticUsageRecord, rates: [String: AgenticModelRate] = rates) -> Double? {
        if let native = record.nativeCostUSD { return native }
        guard let rate = rates[record.pricingModel] else { return nil }
        return cost(of: record, rate: rate)
    }

    static func fullRateCost(of record: AgenticUsageRecord, rates: [String: AgenticModelRate] = rates) -> Double? {
        guard let rate = rates[record.pricingModel] else { return nil }
        return fullRateCost(of: record, rate: rate)
    }

    /// Computes both actual cost and full-rate baseline in a single pass with
    /// an already-resolved `AgenticModelRate`, avoiding duplicate lookups and
    /// effective-rate math in hot snapshot aggregation loops.
    static func costAndBaseline(
        of record: AgenticUsageRecord,
        rate: AgenticModelRate?
    ) -> (cost: Double?, baseline: Double?) {
        guard let rate else { return (record.nativeCostUSD, nil) }
        let effective = effectiveRates(for: rate, record: record)
        let baseline = (Double(record.observedInputTokens) * effective.input
            + Double(record.outputTokens) * effective.output) / 1_000_000
        if let native = record.nativeCostUSD {
            return (native, baseline)
        }
        let write1h = min(record.cacheWrite1hTokens, record.cacheWriteTokens)
        let write5m = record.cacheWriteTokens - write1h
        let total = Double(record.inputTokens) * effective.input
            + Double(write5m) * effective.cacheWrite
            + Double(write1h) * effective.input * cacheWrite1hMultiplier
            + Double(record.cacheReadTokens) * effective.cacheRead
            + Double(record.outputTokens) * effective.output
        return (total / 1_000_000, baseline)
    }

    private static func cost(of record: AgenticUsageRecord, rate: AgenticModelRate) -> Double {
        let effective = effectiveRates(for: rate, record: record)
        let write1h = min(record.cacheWrite1hTokens, record.cacheWriteTokens)
        let write5m = record.cacheWriteTokens - write1h
        let total = Double(record.inputTokens) * effective.input
            + Double(write5m) * effective.cacheWrite
            + Double(write1h) * effective.input * cacheWrite1hMultiplier
            + Double(record.cacheReadTokens) * effective.cacheRead
            + Double(record.outputTokens) * effective.output
        return total / 1_000_000
    }

    private static func fullRateCost(of record: AgenticUsageRecord, rate: AgenticModelRate) -> Double {
        let effective = effectiveRates(for: rate, record: record)
        let total = Double(record.observedInputTokens) * effective.input
            + Double(record.outputTokens) * effective.output
        return total / 1_000_000
    }

    /// Select context rates using all prompt tokens, then apply processing
    /// tier and geography to every category, preserving bespoke cache ratios.
    private static func effectiveRates(
        for rate: AgenticModelRate,
        record: AgenticUsageRecord
    ) -> (input: Double, output: Double, cacheRead: Double, cacheWrite: Double) {
        var tier: AgenticModelRate.ContextTier?
        if !rate.contextTiers.isEmpty {
            let observed = record.observedInputTokens
            for candidate in rate.contextTiers.reversed() {
                if candidate.includesThreshold ? observed >= candidate.threshold : observed > candidate.threshold {
                    tier = candidate
                    break
                }
            }
        }
        let serviceTier = record.serviceTier
        let fast = record.isFast || serviceTier == "fast" || serviceTier == "priority"
        let inputScale = fast ? rate.inputRate(fast: true) / rate.inputPerMillionUSD : 1
        let outputScale = fast ? rate.outputRate(fast: true) / rate.outputPerMillionUSD : 1
        var multiplier = record.inferenceGeo == "us" ? 1.1 : 1.0
        if record.provider == .codex {
            if serviceTier == "batch" || serviceTier == "flex" { multiplier *= 0.5 }
            if serviceTier == "ultrafast", record.model == "gpt-6-astra" { multiplier *= 6 }
        }
        return (
            (tier?.input ?? rate.inputPerMillionUSD) * inputScale * multiplier,
            (tier?.output ?? rate.outputPerMillionUSD) * outputScale * multiplier,
            (tier?.cacheRead ?? rate.cacheReadPerMillionUSD) * inputScale * multiplier,
            (tier?.cacheWrite ?? rate.cacheWritePerMillionUSD) * inputScale * multiplier
        )
    }
}

/// A daily public catalog refresh, with a persistent last-known-good cache.
/// Only public pricing is downloaded; usage logs never leave the device.
actor AgenticPricingCatalog {
    struct Snapshot: Sendable, Codable {
        let fetchedAt: Date
        let reviewedDate: String
        let rates: [String: AgenticModelRate]
    }

    struct Result: Sendable {
        let rates: [String: AgenticModelRate]
        let fetchedAt: Date?
        let warning: String?
    }

    typealias Fetch = @Sendable () async throws -> Data
    private let cacheURL: URL
    private let fetch: Fetch
    private var cached: Snapshot?
    private var lastAttempt: Date?
    private static let maxBytes = 16 * 1024 * 1024

    init(cacheURL: URL? = nil, fetch: @escaping Fetch = AgenticPricingCatalog.download) {
        self.cacheURL = cacheURL ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("app.blau.pilot/agentic-pricing-v1.json")
        self.fetch = fetch
    }

    func load(force: Bool = false, now: Date = Date()) async -> Result {
        if cached == nil,
           let attributes = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
           let size = attributes[.size] as? Int, size <= Self.maxBytes,
           let data = try? Data(contentsOf: cacheURL),
           let saved = try? JSONDecoder().decode(Snapshot.self, from: data),
           saved.reviewedDate == AgenticUsagePricing.reviewedDate {
            cached = saved
        }
        if !force, let cached, now.timeIntervalSince(cached.fetchedAt) < 24 * 60 * 60 {
            return result(warning: nil)
        }
        // A failed fetch retries after five minutes, not every usage scan.
        if !force, let lastAttempt, now.timeIntervalSince(lastAttempt) < 5 * 60 {
            return result(warning: "Pricing refresh unavailable; using saved rates.")
        }
        lastAttempt = now
        do {
            let data = try await fetch()
            try Task.checkCancellation()
            let rates = try Self.decode(data)
            guard !rates.isEmpty else { throw URLError(.cannotParseResponse) }
            let snapshot = Snapshot(fetchedAt: now, reviewedDate: AgenticUsagePricing.reviewedDate, rates: rates)
            cached = snapshot
            try? FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            if let encoded = try? JSONEncoder().encode(snapshot) {
                try? encoded.write(to: cacheURL, options: .atomic)
            }
            return result(warning: nil)
        } catch is CancellationError {
            return result(warning: nil)
        } catch {
            return result(warning: "Pricing refresh unavailable; using saved rates.")
        }
    }

    private func result(warning: String?) -> Result {
        var rates = AgenticUsagePricing.rates
        if let cached { rates.merge(cached.rates) { _, refreshed in refreshed } }
        Self.addRoutingAliases(to: &rates)
        return Result(rates: rates, fetchedAt: cached?.fetchedAt, warning: warning)
    }

    private nonisolated static func download() async throws -> Data {
        guard let url = URL(string: "https://models.dev/api.json") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await BoundedCatalogDownload.fetch(request: request, maxBytes: maxBytes)
    }

    /// Import only USD API providers, never subscription-plan rows (whose
    /// zero prices describe quota access rather than API-equivalent cost).
    /// Prefer the catalog's explicit context threshold over its legacy 200K
    /// field: OpenAI's threshold is 272K, not 200K.
    nonisolated static func decode(_ data: Data) throws -> [String: AgenticModelRate] {
        guard data.count <= maxBytes,
              let providers = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw URLError(.cannotParseResponse) }
        var rates: [String: AgenticModelRate] = [:]
        for provider in ["anthropic", "openai", "xai", "moonshotai", "google"] {
            guard let entry = providers[provider] as? [String: Any],
                  let models = entry["models"] as? [String: [String: Any]] else { continue }
            for id in models.keys.sorted() {
                guard let model = models[id], let canonical = AgenticModel.canonicalize(id),
                      let cost = model["cost"] as? [String: Any],
                      let input = number(cost["input"]), let output = number(cost["output"]),
                      input > 0, output > 0 else { continue }
                let fallback = AgenticUsagePricing.rate(for: canonical)
                // The reviewed price sheet wins over older community rows.
                // A later catalog revision can update existing models.
                if fallback != nil,
                   (model["last_updated"] as? String ?? "") <= AgenticUsagePricing.reviewedDate { continue }
                let cacheRead = number(cost["cache_read"]) ?? fallback?.cacheReadPerMillionUSD
                let cacheWrite = number(cost["cache_write"]) ?? fallback?.cacheWritePerMillionUSD
                var tiers: [AgenticModelRate.ContextTier] = []
                for tier in cost["tiers"] as? [[String: Any]] ?? [] {
                    guard let condition = tier["tier"] as? [String: Any],
                          condition["type"] as? String == "context",
                          let threshold = condition["size"] as? Int, threshold > 0,
                          let tierInput = number(tier["input"]),
                          let tierOutput = number(tier["output"]),
                          let tierCacheRead = number(tier["cache_read"]) else { continue }
                    tiers.append(.init(
                        threshold: threshold, includesThreshold: provider == "xai",
                        input: tierInput, output: tierOutput,
                        cacheRead: tierCacheRead,
                        cacheWrite: number(tier["cache_write"]) ?? tierInput * 1.25
                    ))
                }
                let fastMultiplier = fallback.map { $0.inputRate(fast: true) / $0.inputPerMillionUSD }
                rates[canonical] = AgenticModelRate(
                    input: input, output: output, cacheRead: cacheRead,
                    fastInput: fastMultiplier.map { input * $0 },
                    fastOutput: fastMultiplier.map { output * $0 },
                    cacheWrite: cacheWrite,
                    contextTiers: tiers.isEmpty ? (fallback?.contextTiers ?? []) : tiers
                )
            }
        }
        addRoutingAliases(to: &rates)
        return rates
    }

    /// Use exact public model identities, including models added to the live
    /// catalog after this build. Never fuzzy-match a short id like `k3` to a
    /// reseller's fast variant. Also run on restored caches so new alias rules
    /// apply immediately, without waiting for the next catalog download.
    private nonisolated static func addRoutingAliases(to rates: inout [String: AgenticModelRate]) {
        for (model, rate) in Array(rates) where model.hasPrefix("kimi-k") {
            rates[String(model.dropFirst("kimi-".count))] = rate
            rates["moonshot-ai/" + model] = rate
        }
        for (alias, publicID) in [
            "grok-4.7-build": "grok-4.7", "grok-4.6-build": "grok-4.6",
            "k3": "kimi-k3", "k3-256k": "kimi-k3", "moonshot-ai/kimi-k3": "kimi-k3",
            "kimi-for-coding-highspeed": "kimi-k2.7-code-highspeed",
        ] {
            if let rate = rates[publicID] { rates[alias] = rate }
        }
    }

    private nonisolated static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        return value.isFinite && value >= 0 && value <= 100_000 ? value : nil
    }
}

/// Chunked, strictly bounded HTTPS download avoiding per-byte `AsyncBytes` awaits.
private final class BoundedCatalogDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var buffer = Data()
    private var continuation: CheckedContinuation<Data, any Error>?
    private var finished = false
    private weak var task: URLSessionDataTask?
    private weak var session: URLSession?

    private init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    static func fetch(request: URLRequest, maxBytes: Int) async throws -> Data {
        let delegate = BoundedCatalogDownload(maxBytes: maxBytes)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        delegate.session = session
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(request: request, on: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private func start(request: URLRequest, on session: URLSession, continuation: CheckedContinuation<Data, any Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            session.invalidateAndCancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        let dataTask = session.dataTask(with: request)
        self.task = dataTask
        lock.unlock()
        dataTask.resume()
    }

    private func cancel() {
        lock.lock()
        let activeTask = task
        let activeSession = session
        let cont = finishLocked()
        lock.unlock()
        activeTask?.cancel()
        activeSession?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finishLocked() -> CheckedContinuation<Data, any Error>? {
        guard !finished else { return nil }
        finished = true
        let cont = continuation
        continuation = nil
        return cont
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.expectedContentLength <= Int64(maxBytes) else {
            lock.lock()
            let cont = finishLocked()
            lock.unlock()
            completionHandler(.cancel)
            session.invalidateAndCancel()
            cont?.resume(throwing: URLError(.badServerResponse))
            return
        }
        if response.expectedContentLength > 0 {
            lock.lock()
            buffer.reserveCapacity(min(maxBytes, Int(response.expectedContentLength)))
            lock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        if buffer.count + data.count > maxBytes {
            let cont = finishLocked()
            lock.unlock()
            dataTask.cancel()
            session.invalidateAndCancel()
            cont?.resume(throwing: URLError(.dataLengthExceedsMaximum))
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let result = buffer
        let cont = finishLocked()
        lock.unlock()
        session.finishTasksAndInvalidate()
        guard let cont else { return }
        if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume(returning: result)
        }
    }
}
