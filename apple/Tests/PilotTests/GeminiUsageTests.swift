import Foundation
import Testing
@testable import Pilot

/// Gemini reaches both usage pages through Google's two agent CLIs: their
/// local transcripts feed Agentic Use, and the Antigravity CLI's own usage
/// report feeds the plan card.
@Suite("Gemini usage")
struct GeminiUsageTests {
    // MARK: Fixtures

    private static let userInput = """
    {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-03T09:52:14Z","content":"Summarize the repo"}
    """
    private static let plannerStep = """
    {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-03T09:52:23Z","model":"gemini-4-neon-high","input_tokens":4326,"cache_read_tokens":14686,"output_tokens":167,"thinking":"Listing files","tool_calls":[{"name":"run_command","args":{"CommandLine":"ls"}}]}
    """
    private static let toolStep = """
    {"step_index":4,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-03T09:52:24Z","content":"a \\"PLANNER_RESPONSE\\" appears in tool output, with input_tokens too"}
    """

    private static func chatMessage(id: String, tokens: String) -> String {
        """
        {"id":"\(id)","timestamp":"2026-12-02T10:00:05.250Z","type":"gemini","content":"Done.","thoughts":[],"tokens":\(tokens),"model":"gemini-4-neon"}
        """
    }
    private static let chatTokens = """
    {"input":1000,"output":50,"cached":400,"thoughts":30,"tool":20,"total":1100}
    """

    private static let usageReport = """
    {"conversation_id":"","status":"SUCCESS","response":"Gemini Models\\tWeekly Limit Remaining\\t98%","command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit.","groups":[
      {"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon","buckets":[
        {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9840696454048157,"reset_time":"2026-12-10T09:52:14Z"},
        {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.75,"reset_time":"2026-12-03T14:52:14Z"}]},
      {"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5","buckets":[
        {"id":"other-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":SECONDARY_WEEKLY,"reset_time":"1970-01-01T00:00:00Z"},
        {"id":"other-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}
    ]}}}
    """

    private func parse(_ lines: [String], scope: String = "conversation-1") -> [AgenticUsageRecord] {
        AgenticUsageLoader.parse(
            data: Data((lines.joined(separator: "\n") + "\n").utf8),
            provider: .gemini,
            scope: scope
        )
    }

    private func write(_ lines: [String], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func fetch(
        succeeded: Bool = true, output: String = "", error: String = ""
    ) async -> ProviderFetch {
        await GeminiUsageAdapter.fetch {
            .init(succeeded: succeeded, standardOutput: Data(output.utf8), standardError: Data(error.utf8))
        }
    }

    private func usage(_ fetch: ProviderFetch) -> ProviderUsage? {
        if case .success(let usage) = fetch { return usage }
        return nil
    }

    // MARK: Agentic Use — Antigravity

    @Test("An Antigravity model step is a Gemini 4 Neon call priced at its published rate")
    func antigravityStep() throws {
        let records = parse([Self.userInput, Self.plannerStep, Self.toolStep])
        let record = try #require(records.first)
        #expect(records.count == 1)
        #expect(record.provider == .gemini)
        // The effort level picks a thinking budget, not a different model.
        #expect(record.model == "gemini-4-neon")
        // `input_tokens` is already the uncached portion.
        #expect(record.inputTokens == 4326)
        #expect(record.cacheReadTokens == 14686)
        #expect(record.outputTokens == 167)
        #expect(record.thinkingTokens == nil)
        #expect(record.timestamp == Date(timeIntervalSince1970: 1_796_291_543))
        let cost = try #require(AgenticUsagePricing.cost(of: record))
        #expect(abs(cost - (4326 * 3 + 14686 * 0.15 + 167 * 15) / 1_000_000) < 1e-12)
        #expect(AgenticModel.displayName(for: record.model) == "Gemini 4 Neon")
        #expect(AgenticUseModelPalette.provider(for: record.model) == .gemini)
    }

    @Test("A step logged twice counts once; the same step index in another conversation is its own call")
    func antigravityStepIdentity() {
        let partial = Self.plannerStep.replacingOccurrences(of: "\"output_tokens\":167", with: "\"output_tokens\":9")
        let first = parse([partial, Self.plannerStep], scope: "conversation-1")
        let second = parse([Self.plannerStep], scope: "conversation-2")
        let records = AgenticUsageLoader.deduplicate(first + second)
        #expect(records.count == 2)
        #expect(records.map(\.outputTokens) == [167, 167])
    }

    @Test("Claude models served by Antigravity chart as Antigravity usage at Claude's rate")
    func antigravityResoldModel() throws {
        let line = Self.plannerStep.replacingOccurrences(of: "gemini-4-neon-high", with: "claude-opus-5-5-medium")
        let record = try #require(parse([line]).first)
        #expect(record.model == "antigravity/claude-opus-5-5")
        #expect(record.pricingModel == "claude-opus-5-5")
        #expect(AgenticModel.displayName(for: record.model) == "Antigravity · Opus 5.5")
        #expect(AgenticUseModelPalette.provider(for: record.model) == .gemini)
        #expect(AgenticUsagePricing.cost(of: record) != nil)
    }

    @Test("Transcripts are read from the hidden directory, and their byte-split copies are not counted again")
    func antigravityDiscovery() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for conversation in ["conversation-1", "conversation-2"] {
            let logs = root.appendingPathComponent("\(conversation)/.system_generated/logs")
            try write([Self.userInput, Self.plannerStep, Self.toolStep], to: logs.appendingPathComponent("transcript.jsonl"))
            try write([Self.plannerStep], to: logs.appendingPathComponent("transcript_full.jsonl"))
            try write([Self.plannerStep], to: logs.appendingPathComponent("chunks/transcript/00000000.jsonl"))
        }
        // A conversation that has not produced a transcript yet is not an error.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("conversation-3/scratch"), withIntermediateDirectories: true
        )
        let source = AgenticUsageLoader.Source(
            provider: .gemini, rootDirectory: root, childFilePath: ".system_generated/logs/transcript.jsonl"
        )
        let result = try await AgenticUsageLoader(sources: [source]).load()
        #expect(result.fileCount == 2)
        #expect(result.records.count == 2)
        #expect(result.unreadableFileCount == 0)
        #expect(Set(result.records.compactMap(\.dedupKey)).count == 2)
    }

    // MARK: Agentic Use — Gemini CLI

    @Test("A Gemini CLI message bills thoughts as output and tool prompts as input, apart from the cached prompt")
    func geminiCLIMessage() throws {
        let metadata = """
        {"sessionId":"s1","projectHash":"abc","startTime":"2026-12-02T10:00:00.000Z","lastUpdated":"2026-12-02T10:00:00.000Z","kind":"main"}
        """
        let user = """
        {"id":"u1","timestamp":"2026-12-02T10:00:01.000Z","type":"user","content":"count my \\"tokens\\""}
        """
        let patch = """
        {"$set":{"lastUpdated":"2026-12-02T10:00:06.000Z"}}
        """
        // The CLI appends a message before its usage arrives, then appends
        // the same id again with it.
        let records = AgenticUsageLoader.deduplicate(parse([
            metadata, user,
            Self.chatMessage(id: "m1", tokens: "null"),
            Self.chatMessage(id: "m1", tokens: Self.chatTokens),
            Self.chatMessage(id: "m1", tokens: Self.chatTokens),
            patch,
        ]))
        let record = try #require(records.first)
        #expect(records.count == 1)
        #expect(record.provider == .gemini)
        #expect(record.model == "gemini-4-neon")
        #expect(record.inputTokens == 1000 - 400 + 20)
        #expect(record.cacheReadTokens == 400)
        #expect(record.outputTokens == 50 + 30)
        #expect(record.thinkingTokens == 30)
        #expect(abs(record.timestamp.timeIntervalSince1970 - 1_796_205_605.25) < 0.001)
    }

    @Test("Only Gemini CLI chat files are scanned, including subagent chats, never its other logs")
    func geminiCLIDiscovery() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("project-hash")
        let main = Self.chatMessage(id: "m1", tokens: Self.chatTokens)
        let subagent = Self.chatMessage(id: "m2", tokens: Self.chatTokens)
        try write([main], to: project.appendingPathComponent("chats/session-2026-12-02T10-00-abcd1234.jsonl"))
        try write([subagent], to: project.appendingPathComponent("chats/parent-session/subagent.jsonl"))
        try write([Self.chatMessage(id: "m3", tokens: Self.chatTokens)],
                  to: project.appendingPathComponent("logs/session-abcd1234.jsonl"))
        let source = AgenticUsageLoader.Source(provider: .gemini, rootDirectory: root, requiredAncestor: "chats")
        let result = try await AgenticUsageLoader(sources: [source]).load()
        #expect(result.fileCount == 2)
        #expect(Set(result.records.compactMap(\.dedupKey)) == ["g\u{1F}m1", "g\u{1F}m2"])
    }

    @Test("The default scan covers Antigravity transcripts and Gemini CLI chats, honoring GEMINI_CLI_HOME")
    func defaultSources() throws {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let sources = AgenticUsageLoader.defaultSources(environment: ["GEMINI_CLI_HOME": "/custom/home"], home: home)
            .filter { $0.provider == .gemini }
        let antigravity = try #require(sources.first { $0.childFilePath != nil })
        let cli = try #require(sources.first { $0.requiredAncestor != nil })
        #expect(sources.count == 2)
        #expect(antigravity.rootDirectory.path == "/Users/tester/.gemini/antigravity-cli/brain")
        #expect(antigravity.childFilePath == ".system_generated/logs/transcript.jsonl")
        #expect(cli.rootDirectory.path == "/custom/home/.gemini/tmp")
        #expect(cli.requiredAncestor == "chats")
    }

    // MARK: Pricing

    @Test("Gemini 4 is priced offline, and the live catalog's Google rows price models released later")
    func geminiPricing() throws {
        for model in ["gemini-4-neon", "gemini-4-carbon", "gemini-4-argon", "gemini-4-hydrogen"] {
            #expect(AgenticUsagePricing.isPriced(model), "\(model) needs a bundled rate")
        }
        #expect(AgenticUsagePricing.rate(for: "gemini-4-neon")?.cacheReadPerMillionUSD == 0.15)
        let catalog = Data("""
        {"google":{"models":{
          "gemini-5-xenon":{"last_updated":"2027-02-01","cost":{"input":2,"output":8,"cache_read":0.2}},
          "gemini-embedding-9":{"cost":{"input":0.2,"output":0}}
        }}}
        """.utf8)
        let rates = try AgenticPricingCatalog.decode(catalog)
        #expect(rates["gemini-5-xenon"]?.inputPerMillionUSD == 2)
        #expect(rates["gemini-5-xenon"]?.cacheReadPerMillionUSD == 0.2)
        #expect(rates["gemini-embedding-9"] == nil)
    }

    // MARK: Plan usage

    @Test("The CLI's report becomes the 5-hour and weekly limits, as the share used")
    func planUsageWindows() async throws {
        let report = Self.usageReport.replacingOccurrences(of: "SECONDARY_WEEKLY", with: "1")
        let usage = try #require(usage(await fetch(output: report)))
        #expect(usage.planLabel == nil)
        #expect(usage.credits == nil)
        // Untouched Claude and GPT limits stay off the card.
        #expect(usage.windowsInDisplayOrder.map(\.name) == ["5-hour", "Weekly"])
        let fiveHour = try #require(usage.windowsInDisplayOrder.first)
        let weekly = try #require(usage.windowsInDisplayOrder.last)
        #expect(fiveHour.utilization == 0.25)
        #expect(abs(weekly.utilization - 0.0159303545951843) < 1e-12)
        #expect(fiveHour.resetsAt == Date(timeIntervalSince1970: 1_796_309_534))
        #expect(weekly.resetsAt == Date(timeIntervalSince1970: 1_796_896_334))
    }

    @Test("Claude and GPT limits appear under their group once used; an unused window has no reset")
    func planUsageSecondaryGroup() async throws {
        let report = Self.usageReport.replacingOccurrences(of: "SECONDARY_WEEKLY", with: "0.6")
        let usage = try #require(usage(await fetch(output: report)))
        #expect(usage.windows.map(\.name) == ["Weekly", "5-hour", "Claude and GPT models · Weekly"])
        let secondary = try #require(usage.windows.last)
        #expect(abs(secondary.utilization - 0.4) < 1e-12)
        #expect(secondary.resetsAt == nil)
        #expect(Set(usage.windows.map(\.id)).count == 3)
    }

    @Test("A missing or signed-out CLI asks for sign-in; a throttled account backs off; other failures stay displayable")
    func planUsageFailures() async {
        let missing = await GeminiUsageAdapter.fetch { nil }
        let signedOut = await fetch(succeeded: false, error: "Error: You are not logged into Antigravity.\n")
        let throttled = await fetch(succeeded: false, error: "rpc error: code = ResourceExhausted desc = RESOURCE_EXHAUSTED")
        let garbled = await fetch(output: "Fetching usage… not json")
        let noGroups = await fetch(output: #"{"status":"SUCCESS","command":{"name":"usage","data":{}}}"#)
        let crashed = await fetch(succeeded: false, output: Self.usageReport, error: "panic: redesign in progress")

        if case .notSignedIn = missing {} else { Issue.record("A missing CLI should ask for setup, got \(missing)") }
        if case .notSignedIn = signedOut {} else { Issue.record("Expected notSignedIn, got \(signedOut)") }
        if case .rateLimited(let retryAfter) = throttled {
            #expect(retryAfter == nil)
        } else {
            Issue.record("Expected rateLimited, got \(throttled)")
        }
        for result in [garbled, noGroups, crashed] {
            guard case .failure(let message) = result else {
                Issue.record("Expected a failure, got \(result)")
                continue
            }
            #expect(message == GeminiUsageAdapter.failureMessage)
        }
    }

    @Test("The usage command keeps its log out of the CLI's log directory")
    func usageCommandArguments() {
        // `--log-file` is a global flag: after the subcommand the CLI rejects it.
        #expect(GeminiUsageAdapter.arguments == ["--log-file", "/dev/null", "usage", "--json"])
    }
}
