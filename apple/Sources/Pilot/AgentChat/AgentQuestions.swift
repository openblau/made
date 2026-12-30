import Foundation

/// Some ACP agents finish a turn with a questionnaire encoded as Markdown.
/// Recognize only complete, explicitly numbered choices at the end of a reply.
/// The source message stays intact for replay and export.
struct AgentQuestionSet: Equatable, Sendable {
    struct Option: Equatable, Sendable {
        var title: String
        var detail: String?
        var recommended: Bool
    }

    struct Question: Equatable, Sendable {
        var title: String
        /// A trailing aside from the title, or "Choose any".
        var hint: String?
        var multiple: Bool
        var options: [Option]
        /// What the agent suggested for a written answer.
        var customHint: String?
    }

    let key: String
    let revision: Int
    /// The whole message, redacted, for "Copy Questions".
    let text: String
    let introduction: String
    let questions: [Question]

    init?(_ item: AgentChatItem) {
        guard case .assistant(let raw) = item.content, raw.utf8.count <= 32_768, raw.contains("?"),
              !raw.contains("```"), !raw.contains("~~~") else { return nil }
        let lines = redactProse(raw).components(separatedBy: .newlines)
        let content = lines.indices.filter { !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty }
        guard let start = content.indices.dropLast().first(where: {
            lines[content[$0]].contains("?") && Self.choice(lines[content[$0 + 1]])?.number == 1
        }) else { return nil }

        var index = start
        var result: [Question] = []
        while index < content.count {
            let line = Self.plain(lines[content[index]])
            guard result.count < 12, line.utf8.count <= 1_024, line.contains("?") else { return nil }
            index += 1
            var options: [Option] = []
            var bracketed = true
            // A choice out of sequence or in another style is the next
            // question's own number ("2. Which …?").
            while index < content.count, let choice = Self.choice(lines[content[index]]),
                  choice.number == options.count + 1, options.isEmpty || choice.bracketed == bracketed {
                guard options.count < 12, !choice.option.title.isEmpty else { return nil }
                bracketed = choice.bracketed
                options.append(choice.option)
                index += 1
            }
            let recommended = options.filter(\.recommended).count
            // Plain ordered lists are common in ordinary replies. Require an
            // explicit recommendation unless the agent used [1], [2], …
            guard options.count >= 2, bracketed || recommended > 0 else { return nil }
            let multiple = recommended > 1 || line.contains(
                /(?i)\b(?:choose|pick|select|check) (?:any|multiple|all|one or more)\b|\bmulti[- ]select\b/
            ) || line.contains(/(?i)^(?:what|which)\b.*\binclude[ds]?\b/)
            let (title, aside) = Self.heading(line)
            var customHint: String?
            // The form always offers a written answer, so the agent's own
            // "Other" choice becomes its placeholder.
            if options.count > 2, let last = options.last, !last.recommended, let other = Self.writtenChoice(last) {
                options.removeLast()
                customHint = other.isEmpty ? nil : other
            }
            result.append(Question(title: title, hint: aside ?? (multiple ? "Choose any" : nil), multiple: multiple,
                                   options: options, customHint: customHint))
        }
        key = item.key
        revision = item.revision
        text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        introduction = lines[..<content[start]].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        questions = result
    }

    private static func plain(_ line: String) -> String {
        redactInline(line.replacing("**", with: "").replacing("__", with: "")).trimmingCharacters(in: .whitespaces)
    }

    /// "Which builds (debug or dev)?" → "Which builds?" and "debug or dev",
    /// without the question's own number.
    private static func heading(_ line: String) -> (title: String, aside: String?) {
        let text = line.replacing(/^(?:#{1,6}\s+)?(?:[-*•]\s+)?(?:(?:Q(?:uestion\s+)?)?[0-9]{1,2}[.):]\s+)?/.ignoresCase(), with: "")
        if let match = text.wholeMatch(of: /(.*\S)\s*\(([^()]{1,120})\)\s*\?/) { return (match.1 + "?", String(match.2)) }
        if let match = text.wholeMatch(of: /(.*\?)\s*\(([^()]{1,120})\)/) { return (String(match.1), String(match.2)) }
        return (text, nil)
    }

    /// What a choice such as "Specific flags (specify in Other)" asks the user
    /// to write; empty for a bare "Other", nil for an ordinary choice.
    private static func writtenChoice(_ option: Option) -> String? {
        if option.title.contains(/(?i)^(?:other|something else)\b/) { return option.detail ?? "" }
        guard option.detail?.contains(/(?i)\b(?:specify|describe|enter|type|write|explain)\b.*\bother\b/) == true,
              let first = option.title.first else { return nil }
        return first.lowercased() + option.title.dropFirst()
    }

    private static func choice(_ line: String) -> (number: Int, bracketed: Bool, option: Option)? {
        guard line.utf8.count <= 2_048,
              let match = plain(line).wholeMatch(of: /(?:[-*•]\s+)?(?:\[([0-9]{1,2})\]|([0-9]{1,2})[.)])\s+(.+)/),
              let digits = match.1 ?? match.2, let number = Int(digits) else { return nil }
        var label = String(match.3)
        let marker = /(?i)\(recommended\)|\[recommended\]/
        let recommended = label.contains(marker)
        if recommended { label = label.replacing(marker, with: "").trimmingCharacters(in: .whitespaces) }
        var detail: String?
        if let split = label.firstRange(of: /\s+[–—-]\s+/) {
            detail = String(label[split.upperBound...])
            label = String(label[..<split.lowerBound])
        } else if label.last == ")", let split = label.firstRange(of: " ("),
                  !label[split.upperBound...].dropLast().contains(")") {
            detail = String(label[split.upperBound...].dropLast())
            label = String(label[..<split.lowerBound])
        }
        return (number, match.1 != nil, Option(title: label, detail: detail.map(sentence), recommended: recommended))
    }

    /// Details start with a capital, except names such as "iCloud" or "config.json".
    private static func sentence(_ text: String) -> String {
        guard let word = text.split(separator: " ").first, word.allSatisfy({ $0.isLowercase || $0 == "," || $0 == "-" }) else { return text }
        return word.prefix(1).uppercased() + text.dropFirst()
    }
}

/// One draft follows its message through table cell reuse, zoom and pane resizing.
struct AgentQuestionDraft: Equatable {
    struct Answer: Equatable {
        var selections: Set<Int> = []
        var custom = ""
        var usesCustom = false

        var text: String { custom.trimmingCharacters(in: .whitespacesAndNewlines) }
        var complete: Bool { usesCustom ? !text.isEmpty : !selections.isEmpty }
    }

    let set: AgentQuestionSet
    private(set) var answers: [Answer]
    var page = 0

    init(_ set: AgentQuestionSet) {
        self.set = set
        answers = Array(repeating: Answer(), count: set.questions.count)
        useRecommended()
    }

    var answered: Int { answers.filter(\.complete).count }
    var isComplete: Bool { answered == answers.count }
    var hasRecommendations: Bool { self.set.questions.contains { $0.options.contains(where: \.recommended) } }

    mutating func useRecommended() {
        for (index, question) in set.questions.enumerated() {
            let picks = question.options.indices.filter { question.options[$0].recommended }
            guard !picks.isEmpty else { continue }
            answers[index].selections = Set(picks)
            answers[index].usesCustom = false
        }
    }

    mutating func select(_ option: Int?, for index: Int) {
        let multiple = set.questions[index].multiple
        if let option {
            if multiple {
                if !answers[index].selections.insert(option).inserted {
                    answers[index].selections.remove(option)
                }
            } else {
                answers[index].selections = [option]
                answers[index].usesCustom = false
            }
        } else {
            answers[index].usesCustom = !multiple || !answers[index].usesCustom
            if !multiple { answers[index].selections.removeAll() }
        }
    }

    /// The questions were answered some other way, so no selection counts.
    mutating func clear() { answers = Array(repeating: Answer(), count: answers.count) }

    mutating func edit(_ value: String, for index: Int) {
        answers[index].custom = value
        // Emptying the field takes back an extra answer, not the only one.
        answers[index].usesCustom = !set.questions[index].multiple || !answers[index].text.isEmpty
        if !set.questions[index].multiple { answers[index].selections.removeAll() }
    }

    /// One explicit next-turn prompt. Numbering disambiguates duplicate labels
    /// and lets the agent match selections to its own list without repeating it.
    var reply: String? {
        guard isComplete else { return nil }
        return answers.enumerated().map { index, answer in
            let question = set.questions[index]
            var values = answer.selections.sorted().map { "[\($0 + 1)] " + question.options[$0].title }
            if answer.usesCustom { values.append("Other: " + answer.text) }
            return "\(index + 1). " + values.joined(separator: ", ")
        }.joined(separator: "\n")
    }
}
