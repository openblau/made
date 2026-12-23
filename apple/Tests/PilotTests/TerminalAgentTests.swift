import Foundation
import Testing
@testable import Pilot

/// The rules deciding whether a process running under a terminal pane's shell
/// is a coding agent. Real installs vary a lot in shape — native binaries,
/// version-numbered executables, and npm shims that exec a JS runtime — and a
/// false positive puts a wrong badge on the tab, so the negative cases matter
/// as much as the positive ones.
@Suite("Terminal agent process matching")
struct TerminalAgentTests {
    // MARK: - Native installs

    @Test
    func matchesNativeBinaryByName() {
        let agent = TerminalAgent.match(
            executablePath: "/Users/j/.local/bin/claude",
            arguments: ["/Users/j/.local/bin/claude"]
        )
        #expect(agent == .claude)
    }

    /// Claude Code's native install execs a version-numbered file, so the
    /// basename carries no agent name at all — only the enclosing directory.
    @Test
    func matchesVersionedNativeBinaryByDirectory() {
        let agent = TerminalAgent.match(
            executablePath: "/Users/j/.local/share/claude/versions/2.1.215",
            arguments: ["/Users/j/.local/share/claude/versions/2.1.215"]
        )
        #expect(agent == .claude)
    }

    @Test
    func matchesCodexVendorBinary() {
        let path = "/Users/j/.nvm/versions/node/v24.10.0/lib/node_modules/@openai/codex"
            + "/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex"
        #expect(TerminalAgent.match(executablePath: path, arguments: [path]) == .codex)
    }

    // MARK: - Script-runtime installs

    /// An npm install execs `node …/claude-code/cli.js`: the executable is the
    /// runtime, and only argv[1] names the agent.
    @Test
    func matchesNpmShimThroughScriptRuntime() {
        let agent = TerminalAgent.match(
            executablePath: "/usr/local/bin/node",
            arguments: ["node", "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"]
        )
        #expect(agent == .claude)
    }

    @Test
    func matchesAiderThroughPython() {
        let agent = TerminalAgent.match(
            executablePath: "/opt/homebrew/bin/python3",
            arguments: ["python3", "/opt/homebrew/lib/python3.12/site-packages/aider/main.py"]
        )
        #expect(agent == .aider)
        #expect(TerminalAgent.match(
            executablePath: "/opt/homebrew/bin/python3",
            arguments: ["python3", "-m", "aider"]
        ) == .aider)
    }

    @Test
    func matchesGoogleAgents() {
        #expect(TerminalAgent.match(executablePath: "/Users/j/.local/bin/agy", arguments: ["agy"]) == .agy)
        #expect(TerminalAgent.match(
            executablePath: "/opt/homebrew/Caskroom/antigravity-cli/1.2.0/agy",
            arguments: ["agy"]
        ) == .agy)
        #expect(TerminalAgent.match(executablePath: "/usr/local/bin/node", arguments: [
            "node", "/usr/local/lib/node_modules/@google/gemini-cli/bundle/gemini.js",
        ]) == .gemini)
        #expect(TerminalAgent.match(executablePath: "/usr/local/bin/node", arguments: [
            "node", "--no-warnings", "/usr/local/lib/node_modules/@google/gemini-cli/bundle/gemini.js",
        ]) == .gemini)
    }

    // MARK: - Cursor

    @Test
    func matchesCursorCLIWithoutMatchingIDELauncher() {
        // The `agent` and `cursor-agent` symlinks exec the bundled node binary
        // inside `~/.local/share/cursor-agent/versions/<ver>/`.
        #expect(TerminalAgent.match(
            executablePath: "/Users/j/.local/share/cursor-agent/versions/2026.12.01/node",
            arguments: [
                "/Users/j/.local/bin/agent",
                "--disable-sigusr1",
                "--use-system-ca",
                "/Users/j/.local/share/cursor-agent/versions/2026.12.01/index.js",
            ]
        ) == .cursor)
        #expect(TerminalAgent.match(
            executablePath: "/usr/local/bin/node",
            arguments: [
                "node",
                "--disable-sigusr1",
                "--use-system-ca",
                "/Users/j/.local/share/cursor-agent/versions/2026.12.01/index.js",
            ]
        ) == .cursor)
        #expect(TerminalAgent.match(
            executablePath: "/opt/homebrew/bin/cursor-agent",
            arguments: ["cursor-agent"]
        ) == .cursor)
        #expect(TerminalAgent.match(
            executablePath: "/usr/local/bin/cursor",
            arguments: ["cursor", "."]
        ) == nil)
    }

    // MARK: - OpenCode

    @Test
    func matchesOpenCodeInstalls() {
        #expect(TerminalAgent.match(
            executablePath: "/opt/homebrew/bin/opencode",
            arguments: ["opencode"]
        ) == .opencode)
        #expect(TerminalAgent.match(
            executablePath: "/usr/local/bin/node",
            arguments: ["node", "/usr/local/lib/node_modules/opencode-ai/bin/opencode"]
        ) == .opencode)
    }

    // MARK: - Kimi

    /// Kimi installs to `~/.kimi-code/bin/kimi` but execs with argv[0]
    /// `kimi-code`, so the executable basename and the argument vector
    /// disagree about its name. Both spellings have to resolve.
    @Test
    func matchesKimiByExecutablePath() {
        let agent = TerminalAgent.match(
            executablePath: "/Users/j/.kimi-code/bin/kimi",
            arguments: ["kimi-code"]
        )
        #expect(agent == .kimi)
    }

    @Test
    func matchesKimiByArgvName() {
        let agent = TerminalAgent.match(
            executablePath: nil,
            arguments: ["kimi-code"]
        )
        #expect(agent == .kimi)
    }

    // MARK: - Grok

    @Test
    func matchesGrokByExecutablePath() {
        let agent = TerminalAgent.match(
            executablePath: "/Users/j/.local/bin/grok",
            arguments: ["/Users/j/.local/bin/grok"]
        )
        #expect(agent == .grok)
        #expect(TerminalAgent.match(
            executablePath: "/Users/j/.grok/bin/grok-1.0.96",
            arguments: ["/Users/j/.grok/bin/grok-1.0.96"]
        ) == .grok)
        #expect(TerminalAgent.match(
            executablePath: "/usr/local/bin/grok-1.0.96",
            arguments: ["grok-1.0.96"]
        ) == .grok)
        #expect(TerminalAgent.match(
            executablePath: "/opt/homebrew/Caskroom/grok-build/1.0.0/grok",
            arguments: ["grok"]
        ) == .grok)
    }

    @Test
    func matchesGrokThroughScriptRuntime() {
        let agent = TerminalAgent.match(
            executablePath: "/usr/local/bin/node",
            arguments: ["node", "/usr/local/lib/node_modules/grok-cli/dist/cli.js"]
        )
        #expect(agent == .grok)
    }

    // MARK: - Non-agents

    /// The case that motivates restricting argv inspection to script runtimes:
    /// an editor opened on a file named after an agent is not the agent.
    @Test
    func doesNotMatchEditorOpenedOnAgentNamedFile() {
        let agent = TerminalAgent.match(
            executablePath: "/usr/bin/vim",
            arguments: ["vim", "/Users/j/project/claude.md"]
        )
        #expect(agent == nil)
    }

    @Test
    func doesNotMatchArbitraryArgumentsOfNonRuntime() {
        #expect(TerminalAgent.match(
            executablePath: "/bin/cat",
            arguments: ["cat", "/Users/j/.claude/settings.json"]
        ) == nil)
        #expect(TerminalAgent.match(
            executablePath: "/bin/cat",
            arguments: ["cat", "/Users/j/.grok/config.json"]
        ) == nil)
    }

    /// Component matching must not fire on a directory that merely embeds an
    /// agent name inside a longer word, nor on non-version hyphenated binaries.
    @Test
    func doesNotMatchSubstringOfLongerPathComponent() {
        #expect(TerminalAgent.match(
            executablePath: "/Users/j/src/notclaude/build/run",
            arguments: ["/Users/j/src/notclaude/build/run"]
        ) == nil)
        #expect(TerminalAgent.match(
            executablePath: "/usr/local/bin/claude-desktop",
            arguments: ["claude-desktop"]
        ) == nil)
    }

    @Test
    func doesNotMatchIdleShell() {
        #expect(TerminalAgent.match(executablePath: "/bin/zsh", arguments: ["-zsh"]) == nil)
    }

    @Test
    func doesNotMatchBareScriptRuntime() {
        #expect(TerminalAgent.match(
            executablePath: "/usr/local/bin/node",
            arguments: ["node", "/Users/j/src/app/server.js"]
        ) == nil)
        #expect(TerminalAgent.match(
            executablePath: "/usr/local/bin/node",
            arguments: ["node", "/Users/j/src/app/server.js", "--claude"]
        ) == nil)
        #expect(TerminalAgent.match(
            executablePath: "/opt/homebrew/bin/python3",
            arguments: ["python3", "-c", "import claude"]
        ) == nil)
    }

    @Test
    func returnsNilWithoutAnyProcessInformation() {
        #expect(TerminalAgent.match(executablePath: nil, arguments: []) == nil)
    }

    @Test("Every ChatAgent CLI executable resolves to a TerminalAgent")
    func coversEveryChatAgentCLI() {
        for chatAgent in ChatAgent.allCases {
            let cliName = chatAgent.launchPlan.wrappedCLI?.name ?? chatAgent.launchPlan.executableName
            let matched = TerminalAgent.match(executablePath: "/usr/local/bin/\(cliName)", arguments: [cliName])
            #expect(matched != nil, "Missing TerminalAgent matching for ChatAgent.\(chatAgent.rawValue) (\(cliName))")
        }
    }
}

@Suite("Terminal foreground activity")
struct TerminalProcessActivityTests {
    @Test
    func detectsGoogleAgentProgressWithVisibleComposer() {
        #expect(TerminalAgent.agy.needsVisibleTerminalContentsForActivity)
        #expect(TerminalAgent.gemini.needsVisibleTerminalContentsForActivity)
        #expect(TerminalAgent.agy.activity(
            cursorVisible: true, visibleTerminalContents: "esc to cancel      auto · Gemini"
        ) == .running)
        #expect(TerminalAgent.agy.activity(
            cursorVisible: false, visibleTerminalContents: "Type a message"
        ) == .idle)
        #expect(TerminalAgent.gemini.activity(
            cursorVisible: true, visibleTerminalContents: "Working (esc to cancel, 12s)"
        ) == .running)
        #expect(TerminalAgent.gemini.activity(
            cursorVisible: true, visibleTerminalContents: "(Press Enter to submit, Esc to cancel)"
        ) == .idle)
    }

    @Test("Interactive shells are idle")
    func classifiesInteractiveShellsAsIdle() {
        #expect(TerminalProcessActivity.classify(currentCommand: "zsh") == .idle)
        #expect(TerminalProcessActivity.classify(currentCommand: "-bash") == .idle)
        #expect(TerminalProcessActivity.classify(currentCommand: "/opt/homebrew/bin/fish") == .idle)
    }

    @Test("Foreground commands are running")
    func classifiesForegroundCommandsAsRunning() {
        #expect(TerminalProcessActivity.classify(currentCommand: "turbo") == .running)
        #expect(TerminalProcessActivity.classify(currentCommand: "bun") == .running)
        #expect(TerminalProcessActivity.classify(currentCommand: "/usr/local/bin/node") == .running)
    }

    @Test("Missing tmux output is idle")
    func classifiesMissingCommandAsIdle() {
        #expect(TerminalProcessActivity.classify(currentCommand: nil) == .idle)
        #expect(TerminalProcessActivity.classify(currentCommand: " \n") == .idle)
    }

    @Test("Native cursor distinguishes working agents from agents awaiting input")
    func classifiesAgentCursorActivity() {
        #expect(TerminalAgent.claude.activity(cursorVisible: true) == .idle)
        #expect(TerminalAgent.claude.activity(cursorVisible: false) == .running)
    }

    @Test("Claude background work is active even while its composer cursor is visible")
    func classifiesClaudeBackgroundActivity() {
        let contents = """
        · Slithering… (1m 36s · ↓ 1.0k tokens)
        ───────────────────────────────────────
        ❯
        ───────────────────────────────────────
        ⏵⏵ bypass permissions on · esc to interrupt · ← 2 agents
        """
        #expect(
            TerminalAgent.claude.activity(
                cursorVisible: true,
                visibleTerminalContents: contents
            ) == .running
        )
    }

    @Test("An idle Grok composer has no active status")
    func classifiesIdleGrokComposer() {
        let contents = """
        Worked for 16m27s           stop  [hooks: 1]

        ╭──────────────────────────────╮
        │ ❯ Build anything             │
        ╰──────── Grok 4.6 (xhigh) ─────╯
        Space:prompt  │  Enter:open  │  Ctrl+e:expand thinking
        """
        #expect(
            TerminalAgent.grok.activity(
                cursorVisible: false,
                visibleTerminalContents: contents
            ) == .idle
        )
    }

    @Test("A Grok background command counts as active work")
    func classifiesGrokBackgroundActivity() {
        let contents = """
        Worked for 16m27s           stop  [hooks: 1]

        ○ 1 command still running

        ╭──────────────────────────────╮
        │ ❯ Build anything             │
        ╰──────── Grok 4.6 (xhigh) ─────╯
        """
        #expect(
            TerminalAgent.grok.activity(
                cursorVisible: false,
                visibleTerminalContents: contents
            ) == .running
        )
    }

    @Test("Grok working statuses are active")
    func classifiesActiveGrokStatus() {
        let contents = """
        ╭──────────────────────────────╮
        │ ❯ Add the terminal counter   │
        ╰──────────────────────────────╯
        ⠋ Running tool
        """
        #expect(
            TerminalAgent.grok.activity(
                cursorVisible: false,
                visibleTerminalContents: contents
            ) == .running
        )
    }

    @Test("Codex active turn is detected even while its composer cursor is visible")
    func classifiesCodexActivityWithVisibleComposer() {
        #expect(TerminalAgent.codex.needsVisibleTerminalContentsForActivity)
        let activeContents = """
        • All 22 local test suites passed.

        • Testing local state detection (16m 03s • esc to interrupt) • 1 background t...
          └ Tip: Use /hooks to view and manage lifecycle hooks.


        › Ask Codex to do anything

          GPT-5.3-Astra xhigh fast · ~/Developer/joeblau/src/shortreel · Build multi-
          phone Skydive support · Main [default]
          ← for agents              Goal achieved (9m) · ▲ 1 warning · f2 to view
        """
        let idleContents = """
        • All 22 local test suites passed.

        › Ask Codex to do anything

          GPT-5.3-Astra xhigh fast · ~/Developer/joeblau/src/shortreel · Main [default]
        """
        #expect(
            TerminalAgent.codex.activity(
                cursorVisible: true,
                visibleTerminalContents: activeContents
            ) == .running
        )
        #expect(
            TerminalAgent.codex.activity(
                cursorVisible: true,
                visibleTerminalContents: idleContents
            ) == .idle
        )
        #expect(TerminalAgent.codex.activity(cursorVisible: false) == .running)
    }

    @Test("Trailing blank tmux rows do not hide inline TUI status lines, while interior blanks still isolate scrollback")
    func stripsTrailingBlankRowsOnly() {
        let freshCodexPane = """
        • Working (12s • esc to interrupt)
        › Ask Codex to do anything
        """ + String(repeating: "\n", count: 25)
        #expect(
            TerminalAgent.codex.activity(
                cursorVisible: true,
                visibleTerminalContents: freshCodexPane
            ) == .running
        )

        let freshClaudePane = """
        ❯
        ⏵⏵ bypass permissions on · esc to interrupt
        """ + String(repeating: "\n", count: 20)
        #expect(
            TerminalAgent.claude.activity(
                cursorVisible: true,
                visibleTerminalContents: freshClaudePane
            ) == .running
        )

        let altScreenWithOldMention = """
        Here is the snippet: esc to interrupt
        """ + String(repeating: "\n", count: 20) + """
        › Ask Codex to do anything
        """
        #expect(
            TerminalAgent.codex.activity(
                cursorVisible: true,
                visibleTerminalContents: altScreenWithOldMention
            ) == .idle
        )
    }

    @Test("Cursor CLI distinguishes idle from active Ink TUI states")
    func classifiesCursorActivity() {
        #expect(TerminalAgent.cursor.needsVisibleTerminalContentsForActivity)
        let idleContents = """
        ┌─────────────────────────────────────────────────┐
        │ → Plan, search, build anything                  │
        └─────────────────────────────────────────────────┘
          Auto · /commands · @files
        """
        let activeStopHint = """
        ⠰⠰ Working  12s · 1.2k tokens
        ┌─────────────────────────────────────────────────┐
        │ → Add a follow-up                ctrl+c to stop │
        └─────────────────────────────────────────────────┘
        """
        let activeSpinnerWhileTyping = """
        ⠀⠞ Thinking  8s · 400 tokens
          Tip: Use /run-everything for Run Everything.
        ┌─────────────────────────────────────────────────┐
        │ → also add unit tests                           │
        └─────────────────────────────────────────────────┘
        """
        #expect(
            TerminalAgent.cursor.activity(
                cursorVisible: false,
                visibleTerminalContents: idleContents
            ) == .idle
        )
        #expect(
            TerminalAgent.cursor.activity(
                cursorVisible: false,
                visibleTerminalContents: activeStopHint
            ) == .running
        )
        #expect(
            TerminalAgent.cursor.activity(
                cursorVisible: false,
                visibleTerminalContents: activeSpinnerWhileTyping
            ) == .running
        )
    }

    @Test("OpenCode distinguishes idle from active footer hints")
    func classifiesOpenCodeActivity() {
        #expect(TerminalAgent.opencode.needsVisibleTerminalContentsForActivity)
        let idleContents = """
        ┃ Ask anything...
          tab agents   ctrl+p commands
        """
        let activeContents = """
        ┃ Ask anything...
          esc interrupt   ctrl+p commands
        """
        let armedInterruptContents = """
        ┃ Ask anything...
          press ESC again to interrupt
        """
        #expect(
            TerminalAgent.opencode.activity(
                cursorVisible: false,
                visibleTerminalContents: idleContents
            ) == .idle
        )
        #expect(
            TerminalAgent.opencode.activity(
                cursorVisible: false,
                visibleTerminalContents: activeContents
            ) == .running
        )
        #expect(
            TerminalAgent.opencode.activity(
                cursorVisible: false,
                visibleTerminalContents: armedInterruptContents
            ) == .running
        )
    }

    @Test("Grok cancel-turn hint counts as active work")
    func classifiesGrokCancelHint() {
        let contents = """
        ╭──────────────────────────────╮
        │ ❯ Add tests                  │
        ╰──────────────────────────────╯
        Ctrl+c to cancel the turn
        """
        #expect(
            TerminalAgent.grok.activity(
                cursorVisible: false,
                visibleTerminalContents: contents
            ) == .running
        )
    }

    @Test("Aider reads native cursor visibility without capturing terminal contents")
    func classifiesAiderActivity() {
        #expect(!TerminalAgent.aider.needsVisibleTerminalContentsForActivity)
        #expect(TerminalAgent.aider.activity(cursorVisible: true) == .idle)
        #expect(TerminalAgent.aider.activity(cursorVisible: false) == .running)
    }

    @Test("Kimi status distinguishes an active coder from its idle model label")
    func classifiesKimiStatus() {
        let idleContents = """
        ╭──────────────────────────────╮
        │ >                            │
        ╰──────────────────────────────╯
        auto  K3 thinking: high
        """
        let activeContents = """
        ⠸ thinking...
        Coder Agent Running (Fix IMG-1 icon system)
        """
        #expect(
            TerminalAgent.kimi.activity(
                cursorVisible: false,
                visibleTerminalContents: idleContents
            ) == .idle
        )
        #expect(
            TerminalAgent.kimi.activity(
                cursorVisible: false,
                visibleTerminalContents: activeContents
            ) == .running
        )
    }
}

@Suite("Terminal fast commands")
struct TerminalFastCommandTests {
    @Test("Commands persist independently for each terminal pane")
    func commandsAreStoredPerPane() throws {
        let suiteName = "TerminalFastCommandTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let firstPaneID = UUID()
        let secondPaneID = UUID()

        TerminalFastCommandStore.setCommand("bun dev", for: firstPaneID, defaults: defaults)
        TerminalFastCommandStore.setCommand("swift test", for: secondPaneID, defaults: defaults)

        let reopened = try #require(UserDefaults(suiteName: suiteName))
        #expect(TerminalFastCommandStore.command(for: firstPaneID, defaults: reopened) == "bun dev")
        #expect(TerminalFastCommandStore.command(for: secondPaneID, defaults: reopened) == "swift test")

        TerminalFastCommandStore.removeCommand(for: firstPaneID, defaults: defaults)
        #expect(TerminalFastCommandStore.command(for: firstPaneID, defaults: defaults).isEmpty)
        #expect(TerminalFastCommandStore.command(for: secondPaneID, defaults: defaults) == "swift test")
    }

    @Test("Only non-empty commands can execute")
    func executableCommandsAreTrimmed() {
        #expect(TerminalFastCommandStore.executableCommand(from: "  bun dev  ") == "bun dev")
        #expect(TerminalFastCommandStore.executableCommand(from: "\n\t ") == nil)
    }

    @MainActor
    @Test("The shortcut follows a collapsed terminal, excluding new tabs and other pane kinds")
    func collapsedCommandSelection() {
        let pane = Pane(kind: .terminal)
        pane.isCollapsed = true
        defer {
            pane.isChoosingMode = false
            TerminalFastCommandStore.removeCommand(for: pane.id)
        }
        #expect(TerminalFastCommand(pane: pane) == nil)
        TerminalFastCommandStore.setCommand("make test", for: pane.id)
        #expect(TerminalFastCommand(pane: pane) != nil)
        pane.isChoosingMode = true
        #expect(TerminalFastCommand(pane: pane) == nil)
        pane.isChoosingMode = false
        pane.kind = .editor
        #expect(TerminalFastCommand(pane: pane) == nil)
    }

    @Test("A running process turns the run button into restart")
    @MainActor
    func runButtonShowsRestartWhileRunning() {
        let idle = TerminalFastCommandToolbarActions.runButtonPresentation(command: "bun dev", activity: .idle)
        #expect(idle.symbol == "play.fill" && idle.label == "Run Fast Command")
        let running = TerminalFastCommandToolbarActions.runButtonPresentation(command: "bun dev", activity: .running)
        #expect(running.symbol == "arrow.clockwise" && running.label == "Restart Fast Command")
        #expect(running.toolTip.contains("bun dev"))
        let unset = TerminalFastCommandToolbarActions.runButtonPresentation(command: nil, activity: .running)
        #expect(unset.symbol == "play.fill")
    }

    @Test("Clearing a command removes its preference")
    func clearingCommandRemovesPreference() throws {
        let suiteName = "TerminalFastCommandTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let paneID = UUID()

        TerminalFastCommandStore.setCommand("make serve", for: paneID, defaults: defaults)
        TerminalFastCommandStore.setCommand("", for: paneID, defaults: defaults)

        #expect(TerminalFastCommandStore.command(for: paneID, defaults: defaults).isEmpty)
    }
}
