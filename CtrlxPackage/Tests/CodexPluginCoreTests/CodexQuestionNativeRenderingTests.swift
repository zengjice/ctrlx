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

    @Test("Detached bordered collapsed Orbie question expands and submits free text")
    func detachedBorderedOrbieFreeText() async throws {
        let question = "如果手边有报价单，能发张照片，或补充两套各多少钱、换前轮还是后轮或四轮、第一套哪个品牌是盘哪个是片吗？有产品型号更好，车牌和车架号可遮住。我先按现有信息查。"
        let fixture = DetachedOrbieEditor(
            wrappedTitle: [
                "如果手边有报价单，能发张照片，或补充两套各多少钱、换前轮还是后轮或四轮、第一套哪个品牌是盘哪个是片吗？有产品型号更",
                "好，车牌和车架号可遮住。我先按现有信息查。",
            ]
        )
        let core = try await core(titles: [question])
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer(0, "不用考虑报价")], terminal: fixture.terminal)
        #expect(await fixture.inputs == [.key("S-Left"), .paste("不用考虑报价"), .key("Enter")])
        #expect(await fixture.submitted == "不用考虑报价")
    }

    @Test("Async options accept Codex 0.180 dimmed Other placeholder and leave literal Other drafts untouched")
    func asyncOptionsOtherPlaceholder() async throws {
        let fixture = OtherChoice()
        let firstCore = try await core(titles: ["Choose an option?"], options: ["First", "Second"])
        try await firstCore.answerQuestion(
            sessionID: "%7", requestID: "session:call",
            answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "不用考虑报价")],
            terminal: fixture.terminal
        )
        #expect(await fixture.inputs == [.key("Down"), .key("Down"), .paste("不用考虑报价"), .key("Enter")])
        #expect(await fixture.submitted == "不用考虑报价")

        // A user-typed literal "Other" (not dimmed) must remain fail-closed.
        let literalDraft = OtherChoice(selected: 2, draft: "Other", dimmedDraft: false)
        let secondCore = try await core(titles: ["Choose an option?"], options: ["First", "Second"])
        await #expect(throws: (any Error).self) {
            try await secondCore.answerQuestion(
                sessionID: "%7", requestID: "session:call",
                answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "不用考虑报价")],
                terminal: literalDraft.terminal
            )
        }
        #expect(await literalDraft.inputs.isEmpty)
    }

    @Test("Existing custom Other draft blocks preset option and cross-question navigation, while empty dimmed Other still allows both")
    func otherDraftNavigationGuards() async throws {
        // 1. Non-empty custom draft in Other blocks selecting a preset option (0 keys).
        for draft in ["Unsaved draft", "Other"] {
            let presetBlocked = OtherChoice(selected: 2, draft: draft, dimmedDraft: false)
            let presetCore = try await core(titles: ["Choose an option?"], options: ["First", "Second"])
            await #expect(throws: (any Error).self) {
                try await presetCore.answerQuestion(
                    sessionID: "%7", requestID: "session:call",
                    answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o0"])],
                    terminal: presetBlocked.terminal
                )
            }
            #expect(await presetBlocked.inputs.isEmpty)
        }

        // 2. Non-empty custom draft in Other blocks navigating to another question in the queue (0 keys).
        let queueBlocked = OtherChoice(selected: 2, draft: "Unsaved draft", dimmedDraft: false, hasNextQuestion: true)
        let first = AskUserQuestionRequest.Question(
            id: "q0", question: "Choose an option?", header: "",
            options: [.init(id: "q0-o0", label: "First", description: ""), .init(id: "q0-o1", label: "Second", description: "")],
            multiSelect: false
        )
        let second = AskUserQuestionRequest.Question(id: "q1", question: "Second question?", header: "", options: [], multiSelect: false)
        await #expect(throws: (any Error).self) {
            try await CodexQuestionAnswer.submit(
                .init(questions: [second]),
                answers: [answer(1, "Second answer")],
                allQuestions: [first, second],
                terminal: queueBlocked.terminal
            )
        }
        #expect(await queueBlocked.inputs.isEmpty)

        // 3. Preserved path: empty dimmed Other still allows navigating up to a preset option.
        let emptyOther = OtherChoice(selected: 2, draft: nil)
        let emptyPresetCore = try await core(titles: ["Choose an option?"], options: ["First", "Second"])
        try await emptyPresetCore.answerQuestion(
            sessionID: "%7", requestID: "session:call",
            answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o0"])],
            terminal: emptyOther.terminal
        )
        #expect(await emptyOther.inputs == [.key("Up"), .key("Up"), .key("Enter")])

        // 4. Preserved path: empty dimmed Other still allows navigating to another question in the queue.
        let emptyQueue = OtherChoice(selected: 2, draft: nil, hasNextQuestion: true)
        try await CodexQuestionAnswer.submit(
            .init(questions: [second]),
            answers: [answer(1, "Second answer")],
            allQuestions: [first, second],
            terminal: emptyQueue.terminal
        )
        #expect(await emptyQueue.inputs == [.key("S-Left"), .paste("Second answer"), .key("Enter")])
        #expect(await emptyQueue.submitted == "Second answer")
    }

    @Test("Multi-line Other draft with cursor on a blank continuation row blocks paste, preset selection and queue navigation")
    func otherDraftBlankContinuationLineBlocksAllActions() async throws {
        // 1. Submitting a new custom answer must not paste over a multi-line Other draft.
        let customBlocked = OtherChoice(selected: 2, draft: "Unsaved draft\n", dimmedDraft: false)
        let customCore = try await core(titles: ["Choose an option?"], options: ["First", "Second"])
        await #expect(throws: (any Error).self) {
            try await customCore.answerQuestion(
                sessionID: "%7", requestID: "session:call",
                answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "New custom")],
                terminal: customBlocked.terminal
            )
        }
        #expect(await customBlocked.inputs.isEmpty)

        // 2. Submitting a preset option must also send zero keys.
        let presetBlocked = OtherChoice(selected: 2, draft: "Unsaved draft\n", dimmedDraft: false)
        let presetCore = try await core(titles: ["Choose an option?"], options: ["First", "Second"])
        await #expect(throws: (any Error).self) {
            try await presetCore.answerQuestion(
                sessionID: "%7", requestID: "session:call",
                answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o0"])],
                terminal: presetBlocked.terminal
            )
        }
        #expect(await presetBlocked.inputs.isEmpty)

        // 3. Submitting another question in the queue must send zero keys.
        let queueBlocked = OtherChoice(selected: 2, draft: "Unsaved draft\n", dimmedDraft: false, hasNextQuestion: true)
        let first = AskUserQuestionRequest.Question(
            id: "q0", question: "Choose an option?", header: "",
            options: [.init(id: "q0-o0", label: "First", description: ""), .init(id: "q0-o1", label: "Second", description: "")],
            multiSelect: false
        )
        let second = AskUserQuestionRequest.Question(id: "q1", question: "Second question?", header: "", options: [], multiSelect: false)
        await #expect(throws: (any Error).self) {
            try await CodexQuestionAnswer.submit(
                .init(questions: [second]),
                answers: [answer(1, "Second answer")],
                allQuestions: [first, second],
                terminal: queueBlocked.terminal
            )
        }
        #expect(await queueBlocked.inputs.isEmpty)
    }

    @Test("Synchronous notes multi-line draft with blank continuation row blocks paste while empty Add notes stays working")
    func synchronousNotesBlankContinuationLineAndPreservedPath() async throws {
        // 1. Multi-line synchronous notes draft with cursor on blank continuation row -> 0 keys.
        let blocked = SyncOptionNotes(selected: 2, notesOpen: true, draft: "Unsaved note\n")
        let blockedCore = try await core(titles: ["Choose one?"], synchronous: true, options: ["Opt A", "Opt B"])
        await #expect(throws: (any Error).self) {
            try await blockedCore.answerQuestion(
                sessionID: "%7", requestID: "session:call",
                answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "Sync custom")],
                terminal: blocked.terminal
            )
        }
        #expect(await blocked.inputs.isEmpty)

        // 2. Preserved path: synchronous option 3 -> Tab opens empty dimmed Add notes -> paste -> Enter.
        let working = SyncOptionNotes(selected: 2, notesOpen: false, draft: nil)
        let workingCore = try await core(titles: ["Choose one?"], synchronous: true, options: ["Opt A", "Opt B"])
        try await workingCore.answerQuestion(
            sessionID: "%7", requestID: "session:call",
            answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "Sync custom")],
            terminal: working.terminal
        )
        #expect(await working.inputs == [.key("Tab"), .paste("Sync custom"), .key("Enter")])
        #expect(await working.submitted == "Sync custom")
    }

    @Test("Literal prompt glyph in async free-text draft blocks submission and queue navigation while bare sync prompt stays empty")
    func literalChevronDraftInAsyncFreeTextBlocksAllActions() async throws {
        // 1. Same-question submit with cursor at start (col 2) over literal "›" draft -> 0 keys.
        let sameQuestion = Editor(titles: ["Share details."], draft: "›")
        let sameCore = try await core(titles: ["Share details."])
        await #expect(throws: (any Error).self) {
            try await sameCore.answerQuestion(
                sessionID: "%7", requestID: "session:call",
                answers: [answer(0, "New answer")],
                terminal: sameQuestion.terminal
            )
        }
        #expect(await sameQuestion.inputs.isEmpty)
        #expect(await sameQuestion.draft == "›")

        // 2. Cross-question submit while active async question has literal "›" draft -> 0 keys.
        let crossQuestion = Editor(titles: ["First?", "Second?"], index: 1, draft: "›")
        let crossCore = try await core(titles: ["First?", "Second?"])
        await #expect(throws: (any Error).self) {
            try await crossCore.answerQuestion(
                sessionID: "%7", requestID: "session:call",
                answers: [answer(0, "First answer"), answer(1, "Second answer")],
                terminal: crossQuestion.terminal
            )
        }
        #expect(await crossQuestion.inputs.isEmpty)
        #expect(await crossQuestion.draft == "›")

        // 3. Preserved path: synchronous bare "›" prompt (empty without placeholder) remains recognized as empty.
        let bareSync = Editor(titles: ["Share details."], synchronous: true, draft: "")
        let bareSyncCore = try await core(titles: ["Share details."], synchronous: true)
        try await bareSyncCore.answerQuestion(
            sessionID: "%7", requestID: "session:call",
            answers: [answer(0, "Sync answer")],
            terminal: bareSync.terminal
        )
        #expect(await bareSync.inputs == [.paste("Sync answer"), .key("Enter")])
        #expect(await bareSync.submissions == ["Sync answer"])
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

    private actor DetachedOrbieEditor {
        let wrappedTitle: [String]
        var collapsed = true
        var draft: String?
        var submitted: String?
        var inputs: [PluginQuestionTerminal.Input] = []

        init(wrappedTitle: [String]) {
            self.wrappedTitle = wrappedTitle
        }

        nonisolated var terminal: PluginQuestionTerminal {
            .init(capture: { await self.capture() }, send: { input, screen in
                #expect(await self.capture() == screen)
                await self.send(input)
            })
        }

        func capture() -> PluginQuestionTerminal.Screen {
            if collapsed {
                let rule = String(repeating: "─", count: 120)
                let lines = [
                    "• Working (0s • esc to interrupt)",
                    "",
                    "• Queued follow-up inputs",
                    "  ? 1 question",
                    "    ⇧← to answer",
                    rule,
                    "› Ask Codex to do anything",
                    rule,
                    "  GPT-6.3 Astra default · /repo",
                ]
                return .init(lines: lines, cursorX: 2, cursorY: 6, inputSurface: 5..<8, dimmedInput: true, cursorVisible: true)
            }
            let lines = [
                "• Working (1s • esc to interrupt)",
                "",
                "• Queued follow-up inputs",
                "",
            ] + wrappedTitle.map { "  " + $0 } + [
                "",
                "  " + (draft ?? "Type your answer"),
                "",
                "  enter submit   ⌃] skip   ⇧→ main prompt",
            ]
            let cursorY = 5 + wrappedTitle.count
            let cursorX = draft.map { 2 + $0.count * 2 } ?? 2
            return .init(lines: lines, cursorX: cursorX, cursorY: cursorY, inputSurface: 3..<lines.count, dimmedInput: draft == nil, cursorVisible: true)
        }

        func send(_ input: PluginQuestionTerminal.Input) {
            inputs.append(input)
            switch input {
            case .key("S-Left"):
                collapsed = false
            case let .paste(text):
                draft = text
            case .key("Enter"):
                submitted = draft
                draft = nil
            default:
                break
            }
        }
    }

    private actor OtherChoice {
        var selected: Int
        var draft: String?
        let dimmedDraft: Bool
        let hasNextQuestion: Bool
        var onSecondQuestion = false
        var submitted: String?
        var inputs: [PluginQuestionTerminal.Input] = []

        init(selected: Int = 0, draft: String? = nil, dimmedDraft: Bool = false, hasNextQuestion: Bool = false) {
            self.selected = selected
            self.draft = draft
            self.dimmedDraft = dimmedDraft
            self.hasNextQuestion = hasNextQuestion
        }

        nonisolated var terminal: PluginQuestionTerminal {
            .init(capture: { await self.capture() }, send: { input, screen in
                #expect(await self.capture() == screen)
                await self.send(input)
            })
        }

        func capture() -> PluginQuestionTerminal.Screen {
            if onSecondQuestion {
                let lines = [
                    "",
                    "  2 of 2",
                    "  Second question?",
                    "",
                    "  " + (draft ?? "Type your answer"),
                    "",
                    "  enter submit   ⌃] skip   ⇧→ prev question",
                ]
                return .init(
                    lines: lines,
                    cursorX: draft.map { 2 + $0.count } ?? 2,
                    cursorY: 4,
                    inputSurface: 0..<lines.count,
                    dimmedInput: draft == nil,
                    cursorVisible: true
                )
            }
            let draftLines = (draft ?? "Other").components(separatedBy: "\n")
            let labels = ["First", "Second", draftLines[0]]
            var lines = [""]
            if hasNextQuestion {
                lines.append("  1 of 2")
            }
            lines += ["  Choose an option?", ""]
            let optionsStart = lines.count
            lines += labels.enumerated().map { offset, text in
                (selected == offset ? "  › " : "    ") + "\(offset + 1). \(text)"
            }
            let continuationLines = Array(draftLines.dropFirst())
            lines += continuationLines.map { $0.isEmpty ? "" : "       \($0)" }
            lines += ["", "  enter submit   ⌃] skip   ⇧→ main prompt" + (hasNextQuestion ? "   ⇧← next question" : "")]
            let isOther = selected == 2
            let isDimmed = isOther && (draft == nil ? true : dimmedDraft)
            let lastDraftLine = draftLines.last ?? ""
            let cursorX = isOther ? (draft == nil ? 7 : (continuationLines.isEmpty ? 7 + lastDraftLine.count * 2 : 7 + lastDraftLine.count)) : 1
            let cursorY = isOther ? optionsStart + 2 + continuationLines.count : 0
            return .init(
                lines: lines,
                cursorX: cursorX,
                cursorY: cursorY,
                inputSurface: 0..<lines.count,
                dimmedInput: isDimmed,
                cursorVisible: isOther
            )
        }

        func send(_ input: PluginQuestionTerminal.Input) {
            inputs.append(input)
            switch input {
            case .key("Down"):
                selected += 1
            case .key("Up"):
                selected = max(0, selected - 1)
            case .key("S-Left"):
                onSecondQuestion = true
            case let .paste(text):
                draft = text
            case .key("Enter"):
                submitted = draft
                draft = nil
            default:
                break
            }
        }
    }

    private actor SyncOptionNotes {
        var selected: Int
        var notesOpen: Bool
        var draft: String?
        var submitted: String?
        var inputs: [PluginQuestionTerminal.Input] = []

        init(selected: Int = 2, notesOpen: Bool = false, draft: String? = nil) {
            self.selected = selected
            self.notesOpen = notesOpen
            self.draft = draft
        }

        nonisolated var terminal: PluginQuestionTerminal {
            .init(capture: { await self.capture() }, send: { input, screen in
                #expect(await self.capture() == screen)
                await self.send(input)
            })
        }

        func capture() -> PluginQuestionTerminal.Screen {
            let labels = ["Opt A  Desc A", "Opt B  Desc B", "None of the above  Optionally, add details in notes (tab)"]
            var lines = ["", "  Question 1/1 (1 unanswered)", "  Choose one?", ""]
            lines += labels.enumerated().map { offset, text in
                (selected == offset ? "  › " : "    ") + "\(offset + 1). \(text)"
            }
            let cursorY: Int
            let cursorX: Int
            let footer: String
            if notesOpen {
                let draftLines = (draft ?? "Add notes").components(separatedBy: "\n")
                lines.append("  › " + draftLines[0])
                let continuations = Array(draftLines.dropFirst())
                lines += continuations.map { $0.isEmpty ? "" : "    \($0)" }
                cursorY = lines.count - 1
                cursorX = draft == nil ? 4 : 4 + (draftLines.last?.count ?? 0)
                footer = "  tab or esc to clear notes | enter to submit answer | esc to interrupt"
            } else {
                cursorY = 0
                cursorX = 1
                footer = "  tab to add notes | enter to submit answer | esc to interrupt"
            }
            lines += ["", footer]
            return .init(
                lines: lines,
                cursorX: cursorX,
                cursorY: cursorY,
                inputSurface: 0..<lines.count,
                dimmedInput: notesOpen && draft == nil,
                cursorVisible: notesOpen
            )
        }

        func send(_ input: PluginQuestionTerminal.Input) {
            inputs.append(input)
            switch input {
            case .key("Tab"):
                notesOpen = true
            case let .paste(text):
                draft = text
            case .key("Enter"):
                submitted = draft
                draft = nil
            default:
                break
            }
        }
    }
}
