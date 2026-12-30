import AppKit
import Testing
@testable import Pilot

/// The model picker inside a live pane, against shell agents that answer
/// `session/new` with the probe fixtures and log every later request.
// These tests open transient popovers and share AppKit's key-window state.
@Suite("Agent model picker integration", .serialized)
@MainActor
struct AgentModelPickerIntegrationTests {
    struct Label: Sendable, CustomTestStringConvertible {
        var agent: ChatAgent
        var model: String
        var reasoning: String?
        var testDescription: String { agent.rawValue }
    }

    nonisolated static let labels: [Label] = [
        Label(agent: .claude, model: "Opus 5.5", reasoning: "High"),
        Label(agent: .codex, model: "6 Astra", reasoning: "Extra High"),
        Label(agent: .kimi, model: "K3.1 Pro Highspeed 2x Usage Cost", reasoning: "High"),
        Label(agent: .grok, model: "Grok 4.7 Fast", reasoning: "Medium"),
        Label(agent: .cursor, model: "grok-4.7", reasoning: nil),
        Label(agent: .gemini, model: "Gemini 4 Neon", reasoning: "High"),
    ]

    @Test("Opening the picker automatically loads unused providers without changing the conversation")
    func automaticallyDiscoversProviderModels() async throws {
        let harness = try Harness(.cursor)
        defer { harness.close() }
        try await harness.waitUntil { harness.session.phase == .ready }
        let sessionID = harness.session.rootSessionID
        harness.session.draft = "Keep my draft"
        let catalog = AgentModelCatalog(defaults: harness.defaults)
        #expect(catalog.snapshot(for: .claude) == nil && catalog.snapshot(for: .codex) == nil)
        harness.layout()
        let picker = harness.controller.modelPicker
        picker.show()
        picker.handle(.selectTab(.agent(.claude)))
        let view = try #require(picker.picker)
        #expect(view.state.rows.first?.name == "Loading Claude models…")
        #expect(view.state.rows.first?.isEnabled == false)
        try await harness.waitUntil { ChatAgent.allCases.allSatisfy { catalog.snapshot(for: $0) != nil } }
        try await harness.waitUntil { view.state.rows.first?.isPlaceholder == false }
        for agent in [ChatAgent.claude, .codex, .gemini] {
            picker.handle(.selectTab(.agent(agent)))
            let expected = try #require(ACPSessionConfig(ACPProbeFixtures.result(agent))?.model)
            #expect(view.state.rows.map(\.modelID) == expected.choices.map(\.id))
            #expect(view.state.rows.allSatisfy { $0.isEnabled && !$0.isCurrent })
            #expect(try harness.files.methods(agent).isEmpty, "Discovery sends no prompt or configuration changes")
            #expect(try harness.files.launchCount(agent) == 1)
        }
        #expect(harness.session.agent == .cursor && harness.session.rootSessionID == sessionID)
        #expect(harness.session.draft == "Keep my draft" && harness.session.phase == .ready)
        picker.close()
        picker.show()
        picker.handle(.selectTab(.agent(.codex)))
        #expect(picker.picker?.state.rows.first?.isPlaceholder == false)
        #expect(try harness.files.launchCount(.codex) == 1, "Reopening uses the cached catalog")
    }

    @Test("Failed discovery offers an inline retry without switching providers")
    func discoveryCanRetry() async throws {
        let harness = try Harness(.cursor)
        defer { harness.close() }
        try await harness.waitUntil { harness.session.phase == .ready }
        try harness.files.replyNew(.claude, [:])
        harness.layout()
        let picker = harness.controller.modelPicker
        picker.show()
        picker.handle(.selectTab(.agent(.claude)))
        let view = try #require(picker.picker)
        try await harness.waitUntil { view.state.rows.first?.name == "Retry loading Claude models" }
        #expect(view.state.rows.first?.detail == "Claude did not return any models.")
        #expect(view.state.rows.first?.isEnabled == true)
        #expect(harness.session.agent == .cursor)
        try harness.files.replyNew(.claude, ACPProbeFixtures.result(.claude))
        view.select(rowAt: 0)
        try await harness.waitUntil { view.state.rows.first?.isPlaceholder == false }
        #expect(view.state.rows.contains { $0.modelID == "opus" })
        #expect(harness.session.agent == .cursor && picker.isShown)
        #expect(try harness.files.launchCount(.claude) == 2)
    }

    @Test("Discovery stops an unresponsive agent on timeout or cancellation", arguments: [false, true])
    func discoveryStopsWaiting(cancel: Bool) async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ModelDiscovery-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = #"""
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        read -r _
        printf 'waiting' > "$DIR/waiting"
        while read -r _; do :; done
        printf 'stopped' > "$DIR/stopped"
        """#
        let config = ACPConnection.LaunchConfiguration(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script], environment: ["DIR": directory.path], currentDirectory: directory)
        let task = Task {
            try await AgentModelDiscovery.load(agent: .claude, workingDirectory: directory.path,
                resolveLaunch: { _, _ in .success(config) }, timeout: cancel ? .seconds(30) : .milliseconds(200))
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: directory.appendingPathComponent("waiting").path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("waiting").path))
        if cancel { task.cancel() }
        do {
            _ = try await task.value
            Issue.record("An unresponsive agent must not succeed")
        } catch {
            if cancel { #expect(error is CancellationError) } else {
                #expect(error as? ACPConnectionError == .timedOut(method: ACP.Method.newSession))
            }
        }
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("stopped").path))
    }

    @Test("Installed agents populate the picker", arguments: [ChatAgent.claude, .codex, .gemini])
    func installedAgentReview(agent: ChatAgent) async throws {
        guard let path = ProcessInfo.processInfo.environment["MADE_MODEL_DISCOVERY_REVIEW"] else { return }
        let harness = try Harness(.cursor)
        defer { harness.close() }
        try await harness.waitUntil { harness.session.phase == .ready }
        let config = try await AgentModelDiscovery.load(agent: agent, workingDirectory: NSTemporaryDirectory(),
                                                       resolveLaunch: AgentChatSession.loginShellLaunchResolver)
        let catalog = AgentModelCatalog(defaults: harness.defaults)
        #expect(catalog.record(config, for: agent))
        harness.layout()
        let picker = harness.controller.modelPicker
        picker.show()
        picker.handle(.selectTab(.agent(agent)))
        let controller = try #require(picker.picker)
        #expect(!controller.state.rows.isEmpty && controller.state.rows.allSatisfy { !$0.isPlaceholder && $0.isEnabled })
        controller.view.layoutSubtreeIfNeeded()
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await SnapshotCapture.png(controller.view).write(to: directory.appendingPathComponent(agent.rawValue + ".png"))
    }

    @Test("The trigger reads `{model} {reasoning}` for each agent, and session/new fills the catalog", arguments: labels)
    func triggerLabelAndCatalog(_ expected: Label) async throws {
        let label = AgentModelPickerController.triggerLabel(ACPSessionConfig(try ACPProbeFixtures.result(expected.agent)))
        #expect(label.model == expected.model && label.reasoning == expected.reasoning)

        let harness = try Harness(expected.agent)
        defer { harness.close() }
        try await harness.waitUntil { harness.session.phase == .ready }
        let trigger = harness.controller.modelPicker.trigger
        #expect(trigger.accessibilityIdentifier() == "agent-chat.agent")
        #expect(trigger.accessibilityLabel() == "Model and provider")
        #expect(trigger.agent == expected.agent)
        let text = [expected.model, expected.reasoning].compactMap { $0 }.joined(separator: " ")
        try await harness.waitUntil { trigger.label.stringValue == text }
        let snapshot = try #require(AgentModelCatalog(defaults: harness.defaults).snapshot(for: expected.agent))
        #expect(snapshot.models.count == harness.session.config?.model?.choices.count)
        #expect(snapshot.currentModelID == harness.session.config?.model?.currentID)
    }

    @Test("Agent startup stays centered in split panes and leaves the conversation untouched")
    func startupPresentation() async throws {
        let harness = try Harness(.kimi, holdingSessionNew: true)
        defer { harness.close() }
        let controller = harness.controller
        let views = Harness.descendants(of: controller.view)
        let spinner = try #require(views.first { $0.accessibilityIdentifier() == "agent-chat.starting" } as? NSProgressIndicator)
        let label = try #require(views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Starting Kimi…" })
        #expect(spinner.accessibilityLabel() == label.stringValue)
        #expect(controller.timeline.rows.isEmpty)
        #expect(!harness.composer.isEditable)
        for width in [200, 720] {
            harness.window.setContentSize(NSSize(width: width, height: 600))
            harness.layout()
            let transcript = controller.transcriptScroll
            for view in [spinner, label] {
                let frame = transcript.convert(view.bounds, from: view)
                #expect(!view.isHiddenOrHasHiddenAncestor && !frame.isEmpty)
                #expect(transcript.bounds.contains(frame))
                #expect(abs(frame.midX - transcript.bounds.midX) < 1)
                #expect(abs(frame.midY - transcript.bounds.midY) < 48)
            }
            if let path = ProcessInfo.processInfo.environment["MADE_TOOL_REVIEW_OUTPUT"] {
                let output = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try await SnapshotCapture.writeBoth(harness.window, to: output, name: "agent-startup-\(width)")
            }
        }
        harness.files.release(.kimi)
        try await harness.waitUntil { harness.composer.isEditable }
        #expect(spinner.isHiddenOrHasHiddenAncestor)
        #expect(label.stringValue.hasPrefix("Ask Kimi about "))
        #expect(controller.timeline.rows.isEmpty)

        harness.session.draft = "Hello"
        harness.session.send()
        try await harness.waitUntil { harness.session.phase == .ready && !controller.timeline.rows.isEmpty }
        let history = controller.timeline.rows.map(\.id)
        try harness.files.hold(.kimi)
        harness.session.restart()
        try await harness.waitUntil { !harness.composer.isEditable }
        #expect(controller.timeline.rows.map(\.id) == history)
        #expect(spinner.isHiddenOrHasHiddenAncestor)
        #expect(!controller.transcriptScroll.isHidden)
        harness.files.release(.kimi)
        try await harness.waitUntil { harness.composer.isEditable }
    }

    @Test("Opened while the running agent starts, the picker says it is loading, then lists the models once ready")
    func pickerOpenedWhileStartingRefreshesWhenReady() async throws {
        let harness = try Harness(.cursor, holdingSessionNew: true)
        defer { harness.close() }
        try await harness.waitUntil { harness.session.phase == .starting }
        harness.layout()
        let picker = harness.controller.modelPicker
        picker.trigger.performClick(nil)
        #expect(picker.isShown)
        let view = try #require(picker.picker)
        #expect(view.state.selectedTab == .agent(.cursor))
        #expect(view.state.rows.map(\.name) == ["Loading Cursor models…"])
        #expect(view.state.rows.allSatisfy { $0.isPlaceholder && !$0.isEnabled })
        // A click on the placeholder selects nothing and keeps the popover open.
        picker.handle(.selectModel(agent: .cursor, modelID: ""))
        #expect(harness.session.pendingModel == nil && picker.isShown)

        harness.files.release(.cursor)
        try await harness.waitUntil { harness.session.phase == .ready }
        // The pane's observation refreshes the open popover.
        try await harness.waitUntil { view.state.rows.count == 47 }
        #expect(view.state.rows.filter(\.isCurrent).map(\.modelID) == ["grok-4.7[context=256k,reasoning_effort=high,fast=true]"])
        #expect(view.state.rows.allSatisfy { !$0.isPlaceholder })
        #expect(view.state.isEditable)
        picker.close()
    }

    @Test("The trigger opens the picker on the running agent; Esc closes it and returns focus to the composer")
    func popoverOpensAndCloses() async throws {
        let harness = try Harness(.codex)
        defer { harness.close() }
        try await harness.waitUntil { harness.session.phase == .ready }
        harness.layout()
        let picker = harness.controller.modelPicker
        harness.window.makeFirstResponder(nil)
        picker.trigger.performClick(nil)
        #expect(picker.isShown)
        let view = try #require(picker.picker)
        #expect(view.state.selectedTab == .agent(.codex))
        #expect(view.state.rows.map(\.modelID).prefix(2) == ["gpt-6.1-sol", "gpt-6-astra"])
        #expect(view.state.rows.filter(\.isCurrent).map(\.modelID) == ["gpt-6-astra"])
        #expect(view.state.reasoningTitle == "6 Astra")
        #expect(view.state.reasoning.first { $0.isCurrent }?.name == "Extra High")
        #expect(view.state.fast?.currentID == "off" && view.state.modeName == "Auto review" && !view.state.modeIsUnrestricted)
        #expect(view.state.isEditable && view.isFooterVisible && view.isReasoningVisible)
        #expect(view.visibleRows.count == AgentModelPickerMetrics.collapsedRowCount)

        // A refresh while open keeps the search text.
        view.searchField.stringValue = "sol"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: view.searchField))
        harness.controller.modelPicker.handle(.selectTab(.agent(.claude)))
        #expect(view.state.selectedTab == .agent(.claude) && view.state.rows.first?.isPlaceholder == true)
        #expect(view.state.reasoningTitle == nil && view.state.modeName == nil, "Reasoning and the footer belong to the running tab")
        harness.controller.modelPicker.handle(.selectTab(.agent(.codex)))
        harness.controller.modelPicker.refresh()
        #expect(view.searchField.stringValue == "sol")
        #expect(view.visibleRows.map(\.modelID) == ["gpt-6.1-sol", "gpt-6-sol", "gpt-5.6-sol"])

        view.view.cancelOperation(nil)
        try await harness.waitUntil { !picker.isShown && picker.picker == nil }
        // AppKit may reassign first responder as the parent window becomes key
        // again; the pane re-asserts composer focus on the next turn. A host
        // that cannot make the window key (an inactive CI runner) doesn't
        // route first responder reliably, so focus is checked only when it can.
        guard NSApp.isActive || harness.window.isKeyWindow else { return }
        try await harness.waitUntil { harness.window.firstResponder === harness.composer }
        #expect(harness.window.firstResponder === harness.composer, "Closing the picker returns focus to the composer")
    }

    @Test("A glass grid cell applies its model before its effort and keeps providers on the right")
    func selectModelAndEffort() async throws {
        let harness = try Harness(.codex)
        defer { harness.close() }
        let codex = try ACPProbeFixtures.result(.codex)
        try harness.files.reply(.codex, 1, options(codex, current: ["model": "gpt-6.1-sol"]))
        try harness.files.reply(.codex, 2, options(codex, current: ["model": "gpt-6.1-sol", "reasoning_effort": "low"]))
        try await harness.waitUntil { harness.session.phase == .ready }
        harness.layout()
        let picker = harness.controller.modelPicker
        picker.show()
        let view = try #require(picker.picker)
        view.view.layoutSubtreeIfNeeded()
        let row = try #require(view.visibleRows.firstIndex { $0.modelID == "gpt-6.1-sol" })
        let column = try #require(view.state.reasoning.firstIndex { $0.id == "low" })
        let cell = view.effortCells[row][column]
        #expect(view.railButtons.allSatisfy { $0.frame.minX >= cell.convert(cell.bounds, to: view.root).maxX })
        cell.performClick(nil)
        try await harness.waitUntil { harness.session.config?.thoughtLevel?.currentID == "low" && !harness.session.isChangingModel }
        #expect(harness.session.config?.model?.currentID == "gpt-6.1-sol")
        #expect(try harness.requests(.codex).suffix(2) == [
            ["configId": "model", "value": "gpt-6.1-sol"], ["configId": "reasoning_effort", "value": "low"]
        ])
    }

    @Test("Model, reasoning, Fast and mode choices send set_config_option and show once acknowledged")
    func selectionsSendTheirRequests() async throws {
        let harness = try Harness(.codex)
        defer { harness.close() }
        let codex = try ACPProbeFixtures.result(.codex)
        try harness.files.reply(.codex, 1, options(codex, current: ["model": "gpt-6-luna"]))
        try harness.files.reply(.codex, 2, options(codex, current: ["model": "gpt-6.1-sol"]))
        try harness.files.reply(.codex, 3, options(codex, current: ["model": "gpt-6.1-sol", "reasoning_effort": "low"]))
        try harness.files.reply(.codex, 4, options(codex, current: ["model": "gpt-6.1-sol", "reasoning_effort": "low",
                                                                    "fast-mode": "on"]))
        try harness.files.reply(.codex, 5, options(codex, current: ["model": "gpt-6.1-sol", "reasoning_effort": "low",
                                                                    "fast-mode": "on", "mode": "read-only"]))
        try await harness.waitUntil { harness.session.phase == .ready }
        harness.layout()
        let picker = harness.controller.modelPicker
        picker.show()
        let view = try #require(picker.picker)

        // A row click keeps the popover open: Codex's reasoning column follows the model.
        view.expand()
        let luna = try #require(view.visibleRows.firstIndex { $0.modelID == "gpt-6-luna" })
        view.select(rowAt: luna)
        try await harness.waitUntil { harness.session.modelName == "6 Luna" && !harness.session.isChangingModel }
        #expect(try harness.requests(.codex).last == ["configId": "model", "value": "gpt-6-luna"])
        try await harness.waitUntil { picker.trigger.label.stringValue == "6 Luna Extra High" }
        #expect(picker.isShown && view.state.rows.first { $0.isCurrent }?.modelID == "gpt-6-luna")

        view.select(rowAt: 0)
        try await harness.waitUntil { harness.session.modelName == "6.1 Sol" && !harness.session.isChangingModel }
        #expect(try harness.requests(.codex).last == ["configId": "model", "value": "gpt-6.1-sol"])

        picker.handle(.selectReasoning("low"))
        try await harness.waitUntil { harness.session.config?.thoughtLevel?.currentID == "low" && !harness.session.isChangingModel }
        #expect(try harness.requests(.codex).last == ["configId": "reasoning_effort", "value": "low"])
        try await harness.waitUntil { !picker.isShown }
        try await harness.waitUntil { picker.trigger.label.stringValue == "6.1 Sol Low" }

        picker.show()
        picker.handle(.setFast("on"))
        try await harness.waitUntil { harness.session.config?.fast?.currentID == "on" && !harness.session.isChangingModel }
        #expect(try harness.requests(.codex).last == ["configId": "fast-mode", "value": "on"])
        try await harness.waitUntil { picker.picker?.state.fast?.currentID == "on" }

        picker.handle(.selectMode("read-only"))
        try await harness.waitUntil { harness.session.config?.mode?.currentID == "read-only" && !harness.session.isChangingModel }
        #expect(try harness.requests(.codex).last == ["configId": "mode", "value": "read-only"])
        try await harness.waitUntil { picker.picker?.state.modeName == "Read-only" }
        #expect(try harness.requests(.codex).count == 5)
    }

    @Test("An unrestricted mode asks first: Cancel sends nothing, Allow sends the change")
    func unrestrictedModeNeedsConfirmation() async throws {
        let harness = try Harness(.codex)
        defer { harness.close() }
        let codex = try ACPProbeFixtures.result(.codex)
        try harness.files.reply(.codex, 1, options(codex, current: ["mode": "agent-full-access"]))
        try await harness.waitUntil { harness.session.phase == .ready }
        harness.layout()
        let prompt = ConfirmationPrompt()
        harness.controller.confirmUnrestrictedMode = { agent, choice in
            prompt.asked.append("\(agent.rawValue):\(choice.id)")
            return prompt.allow
        }
        let picker = harness.controller.modelPicker
        picker.show()
        picker.handle(.selectMode("agent-full-access"))
        try await harness.waitUntil { !picker.isShown }
        try await harness.waitUntil { prompt.asked.count == 1 && !harness.session.isChangingModel }
        #expect(prompt.asked == ["codex:agent-full-access"])
        #expect(harness.session.config?.mode?.currentID == "agent")
        try await Task.sleep(for: .milliseconds(100))
        #expect(try harness.requests(.codex).isEmpty, "A cancelled confirmation sends nothing")

        prompt.allow = true
        picker.handle(.selectMode("agent-full-access"))
        try await harness.waitUntil { harness.session.config?.mode?.currentID == "agent-full-access" }
        #expect(try harness.requests(.codex) == [["configId": "mode", "value": "agent-full-access"]])
        #expect(prompt.asked.count == 2)
    }

    @Test("A cached model on another provider switches agent and is selected once that agent is ready")
    func crossProviderSelection() async throws {
        let harness = try Harness(.claude)
        defer { harness.close() }
        let codex = try ACPProbeFixtures.result(.codex)
        try #require(AgentModelCatalog(defaults: harness.defaults).record(try #require(ACPSessionConfig(codex)), for: .codex))
        try harness.files.reply(.codex, 1, options(codex, current: ["model": "gpt-6-luna"]))
        try harness.files.reply(.codex, 2, options(codex, current: ["model": "gpt-6-luna", "reasoning_effort": "low"]))
        try await harness.waitUntil { harness.session.phase == .ready }
        harness.layout()
        let picker = harness.controller.modelPicker
        picker.show()
        let view = try #require(picker.picker)
        picker.handle(.selectTab(.agent(.codex)))
        #expect(view.state.rows.count == 8 && !view.state.rows.contains(where: \.isCurrent))
        #expect(view.state.isEditable && view.isReasoningVisible)
        picker.handle(.toggleFavorite(agent: .codex, modelID: "gpt-6-luna"))
        #expect(view.state.rows.first { $0.modelID == "gpt-6-luna" }?.isFavorite == true)
        picker.handle(.selectTab(.favorites))
        #expect(view.state.rows.map(\.name) == ["6 Luna"] && view.state.rows.first?.agent == .codex)

        let low = try #require(view.state.reasoning.firstIndex { $0.id == "low" })
        view.effortCells[0][low].performClick(nil)
        #expect(harness.session.agent == .codex)
        try await harness.waitUntil { !picker.isShown }
        try await harness.waitUntil { harness.session.config?.thoughtLevel?.currentID == "low" && harness.session.modelName == "6 Luna" && !harness.session.isChangingModel }
        #expect(try harness.requests(.codex) == [["configId": "model", "value": "gpt-6-luna"], ["configId": "reasoning_effort", "value": "low"]])
        try await harness.waitUntil { picker.trigger.agent == .codex && picker.trigger.label.stringValue == "6 Luna Low" }
    }

    @Test("A moved favorite is saved and shown in its new place without selecting it")
    func reorderFavorites() async throws {
        let harness = try Harness(.claude)
        defer { harness.close() }
        try await harness.waitUntil { harness.session.phase == .ready }
        harness.layout()
        let catalog = AgentModelCatalog(defaults: harness.defaults)
        for id in ["a", "b", "c"] { catalog.addFavorite(.init(agent: .codex, modelID: id)) }
        let picker = harness.controller.modelPicker
        picker.show()
        let view = try #require(picker.picker)
        picker.handle(.selectTab(.favorites))
        #expect(view.moveRow(at: 2, by: -1))
        #expect(view.visibleRows.map(\.modelID) == ["a", "c", "b"] && view.rowViews.map(\.row.modelID) == ["a", "c", "b"])
        #expect(catalog.favorites().map(\.modelID) == ["a", "c", "b"])
        #expect(picker.isShown && harness.session.agent == .claude)
    }

    @Test("The Gemini tab switches to Antigravity and selects the advertised model and thought level")
    func selectGemini() async throws {
        let harness = try Harness(.claude)
        defer { harness.close() }
        let gemini = try ACPProbeFixtures.result(.gemini)
        let model = "gemini-4-carbon"
        try harness.files.reply(.gemini, 1, options(gemini, current: ["model": model]))
        try harness.files.reply(.gemini, 2, options(gemini, current: ["model": model, "thought_level": "low"]))
        try await harness.waitUntil { harness.session.phase == .ready }
        harness.layout()
        let picker = harness.controller.modelPicker
        picker.show()
        let view = try #require(picker.picker)
        let tab = try #require(view.railButtons.first { $0.kind == .agent(.gemini) })
        #expect(tab.accessibilityLabel() == "Gemini" && tab.image != nil)
        tab.performClick(nil)
        try await harness.waitUntil { view.visibleRows.contains { $0.modelID == model } }
        let row = try #require(view.visibleRows.firstIndex { $0.modelID == model })
        let low = try #require(view.state.reasoning.firstIndex { $0.id == "low" })
        view.effortCells[row][low].performClick(nil)
        try await harness.waitUntil { picker.trigger.label.stringValue == "Gemini 4 Carbon Low" }
        #expect(harness.session.agent == .gemini && picker.trigger.agent == .gemini)
        #expect(try harness.requests(.gemini) == [
            ["configId": "model", "value": model], ["configId": "thought_level", "value": "low"],
        ])
    }

    @Test("A running-agent model is enabled only while the session can select it, on every tab")
    func runningAgentRowsMatchWhatTheSessionCanSelect() async throws {
        let harness = try Harness(.codex)
        defer { harness.close() }
        let catalog = AgentModelCatalog(defaults: harness.defaults)
        try #require(catalog.record(try #require(ACPSessionConfig(ACPProbeFixtures.result(.claude))), for: .claude))
        try await harness.waitUntil { harness.session.phase == .ready }
        harness.layout()
        catalog.addFavorite(.init(agent: .codex, modelID: "gpt-6-luna"))
        catalog.addFavorite(.init(agent: .claude, modelID: "opus"))
        let picker = harness.controller.modelPicker
        picker.show()
        let view = try #require(picker.picker)
        picker.handle(.selectTab(.favorites))
        #expect(view.state.rows.map(\.isEnabled) == [true, true])

        // Mid-change (or mid-turn), the running agent's favorite is disabled; another provider's is not.
        harness.session.changingConfigOptionID = "mode"
        picker.refresh()
        #expect(view.state.rows.map(\.isEnabled) == [false, true])
        #expect(view.rowViews[0].alphaValue < 1 && view.rowViews[1].alphaValue == 1)
        view.select(rowAt: 0)
        harness.session.changingConfigOptionID = nil

        // Live config without model choices: the cached rows are shown but inert, with a reason.
        let live = try #require(harness.session.config)
        var bare = live
        bare.legacyModels = nil
        let modelIndex = try #require(bare.options.firstIndex { $0.category == .model })
        bare.options[modelIndex].choices = []
        harness.session.config = bare
        picker.handle(.selectTab(.agent(.codex)))
        #expect(view.state.isEditable && view.state.rows.count == 8)
        #expect(view.state.rows.allSatisfy { !$0.isEnabled && $0.disabledReason == AgentModelPickerController.notOfferedReason })
        #expect(view.rowViews.first?.toolTip == AgentModelPickerController.notOfferedReason)
        picker.handle(.selectTab(.favorites))
        #expect(view.state.rows.map(\.isEnabled) == [false, true])
        // A selection that still arrives is reported rather than dropped.
        picker.handle(.selectModel(agent: .codex, modelID: "gpt-6-luna"))
        #expect(harness.session.composerError == "Codex no longer offers the selected model.")
        try await harness.waitUntil { !picker.isShown }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try harness.requests(.codex).isEmpty, "Disabled rows send nothing")

        // An unlisted current mode is classified by its reported ID and shown sanitized.
        harness.session.config = live.settingCurrent(optionID: "mode", to: "yo\u{202E}lo")
        picker.show()
        let reopened = try #require(picker.picker)
        #expect(reopened.state.modeName == "yolo" && reopened.state.modeIsUnrestricted)
        #expect(reopened.modeButton.isUnrestricted)
    }

    @Test("The popover keeps the full glass card inside its safe area")
    func popoverUsesFullSizeContent() async throws {
        let harness = try Harness(.codex)
        defer { harness.close() }
        try await harness.waitUntil { harness.session.phase == .ready }
        harness.layout()
        let picker = harness.controller.modelPicker
        picker.show()
        let popover = try #require(picker.popover)
        let view = try #require(picker.picker)
        #expect(popover.hasFullSizeContent)
        view.view.layoutSubtreeIfNeeded()
        let insets = view.view.safeAreaInsets
        #expect(view.root.convert(view.root.bounds, to: view.view) == view.view.safeAreaRect)
        #expect(view.preferredContentSize.width == view.metrics.width + insets.left + insets.right)
        let height = view.metrics.height(models: view.state.rows.count, groups: 0, reasoning: true, footer: true)
        #expect(view.preferredContentSize.height == height + insets.top + insets.bottom)
        picker.close()
    }

    // MARK: Helpers

    @MainActor
    private final class ConfirmationPrompt {
        var asked: [String] = []
        var allow = false
    }

    private func options(_ result: JSONValue, current: [String: String]) -> JSONValue {
        let list = (result["configOptions"]?.arrayValue ?? []).map { option -> JSONValue in
            guard case .object(var fields) = option, let id = option["id"]?.stringValue, let value = current[id] else { return option }
            fields["currentValue"] = .string(value)
            return .object(fields)
        }
        return ["configOptions": .array(list)]
    }

    private func key(_ code: UInt16, _ characters: String, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                      isARepeat: false, keyCode: code))
    }
}

/// Shell agents: each answers initialize and session/new with its probe
/// fixture, then logs every request and answers request N of an agent with
/// `<agent>-N.json` when the test wrote one (else an empty result).
private struct PickerAgentFiles {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AgentModelPicker-\(UUID())")

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func reply(_ agent: ChatAgent, _ number: Int, _ value: JSONValue) throws {
        try value.serialized().write(to: directory.appendingPathComponent("\(agent.rawValue)-\(number).json"))
    }

    func replyNew(_ agent: ChatAgent, _ value: JSONValue) throws {
        try value.serialized().write(to: directory.appendingPathComponent("\(agent.rawValue)-new.json"))
    }

    func launchCount(_ agent: ChatAgent) throws -> Int {
        let url = directory.appendingPathComponent("\(agent.rawValue)-launches.log")
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count
    }

    func methods(_ agent: ChatAgent) throws -> [String] {
        let url = directory.appendingPathComponent("\(agent.rawValue).log")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap {
            try JSONValue.parse(Data($0.utf8))["method"]?.stringValue
        }
    }

    func launch(_ agent: ChatAgent) throws -> ACPConnection.LaunchConfiguration {
        try ACPProbeFixtures.result(agent).serialized().write(to: directory.appendingPathComponent("\(agent.rawValue)-new.json"))
        let script = #"""
        printf 'started\n' >> "$DIR/AGENT-launches.log"
        reply() { printf '{"jsonrpc":"2.0","id":%s,"result":' "$1"; cat "$DIR/$2.json"; printf '}\n'; }
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":false}}}'
        read -r _
        while [ -f "$DIR/AGENT-hold" ]; do sleep 0.05; done
        reply 2 AGENT-new
        n=0
        while read -r line; do
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
          [ -z "$id" ] && continue
          printf '%s\n' "$line" >> "$DIR/AGENT.log"
          n=$((n+1))
          if [ -f "$DIR/AGENT-$n.json" ]; then reply "$id" "AGENT-$n"; else printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"; fi
        done
        """#.replacingOccurrences(of: "AGENT", with: agent.rawValue)
        return ACPConnection.LaunchConfiguration(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
            environment: ["DIR": directory.path, "PATH": "/usr/bin:/bin"], currentDirectory: directory
        )
    }

    /// `{configId, value}` of each `session/set_config_option` the agent received.
    func requests(_ agent: ChatAgent) throws -> [[String: String]] {
        let url = directory.appendingPathComponent("\(agent.rawValue).log")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").compactMap { line in
            let message = try JSONValue.parse(Data(line.utf8))
            guard message["method"]?.stringValue == ACP.Method.setConfigOption, let params = message["params"] else { return nil }
            return ["configId": params["configId"]?.stringValue ?? "", "value": params["value"]?.stringValue ?? ""]
        }
    }

    /// Holds `agent`'s session/new answer until `release` (the session stays `.starting`).
    func hold(_ agent: ChatAgent) throws {
        try Data().write(to: directory.appendingPathComponent("\(agent.rawValue)-hold"))
    }

    func release(_ agent: ChatAgent) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(agent.rawValue)-hold"))
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

/// A pane on a scripted agent in an offscreen window.
@MainActor
private struct Harness {
    let session: AgentChatSession
    let controller: AgentChatPaneViewController
    let window: NSWindow
    let composer: AgentChatComposerTextView
    let defaults: UserDefaults
    let files: PickerAgentFiles
    private let suite: String

    init(_ agent: ChatAgent, holdingSessionNew: Bool = false) throws {
        suite = "AgentModelPickerIntegrationTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        files = try PickerAgentFiles()
        if holdingSessionNew { try files.hold(agent) }
        var launches: [ChatAgent: ACPConnection.LaunchConfiguration] = [:]
        for agent in ChatAgent.allCases { launches[agent] = try files.launch(agent) }
        let pane = Pane(kind: .agentChat)
        session = AgentChatSession(paneID: pane.id, agent: agent, workingDirectory: NSTemporaryDirectory(), defaults: defaults,
                                   resolveLaunch: { [launches] agent, _ in
                                       launches[agent].map { .success($0) } ?? .failure(.noWorkingDirectory)
                                   })
        controller = AgentChatPaneViewController(pane: pane, session: session)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 720), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        SnapshotCapture.mountPane(controller, in: window)
        window.setContentSize(NSSize(width: 720, height: 720))
        // A popover needs an on-screen positioning view.
        window.orderFront(nil)
        controller.updatePresentation(isActive: true, isSelected: true)
        composer = try #require(Self.descendants(of: controller.view).compactMap { $0 as? AgentChatComposerTextView }.first)
    }

    func close() {
        controller.closePane()
        session.shutDown()
        window.close()
        files.remove()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func requests(_ agent: ChatAgent) throws -> [[String: String]] { try files.requests(agent) }

    func layout() { controller.view.layoutSubtreeIfNeeded() }

    func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(predicate())
    }

    static func descendants(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants(of: $0) } }
}
