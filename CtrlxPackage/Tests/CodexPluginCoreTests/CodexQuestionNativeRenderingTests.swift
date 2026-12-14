import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CodexPluginCore

@Suite("Codex native question rendering regressions")
struct CodexQuestionNativeRenderingTests {
    @Test("Async queue progress does not become question text", arguments: [false, true])
    func queueProgress(collapsed: Bool) async throws {
        let fixture = Editor(titles: ["First question?", "Second question?"], collapsed: collapsed)
        let core = try await core(titles: ["First question?", "Second question?"])
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer(0, "First answer"), answer(1, "Second answer")], terminal: fixture.terminal)
        #expect(await fixture.inputs.filter { $0 == .key("Enter") }.count == 2)
        #expect(await fixture.submissions == ["First answer", "Second answer"])
    }

    @Test("A complete form submits from any selected native question", arguments: [[2, 0], [2, 1], [3, 0], [3, 1], [3, 2]], [false, true])
    func completeFormFromAnyQuestion(configuration: [Int], collapsed: Bool) async throws {
        let titles = Array(["First?", "Second?", "Third?"].prefix(configuration[0]))
        let fixture = Editor(titles: titles, collapsed: collapsed, index: configuration[1])
        let core = try await core(titles: titles)
        let text = titles.indices.map { "Answer \($0 + 1)" }
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: text.enumerated().map { answer($0.offset, $0.element) }, terminal: fixture.terminal)
        #expect(await fixture.submittedTitles == titles)
        #expect(await fixture.submissions == text)
        #expect(await fixture.inputs.filter { $0 == .key("Enter") }.count == titles.count)
        #expect(await fixture.inputs.filter {
            if case .paste = $0 {
                true
            } else {
                false
            }
        }.count == titles.count)
        #expect(await fixture.draft == nil)
    }

    @Test("An earlier or later requested question can be located without answering its neighbors", arguments: [0, 2])
    func locateQuestion(target: Int) async throws {
        let titles = ["First?", "Second?", "Third?"]
        let fixture = Editor(titles: titles, index: 1)
        let questions = titles.enumerated().map { AskUserQuestionRequest.Question(id: "q\($0.offset)", question: $0.element, header: "", options: [], multiSelect: false) }
        try await CodexQuestionAnswer.submit(.init(questions: [questions[target]]), answers: [answer(target, "Selected answer")], allQuestions: questions, terminal: fixture.terminal)
        #expect(await fixture.submittedTitles == [titles[target]])
        #expect(await fixture.submissions == ["Selected answer"])
        #expect(await fixture.titles == titles.enumerated().filter { $0.offset != target }.map(\.element))
    }

    @Test("Question search leaves existing drafts and unknown titles untouched", arguments: [false, true])
    func unsafeNavigation(unknown: Bool) async throws {
        let fixture = Editor(titles: ["First?", unknown ? "Unexpected?" : "Second?"], index: 1, draft: unknown ? nil : "Unsaved notes")
        let core = try await core(titles: ["First?", "Second?"])
        await #expect(throws: (any Error).self) {
            try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer(0, "First answer"), answer(1, "Second answer")], terminal: fixture.terminal)
        }
        #expect(await fixture.inputs.isEmpty)
        #expect(await fixture.draft == (unknown ? nil : "Unsaved notes"))
    }

    @Test("The last selected question retains its real title")
    func lastQuestionProgress() async throws {
        let fixture = Editor(titles: ["First?", "Second?"], index: 1)
        let first = AskUserQuestionRequest.Question(id: "q0", question: "First?", header: "", options: [], multiSelect: false)
        let second = AskUserQuestionRequest.Question(id: "q1", question: "Second?", header: "", options: [], multiSelect: false)
        try await CodexQuestionAnswer.submit(.init(questions: [second]), answers: [answer(1, "Second answer")], allQuestions: [first, second], terminal: fixture.terminal)
        #expect(await fixture.submissions == ["Second answer"])
    }

    @Test("Numeric question text is preserved when there is no queue progress")
    func numericTitle() async throws {
        let title = "1 of 2\nContinue with the first part?"
        let fixture = Editor(titles: [title])
        let core = try await core(titles: [title])
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer(0, "Yes")], terminal: fixture.terminal)
        #expect(await fixture.submissions == ["Yes"])
    }

    @Test("Markdown source matches native visible question text", arguments: [
        ["Use **production**?", "Use production?"],
        ["Use `production`?", "Use production?"],
        ["Use [production](https://example.com)?", "Use production?"],
        ["First line\nSecond line?", "First line\nSecond line?"],
        [#"Keep \*literal\*?"#, "Keep *literal*?"],
    ])
    func markdownQuestion(pair: [String]) async throws {
        let fixture = Editor(titles: [pair[1]])
        let core = try await core(titles: [pair[0]])
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer(0, "Yes")], terminal: fixture.terminal)
        #expect(await fixture.submissions == ["Yes"])
    }

    @Test("Native rendered option labels map back to their original IDs")
    func markdownOptions() async throws {
        let fixture = Choice()
        let core = try await core(titles: ["Use **production**?"], options: ["**Production**", "`Staging`"])
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o1"])], terminal: fixture.terminal)
        #expect(await fixture.inputs == [.key("Down"), .key("Enter")])
    }

    @Test("Rendered duplicate questions are rejected before any terminal access")
    func renderedDuplicates() async throws {
        let fixture = Editor(titles: ["Use production?", "Use production?"])
        let core = try await core(titles: ["Use **production**?", "Use production?"])
        await #expect(throws: (any Error).self) {
            try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer(0, "Yes"), answer(1, "No")], terminal: fixture.terminal)
        }
        #expect(await fixture.captures == 0)
        #expect(await fixture.inputs.isEmpty)
    }

    @Test("Literal synchronous question text keeps its Markdown punctuation")
    func synchronousLiteral() async throws {
        let fixture = Editor(titles: ["Use **production**?"], synchronous: true)
        let core = try await core(titles: ["Use **production**?"], synchronous: true)
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer(0, "Yes")], terminal: fixture.terminal)
        #expect(await fixture.submissions == ["Yes"])
    }

    @Test("Short, clipped and collapsed drafts submit once", arguments: [false, true], [
        String(repeating: "x", count: 1_000),
        String(repeating: "x", count: 1_001),
        String(repeating: "x", count: AgentChatWire.maximumInputBytes),
        String(repeating: "中\n", count: 510) + "末尾",
        String(repeating: "👨‍👩‍👧‍👦", count: 143),
    ])
    func longAnswer(synchronous: Bool, text: String) async throws {
        let fixture = Editor(titles: ["Share details."], synchronous: synchronous)
        let core = try await core(titles: ["Share details."], synchronous: synchronous)
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer(0, text)], terminal: fixture.terminal)
        #expect(await fixture.inputs == [.paste(text), .key("Enter")])
        #expect(await fixture.submissions == [text])
        #expect(await fixture.draft == nil)
    }

    @Test("An unrelated paste placeholder is not a successful paste")
    func wrongPlaceholder() async throws {
        let fixture = Editor(titles: ["Share details."], wrongCount: true)
        let core = try await core(titles: ["Share details."])
        await #expect(throws: (any Error).self) {
            try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer(0, String(repeating: "x", count: 1_001))], terminal: fixture.terminal)
        }
        #expect(await fixture.inputs.count == 1)
        #expect(await fixture.submissions.isEmpty)
    }

    @Test("An existing collapsed draft is left untouched")
    func existingDraft() async throws {
        let fixture = Editor(titles: ["Share details."], draft: String(repeating: "x", count: 1_001))
        let core = try await core(titles: ["Share details."])
        await #expect(throws: (any Error).self) {
            try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer(0, "New answer")], terminal: fixture.terminal)
        }
        #expect(await fixture.inputs.isEmpty)
    }

    private func answer(_ index: Int, _ text: String) -> QuestionAnswer {
        .init(questionID: "q\(index)", selectedOptionIDs: [], freeText: text)
    }

    private func core(titles: [String], synchronous: Bool = false, options: [String]? = nil) async throws -> CodexPluginCore {
        let core = CodexPluginCore(correlation: .init(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let questions: [[String: Any]] = titles.map { title in
            var question: [String: Any] = [synchronous ? "question" : "title": title]
            if let options {
                question["options"] = options
            }
            return question
        }
        let payload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse", "session_id": "session", "cwd": "/host/repo", "tool_name": synchronous ? "request_user_input" : "request_user_input_async", "tool_use_id": "call", "tool_input": ["questions": questions],
        ])
        _ = await core.handleIngress(.init(pluginID: "codex", context: ["TMUX_PANE": "%7"], payload: payload))
        return core
    }

    /// Native 0.177.4 display behavior: progress only for multiple pending
    /// questions, a scrolling literal draft, and atomic large-paste elements.
    private actor Editor {
        var titles: [String]
        var index: Int
        let synchronous: Bool
        let wrongCount: Bool
        var collapsed: Bool
        var draft: String?
        var inputs: [PluginQuestionTerminal.Input] = []
        var submissions: [String] = []
        var submittedTitles: [String] = []
        var captures = 0

        init(titles: [String], synchronous: Bool = false, collapsed: Bool = false, index: Int = 0, wrongCount: Bool = false, draft: String? = nil) {
            self.titles = titles
            self.synchronous = synchronous
            self.collapsed = collapsed
            self.index = index
            self.wrongCount = wrongCount
            self.draft = draft
        }

        nonisolated var terminal: PluginQuestionTerminal {
            .init(capture: { await self.capture() }, send: { input, screen in
                #expect(await self.capture() == screen)
                await self.send(input)
            })
        }

        func capture() -> PluginQuestionTerminal.Screen {
            captures += 1
            if collapsed {
                return .init(lines: ["", "Queued follow-up inputs ? \(titles.count) questions shift+← to answer", "", "› Ask Codex to do anything", ""], cursorX: 2, cursorY: 3)
            }
            var lines = [""]
            if synchronous {
                lines.append("  Question 1/1 (1 unanswered)")
            } else if titles.count > 1 {
                lines.append("  \(index + 1) of \(titles.count)")
            }
            lines += titles[index].components(separatedBy: "\n").map { "  " + $0 }
            lines.append("")
            let visible: String
            if let draft {
                let count = draft.unicodeScalars.count
                visible = count > 1_000 ? "[Pasted Content \(wrongCount ? count - 1 : count) chars]" : String(draft.suffix(100))
            } else {
                visible = synchronous ? "Type your answer (optional)" : "Type your answer"
            }
            let input = visible.components(separatedBy: "\n")
            lines += input.enumerated().map { row, text in (synchronous && row == 0 ? "  › " : "    ") + text }
            let cursorY = lines.count - 1
            lines += ["", synchronous ? "  enter to submit answer | esc to interrupt" : "  enter submit   ⌃] skip   ⇧→ " + (index > 0 ? "prev question" : "main prompt") + (index + 1 < titles.count ? "   ⇧← next question" : ""), ""]
            return .init(lines: lines, cursorX: synchronous ? 4 : 2, cursorY: cursorY, inputSurface: 0..<lines.count, dimmedInput: draft == nil)
        }

        func send(_ input: PluginQuestionTerminal.Input) {
            inputs.append(input)
            switch input {
            case .key("S-Left"):
                if collapsed {
                    collapsed = false
                } else {
                    index = min(index + 1, titles.count - 1)
                }
            case .key("S-Right"): index = max(0, index - 1)
            case let .paste(text): draft = text
            case .key("Enter"):
                if let draft {
                    submittedTitles.append(titles[index])
                    submissions.append(draft)
                }
                draft = nil
                titles.remove(at: index)
                index = min(index, max(0, titles.count - 1))
            default: break
            }
        }
    }

    private actor Choice {
        var selected = 0
        var inputs: [PluginQuestionTerminal.Input] = []
        nonisolated var terminal: PluginQuestionTerminal {
            .init(capture: { await self.capture() }, send: { input, screen in
                #expect(await self.capture() == screen)
                await self.send(input)
            })
        }

        func capture() -> PluginQuestionTerminal.Screen {
            let labels = ["Production", "Staging", "Other"]
            let lines = ["", "  Use production?", ""] + labels.enumerated().map { offset, text in
                (selected == offset ? "  › " : "    ") + "\(offset + 1). \(text)"
            } + ["", "  enter submit   ⌃] skip   ⇧→ main prompt", ""]
            return .init(lines: lines, cursorX: 0, cursorY: 0, inputSurface: 0..<lines.count, cursorVisible: false)
        }

        func send(_ input: PluginQuestionTerminal.Input) {
            inputs.append(input)
            if input == .key("Down") {
                selected += 1
            }
        }
    }
}
