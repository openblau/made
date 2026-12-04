import Foundation

/// Both of Google's agent CLIs log under `~/.gemini`, in different shapes.
///
/// Antigravity (`agy`) appends one `PLANNER_RESPONSE` step per model
/// call. `input_tokens` is already the uncached portion, and a step is
/// identified by its index within the conversation, so the conversation
/// directory scopes the key.
///
/// Gemini CLI appends a `gemini` message per model call and appends the
/// same message id again once its usage arrives, so only the copy with
/// `tokens` is a record. `input` is the whole prompt including `cached`;
/// `thoughts` and `tool` are reported apart from `output` and `input`
/// but bill with them.
enum GeminiUsageLog {
    /// The only lines worth decoding: Antigravity model steps, and Gemini
    /// CLI messages that carry usage.
    static let lineNeedles: [[UInt8]] = [
        Array("\"PLANNER_RESPONSE\"".utf8),
        Array("\"tokens\"".utf8),
    ]

    /// Decodes one log line into a usage record, or `nil` when the line is
    /// not a model call. `scope` names the Antigravity conversation the line
    /// belongs to.
    static func record(
        from line: Data,
        decoder: JSONDecoder,
        scope: String
    ) -> AgenticUsageRecord? {
        guard let raw = try? decoder.decode(RawGeminiLine.self, from: line),
              let rawModel = raw.model, !rawModel.isEmpty else { return nil }
        if raw.type == "PLANNER_RESPONSE" {
            guard let createdAt = raw.createdAt,
                  let timestamp = AgenticUsageLoader.parseISOTimestamp(createdAt),
                  let step = raw.stepIndex else { return nil }
            let input = max(0, raw.inputTokens ?? 0)
            let cached = max(0, raw.cacheReadTokens ?? 0)
            let output = max(0, raw.outputTokens ?? 0)
            guard input > 0 || cached > 0 || output > 0 else { return nil }
            return AgenticUsageRecord(
                provider: .gemini,
                dedupKey: "g\u{1F}\(scope)\u{1F}\(step)\u{1F}\(createdAt)",
                model: AgenticModel.canonicalizeAntigravity(rawModel),
                timestamp: timestamp,
                inputTokens: input,
                cacheWriteTokens: 0,
                cacheWrite1hTokens: 0,
                cacheReadTokens: cached,
                outputTokens: output,
                thinkingTokens: nil,
                isFast: false,
                nativeCostUSD: nil
            )
        }
        guard raw.type == "gemini", let tokens = raw.tokens, let id = raw.id,
              let timestamp = raw.timestamp.flatMap(AgenticUsageLoader.parseISOTimestamp) else { return nil }
        let prompt = max(0, tokens.input ?? 0)
        let cached = min(prompt, max(0, tokens.cached ?? 0))
        let thoughts = max(0, tokens.thoughts ?? 0)
        let input = prompt - cached + max(0, tokens.tool ?? 0)
        let output = max(0, tokens.output ?? 0) + thoughts
        guard input > 0 || cached > 0 || output > 0 else { return nil }
        return AgenticUsageRecord(
            provider: .gemini,
            dedupKey: "g\u{1F}" + id,
            model: rawModel.hasPrefix("models/") ? String(rawModel.dropFirst("models/".count)) : rawModel,
            timestamp: timestamp,
            inputTokens: input,
            cacheWriteTokens: 0,
            cacheWrite1hTokens: 0,
            cacheReadTokens: cached,
            outputTokens: output,
            thinkingTokens: tokens.thoughts.map { max(0, $0) },
            isFast: false,
            nativeCostUSD: nil
        )
    }
}

private struct RawGeminiLine: Decodable {
    let type: String?
    let model: String?
    // Antigravity
    let stepIndex: Int?
    let createdAt: String?
    let inputTokens: Int?
    let cacheReadTokens: Int?
    let outputTokens: Int?
    // Gemini CLI
    let id: String?
    let timestamp: String?
    let tokens: RawGeminiTokens?

    enum CodingKeys: String, CodingKey {
        case type, model, id, timestamp, tokens
        case stepIndex = "step_index"
        case createdAt = "created_at"
        case inputTokens = "input_tokens"
        case cacheReadTokens = "cache_read_tokens"
        case outputTokens = "output_tokens"
    }
}

private struct RawGeminiTokens: Decodable {
    let input: Int?
    let output: Int?
    let cached: Int?
    let thoughts: Int?
    let tool: Int?
}
