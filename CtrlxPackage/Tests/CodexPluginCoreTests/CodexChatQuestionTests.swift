import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CodexPluginCore

@Suite("Codex Chat questions")
struct CodexChatQuestionTests {
    @Test("Question hooks retain full options without replacing the working state")
    func form() async throws {
        let core = makeCore()
        let event = try #require(await core.handleIngress(frame(questions: [["title": "Pick a target", "options": ["First", "Second"]]])))
        let form = try #require(await core.chatQuestions(requestIDs: ["session:call"]).first)
        guard case let .askUserQuestion(request) = form.request else { Issue.record("Missing question form")
            return
        }
        #expect(event.state == nil)
        #expect(form.requestID == "session:call")
        #expect(request.questions[0].question == "Pick a target")
        #expect(request.questions[0].options.map(\.label) == ["First", "Second"])
        #expect(request.questions[0].options.map(\.id) == ["q0-o0", "q0-o1"])
    }

    @Test("Async native free text is submitted through its own answer surface")
    func freeText() async throws {
        let fixture = TerminalFixture(titles: ["Share details."])
        let core = makeCore()
        _ = try await core.handleIngress(frame())
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "My answer")], terminal: fixture.terminal)
        #expect(await fixture.inputs == [.paste("My answer"), .key("Enter")])
    }

    @Test("Synchronous questions use the native notes composer")
    func synchronousFreeText() async throws {
        let fixture = TerminalFixture(titles: ["Share details."], synchronous: true)
        let core = makeCore()
        _ = try await core.handleIngress(frame(questions: [["question": "Share details."]], tool: "request_user_input"))
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "Synchronous answer")], terminal: fixture.terminal)
        #expect(await fixture.inputs == [.paste("Synchronous answer"), .key("Enter")])
    }

    @Test("Secret native questions retain Terminal instead of exposing an unmasked Chat field")
    func secretQuestion() async throws {
        let core = makeCore()
        let event = try #require(await core.handleIngress(frame(questions: [["question": "Password?", "is_secret": true]], tool: "request_user_input")))
        #expect(event.notification?.isQuestion == true)
        #expect(await core.chatQuestions(requestIDs: ["session:call"]).isEmpty)
    }

    @Test("Every question in a call is answered, in native order", arguments: [false, true])
    func multipleQuestions(collapses: Bool) async throws {
        let fixture = TerminalFixture(titles: ["First question?", "Second question?"], collapses: collapses)
        let core = makeCore()
        _ = try await core.handleIngress(frame(questions: [["title": "First question?"], ["title": "Second question?"]]))
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [
            .init(questionID: "q0", selectedOptionIDs: [], freeText: "First answer"),
            .init(questionID: "q1", selectedOptionIDs: [], freeText: "Second answer"),
        ], terminal: fixture.terminal)
        let expected: [PluginQuestionTerminal.Input] = [.paste("First answer"), .key("Enter")] + (collapses ? [.key("S-Left")] : []) + [.paste("Second answer"), .key("Enter")]
        #expect(await fixture.inputs == expected)
    }

    @Test("Typed drafts, missing surfaces, unrelated popups and remapped submit keys are never written", arguments: 0..<6)
    func unsafeInput(kind: Int) async throws {
        let fixture = TerminalFixture(titles: ["Share details."], unsafe: kind)
        let core = makeCore()
        _ = try await core.handleIngress(frame())
        await #expect(throws: (any Error).self) {
            try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "Answer")], terminal: fixture.terminal)
        }
        #expect(await fixture.inputs.isEmpty)
    }

    @Test("Invalid, duplicate, incomplete and foreign answers fail before terminal access", arguments: 0..<5)
    func invalidAnswer(kind: Int) async throws {
        let fixture = TerminalFixture(titles: ["Share details."])
        let core = makeCore()
        _ = try await core.handleIngress(frame())
        let answers: [QuestionAnswer] = switch kind {
        case 0: []
        case 1: [.init(questionID: "other", selectedOptionIDs: [], freeText: "Answer")]
        case 2: [.init(questionID: "q0", selectedOptionIDs: ["foreign"], freeText: nil)]
        case 3: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "\u{1b}[2J")]
        default: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "Answer"), .init(questionID: "q0", selectedOptionIDs: [], freeText: "Again")]
        }
        await #expect(throws: (any Error).self) {
            try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: answers, terminal: fixture.terminal)
        }
        #expect(await fixture.captures == 0)
    }

    @Test("Partial asynchronous replies do not close the remaining questions")
    func partialResolution() async throws {
        let core = makeCore()
        _ = try await core.handleIngress(frame(questions: [["title": "First?"], ["title": "Second?"]]))
        let first = try await core.handleIngress(reply(index: 0))
        #expect(first?.resolvedQuestionIDs == nil)
        let forms = await core.chatQuestions(requestIDs: ["session:call"])
        guard case let .askUserQuestion(remaining) = forms.first?.request else { Issue.record("Missing remaining question")
            return
        }
        #expect(remaining.questions.map(\.id) == ["q1"])
        let duplicate = try await core.handleIngress(reply(index: 0))
        #expect(duplicate?.resolvedQuestionIDs == nil)
        let second = try await core.handleIngress(reply(index: 1))
        #expect(second?.resolvedQuestionIDs == ["session:call"])
        #expect(await core.chatQuestions(requestIDs: ["session:call"]).isEmpty)
        let fixture = TerminalFixture(titles: ["Second?"])
        await #expect(throws: (any Error).self) {
            try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [], terminal: fixture.terminal)
        }
        #expect(await fixture.captures == 0)
    }

    @Test("Transcript renders questions and correlated answers without the protocol envelope")
    func transcript() throws {
        let question = CodexQuestionTranscript.question(name: "functions.request_user_input_async", arguments: #"{"questions":[{"title":"Which directory?","options":["Current","New"]}]}"#)
        #expect(question == "Which directory?\n• Current\n• New")
        let data = try JSONSerialization.data(withJSONObject: [["answer": "Current", "question": "Which directory?", "questionItemId": #"["request_user_input_async","call",0]"#]])
        let wrapper = "<send_user_message_question_reply>\(String(decoding: data, as: UTF8.self))</send_user_message_question_reply>"
        #expect(CodexQuestionTranscript.reply(wrapper) == "Which directory?\n\nCurrent")
        for text in ["Explain " + wrapper, wrapper + " ordinary text", "<send_user_message_question_reply>broken</send_user_message_question_reply>"] {
            #expect(CodexQuestionTranscript.reply(text) == nil)
        }
    }

    @Test("Native choices and custom answers retain semantics even when redraw is delayed", arguments: 0..<4)
    func options(kind: Int) async throws {
        let custom = kind % 2 == 1
        let fixture = OptionFixture(lag: kind >= 2)
        let core = makeCore()
        _ = try await core.handleIngress(frame(questions: [["title": "Pick a target", "options": ["First", "Second"]]]))
        let answer = QuestionAnswer(questionID: "q0", selectedOptionIDs: custom ? [] : ["q0-o1"], freeText: custom ? "Different target" : nil)
        try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [answer], terminal: fixture.terminal)
        #expect(await fixture.inputs == (custom ? [.key("Down"), .key("Down"), .paste("Different target"), .key("Enter")] : [.key("Down"), .key("Enter")]))
    }

    @Test("Equal prompts in a native queue require Terminal instead of guessing identity")
    func ambiguousQuestions() async throws {
        let fixture = TerminalFixture(titles: ["Share details.", "Share details."])
        let core = makeCore()
        _ = try await core.handleIngress(frame(questions: [["title": "Share details."], ["title": "Share details."]]))
        await #expect(throws: (any Error).self) {
            try await core.answerQuestion(sessionID: "%7", requestID: "session:call", answers: [
                .init(questionID: "q0", selectedOptionIDs: [], freeText: "First"), .init(questionID: "q1", selectedOptionIDs: [], freeText: "Second"),
            ], terminal: fixture.terminal)
        }
        #expect(await fixture.captures == 0)
    }

    private func makeCore() -> CodexPluginCore {
        .init(correlation: .init(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
    }

    private func frame(questions: [[String: Any]] = [["title": "Share details."]], tool: String = "request_user_input_async") throws -> IngressFrame {
        try .init(pluginID: "codex", context: ["TMUX_PANE": "%7"], payload: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse", "session_id": "session", "cwd": "/host/repo", "tool_name": tool, "tool_use_id": "call", "tool_input": ["questions": questions],
        ]))
    }

    private func reply(index: Int) throws -> IngressFrame {
        let data = try JSONSerialization.data(withJSONObject: [["answer": "Answer", "question": "Question", "questionItemId": "[\"request_user_input_async\",\"call\",\(index)]"]])
        return try .init(pluginID: "codex", context: ["TMUX_PANE": "%7"], payload: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit", "session_id": "session", "cwd": "/host/repo", "prompt": "<send_user_message_question_reply>\(String(decoding: data, as: UTF8.self))</send_user_message_question_reply>",
        ]))
    }

    private actor TerminalFixture {
        let titles: [String]
        let unsafe: Int?
        let synchronous: Bool
        let collapses: Bool
        var collapsed = false
        var index = 0
        var draft = "Type your answer"
        var inputs: [PluginQuestionTerminal.Input] = []
        var captures = 0

        init(titles: [String], unsafe: Int? = nil, synchronous: Bool = false, collapses: Bool = false) {
            self.titles = titles
            self.unsafe = unsafe
            self.synchronous = synchronous
            self.collapses = collapses
        }

        nonisolated var terminal: PluginQuestionTerminal {
            .init(capture: { await self.capture() }, send: { input, expected in
                #expect(await self.capture() == expected)
                await self.send(input)
            })
        }

        func capture() -> PluginQuestionTerminal.Screen {
            captures += 1
            if collapsed {
                let lines = ["", "Queued follow-up inputs ? \(titles.count - index) question shift+← to answer", "", "› Ask Codex to do anything", ""]
                return .init(lines: lines, cursorX: 2, cursorY: 3)
            }
            if synchronous {
                let lines = ["", "  Question 1/1 (1 unanswered)", "  \(titles[0])", "", "  › \(draft == "Type your answer" ? "Type your answer (optional)" : draft)", "", "", "  enter to submit answer | esc to interrupt", ""]
                return .init(lines: lines, cursorX: 4, cursorY: 4, inputSurface: 0..<lines.count, dimmedInput: draft == "Type your answer")
            }
            let lines = ["", "  \(titles[min(index, titles.count - 1)])", "", "  \(unsafe == 0 ? "Existing draft" : draft)", "", unsafe == 3 ? "  ctrl+s submit   ⌃] skip   ⇧→ main prompt" : "  enter submit   ⌃] skip   ⇧→ main prompt", "", "", ""]
            return .init(lines: lines, cursorX: unsafe == 4 ? 9 : 2, cursorY: unsafe == 2 ? 1 : 3, inputSurface: unsafe == 1 ? nil : 0..<7, dimmedInput: draft == "Type your answer" && unsafe != 5)
        }

        func send(_ input: PluginQuestionTerminal.Input) {
            inputs.append(input)
            switch input {
            case let .paste(text): draft = text
            case .key("Enter"): index += 1
                draft = "Type your answer"
                collapsed = collapses
            case .key("S-Left"): collapsed = false
            default: break
            }
        }
    }

    private actor OptionFixture {
        let lag: Bool
        var selected = 0
        var draft: String?
        var inputs: [PluginQuestionTerminal.Input] = []
        var pendingSelection: Int?
        var ticks = 0

        init(lag: Bool) {
            self.lag = lag
        }

        nonisolated var terminal: PluginQuestionTerminal {
            .init(capture: { await self.capture() }, send: { input, expected in
                #expect(await self.capture() == expected)
                await self.send(input)
            })
        }

        func capture() -> PluginQuestionTerminal.Screen {
            if let pendingSelection {
                if ticks == 0 {
                    selected = pendingSelection
                    self.pendingSelection = nil
                } else {
                    ticks -= 1
                }
            }
            let labels = ["First", "Second", draft ?? "Type another answer"]
            let lines = ["", "  Pick a target", ""] + labels.enumerated().map { offset, text in
                (offset == selected ? "  › " : "    ") + "\(offset + 1). " + text
            } + ["", "  enter submit   ⌃] skip   ⇧→ main prompt", ""]
            return .init(lines: lines, cursorX: 7, cursorY: selected + 3, inputSurface: 0..<lines.count, dimmedInput: selected == 2 && draft == nil, cursorVisible: selected == 2)
        }

        func send(_ input: PluginQuestionTerminal.Input) {
            inputs.append(input)
            switch input {
            case .key("Down"):
                if lag {
                    pendingSelection = selected + 1
                    ticks = 3
                } else {
                    selected += 1
                }
            case .key("Up"): selected -= 1
            case let .paste(text): draft = text
            default: break
            }
        }
    }
}
