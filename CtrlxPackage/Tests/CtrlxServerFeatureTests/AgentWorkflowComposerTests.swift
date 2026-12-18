import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct AgentWorkflowComposerTests {
    private let codex = AgentWorkflowComposer(prompt: "› ", dimPlaceholder: "Ask Codex to do anything", pendingInputHints: ["Queued follow-up inputs"])
    private let claude = ClaudeCodePluginCore().workflowComposer

    @Test("Antigravity's two-column empty prompt and colored mode placeholders are ready without treating a draft as a placeholder")
    func antigravityInput() {
        let composer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let rule = String(repeating: "─", count: 80)
        #expect(AgentWorkflowComposerInspection.readiness(capture([rule, "> ", rule], cursor: 1, x: 2), composer: composer) == .ready)
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([rule, "\u{1b}[94m>\u{1b}[39m \u{1b}[90mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)\u{1b}[39m", rule], cursor: 1, x: 2),
            composer: composer
        ) == .ready)
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([rule, "\u{1b}[38;5;111m>\u{1b}[39m \u{1b}[38;5;109mPlan mode: research & plan only (shift+tab to cycle)\u{1b}[39m", rule], cursor: 1, x: 2),
            composer: composer
        ) == .ready)
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([rule, "\u{1b}[38;5;69m>\u{1b}[39m \u{1b}[38;5;241mAccept-edits mode: file edits auto-approved (shift+tab to cycle)\u{1b}[39m", rule], cursor: 1, x: 2),
            composer: composer
        ) == .ready)
        let narrowRule = String(repeating: "─", count: 55)
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([narrowRule, "\u{1b}[38;5;111m>\u{1b}[39m \u{1b}[38;5;109mAuto mode: edits & safe commands auto-approved (s...\u{1b}[39m", narrowRule], cursor: 1, x: 2, width: 55),
            composer: composer
        ) == .ready)
        // Uncolored text with the exact same placeholder string is still treated as a typed draft.
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([rule, "> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)", rule], cursor: 1, x: 2),
            composer: composer
        ) == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(capture([rule, "> unsent draft", rule], cursor: 1, x: 2), composer: composer) == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(capture([rule, "> first line", "second line", rule], cursor: 1, x: 2), composer: composer) == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(capture([rule, "> ", rule], cursor: 1, x: 2, visible: false), composer: composer) == .unavailable)
    }

    @Test("Antigravity image receipts use native media counts and preserve existing drafts")
    func antigravityMedia() {
        let composer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let rule = String(repeating: "─", count: 80)
        let staged = capture(["  ▸ 📎 2 media attached", rule, "> ", rule], cursor: 2)
        #expect(AgentWorkflowComposerInspection.imageNumbers(staged, composer: composer) == [1, 2])
        #expect(AgentWorkflowComposerInspection.readiness(staged, composer: composer) == .awaitingHuman)
        let draft = capture(["  ▸ 📎 2 media attached", rule, "> unsent", rule], cursor: 2)
        #expect(AgentWorkflowComposerInspection.imageNumbers(draft, composer: composer) == nil)
        #expect(AgentWorkflowComposerInspection.imageNumbers(capture([rule, "> ", rule], cursor: 1), composer: composer) == nil)
    }

    @Test("Native Antigravity idle and draft captures", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_AGY_UI_EVIDENCE"] != nil))
    func nativeAntigravityInput() throws {
        let root = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment["CTRLX_AGY_UI_EVIDENCE"]))
        let composer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        for (file, expected) in [("empty", AgentWorkflowReadiness.ready), ("changed", .ready), ("effort", .ready), ("draft-home", .draft)] {
            let output = try String(contentsOf: root.appendingPathComponent(file + ".txt"), encoding: .utf8)
            let capture = try AgentWorkflowTerminalCapture.parse(output)
            #expect(AgentWorkflowComposerInspection.readiness(capture, composer: composer) == expected)
        }
    }

    @Test("Native Traex TUI capture admits the empty composer", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_TRAEX_INPUT_PROBE"] != nil))
    func nativeTraexCapture() throws {
        let path = try #require(ProcessInfo.processInfo.environment["CTRLX_TRAEX_INPUT_PROBE"])
        let output = try String(contentsOfFile: path, encoding: .utf8)
        let native = try AgentWorkflowTerminalCapture.parse(output)
        let core = CodexPluginCore(distribution: .traex)
        #expect(AgentWorkflowComposerInspection.readiness(native, composer: core.workflowComposer) == .ready)
    }

    @Test("Native pi admits an empty composer and preserves a typed draft", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_PI_UI_EVIDENCE"] != nil))
    func nativePiCapture() throws {
        let root = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment["CTRLX_PI_UI_EVIDENCE"]))
        let registry = PluginRegistry()
        registry.attachPaths(CtrlxPaths(stateRootOverride: root.appendingPathComponent("registry")))
        let provider = try #require(registry.makeCore("pi") as? any AgentWorkflowProviding)
        for (file, expected) in [("composer.txt", AgentWorkflowReadiness.ready), ("draft.txt", .unavailable)] {
            let output = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let native = try AgentWorkflowTerminalCapture.parse(output)
            #expect(AgentWorkflowComposerInspection.readiness(native, composer: provider.workflowComposer) == expected)
        }
    }

    @Test("Native pi receipts pass Host delivery and final-answer verification", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_PI_UI_EVIDENCE"] != nil))
    func nativePiTranscript() async throws {
        struct Turn: Decodable { let sessionID, nativeTurnID, input, answer: String }
        let root = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment["CTRLX_PI_UI_EVIDENCE"]))
        let turn = try JSONDecoder().decode(Turn.self, from: Data(contentsOf: root.appendingPathComponent("turn.json")))
        let registry = PluginRegistry()
        registry.attachPaths(CtrlxPaths(stateRootOverride: root.appendingPathComponent("registry")))
        let provider = try #require(registry.makeCore("pi") as? any AgentWorkflowProviding)
        let path = root.appendingPathComponent("session.jsonl").path
        let parser = provider.workflowTranscript(conversationID: turn.sessionID, nativeTurnID: turn.nativeTurnID, prompt: turn.input, candidate: turn.answer)
        let reader = try AgentWorkflowTranscriptFile(path: path, parser: parser)
        let native = PluginWorkflowTurn(nativeTurnID: turn.nativeTurnID, transcriptPath: path)
        let delivery = try #require(await reader.verifyDelivery(native, input: turn.input))
        let completion = try AgentWorkflowTranscriptFile(path: path, parser: parser)
        #expect(try await completion.start(at: delivery))
        let result = try #require(await completion.verifiedOutcome(at: path, hasStop: true))
        #expect(result.0 == .succeeded(turn.answer))
        let wrongInput = try AgentWorkflowTranscriptFile(path: path, parser: parser)
        #expect(try await wrongInput.verifyDelivery(native, input: "Another task") == nil)
    }

    @Test("Traex's rotating dim suggestions are empty input, while typed drafts are retained")
    func traexSuggestions() {
        let composer = AgentWorkflowComposer(prompt: "❯ ", dimPlaceholder: "Ask TRAE CLI to do anything", allowsAnyDimPlaceholder: true)
        for suggestion in ["Ask TRAE CLI to do anything", "Implement {feature}", "Find and fix a bug in @filename"] {
            let empty = capture(["❯ \u{1b}[2m\(suggestion)\u{1b}[0m", ""], cursor: 0)
            #expect(AgentWorkflowComposerInspection.readiness(empty, composer: composer) == .ready)
            let typed = capture(["❯ \(suggestion)", ""], cursor: 0)
            #expect(AgentWorkflowComposerInspection.readiness(typed, composer: composer) == .draft)
        }
        let changed = capture(["❯ \u{1b}[2mImplement {feature}\u{1b}[0m human draft", ""], cursor: 0)
        #expect(AgentWorkflowComposerInspection.readiness(changed, composer: composer) == .draft)
    }

    @Test(arguments: ["claude-code", "antigravity"], [(1, 2), (1, 7), (2, 5)])
    func navigationAcceptsDraftCaretWithoutChangingSubmissionRules(plugin: String, position: (Int, Int)) {
        let composer = plugin == "claude-code" ? claude : AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let rule = String(repeating: "─", count: 80)
        let prompt = plugin == "claude-code" ? "❯ " : "> "
        let (cursor, x) = position
        let rows = cursor == 1 ? [rule, prompt + "draft", rule] : [rule, prompt + "draft", "tail!", rule]
        let normal = capture(rows, cursor: cursor, x: x)
        #expect(AgentWorkflowComposerInspection.inspect(normal, composer: composer, forNavigation: true).readiness == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(normal, composer: composer) == (cursor == 1 && x == 2 ? .draft : .unavailable))
        let copying = capture(rows, cursor: cursor, x: x, copyMode: true)
        #expect(AgentWorkflowComposerInspection.inspect(copying, composer: composer, forNavigation: true).readiness == .unavailable)
        let unknown = capture(["unknown", prompt + "draft", "unknown"], cursor: 1, x: x)
        #expect(AgentWorkflowComposerInspection.inspect(unknown, composer: composer, forNavigation: true).readiness == .unavailable)
    }

    @Test
    func navigationRecognizesClaudesTitledMultilineComposer() {
        let top = String(repeating: "─", count: 20) + " Claude " + String(repeating: "─", count: 52)
        let rule = String(repeating: "─", count: 80)
        let screen = capture([top, "❯ draft", "tail!", rule], cursor: 2, x: 5)
        #expect(AgentWorkflowComposerInspection.inspect(screen, composer: claude, forNavigation: true).readiness == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(screen, composer: claude) == .unavailable)
    }

    @Test(arguments: ["claude-code", "antigravity"], ["tail!", "> abc", "❯ abc", "  > abc"])
    func navigationFindsTheBorderedPromptInsteadOfAQuotedContinuation(plugin: String, continuation: String) {
        let composer = plugin == "claude-code" ? claude : AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let rule = String(repeating: "─", count: 80)
        let prompt = composer.prompt
        let tops = plugin == "claude-code" ? [rule, String(repeating: "─", count: 20) + " Claude " + String(repeating: "─", count: 52)] : [rule]
        for top in tops {
            let rows = [top, prompt + "first", continuation, prompt + "nested quote", rule]
            for (cursor, x) in [(1, 7), (2, 5), (3, 8)] {
                let screen = capture(rows, cursor: cursor, x: x)
                #expect(AgentWorkflowComposerInspection.inspect(screen, composer: composer, forNavigation: true).readiness == .draft)
                #expect(AgentWorkflowComposerInspection.readiness(screen, composer: composer) == .unavailable)
                #expect(AgentWorkflowComposerInspection.inspect(capture(rows, cursor: cursor, x: x, copyMode: true), composer: composer, forNavigation: true).readiness == .unavailable)
            }
        }
        // Separate complete inputs remain valid; an unbordered dialog does not.
        let other = capture([rule, prompt + "old", rule, prompt + "unknown", rule], cursor: 3, x: 5)
        #expect(AgentWorkflowComposerInspection.inspect(other, composer: composer, forNavigation: true).readiness == .draft)
        let unbordered = capture([rule, prompt + "old", rule, "dialog", prompt + "unknown", rule], cursor: 4, x: 5)
        #expect(AgentWorkflowComposerInspection.inspect(unbordered, composer: composer, forNavigation: true).readiness == .unavailable)
    }

    private func capture(_ rows: [String], cursor: Int, x: Int = 2, width: Int = 80, paste: Bool? = true, copyMode: Bool = false, visible: Bool = true) -> AgentWorkflowTerminalCapture {
        .init(
            ansi: rows.joined(separator: "\n") + "\n",
            width: width,
            height: rows.count,
            cursorX: x,
            cursorY: cursor,
            cursorVisible: visible,
            bracketedPaste: paste,
            inCopyMode: copyMode,
            foregroundCommand: "agent"
        )
    }

    @Test(arguments: ["codex", "claude"])
    func imageStagingRequiresTheExactVisibleAttachments(agent: String) {
        let composer = agent == "codex" ? codex : claude
        let prefix = composer.prompt
        let staged = capture([prefix + "[Image #1] [Image #2]", ""], cursor: 0, x: 24)
        #expect(AgentWorkflowComposerInspection.hasImages(staged, composer: composer, count: 2))
        #expect(!AgentWorkflowComposerInspection.hasImages(staged, composer: composer, count: 1))
        for text in ["[Image #1] not my draft", "[Image #2]", "[Image #1] [Image #2] changed", "/tmp/image.png"] {
            let other = capture([prefix + text, ""], cursor: 0, x: 24)
            #expect(!AgentWorkflowComposerInspection.hasImages(other, composer: composer, count: 2))
        }
        let wrapped = capture([prefix + "[Image #1] [Image #2]", "  [Image #3]", ""], cursor: 1, x: 12)
        #expect(AgentWorkflowComposerInspection.hasImages(wrapped, composer: composer, count: 3))
        let later = capture([prefix + "[Image #3] [Image #5]", ""], cursor: 0, x: 24)
        #expect(AgentWorkflowComposerInspection.imageNumbers(later, composer: composer) == [3, 5])
        let repeated = capture([prefix + "[Image #3] [Image #3]", ""], cursor: 0, x: 24)
        #expect(AgentWorkflowComposerInspection.imageNumbers(repeated, composer: composer) == nil)
        let copying = capture([prefix + "[Image #1] [Image #2]", ""], cursor: 0, copyMode: true)
        #expect(!AgentWorkflowComposerInspection.hasImages(copying, composer: composer, count: 2))
    }

    @Test
    func legacyModeKeepsComposerChecksAndDoesNotRetryReadyInput() async throws {
        let empty = capture(["› \u{1b}[2mAsk Codex to do anything\u{1b}[0m", ""], cursor: 0, paste: nil)
        var reads = 0
        let settled = try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
            reads += 1
            return empty
        }
        #expect(reads == 1)
        #expect(AgentWorkflowComposerInspection.inspect(settled, composer: codex).readiness == .ready)
        #expect(AgentWorkflowComposerInspection.inspect(settled, composer: codex).issue == nil)
        let draft = capture(["› unsent text", ""], cursor: 0, paste: nil)
        #expect(AgentWorkflowComposerInspection.readiness(draft, composer: codex) == .draft)
        let rule = String(repeating: "─", count: 80)
        let claudeEmpty = capture([rule, "❯ \u{1b}[7m \u{1b}[0m", rule], cursor: 1, paste: nil, visible: false)
        #expect(AgentWorkflowComposerInspection.readiness(claudeEmpty, composer: claude) == .ready)
        let images = capture(["› [Image #1] [Image #2]", ""], cursor: 0, x: 24, paste: nil)
        #expect(AgentWorkflowComposerInspection.hasImages(images, composer: codex, count: 2))
        let wrongImages = capture(["› [Image #1] other draft", ""], cursor: 0, x: 24, paste: nil)
        #expect(!AgentWorkflowComposerInspection.hasImages(wrongImages, composer: codex, count: 1))
    }

    @Test
    func unavailableInputExplainsTheFailedCheck() {
        let rows = ["› \u{1b}[2mAsk Codex to do anything\u{1b}[0m", ""]
        let cases: [(AgentWorkflowTerminalCapture, String)] = [
            (capture(rows, cursor: 0, copyMode: true), "copy mode"),
            (capture(rows, cursor: 0, paste: false), "paste mode"),
            (capture(rows, cursor: 0, x: 5, paste: nil), "start of the Agent input"),
            (capture(rows, cursor: 0, paste: nil, visible: false), "cursor is not visible"),
            (capture(["$ ", ""], cursor: 0, paste: nil), "prompt was not recognized"),
        ]
        for (terminal, reason) in cases {
            let inspection = AgentWorkflowComposerInspection.inspect(terminal, composer: codex)
            #expect(inspection.readiness == .unavailable)
            #expect(inspection.issue?.contains(reason) == true)
        }
    }

    @Test
    func nativeCodexPlaceholderIsEmptyButIdenticalDraftIsNot() {
        // Empty composer captured from Codex 0.163.0. Text alone is ambiguous
        // after the user types the placeholder and moves the cursor to Home.
        let prefix = ["", "  >_ \u{1b}[1mOpenAI Codex\u{1b}[0;2m (v0.163.0)\u{1b}[0m", "", "", ""]
        let empty = capture(prefix + ["\u{1b}[1m›\u{1b}[0m \u{1b}[2mAsk Codex to do anything\u{1b}[0m", ""], cursor: 5)
        #expect(AgentWorkflowComposerInspection.readiness(empty, composer: codex) == .ready)
        let draft = capture(prefix + ["› Ask Codex to do anything", ""], cursor: 5)
        #expect(AgentWorkflowComposerInspection.readiness(draft, composer: codex) == .draft)
    }

    @Test
    func nativeClaudeEmptyComposerAndHomePositionDraft() {
        // Claude Code 2.1.308 uses NBSP after ❯ and a full-width rule either side.
        let rule = String(repeating: "─", count: 80)
        for text in ["", "workflow draft", "你好 🐈"] {
            let terminal = capture([rule, "❯\u{a0}\(text)", rule, "  ⏵⏵ auto mode on (shift+tab to cycle)"], cursor: 1)
            #expect(AgentWorkflowComposerInspection.readiness(terminal, composer: claude) == (text.isEmpty ? .ready : .draft))
        }
    }

    @Test
    func blankFirstLineDoesNotHideMultilineDraft() {
        let rule = String(repeating: "─", count: 80)
        let terminal = capture([rule, "❯ ", "  important unsent text", rule], cursor: 1)
        #expect(AgentWorkflowComposerInspection.readiness(terminal, composer: claude) == .draft)
    }

    @Test
    func nativeClaudeInverseCaretAcceptsOnlyEmptyInput() {
        // Native 2.1.308 capture: cursor_flag=0 and an inverse blank at x=2.
        let rule = "\u{1b}[38;5;244m" + String(repeating: "─", count: 140)
        let caret = "\u{1b}[39m❯\u{a0}\u{1b}[7m \u{1b}[0m"
        let empty = capture([rule, caret, rule, "manual mode on"], cursor: 1, width: 140, visible: false)
        #expect(AgentWorkflowComposerInspection.readiness(empty, composer: claude) == .ready)
        let draft = capture([rule, caret + "draft", rule], cursor: 1, width: 140, visible: false)
        #expect(AgentWorkflowComposerInspection.readiness(draft, composer: claude) == .draft)
        let multiline = capture([rule, caret, "  unsent second line", rule], cursor: 1, width: 140, visible: false)
        #expect(AgentWorkflowComposerInspection.readiness(multiline, composer: claude) == .draft)
        let ordinary = AgentWorkflowComposer(prompt: "❯ ", enclosedByRules: true)
        #expect(AgentWorkflowComposerInspection.readiness(empty, composer: ordinary) == .unavailable)
    }

    @Test("A renamed Claude conversation still accepts automatic input when its composer is empty", arguments: [42, 115])
    func nativeClaudeTitledComposer(width: Int) {
        // Claude Code 2.1.330 puts its title against the right edge of the top rule.
        let color = "\u{1b}[38;5;244m"
        let title = String(repeating: "─", count: width - 21) + " CtrlX 中文会话 123 ─"
        let upper = color + title
        let lower = color + String(repeating: "─", count: width)
        let caret = "\u{1b}[39m❯\u{a0}\u{1b}[7m \u{1b}[0m"
        func readiness(_ rows: [String]) -> AgentWorkflowReadiness {
            AgentWorkflowComposerInspection.readiness(capture(rows, cursor: 1, width: width, visible: false), composer: claude)
        }

        #expect(readiness([upper, caret, lower]) == .ready)
        #expect(readiness([upper, caret + "unsent draft", lower]) == .draft)
        #expect(readiness([upper, caret, "unsent second line", lower]) == .draft)
        #expect(readiness([title, caret, lower]) == .draft)
        #expect(readiness([upper, caret, upper]) == .draft)
    }

    @Test
    func pendingQuestionsBlockAnOtherwiseEmptyComposer() {
        let terminal = capture(["Queued follow-up inputs", "? 1 question", "", "› \u{1b}[2mAsk Codex to do anything"], cursor: 3)
        #expect(AgentWorkflowComposerInspection.readiness(terminal, composer: codex) == .awaitingHuman)
    }

    @Test
    func unusableInputModesAndUnknownLayoutsAreRejected() {
        let rule = String(repeating: "─", count: 80)
        let lines = [rule, "❯ ", rule]
        for terminal in [capture(lines, cursor: 1, paste: false), capture(lines, cursor: 1, copyMode: true), capture(lines, cursor: 1, visible: false), capture(lines, cursor: 1, x: 4), capture(["shell> ", "", ""], cursor: 0)] {
            #expect(AgentWorkflowComposerInspection.readiness(terminal, composer: claude) == .unavailable)
        }
    }

    @Test
    func tabFitRedrawSettlesBeforeInspectingEmptyInput() async throws {
        // Native Codex 0.166.0: after Fit the cursor temporarily points at
        // an empty row, then returns to the unchanged dim placeholder.
        let redrawing = capture(["OpenAI Codex", "", "", "", ""], cursor: 2)
        let empty = capture(["OpenAI Codex", "", "› \u{1b}[2mAsk Codex to do anything\u{1b}[0m", "", ""], cursor: 2)
        #expect(AgentWorkflowComposerInspection.readiness(redrawing, composer: codex) == .unavailable)
        var reads = 0
        let result = try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
            reads += 1
            return reads == 1 ? redrawing : empty
        }
        #expect(reads == 2)
        #expect(AgentWorkflowComposerInspection.readiness(result, composer: codex) == .ready)
    }

    @Test(arguments: ["ready", "draft", "question", "copy-mode"])
    func knownInputStatesAreNotRetried(scenario: String) async throws {
        let snapshot: AgentWorkflowTerminalCapture
        switch scenario {
        case "draft": snapshot = capture(["› unsent task", ""], cursor: 0)
        case "question": snapshot = capture(["Queued follow-up inputs", "", "› \u{1b}[2mAsk Codex to do anything"], cursor: 2)
        default: snapshot = capture(["› \u{1b}[2mAsk Codex to do anything", ""], cursor: 0, copyMode: scenario == "copy-mode")
        }
        var reads = 0
        let result = try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
            reads += 1
            return snapshot
        }
        #expect(reads == 1)
        #expect(result.ansi == snapshot.ansi)
        #expect(AgentWorkflowComposerInspection.readiness(result, composer: codex) == AgentWorkflowComposerInspection.readiness(snapshot, composer: codex))
    }

    @Test
    func unknownInputDoesNotWaitIndefinitelyOrBecomeReady() async throws {
        let snapshot = capture(["", "", ""], cursor: 1)
        var reads = 0
        let result = try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
            reads += 1
            return snapshot
        }
        #expect(reads == 5)
        #expect(AgentWorkflowComposerInspection.readiness(result, composer: codex) == .unavailable)
    }

    @Test
    func cancelledRedrawWaitDoesNotReadAgain() async throws {
        let snapshot = capture(["", "", ""], cursor: 1)
        var reads = 0
        let task = Task {
            try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
                reads += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return snapshot
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(reads == 1)
    }

    @Test
    func identityFailureDuringRedrawIsNotSuppressed() async throws {
        let snapshot = capture(["", "", ""], cursor: 1)
        var reads = 0
        let error = AgentWorkflowError("The pane was replaced.")
        await #expect(throws: error) {
            try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
                reads += 1
                if reads > 1 {
                    throw error
                }
                return snapshot
            }
        }
        #expect(reads == 2)
    }
}
