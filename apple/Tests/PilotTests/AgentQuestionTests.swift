import AppKit
import Testing
@testable import Pilot

/// Questionnaires that agents write as Markdown: what counts as one, how the
/// answers are kept, and the reply they become.
@Suite("Agent questions")
@MainActor
struct AgentQuestionTests {
    static let message = """
    I read the settings and the daemon.

    Where should feature flags be stored and evaluated?
    - [1] (Recommended) Shared across app and orbitd (registry in orbit-types, persisted in orbitd)
    - [2] App-local only (persisted in a JSON file beside config.json, UI-only)

    How should "Feature Flags" appear under Settings & Tools in dev builds (debug or ORBIT_VARIANT=dev)?
    - [1] A section inside Advanced
    - [2] (Recommended) Its own page

    What initial flags should be included in this first pass?
    - [1] (Recommended) New session sidebar
    - [2] Agent traces
    - [3] Specific flags I want to test right now (specify in Other)
    """

    private func parse(_ text: String) -> AgentQuestionSet? {
        AgentQuestionSet(AgentChatItem(id: "q", content: .assistant(text), revision: 3))
    }

    @Test("Titles, asides, details, recommendations, and the written answer come out of the agent's list")
    func parsing() throws {
        let set = try #require(parse(Self.message))
        #expect(set.introduction == "I read the settings and the daemon.")
        #expect(set.text == Self.message && set.key == "root/q" && set.revision == 3)
        #expect(set.questions.map(\.title) == [
            "Where should feature flags be stored and evaluated?",
            "How should \"Feature Flags\" appear under Settings & Tools in dev builds?",
            "What initial flags should be included in this first pass?",
        ])
        #expect(set.questions.map(\.hint) == [nil, "debug or ORBIT_VARIANT=dev", "Choose any"])
        #expect(set.questions.map(\.multiple) == [false, false, true])
        #expect(set.questions[0].options[0] == .init(title: "Shared across app and orbitd",
                                                     detail: "Registry in orbit-types, persisted in orbitd", recommended: true))
        #expect(set.questions[2].options.map(\.title) == ["New session sidebar", "Agent traces"])
        #expect(set.questions[2].customHint == "specific flags I want to test right now")
    }

    @Test("Numbered questions and choices without brackets parse when the agent recommends one")
    func numberedQuestions() throws {
        let set = try #require(parse("""
        1. **Which database?**
        - [1] Postgres (Recommended)
        - [2] SQLite - no server
        2. Which region (EU or US)?
        - [1] EU
        - [2] US
        """))
        #expect(set.questions.map(\.title) == ["Which database?", "Which region?"])
        #expect(set.questions[0].options == [.init(title: "Postgres", detail: nil, recommended: true),
                                             .init(title: "SQLite", detail: "No server", recommended: false)])
        #expect(parse("Which one?\n1. A (Recommended)\n2. B") != nil)
        let names = try #require(parse("Which one?\n- [1] A (iCloud only)\n- [2] B (config.json)\n- [3] C (built-in, free)"))
        #expect(names.questions[0].options.map(\.detail) == ["iCloud only", "config.json", "Built-in, free"])
    }

    @Test("Ordinary replies stay prose", arguments: [
        "Done. Want me to run the tests?",
        "Shall I continue?\n1. Fix the test\n2. Ship it",
        "Which one?\n- [1] Only one choice",
        "Which one?\n- [1] A\n- [2] B\n\nLet me know, and I'll start.",
        "Which one?\n- [2] B\n- [3] C",
        "Look:\n```\nWhich?\n- [1] A\n- [2] B\n```",
        "Which one?\n" + (1...13).map { "- [\($0)] Choice \($0)" }.joined(separator: "\n"),
        "Which one?\n- [1] A\n- [2] B\n" + String(repeating: "x", count: 33_000),
    ])
    func proseIsNotAForm(text: String) { #expect(parse(text) == nil) }

    @Test("Secrets in a question are redacted before they reach the form")
    func redaction() throws {
        let secret = "ghp_abcdefghijklmnopqrstuvwxyz0123456789"
        let set = try #require(parse("Use \(secret)?\n- [1] Yes, \(secret)\n- [2] No"))
        #expect(!"\(set)".contains(secret))
    }

    @Test("Answers follow single and multiple choice, and the reply names each choice by the agent's number")
    func draftAndReply() throws {
        var draft = AgentQuestionDraft(try #require(parse(Self.message)))
        #expect(draft.answered == 3 && draft.isComplete)
        #expect(draft.reply == "1. [1] Shared across app and orbitd\n2. [2] Its own page\n3. [1] New session sidebar")
        draft.select(1, for: 0)
        #expect(draft.answers[0].selections == [1], "A radio choice replaces the last one")
        draft.select(1, for: 2)
        #expect(draft.answers[2].selections == [0, 1])
        draft.edit("sync-preview", for: 2)
        #expect(draft.reply?.hasSuffix("3. [1] New session sidebar, [2] Agent traces, Other: sync-preview") == true)
        draft.edit("", for: 2)
        #expect(draft.isComplete && !draft.answers[2].usesCustom, "An emptied extra answer is taken back")
        draft.edit("In the keychain", for: 0)
        #expect(draft.answers[0].selections.isEmpty)
        draft.edit("  ", for: 0)
        #expect(draft.answered == 2 && draft.reply == nil, "An empty written answer is no answer")
        draft.useRecommended()
        #expect(draft.reply?.hasPrefix("1. [1] Shared") == true)
        draft.clear()
        #expect(draft.answered == 0 && draft.reply == nil)
    }

    @Test("The form fits its height at every width, open, docked, and finished", arguments: [180, 280, 360, 460, 560, 760, 1_000] as [CGFloat])
    func layout(width: CGFloat) async throws {
        let set = try #require(parse(Self.message))
        for dark in [false, true] {
            for (name, compact, state) in [("open", false, AgentQuestionFormView.State.open), ("docked", true, .open),
                                           ("sent", false, .sent), ("replied", false, .answeredInComposer)] {
                let form = AgentQuestionFormView(set)
                form.show(compact: compact)
                form.finish(state)
                let height = ceil(form.height(for: width))
                let host = AgentChatSurfaceView(fill: .thread, cornerRadius: 0)
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                form.frame = host.bounds
                host.addSubview(form)
                host.layoutSubtreeIfNeeded()
                var bottom: CGFloat = 0
                for view in descendants(of: form) where view !== form && !isHidden(view, in: form) {
                    let frame = form.convert(view.bounds, from: view)
                    guard frame.width > 0.5, frame.height > 0.5 else { continue }
                    #expect(form.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(name) \(width): \(type(of: view)) \(frame)")
                    bottom = max(bottom, frame.maxY)
                    if let field = view as? NSTextField, !field.isEditable, !field.stringValue.isEmpty, let cell = field.cell {
                        let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: frame.width, height: .greatestFiniteMagnitude)).height
                        #expect(frame.height + 0.5 >= needed, "\(name) \(width): '\(field.stringValue)' is clipped")
                    }
                }
                #expect(height - bottom <= 16, "\(name) \(width) ends with blank space")
                let buttons = descendants(of: form).compactMap { $0 as? AgentChatClosureButton }.filter { !isHidden($0, in: form) }
                for (index, button) in buttons.enumerated() {
                    #expect(!buttons[..<index].contains { $0.frame.intersects(button.frame) }, "\(name) \(width): buttons overlap")
                }
                try await capture(host, name: "questions-\(name)-\(Int(width))-\(dark ? "dark" : "light")")
            }
        }
    }

    @Test("A finished form answers nothing more")
    func finishedForm() throws {
        let form = AgentQuestionFormView(try #require(parse(Self.message)))
        var sent: [String] = []
        form.onSend = { sent.append($0) }
        form.canSend = false
        let send = try #require(descendants(of: form).compactMap { $0 as? NSButton }
            .first { $0.accessibilityIdentifier() == "agent-chat.questions.next" })
        #expect(!send.isEnabled, "Nothing can be sent while the session is busy")
        form.canSend = true
        send.performClick(nil)
        #expect(sent.count == 1)
        form.finish(.sent)
        #expect(send.isHidden)
        let fields = descendants(of: form).compactMap { $0 as? NSTextField }.filter { $0.accessibilityIdentifier().hasSuffix(".custom") }
        #expect(fields.count == 3 && fields.allSatisfy { isHidden($0, in: form) }, "Fields nobody wrote in are gone")
        #expect(form.draft.answered == 3, "The sent answers stay visible")
        #expect(form.accessibilityLabel() == "Questions, Answers sent")
    }

    private func descendants(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants(of: $0) } }

    private func isHidden(_ view: NSView, in root: NSView) -> Bool {
        var current: NSView? = view
        while let node = current, node !== root {
            if node.isHidden { return true }
            current = node.superview
        }
        return false
    }

    private func capture(_ view: NSView, name: String) async throws {
        guard let destination = ProcessInfo.processInfo.environment["MADE_TOOL_REVIEW_OUTPUT"] else { return }
        let output = URL(fileURLWithPath: destination).appendingPathComponent("agent-chat-gallery")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try await SnapshotCapture.png(view).write(to: output.appendingPathComponent(name + ".png"))
    }
}
