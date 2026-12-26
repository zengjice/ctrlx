import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Drives the native question surface, never the ordinary message composer.
/// Unknown layouts and existing notes are left for the user in Terminal.
enum CodexQuestionAnswer {
    struct View: Sendable {
        let title: String
        let selected: Int?
        let optionLabels: [String]
        let emptyAnswer: Bool
        let answerText: String
        let synchronous: Bool
        let selectingOption: Bool
        let canAdvance: Bool
        let canRetreat: Bool
    }

    static func normalized(_ text: String) -> String {
        text.filter { !$0.isWhitespace }
    }

    private static func displayed(_ source: String, markdown: Bool) -> String {
        guard markdown, let parsed = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return normalized(source)
        }
        return normalized(String(parsed.characters))
    }

    private static func isProgress(_ line: String, synchronous: Bool, count: Int?) -> Bool {
        let words = line.split(separator: " ")
        let numbers: [Substring]
        if synchronous {
            guard words.count >= 2, words[0] == "Question" else { return false }
            numbers = words[1].split(separator: "/")
        } else {
            guard words.count == 3, words[1] == "of" else { return false }
            numbers = [words[0], words[2]]
        }
        guard
            numbers.count == 2, numbers.allSatisfy({ $0.first != "0" && $0.utf8.allSatisfy { (48...57).contains($0) } }),
            let current = Int(numbers[0]), let total = Int(numbers[1]),
            current > 0, current <= total, synchronous || total > 1 else { return false }
        return count == nil || count == total
    }

    static func view(_ screen: PluginQuestionTerminal.Screen, queueCount: Int? = nil) -> View? {
        guard
            let surface = screen.inputSurface, surface.lowerBound >= 0, surface.upperBound <= screen.lines.count,
            !screen.cursorVisible || (surface.contains(screen.cursorY) && screen.cursorX >= 2) else { return nil }
        let lines = Array(screen.lines[surface]).map { $0.trimmingCharacters(in: .whitespaces) }
        let end = (lines.lastIndex(where: { !$0.isEmpty }) ?? 0) + 1
        let footer = lines.prefix(end).suffix(4).joined(separator: " ")
        let hints = lines.prefix(end).suffix(4).flatMap { $0.components(separatedBy: "|") }.map { $0.trimmingCharacters(in: .whitespaces) }
        let synchronous = hints.contains("enter to submit answer") || hints.contains("enter to submit all")
        let asynchronous = lines.prefix(end).suffix(4).contains { $0 == "enter submit" || $0.hasPrefix("enter submit ") } && footer.contains("skip")
            && (footer.contains("main prompt") || footer.contains("prev question"))
        guard
            synchronous || asynchronous,
            let footerRow = lines.indices.last(where: { lines[$0].contains(synchronous ? "to submit" : " submit") }) else { return nil }
        var options: [(row: Int, label: String, selected: Bool)] = []
        for row in 0..<footerRow {
            let line = lines[row]
            let value = line.hasPrefix("› ") ? String(line.dropFirst(2)) : line
            guard let dot = value.range(of: ". "), Int(value[..<dot.lowerBound]) == options.count + 1 else { continue }
            options.append((row, String(value[dot.upperBound...]), line.hasPrefix("› ")))
        }
        guard
            let cursorY = screen.cursorVisible ? screen.cursorY - surface.lowerBound : options.first(where: \.selected)?.row,
            cursorY >= 0, cursorY < footerRow else { return nil }
        let start = options.first?.row ?? cursorY
        var titleLines = Array(lines.prefix(start))
        if
            let first = titleLines.firstIndex(where: { !$0.isEmpty }),
            isProgress(titleLines[first], synchronous: synchronous, count: queueCount),
            titleLines.dropFirst(first + 1).contains(where: { !$0.isEmpty }) {
            titleLines.remove(at: first)
        }
        let title = titleLines.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let inputLine = lines[cursorY]
        let selectedOption = options.first(where: \.selected)
        let answer: String
        let atEmptyInputStart: Bool
        if let selectedOption, selectedOption.row == cursorY {
            answer = selectedOption.label
            atEmptyInputStart = !synchronous
        } else if synchronous {
            let startsWithPrompt = inputLine == "›" || inputLine.hasPrefix("› ")
            answer = inputLine == "›" ? "" : (inputLine.hasPrefix("› ") ? String(inputLine.dropFirst(2)) : inputLine)
            let noPriorNoteLines = selectedOption.map {
                cursorY > $0.row && lines[($0.row + 1)..<cursorY].allSatisfy(\.isEmpty)
            } ?? true
            atEmptyInputStart = startsWithPrompt && noPriorNoteLines
        } else {
            answer = inputLine
            atEmptyInputStart = options.isEmpty
        }
        let placeholders = ["Type your answer", "Type your answer (optional)", "Type another answer", "Add notes", "Other"]
        let empty = screen.cursorVisible && atEmptyInputStart
            && (answer.isEmpty || (screen.dimmedInput && placeholders.contains(answer)))
            && lines[(cursorY + 1)..<footerRow].allSatisfy { $0.isEmpty || $0.contains("tab or esc to clear notes") }
        let selecting = selectedOption?.row == cursorY
            && (!screen.cursorVisible || empty)
            && !footer.contains("clear notes") && !footer.contains("edit notes")
        return .init(title: title, selected: options.firstIndex(where: \.selected), optionLabels: options.map(\.label), emptyAnswer: empty, answerText: answer, synchronous: synchronous, selectingOption: selecting, canAdvance: asynchronous && footer.contains("next question"), canRetreat: asynchronous && footer.contains("prev question"))
    }

    static func validate(_ answers: [QuestionAnswer], for request: AskUserQuestionRequest) throws {
        guard answers.count == request.questions.count, Set(answers.map(\.questionID)).count == answers.count else { throw failure }
        for question in request.questions {
            guard
                let answer = answers.first(where: { $0.questionID == question.id }), !question.multiSelect,
                answer.selectedOptionIDs.count <= 1,
                answer.selectedOptionIDs.allSatisfy({ id in question.options.contains { $0.id == id } }) else { throw failure }
            let text = answer.freeText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard
                text.utf8.count <= AgentChatWire.maximumInputBytes,
                !text.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" && $0 != "\t" }),
                (answer.selectedOptionIDs.count == 1 && text.isEmpty) || (answer.selectedOptionIDs.isEmpty && !text.isEmpty && question.allowsFreeText) else { throw failure }
        }
    }

    static func submit(
        _ request: AskUserQuestionRequest, answers: [QuestionAnswer],
        allQuestions: [AskUserQuestionRequest.Question], terminal: PluginQuestionTerminal, asynchronous: Bool = true
    ) async throws {
        try validate(answers, for: request)
        // Text is only a layout check, never a replacement for the Host's
        // request/process identity. Equal prompts cannot disambiguate a queue.
        let titles = allQuestions.map { displayed($0.question, markdown: asynchronous) }
        for question in request.questions {
            guard titles.filter({ $0 == displayed(question.question, markdown: asynchronous) }).count == 1 else { throw failure }
        }
        var submittedCount = 0
        for question in request.questions {
            guard let answer = answers.first(where: { $0.questionID == question.id }) else { throw failure }
            let title = displayed(question.question, markdown: asynchronous)
            let labels = question.options.map { displayed($0.label, markdown: asynchronous) }
            var submitted = false
            var searchingForward = true
            for _ in 0..<min(80, allQuestions.count * 2 + question.options.count + 12) {
                try Task.checkCancellation()
                let count = asynchronous ? allQuestions.count - submittedCount : request.questions.count
                let screen = try await terminal.capture()
                if asynchronous, screen.cursorVisible, let prompt = CodexQuestionPrompt(lines: screen.lines, cursorRow: screen.cursorY, cursorColumn: screen.cursorX), prompt.count >= 1 {
                    guard prompt.count == allQuestions.count - submittedCount else { throw failure }
                    try await perform(.key("S-Left"), screen: screen, terminal: terminal) { next in
                        view(next, queueCount: count).map { !$0.synchronous && titles.contains(normalized($0.title)) } == true
                    }
                } else if let current = view(screen, queueCount: count) {
                    guard current.synchronous != asynchronous else { throw failure }
                    guard normalized(current.title) == title else {
                        // Only navigate a known, empty native question surface.
                        guard current.emptyAnswer || current.selectingOption else { throw failure }
                        guard titles.contains(normalized(current.title)) else { throw failure }
                        // Reach the end once, then search back without bouncing
                        // between the last two questions.
                        if !current.canAdvance {
                            searchingForward = false
                        }
                        guard searchingForward || current.canRetreat else { throw failure }
                        try await perform(.key(searchingForward ? "S-Left" : "S-Right"), screen: screen, terminal: terminal) { next in
                            view(next, queueCount: count).map { $0.title != current.title } == true
                        }
                        try await Task.sleep(for: .milliseconds(150))
                        continue
                    }
                    let nativeLabels = Array(current.optionLabels.prefix(question.options.count))
                    guard
                        nativeLabels.count == question.options.count,
                        zip(nativeLabels, labels).allSatisfy({ !normalized($0).isEmpty && (normalized($0).hasPrefix($1) || $1.hasPrefix(normalized($0))) }) else { throw failure }
                    let custom = answer.freeText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let selected = answer.selectedOptionIDs.first.flatMap { id in question.options.firstIndex { $0.id == id } }
                    if !question.options.isEmpty {
                        let target = selected ?? question.options.count
                        guard let nativeSelected = current.selected, current.optionLabels.indices.contains(target) else { throw failure }
                        if nativeSelected != target {
                            guard current.selectingOption else { throw failure }
                            let nextIndex = nativeSelected + (nativeSelected < target ? 1 : -1)
                            try await perform(.key(nativeSelected < target ? "Down" : "Up"), screen: screen, terminal: terminal) { next in
                                view(next, queueCount: count).map { $0.title == current.title && $0.selected == nextIndex } == true
                            }
                        } else if selected != nil {
                            guard current.selectingOption else { throw failure }
                            try await terminal.send(.key("Enter"), screen)
                            submitted = true
                            break
                        } else if current.synchronous, !current.emptyAnswer {
                            guard current.answerText == current.optionLabels[nativeSelected] else { throw failure }
                            try await perform(.key("Tab"), screen: screen, terminal: terminal) { next in
                                view(next, queueCount: count).map { $0.title == current.title && $0.emptyAnswer } == true
                            }
                        } else {
                            guard current.emptyAnswer else { throw failure }
                            let receipt = try await paste(custom, question: question, title: title, count: count, synchronous: current.synchronous, screen: screen, terminal: terminal)
                            try await terminal.send(.key("Enter"), receipt)
                            submitted = true
                            break
                        }
                    } else {
                        guard current.emptyAnswer, screen.cursorX == (current.synchronous ? 4 : 2) else { throw failure }
                        let receipt = try await paste(custom, question: question, title: title, count: count, synchronous: current.synchronous, screen: screen, terminal: terminal)
                        try await terminal.send(.key("Enter"), receipt)
                        submitted = true
                        break
                    }
                } else {
                    throw failure
                }
                try await Task.sleep(for: .milliseconds(150))
            }
            guard submitted else { throw failure }
            submittedCount += 1
            if question.id != request.questions.last?.id {
                try await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    static var failure: AgentWorkflowError {
        .init("The native question or its draft could not be verified. Open Terminal to review it; an answer is never retried automatically.")
    }

    private static func paste(_ text: String, question: AskUserQuestionRequest.Question, title: String, count: Int, synchronous: Bool, screen: PluginQuestionTerminal.Screen, terminal: PluginQuestionTerminal) async throws -> PluginQuestionTerminal.Screen {
        try await perform(.paste(text), screen: screen, terminal: terminal) { next in
            guard
                next.cursorVisible, let surface = next.inputSurface, surface.contains(next.cursorY),
                !next.matchesInput(screen), view(next, queueCount: count)?.synchronous == synchronous,
                normalized(next.lines[surface.lowerBound...next.cursorY].joined()).contains(title),
                let draft = visibleDraft(next, synchronous: synchronous, options: question.options.count), !draft.isEmpty else { return false }
            let literal = normalized(text)
            if draft == literal {
                return !next.dimmedInput
            }
            if draft.hasPrefix("[PastedContent") {
                // The field was empty before this single paste. A newly created
                // native element must describe this paste's Unicode scalar count.
                let scalars = text.unicodeScalars.count
                guard scalars > 1_000 else { return false }
                let placeholder = "[PastedContent\(scalars)chars]"
                if draft == placeholder {
                    return true
                }
                guard draft.hasPrefix(placeholder + "#"), let ordinal = Int(draft.dropFirst(placeholder.count + 1)) else { return false }
                return ordinal >= 2
            }
            // The native textarea can scroll a literal draft before reaching
            // the collapse threshold. Its visible tail is not the whole buffer.
            return !next.dimmedInput && literal.hasSuffix(draft)
        }
    }

    private static func visibleDraft(_ screen: PluginQuestionTerminal.Screen, synchronous: Bool, options: Int) -> String? {
        guard let surface = screen.inputSurface, surface.lowerBound >= 0, surface.upperBound <= screen.lines.count, surface.contains(screen.cursorY) else { return nil }
        let rows = screen.lines[surface.lowerBound...screen.cursorY].map { $0.trimmingCharacters(in: .whitespaces) }
        let marker = synchronous ? "› " : options > 0 ? "› \(options + 1). " : nil
        if let marker {
            guard let start = rows.lastIndex(where: { $0.hasPrefix(marker) }) else { return nil }
            return normalized(([String(rows[start].dropFirst(marker.count))] + rows.dropFirst(start + 1)).joined())
        }
        // Promptless async input is separated from the question by a spacer.
        // Keep the final visible paragraph when earlier input has scrolled away.
        var last = rows.count - 1
        while last > 0, rows[last].isEmpty {
            last -= 1
        }
        var first = last
        while first > 0, !rows[first - 1].isEmpty {
            first -= 1
        }
        guard first > 0 else { return nil }
        return normalized(rows[first...last].joined())
    }

    /// A delayed repaint is not permission to repeat a key. Observe its specific
    /// effect before queuing another key (especially the final Return).
    @discardableResult
    private static func perform(_ input: PluginQuestionTerminal.Input, screen: PluginQuestionTerminal.Screen, terminal: PluginQuestionTerminal, applied: @Sendable (PluginQuestionTerminal.Screen) -> Bool) async throws -> PluginQuestionTerminal.Screen {
        try await terminal.send(input, screen)
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(100))
            let next = try await terminal.capture()
            if applied(next) {
                return next
            }
        }
        throw failure
    }
}
