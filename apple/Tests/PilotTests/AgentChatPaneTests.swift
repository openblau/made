import AppKit
import Testing
@testable import Pilot

/// The integrated pane against scripted agents (spec §3.7–§3.9): Stop,
/// Steer / Queue, the docked approval card, the context meter's new home,
/// the step cursor, and the Inspector overlay.
@Suite("Agent chat pane integration")
@MainActor
struct AgentChatPaneTests {
    @Test("While a turn runs: Stop is visible, the send button steers or queues, and Esc / Cmd-. follow their order",
          arguments: [false, true])
    func runningTurnControls(steering: Bool) async throws {
        let harness = try Harness(steering: steering, #"""
        read -r _
        update '{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Run tests","kind":"execute","status":"in_progress","rawInput":{"command":"bun test"}}'
        while read -r r; do
          case "$r" in
            *_session/steering*) id=$(printf '%s' "$r" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p'); sleep 0.4; printf '{"jsonrpc":"2.0","id":%s,"result":{"outcome":"injected"}}\n' "$id" ;;
            *session/cancel*) printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}'; break ;;
          esac
        done
        read -r _
        """#)
        defer { harness.close() }
        try await harness.sendPrompt("Run the tests")
        let controller = harness.controller
        try await harness.waitUntil { harness.session.isTurnRunning && !controller.stopButton.isHidden }
        harness.layout()
        #expect(!controller.stopButton.isHidden && controller.stopButton.isEnabled)
        #expect(controller.stopButton.accessibilityIdentifier() == "agent-chat.stop")
        let send = try #require(harness.view(AgentChatSendButton.self))
        #expect(send.mode == (steering ? .steer : .queue))
        #expect(!send.isEnabled, "An empty draft can't steer or queue")
        #expect(harness.composer.placeholder == (steering ? "Steer the current run…" : "Queue a message for after this turn…"))
        #expect(controller.composerChip.isHidden == !steering)
        if steering { #expect(controller.composerChip.label.stringValue == "Steering current run") }
        let attach = try #require(harness.identified("agent-chat.attach") as? NSButton)
        #expect(attach.isEnabled, "Attachments remain available while steering or queueing")

        harness.type("Also check lint")
        #expect(send.isEnabled)
        harness.composer.keyDown(with: try key(36, "\r"))
        if steering {
            // A pending bubble until the agent answers, then the delivered message marked as a steer.
            try await harness.waitUntil {
                if case .user(let item)? = controller.timeline.rows.last { item.id == AgentChatPaneViewController.pendingSteerID } else { false }
            }
            #expect(controller.timeline.userCaptions.values.contains("Sending to running turn…"))
            try await harness.waitUntil { harness.session.transcript.items.contains { $0.content == .user("Also check lint") } }
            #expect(harness.session.isTurnRunning, "A steer joins the running turn")
            try await harness.waitUntil { !controller.timeline.rows.contains { $0.id.hasSuffix(AgentChatPaneViewController.pendingSteerID) } }
            harness.layout()
            let steered = try #require(controller.timeline.rows.lastIndex {
                if case .user(let item) = $0 { item.content == .user("Also check lint") } else { false }
            })
            let bubble = try #require(controller.table.view(atColumn: 0, row: steered, makeIfNecessary: true) as? UserBubbleCellView)
            #expect(bubble.captionLabel.stringValue == "Sent to running turn" && !bubble.captionLabel.isHidden)
        } else {
            try await harness.waitUntil { harness.session.queuedPrompt == "Also check lint" }
            harness.layout()
            #expect(controller.composerChip.isHidden)
            func queuedRow() -> Int? { controller.timeline.rows.firstIndex { $0.id.hasSuffix(AgentChatPaneViewController.queuedPromptID) } }
            try await harness.waitUntil { queuedRow() != nil }
            harness.layout()
            let row = try #require(queuedRow())
            #expect(row == controller.timeline.rows.count - 1, "The queued prompt waits at the end of the conversation")
            let bubble = try #require(controller.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? UserBubbleCellView)
            #expect(bubble.captionLabel.stringValue == "Queued for after this turn" && bubble.bubble.fill == nil)
            bubble.removeButton?.performClick(nil)
            #expect(harness.session.queuedPrompt == nil)
            try await harness.waitUntil { queuedRow() == nil }
        }
        try await harness.waitUntil { harness.composer.string.isEmpty }

        // Esc with a draft does nothing; with the Inspector open it only closes the Inspector.
        harness.type("unsent")
        #expect(!controller.handleEscape(fromComposer: true))
        harness.type("")
        controller.openInspector(.run, tab: nil)
        #expect(controller.inspector.isPresented)
        #expect(controller.handleEscape(fromComposer: true))
        #expect(!controller.inspector.isPresented && harness.session.isTurnRunning)

        harness.composer.keyDown(with: try key(47, ".", flags: .command))
        try await harness.waitUntil { harness.session.phase == .ready && controller.stopButton.isHidden }
        harness.layout()
        #expect(send.mode == .send)
    }

    @Test("A subagent named after the root agent still says who is asking")
    func approvalNamesASubagent() async throws {
        let harness = try Harness(steering: false, #"""
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"subagent_update","sessionId":"c1","title":"Claude","state":{"state":"running"}}}}'
        printf '%s\n' '{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{"sessionId":"c1","toolCall":{"toolCallId":"t1","title":"Push branch","kind":"execute","rawInput":{"command":"git push origin main"}},"options":[{"optionId":"allow","name":"Allow once","kind":"allow_once"},{"optionId":"reject","name":"Reject","kind":"reject_once"}]}}'
        read -r _
        """#)
        defer { harness.close() }
        try await harness.sendPrompt("Ship it")
        let card = harness.controller.approvalCard
        try await harness.waitUntil { !card.isHidden }
        #expect(card.headerLabel.stringValue == "Claude is asking for permission")
        #expect(!card.headerLabel.isHidden)
    }

    @Test("Approvals dock above the composer, never take focus, and become inline records once decided")
    func approvalsDockAboveTheComposer() async throws {
        let harness = try Harness(steering: false, #"""
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1","title":"Push branch","kind":"execute","rawInput":{"command":"git push origin main"}},"options":[{"optionId":"allow","name":"Allow once","kind":"allow_once"},{"optionId":"always","name":"Always allow","kind":"allow_always"},{"optionId":"reject","name":"Reject","kind":"reject_once"}]}}'
        printf '%s\n' '{"jsonrpc":"2.0","id":"p2","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t2","title":"Delete build output","kind":"delete"},"options":[{"optionId":"allow","name":"Allow once","kind":"allow_once"}]}}'
        read -r _
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        read -r _
        """#)
        defer { harness.close() }
        try await harness.sendPrompt("Ship it")
        let card = harness.controller.approvalCard
        try await harness.waitUntil { harness.session.permissionQueue.count == 2 && card.headerLabel.stringValue.hasSuffix("1 more") }
        harness.layout()
        #expect(!card.isHidden && card.accessibilityIdentifier() == "agent-chat.approval")
        #expect(card.headerLabel.stringValue.hasSuffix("1 more"))
        #expect(card.titleLabel.stringValue == "Push branch")
        #expect(harness.window.firstResponder !== card, "Approval cards never take focus by themselves")
        let composerCard = try #require(harness.identified("agent-chat.composer-card"))
        let root = harness.controller.view
        #expect(root.convert(card.bounds, from: card).minY >= root.convert(composerCard.bounds, from: composerCard).maxY,
                "The card docks above the composer")
        let options = harness.views(NSButton.self).filter { $0.accessibilityIdentifier() == "agent-chat.approval.option" }
        #expect(options.map(\.title) == ["Allow once", "Always allow", "Reject"], "Agent options verbatim, in order")
        options[0].performClick(nil)
        try await harness.waitUntil { harness.controller.timeline.rows.contains { if case .approvalRecord = $0 { true } else { false } } }
        harness.layout()
        #expect(card.titleLabel.stringValue == "Delete build output")
        #expect(!card.headerLabel.stringValue.contains("more"))
        // Explicit focus (a click) arms the card; once it hides, focus returns to the composer.
        harness.window.makeFirstResponder(card)
        #expect(card.isArmedForReturn)
        card.cancelButton.performClick(nil)
        try await harness.waitUntil { harness.session.phase == .ready && card.isHidden }
        #expect(harness.window.firstResponder === harness.composer, "A hidden approval card doesn't keep keyboard focus")
        let records = harness.controller.timeline.rows.compactMap { row -> AgentChatItem.Approval? in
            if case .approvalRecord(let item) = row, case .approval(let approval) = item.content { approval } else { nil }
        }
        #expect(records.map(\.decision) == [.chose(optionID: "allow", name: "Allow once", allows: true), .cancelledByUser])
        harness.layout()
        let recordRow = try #require(harness.controller.timeline.rows.firstIndex { if case .approvalRecord = $0 { true } else { false } })
        #expect(harness.controller.table.view(atColumn: 0, row: recordRow, makeIfNecessary: true) is ApprovalRecordView)
    }

    @Test("Auto-approve sits beside the attachment button once a session runs, asks first, and marks what it answers")
    func autoApproveSwitch() async throws {
        let harness = try Harness(steering: false, #"""
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1","title":"Push branch","kind":"execute","rawInput":{"command":"git push origin main"}},"options":[{"optionId":"always","name":"Always allow","kind":"allow_always"},{"optionId":"allow","name":"Allow once","kind":"allow_once"},{"optionId":"reject","name":"Reject","kind":"reject_once"}]}}'
        read -r _
        while read -r r; do case "$r" in *session/cancel*) printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}'; break ;; esac; done
        read -r _
        """#)
        defer { harness.close() }
        let controller = harness.controller
        let control = controller.autoApproveControl
        #expect(control.isHidden, "Hidden before the session is up")
        #expect(controller.composerTopRow.isHidden)
        final class Sheet { var asked = 0; var answer = false }
        let sheet = Sheet()
        controller.confirmAutoApprove = { agent in
            #expect(agent == .claude)
            sheet.asked += 1
            return sheet.answer
        }

        try await harness.sendPrompt("Ship it")
        let card = controller.approvalCard
        try await harness.waitUntil { !card.isHidden && harness.session.pendingPermission != nil }
        harness.layout()
        #expect(!control.isHidden && controller.composerTopRow.isHidden)
        #expect(control.toggle.state == .off, "Off by default")
        #expect(control.label.stringValue == "Auto-approve")
        #expect(control.toggle.controlSize == .mini)
        #expect(control.toggle.toolTip == "Approve the agent's requests automatically for this session")
        #expect(control.toggle.accessibilityIdentifier() == "agent-chat.auto-approve")
        #expect(control.toggle.accessibilityLabel() == "Auto-approve requests")
        #expect(harness.identified("agent-chat.auto-approve") === control.toggle)
        // In the row of controls beneath the input, switch before label.
        let root = controller.view
        let input = try #require(harness.composer.enclosingScrollView)
        let switchFrame = root.convert(control.bounds, from: control)
        let inputFrame = root.convert(input.bounds, from: input)
        let attach = try #require(harness.identified("agent-chat.attach"))
        #expect(switchFrame.maxY <= inputFrame.minY, "Below the input")
        #expect(switchFrame.minX >= root.convert(attach.bounds, from: attach).maxX)
        #expect(control.convert(control.toggle.bounds, from: control.toggle).maxX <= control.convert(control.label.bounds, from: control.label).minX)
        #expect(switchFrame.height > 0 && switchFrame.width > 0)

        // Cancel on the sheet reverts the switch and leaves the card.
        control.toggle.performClick(nil)
        try await harness.waitUntil { sheet.asked == 1 && !harness.session.isConfirmingAutoApprove }
        try await harness.waitUntil { control.toggle.state == .off }
        #expect(!harness.session.isAutoApproveEnabled && !card.isHidden)

        // Confirming answers the waiting request with allow_once and records it as auto-approved.
        sheet.answer = true
        control.toggle.performClick(nil)
        try await harness.waitUntil { harness.session.isAutoApproveEnabled && card.isHidden }
        #expect(control.toggle.state == .on)
        try await harness.waitUntil { controller.timeline.rows.contains { if case .approvalRecord = $0 { true } else { false } } }
        harness.layout()
        let recordRow = try #require(controller.timeline.rows.firstIndex { if case .approvalRecord = $0 { true } else { false } })
        guard case .approvalRecord(let item) = controller.timeline.rows[recordRow], case .approval(let approval) = item.content else {
            Issue.record("No approval record"); return
        }
        #expect(approval.autoApproved)
        #expect(approval.decision == .chose(optionID: "allow", name: "Allow once", allows: true))
        let recordView = try #require(controller.table.view(atColumn: 0, row: recordRow, makeIfNecessary: true) as? ApprovalRecordView)
        #expect(recordView.statusLabel.stringValue == "Auto-approved · Allow once")
        try await captureReview(harness, name: "agent-chat-auto-approve")

        // Off needs no confirmation.
        control.toggle.performClick(nil)
        #expect(!harness.session.isAutoApproveEnabled && sheet.asked == 2)
        control.toggle.performClick(nil)
        try await harness.waitUntil { harness.session.isAutoApproveEnabled }

        // A new conversation hides the switch and starts it off.
        harness.session.startNewConversation()
        harness.layout()
        try await harness.waitUntil { harness.session.phase == .ready }
        try await harness.waitUntil { !control.isHidden }
        #expect(!harness.session.isAutoApproveEnabled && control.toggle.state == .off)

        // Closing the pane turns it off.
        await harness.session.enableAutoApprove()
        #expect(harness.session.isAutoApproveEnabled)
        controller.closePane()
        #expect(!harness.session.isAutoApproveEnabled)
    }

    private func captureReview(_ harness: Harness, name: String) async throws {
        guard let destination = ProcessInfo.processInfo.environment["MADE_TOOL_REVIEW_OUTPUT"] else { return }
        // Let the switch finish its toggle animation before the snapshot.
        try await Task.sleep(for: .milliseconds(500))
        harness.layout()
        let output = URL(fileURLWithPath: destination)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try await SnapshotCapture.writeBoth(harness.window, to: output, name: name)
    }

    @Test("The context meter leaves the composer for a disabled item in the Conversation menu")
    func contextMeterMovesToTheConversationMenu() async throws {
        let harness = try Harness(steering: false, #"""
        read -r _
        update '{"sessionUpdate":"usage_update","used":1200,"size":200000}'
        update '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}'
        printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":5,"cachedReadTokens":990,"cachedWriteTokens":0}}}'
        read -r _
        """#)
        defer { harness.close() }
        try await harness.sendPrompt("Measure")
        try await harness.waitUntil { harness.session.phase == .ready && harness.session.lastTurnUsage != nil }
        try await Task.sleep(for: .milliseconds(60))
        harness.layout()
        let button = try #require(harness.identified("agent-chat.conversation-menu") as? NSButton)
        #expect(button.accessibilityLabel() == "Conversation")
        let conversation = try #require(button.menu)
        #expect(conversation.items.prefix(2).map(\.title) == ["New Conversation", "Restart Agent"])
        let info = try #require(conversation.items.last)
        #expect(info.identifier == AgentChatAgentMenu.contextItemIdentifier)
        #expect(info.title == "Context 1.2k / 200k · Cache 99%")
        #expect(!info.isEnabled)
        let trigger = try #require(harness.identified("agent-chat.agent"))
        let root = harness.controller.view
        #expect(root.convert(button.bounds, from: button).maxX <= root.convert(trigger.bounds, from: trigger).minX,
                "The Conversation button sits left of the model trigger")
        let composerCard = try #require(harness.identified("agent-chat.composer-card"))
        let labels = harness.descendants(of: composerCard).compactMap { $0 as? NSTextField }
        #expect(!labels.contains { $0.stringValue.contains("200k") || $0.stringValue.contains("Cache") })
        #expect(!(trigger.toolTip ?? "").contains("Context"))
    }

    @Test("Transcript rows sit evenly inside the composer card's edges, closer in a narrow pane", arguments: [(560, 16), (420, 8)] as [(CGFloat, CGFloat)])
    func transcriptEdgesFollowComposer(width: CGFloat, inset: CGFloat) async throws {
        let tools = (1...5).map { index in
            #"update '{"sessionUpdate":"tool_call","toolCallId":"e\#(index)","title":"Read file\#(index).swift","kind":"read","status":"completed","rawInput":{"file_path":"/repo/file\#(index).swift"}}'"#
        }.joined(separator: "\n")
        let harness = try Harness(steering: false, width: width, "read -r _\n" + tools + "\n" + #"""
        update '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All five files read."}}'
        printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        read -r _
        """#)
        defer { harness.close() }
        try await harness.sendPrompt(String(repeating: "Read every file and report back. ", count: 6))
        try await harness.waitUntil {
            harness.session.phase == .ready && harness.controller.timeline.rows.contains { row in
                if case .activity(let group) = row { group.state == .settled } else { false }
            }
        }
        harness.layout()
        let controller = harness.controller
        let root = controller.view
        let composer = try #require(harness.identified("agent-chat.composer-card"))
        let composerFrame = root.convert(composer.bounds, from: composer).insetBy(dx: inset, dy: 0)
        #expect(controller.transcriptScroll.scrollerStyle == .overlay, "The scroller never narrows the rows")
        let rows = controller.timeline.rows
        let cardRow = try #require(rows.firstIndex { if case .activity = $0 { true } else { false } })
        let card = try #require(controller.table.view(atColumn: 0, row: cardRow, makeIfNecessary: true) as? ActivityCardView)
        #expect(card.chrome.isHidden, "A collapsed group is one plain line")
        let header = root.convert(card.header.bounds, from: card.header)
        #expect(abs(header.minX - composerFrame.minX) < 0.5, "Header leading \(header.minX) vs composer \(composerFrame.minX)")
        guard case .activity(let group) = rows[cardRow] else { return }
        controller.timeline.toggleExpanded(group.id)
        harness.layout()
        #expect(!card.chrome.isHidden)
        let chrome = root.convert(card.chrome.bounds, from: card.chrome)
        #expect(abs(chrome.minX - composerFrame.minX - ActivityHeaderView.labelX) < 0.5, "The card starts under the header's label")
        #expect(abs(chrome.maxX - composerFrame.maxX) < 0.5, "Card trailing \(chrome.maxX) vs composer \(composerFrame.maxX)")
        let userRow = try #require(rows.firstIndex { if case .user = $0 { true } else { false } })
        let bubble = try #require(controller.table.view(atColumn: 0, row: userRow, makeIfNecessary: true) as? UserBubbleCellView)
        let bubbleFrame = root.convert(bubble.bubble.bounds, from: bubble.bubble)
        #expect(abs(bubbleFrame.maxX - composerFrame.maxX) < 0.5, "Bubble trailing \(bubbleFrame.maxX) vs composer \(composerFrame.maxX)")
    }

    @Test("j/k move a visible step cursor, Enter opens the Inspector overlay, / and Shift-Tab move focus")
    func keyboardCursorAndInspector() async throws {
        let tools = (1...5).map { index in
            #"update '{"sessionUpdate":"tool_call","toolCallId":"r\#(index)","title":"Read file\#(index).swift","kind":"read","status":"completed","rawInput":{"file_path":"/repo/file\#(index).swift"}}'"#
        }.joined(separator: "\n")
        let harness = try Harness(steering: false, "read -r _\n" + tools + "\n" + #"""
        update '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All five files read."}}'
        printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        read -r _
        """#)
        defer { harness.close() }
        try await harness.sendPrompt("Read the files")
        try await harness.waitUntil {
            harness.session.phase == .ready && harness.controller.timeline.rows.contains { row in
                if case .activity(let group) = row { group.state == .settled } else { false }
            }
        }
        harness.layout()
        let controller = harness.controller
        guard case .activity(let group)? = controller.timeline.rows.first(where: { if case .activity = $0 { true } else { false } }) else {
            Issue.record("expected an activity row")
            return
        }
        #expect(group.summary.hasPrefix("Explored "))
        #expect(harness.identified("agent-chat.activity") != nil)
        #expect(harness.window.makeFirstResponder(controller.table))
        controller.table.keyDown(with: try key(38, "j"))
        #expect(controller.timeline.cursor.stop == .card(groupID: group.id), "A collapsed card is one stop")
        #expect(!controller.timeline.cursor.ring.isHidden, "The cursor shows a focus ring")
        controller.table.keyDown(with: try key(36, "\r"))
        #expect(controller.inspector.subject == .group(id: group.id))
        #expect(harness.identified("agent-chat.inspector")?.isHidden == false)
        #expect(controller.inspector.view.isDescendant(of: controller.view), "The Inspector overlays the transcript area")
        controller.table.keyDown(with: try key(53, "\u{1b}"))
        #expect(!controller.inspector.isPresented)

        controller.timeline.toggleExpanded(group.id)
        harness.layout()
        #expect(harness.window.makeFirstResponder(controller.table))
        controller.table.keyDown(with: try key(38, "j"))
        controller.table.keyDown(with: try key(38, "j"))
        guard case .step(let key, false)? = controller.timeline.cursor.stop else {
            Issue.record("expected a step stop")
            return
        }
        #expect(harness.identified("agent-chat.step") != nil)
        controller.table.keyDown(with: try self.key(40, "k"))
        controller.table.keyDown(with: try self.key(38, "j"))
        #expect(controller.timeline.cursor.stop == .step(key: key, isThought: false))
        controller.table.keyDown(with: try self.key(36, "\r"))
        #expect(controller.inspector.subject == .step(key: key))
        controller.inspector.dismiss()

        #expect(harness.window.makeFirstResponder(controller.table))
        controller.table.keyDown(with: try self.key(44, "/"))
        #expect(harness.window.firstResponder === harness.composer)
        harness.composer.insertBacktab(nil)
        #expect(harness.window.firstResponder === controller.table, "Shift-Tab from the composer focuses the transcript")
        // Type-select never steals letters from the cursor.
        #expect(!controller.table.allowsTypeSelect)
    }

    // MARK: Questions

    /// Ends its turn with four questions, then answers one more prompt.
    private static let questionScript = #"""
    read -r _
    update '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"I read the settings and the daemon.\n\nWhere should feature flags be stored and evaluated?\n- [1] (Recommended) Shared across app and orbitd (registry in orbit-types, persisted in orbitd with HTTP/agent action + env override)\n- [2] App-local only (persisted in a JSON file beside config.json like admin.json, UI-only)\n- [3] App-local plus daemon-synced preferences (read locally on launch, synced to orbitd)\n\nHow should \"Feature Flags\" appear under Settings & Tools in dev builds (debug or ORBIT_VARIANT=dev)?\n- [1] (Recommended) Its own page in the sidebar\n- [2] A section inside Advanced\n\nWhat flag types and controls do you need for v1?\n- [1] Boolean toggles only\n- [2] (Recommended) Boolean + multi-variant (enum/string) flags + Reset to defaults\n\nWhat initial flags should be included in this first pass?\n- [1] (Recommended) New session sidebar\n- [2] Agent traces\n- [3] Specific flags I want to test right now (specify in Other)"}}'
    printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
    read -r _
    update '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"On it."}}'
    printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
    read -r _
    """#

    @Test("A wide pane asks every question in the transcript and sends the answers without touching the composer")
    func questionsInTheTranscript() async throws {
        let harness = try Harness(steering: false, width: 760, Self.questionScript)
        defer { harness.close() }
        let controller = harness.controller
        try await harness.sendPrompt("Add feature flags")
        try await harness.waitUntil { controller.questions.active != nil && !controller.timeline.questionForms.isEmpty }
        harness.layout()
        let form = try #require(controller.questions.active)
        #expect(!controller.questions.isDocked && !form.compact)
        #expect(form.isDescendant(of: controller.table))
        #expect(controller.timeline.rows.map(\.id).suffix(2).last == "questions-" + form.draft.set.key)
        guard case .prose(let introduction)? = controller.timeline.rows.dropLast().last else { Issue.record("no introduction"); return }
        #expect(introduction.content == .assistant("I read the settings and the daemon."))
        #expect(harness.composer.placeholder == "Or answer in your own words")
        #expect(form.draft.isComplete, "Recommended answers are chosen from the start")
        try await captureReview(harness, name: "agent-chat-questions-wide")

        // A field in the table takes the click that a table would normally keep.
        let field = try #require(harness.identified("agent-chat.questions.3.custom") as? NSTextField)
        #expect(controller.table.validateProposedFirstResponder(field, for: nil))
        field.stringValue = "sync-preview"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        harness.type("half a thought")
        let send = try #require(harness.identified("agent-chat.questions.next") as? NSButton)
        #expect(send.title == "Send Answers" && send.isEnabled)
        let openHeight = form.height(for: 700)
        send.performClick(nil)
        #expect(form.state == .sent && form.height(for: 700) < openHeight)
        let reply = "1. [1] Shared across app and orbitd\n2. [1] Its own page in the sidebar\n"
            + "3. [2] Boolean + multi-variant (enum/string) flags + Reset to defaults\n4. [1] New session sidebar, Other: sync-preview"
        #expect(harness.session.transcript.items.contains { $0.content == .user(reply) })
        #expect(harness.composer.string == "half a thought", "The unsent draft survives")
        try await harness.waitUntil { controller.timeline.followsOutput }
        try await harness.waitUntil { harness.session.transcript.items.contains { $0.content == .assistant("On it.") } && harness.session.phase == .ready }
        try await harness.waitUntil { controller.questions.active == nil && harness.composer.placeholder == "Ask anything" }
        harness.layout()
        let row = try #require(controller.timeline.rows.firstIndex { if case .questions = $0 { true } else { false } })
        #expect(form.isDescendant(of: controller.table), "The answered form stays in the conversation")
        #expect(abs(controller.table.rect(ofRow: row).height - form.height(for: form.bounds.width)) <= 9)
        let controls = harness.descendants(of: form).compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        #expect(controls.allSatisfy { !$0.isEnabled })
        try await captureReview(harness, name: "agent-chat-questions-sent")
    }

    @Test("A narrow pane docks one question at a time where the composer was")
    func questionsInTheDock() async throws {
        let harness = try Harness(steering: false, width: 420, Self.questionScript)
        defer { harness.close() }
        let controller = harness.controller
        try await harness.sendPrompt("Add feature flags")
        try await harness.waitUntil { controller.questions.isDocked }
        harness.layout()
        let form = try #require(controller.questions.active)
        let composerCard = try #require(harness.identified("agent-chat.composer-card"))
        #expect(form.compact && composerCard.isHidden && !controller.questions.dock.isHidden)
        #expect(!controller.timeline.rows.contains { if case .questions = $0 { true } else { false } })
        #expect(harness.window.firstResponder !== harness.composer)
        #expect(controller.questions.dock.bounds.height <= controller.view.bounds.height * 0.66 + 1)
        func button(_ name: String) throws -> NSButton { try #require(harness.identified("agent-chat.questions." + name) as? NSButton) }
        #expect(try !button("back").isEnabled && button("next").title == "Next")
        try await captureReview(harness, name: "agent-chat-questions-narrow")
        #expect(harness.identified("agent-chat.questions.1.0") == nil, "Hidden questions are out of the key loop")
        try button("next").performClick(nil)
        harness.layout()
        #expect(form.draft.page == 1 && harness.identified("agent-chat.questions.1.0") != nil)
        try button("1.1").performClick(nil)
        try button("back").performClick(nil)
        #expect(form.draft.page == 0)

        // Resizing moves the same form, with its answers, between the two places.
        harness.window.setContentSize(NSSize(width: 800, height: 720))
        harness.layout()
        try await harness.waitUntil { !controller.questions.isDocked && !composerCard.isHidden }
        harness.layout()
        #expect(form.isDescendant(of: controller.table) && form.draft.answers[1].selections == [1])
        harness.window.setContentSize(NSSize(width: 420, height: 720))
        harness.layout()
        try await harness.waitUntil { controller.questions.isDocked && composerCard.isHidden }
        for _ in 0..<3 { try button("next").performClick(nil) }
        #expect(try button("next").title == "Send Answers")
        try button("next").performClick(nil)
        try await harness.waitUntil { !controller.questions.isDocked && !composerCard.isHidden }
        #expect(form.state == .sent)
        try await harness.waitUntil { harness.window.firstResponder === harness.composer }
        #expect(harness.session.transcript.items.contains { if case .user(let text) = $0.content { text.contains("2. [2] A section inside Advanced") } else { false } })
    }

    @Test("Writing a message instead of using the docked form brings the composer back and closes the questions")
    func questionsAnsweredInTheComposer() async throws {
        let harness = try Harness(steering: false, width: 420, Self.questionScript)
        defer { harness.close() }
        let controller = harness.controller
        try await harness.sendPrompt("Add feature flags")
        try await harness.waitUntil { controller.questions.isDocked }
        harness.layout()
        let form = try #require(controller.questions.active)
        try #require(harness.identified("agent-chat.questions.write") as? NSButton).performClick(nil)
        harness.layout()
        #expect(!controller.questions.isDocked && harness.window.firstResponder === harness.composer)
        #expect(controller.timeline.rows.contains { if case .questions = $0 { true } else { false } }, "The questions stay readable")
        harness.type("Keep it all local for now")
        harness.composer.keyDown(with: try key(36, "\r"))
        try await harness.waitUntil { form.state == .answeredInComposer }
        #expect(form.draft.answered == 0, "Nothing looks chosen that was never sent")
        #expect(controller.questions.active == nil)
    }

    private func key(_ code: UInt16, _ characters: String, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                      isARepeat: false, keyCode: code))
    }
}

/// A pane with a scripted agent in an offscreen window (animations off, so
/// settles are acknowledged at once).
@MainActor
private struct Harness {
    let session: AgentChatSession
    let controller: AgentChatPaneViewController
    let window: NSWindow
    let composer: AgentChatComposerTextView
    private let suite: String

    init(steering: Bool, width: CGFloat = 560, _ body: String) throws {
        suite = "AgentChatPaneTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let preamble = #"""
        update() { printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":%s}}\n' "$1"; }
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":false},"_meta":{"steering":{"supported":STEER}}}}'
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'

        """#.replacingOccurrences(of: "STEER", with: steering ? "true" : "false")
        let launch = ACPConnection.LaunchConfiguration(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", preamble + body], environment: [:],
            currentDirectory: FileManager.default.temporaryDirectory
        )
        let pane = Pane(kind: .agentChat)
        session = AgentChatSession(paneID: pane.id, agent: .claude, workingDirectory: NSTemporaryDirectory(), defaults: defaults,
                                   resolveLaunch: { _, _ in .success(launch) })
        controller = AgentChatPaneViewController(pane: pane, session: session)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 720), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        SnapshotCapture.mountPane(controller, in: window)
        window.setContentSize(NSSize(width: width, height: 720))
        controller.updatePresentation(isActive: true, isSelected: true)
        composer = try #require(Self.descendants(of: controller.view).compactMap { $0 as? AgentChatComposerTextView }.first)
    }

    func close() {
        controller.closePane()
        session.shutDown()
        window.close()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func sendPrompt(_ text: String) async throws {
        try await waitUntil { session.phase == .ready }
        session.draft = text
        session.send()
    }

    func type(_ text: String) {
        composer.string = text
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: composer))
    }

    func layout() {
        controller.view.layoutSubtreeIfNeeded()
        controller.table.layoutSubtreeIfNeeded()
    }

    func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(predicate())
    }

    func descendants(of view: NSView) -> [NSView] { Self.descendants(of: view) }

    static func descendants(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants(of: $0) } }

    func identified(_ identifier: String) -> NSView? {
        descendants(of: controller.view).first { $0.accessibilityIdentifier() == identifier }
    }

    func view<T: NSView>(_ type: T.Type) -> T? { descendants(of: controller.view).compactMap { $0 as? T }.first }

    func views<T: NSView>(_ type: T.Type) -> [T] { descendants(of: controller.view).compactMap { $0 as? T } }
}
