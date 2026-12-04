import Foundation

private typealias JSON = UsageJSON

/// Reads Gemini plan usage by asking the Antigravity CLI (`agy`) for it.
///
/// Unlike every other provider, Pilot never reads this one's credentials.
/// Antigravity keeps its Google sign-in in the Keychain and refreshes its
/// hourly tokens itself, and `agy usage --json` already prints the limits its
/// own usage screen shows. Running that command leaves the sign-in entirely
/// inside the CLI; Pilot only reads what it prints.
enum GeminiUsageAdapter {
    static let executableName = "agy"
    /// `--log-file` is a global flag, so it precedes the subcommand. Without
    /// it every poll would add a file to the CLI's log directory and repoint
    /// its `cli.log` link away from the user's own last session.
    static let arguments = ["--log-file", "/dev/null", "usage", "--json"]
    static let failureMessage = "Gemini: couldn’t read plan usage from the Antigravity CLI."

    /// The CLI's output is untrusted input: bound what one report can add.
    private static let maxGroups = 8
    private static let maxBucketsPerGroup = 8
    private static let maxNameLength = 40

    /// What one run of the usage command produced.
    struct CommandOutput: Sendable {
        /// Whether the command exited with status zero.
        let succeeded: Bool
        let standardOutput: Data
        var standardError = Data()
    }

    /// Runs the usage command, or returns `nil` when the CLI is not
    /// installed. Injectable so tests never launch a real process.
    typealias Command = @Sendable () async -> CommandOutput?

    static let liveCommand: Command = {
        guard let executable = await locateExecutable() else { return nil }
        let invocation = ProcessInvocation(
            executableURL: executable,
            arguments: arguments,
            // The CLI reads project configuration from its working
            // directory; an empty one keeps this a pure account query.
            currentDirectoryURL: FileManager.default.temporaryDirectory,
            timeout: .seconds(30),
            standardOutputLimit: 256 * 1_024,
            standardErrorLimit: 64 * 1_024
        )
        do {
            let result = try await ProcessRunner.run(invocation)
            return CommandOutput(
                succeeded: true,
                standardOutput: result.standardOutput,
                standardError: result.standardError
            )
        } catch let error as ProcessRunnerError {
            return CommandOutput(
                succeeded: false,
                standardOutput: error.result?.standardOutput ?? Data(),
                standardError: error.result?.standardError ?? Data()
            )
        } catch {
            return CommandOutput(succeeded: false, standardOutput: Data())
        }
    }

    /// Checks the app's own PATH and the usual install directories first
    /// (`agy install` uses `~/.local/bin`), and only then pays for a login
    /// shell to learn the user's PATH.
    static func locateExecutable() async -> URL? {
        if let url = ChatAgentLauncher.locate(
            executableName,
            searchPath: ProcessInfo.processInfo.environment["PATH"],
            fallbackDirectories: ChatAgentLauncher.fallbackSearchDirectories(home: NSHomeDirectory())
        ) {
            return url
        }
        let shellPath = await LoginShellEnvironment.shared.environment()["PATH"]
        return ChatAgentLauncher.locate(executableName, searchPath: shellPath, fallbackDirectories: [])
    }

    static func fetch(command: Command = liveCommand) async -> ProviderFetch {
        guard let output = await command() else { return .notSignedIn }
        if output.succeeded,
           let root = try? JSONSerialization.jsonObject(with: output.standardOutput) as? [String: Any],
           let usage = parse(root) {
            return .success(usage)
        }
        return classifyFailure(output)
    }

    /// A signed-out CLI and a throttled account both fail the command; tell
    /// them apart from what it printed so the card can say which, and so a
    /// throttled account backs off instead of being asked again.
    private static func classifyFailure(_ output: CommandOutput) -> ProviderFetch {
        // Whitespace is collapsed and a space leads the text so the phrases
        // match whole words ("sign in", never "design in").
        let text = " " + [output.standardError, output.standardOutput]
            .map { String(decoding: $0.prefix(16 * 1_024), as: UTF8.self) }
            .joined(separator: " ")
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if [" not logged in", " logged into ", " log in", " sign in", "unauthenticated"]
            .contains(where: text.contains) {
            return .notSignedIn
        }
        if ["resource_exhausted", "resource exhausted", "rate limit", "too many requests"]
            .contains(where: text.contains) {
            return .rateLimited(retryAfter: nil)
        }
        return .failure(failureMessage)
    }

    /// Parses the usage report: groups of models that share limits, each with
    /// a bucket per window. Returns `nil` when the report carries no groups
    /// at all, which is an error reply rather than an empty plan.
    ///
    /// The group that names Gemini is the plan itself. Antigravity also meters
    /// the Claude and GPT models it serves in their own group; those limits
    /// are listed, under the group's name, only once they have been used, so
    /// an account that never touches them keeps a two-line card.
    static func parse(_ root: [String: Any]) -> ProviderUsage? {
        guard let command = JSON.dictionary(root, keys: ["command"]),
              let data = JSON.dictionary(command, keys: ["data"]),
              let rawGroups = data["groups"] as? [Any] else { return nil }

        let groups = rawGroups.prefix(maxGroups).compactMap { $0 as? [String: Any] }
        let primaryIndex = groups.firstIndex {
            JSON.string($0, keys: ["name"])?.localizedCaseInsensitiveContains("gemini") == true
        } ?? 0
        var primary: [UsageWindow] = []
        var secondary: [UsageWindow] = []
        for (groupIndex, group) in groups.enumerated() {
            let isPrimary = groupIndex == primaryIndex
            let groupName = JSON.string(group, keys: ["name"]).map { String($0.prefix(maxNameLength)) }
            let buckets = (group["buckets"] as? [Any] ?? []).prefix(maxBucketsPerGroup)
            for (bucketIndex, rawBucket) in buckets.enumerated() {
                guard let bucket = rawBucket as? [String: Any],
                      let remaining = JSON.number(bucket, keys: ["remaining_fraction", "remainingFraction"]),
                      remaining.isFinite else { continue }
                let utilization = min(max(1 - remaining, 0), 1)
                guard isPrimary || utilization > 0 else { continue }
                let label = windowLabel(bucket)
                let window = UsageWindow(
                    id: "gemini-\(groupIndex)-\(bucketIndex)",
                    name: isPrimary ? label : [groupName, label].compactMap { $0 }.joined(separator: " · "),
                    utilization: utilization,
                    resetsAt: resetDate(bucket)
                )
                if isPrimary { primary.append(window) } else { secondary.append(window) }
            }
        }
        return ProviderUsage(planLabel: nil, windows: primary + secondary)
    }

    /// Names a bucket from its window code ("5h", "weekly") the way the other
    /// cards name theirs, falling back to the CLI's own title.
    private static func windowLabel(_ bucket: [String: Any]) -> String {
        let window = JSON.string(bucket, keys: ["window"])?.lowercased() ?? ""
        if window.hasSuffix("h"), let hours = Int(window.dropLast()), hours > 0 {
            return "\(hours)-hour"
        }
        switch window {
        case "daily": return "Daily"
        case "weekly": return "Weekly"
        case "monthly": return "Monthly"
        default: break
        }
        guard var title = JSON.string(bucket, keys: ["name"]) else { return "Usage" }
        // The CLI titles a bucket by what remains ("Weekly Limit Remaining");
        // the card shows what is used.
        if title.lowercased().hasSuffix(" remaining") { title.removeLast(" remaining".count) }
        return String(title.prefix(maxNameLength))
    }

    /// An unused window reports the Unix epoch as its reset time.
    private static func resetDate(_ bucket: [String: Any]) -> Date? {
        guard let date = JSON.date(JSON.value(bucket, keys: ["reset_time", "resetTime"])),
              date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }
}
