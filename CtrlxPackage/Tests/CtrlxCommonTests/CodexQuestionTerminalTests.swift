import SwiftTerm
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
struct CodexQuestionTerminalTests {
    final private class Delegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) { }
    }

    private func drawPrompt(_ terminal: Terminal) {
        // Cursor movement leaves unwritten cells between words, as a TUI
        // incremental repaint can. They display identically to printed spaces.
        terminal.feed(text: "\u{1B}[2J\u{1B}[2;3H•\u{1B}[1CQueued\u{1B}[1Cfollow-up\u{1B}[1Cinputs")
        terminal.feed(text: "\u{1B}[3;3H?\u{1B}[1C1\u{1B}[1Cquestion\u{1B}[1C·\u{1B}[1C19s")
        terminal.feed(text: "\u{1B}[4;5H⇧←\u{1B}[1Cto\u{1B}[1Canswer")
        terminal.feed(text: "\u{1B}[7;1H›\u{1B}[1CAsk Codex to do anything\u{1B}[7;3H")
    }

    @Test("Terminal blank cells are spaces in the composer and Questions footer", arguments: [false, true])
    func unwrittenCells(warning: Bool) throws {
        let delegate = Delegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: 80, rows: 12))
        drawPrompt(terminal)
        if warning {
            terminal.feed(text: "\u{1B}[5;30H⚠\u{1B}[1Cweekly limit: 8% left · /status\u{1B}[7;3H")
        }
        let composer = try #require(terminal.getLine(row: 6))
        let before = composer.translateToString(trimRight: true)
        #expect(before.contains("\0"))
        #expect(try CodexQuestionPrompt(terminal: terminal).count == 1)
        #expect(composer.translateToString(trimRight: true) == before)
        #expect(terminal.buffer.x == 2 && terminal.buffer.y == 6)
    }

    @Test("The current reset notice is recognized after native terminal wrapping", arguments: [120, 69, 48], [
        "⚠ weekly limit: 13% left · resets at 14:43 on 4 Nov · /status",
        "⚠ weekly limit: only <1% left · resets at 12:02 on 19 Dec · /status",
    ])
    func resetNotice(columns: Int, warning: String) throws {
        let delegate = Delegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: columns, rows: 12))
        drawPrompt(terminal)
        terminal.feed(text: "\u{1B}[5;1H\(warning)\u{1B}[7;3H")
        #expect(try CodexQuestionPrompt(terminal: terminal).count == 1)
        #expect(terminal.buffer.x == 2 && terminal.buffer.y == 6)
    }

    @Test("Blank-cell conversion preserves drafts and does not join text fragments", arguments: [
        "draft", "你好", "🧑‍💻", "As\u{1B}[1Ck Codex to do anything", "Ask Codex to do anything draft",
    ])
    func drafts(text: String) {
        let delegate = Delegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: 80, rows: 12))
        drawPrompt(terminal)
        terminal.feed(text: "\u{1B}[7;1H\u{1B}[2K›\u{1B}[1C\(text)\u{1B}[7;3H")
        #expect(throws: CodexQuestionPrompt.RecognitionError.unrecognizedComposer) {
            try CodexQuestionPrompt(terminal: terminal)
        }
    }

    @Test("Incomplete or unknown footers remain manual after blank-cell conversion", arguments: [
        "⇧←", "⇧→ to answer", "⇧← to answer extra", "⇧← to answer\r\nunknown warning",
    ])
    func incompleteFooter(hint: String) {
        let delegate = Delegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: 80, rows: 12))
        drawPrompt(terminal)
        terminal.feed(text: "\u{1B}[4;1H\u{1B}[2K\(hint)\u{1B}[7;3H")
        #expect(throws: CodexQuestionPrompt.RecognitionError.unrecognizedFooter) {
            try CodexQuestionPrompt(terminal: terminal)
        }
    }

    @Test("The cursor must still be at the empty composer's input start")
    func cursorGuard() {
        let delegate = Delegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: 80, rows: 12))
        drawPrompt(terminal)
        terminal.feed(text: "\u{1B}[7;4H")
        #expect(throws: CodexQuestionPrompt.RecognitionError.cursorNotAtStart) {
            try CodexQuestionPrompt(terminal: terminal)
        }
    }

    @Test("An empty queue can reset after an incremental repaint with blank cells")
    func emptyQueue() throws {
        let delegate = Delegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: 80, rows: 12))
        drawPrompt(terminal)
        #expect(try CodexQuestionPrompt(terminal: terminal).count == 1)
        terminal.feed(text: "\u{1B}[2;1H\u{1B}[2K\u{1B}[3;1H\u{1B}[2K\u{1B}[4;1H\u{1B}[2K\u{1B}[7;3H")
        let count = try CodexQuestionPrompt(terminal: terminal).count
        #expect(count == 0)
    }

    @Test("An invalid cursor row has a distinct diagnostic")
    func invalidRow() {
        #expect(throws: CodexQuestionPrompt.RecognitionError.cursorOutsideScreen) {
            try CodexQuestionPrompt(validating: [], cursorRow: 0, cursorColumn: 2)
        }
    }

    @Test("Detached unshaded bordered composer recognizes collapsed Questions", arguments: [false, true])
    func detachedBorderedComposer(warning: Bool) throws {
        let delegate = Delegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: 80, rows: 14))
        let rule = String(repeating: "─", count: 80)
        terminal.feed(text: "\u{1B}[2J\u{1B}[2;1H• Queued follow-up inputs")
        terminal.feed(text: "\u{1B}[3;1H  ? 1 question")
        terminal.feed(text: "\u{1B}[4;1H    ⇧← to answer")
        if warning {
            terminal.feed(text: "\u{1B}[5;1H⚠ weekly limit: 8% left · /status")
        }
        terminal.feed(text: "\u{1B}[7;1H\(rule)")
        terminal.feed(text: "\u{1B}[8;1H› Ask Codex to do anything")
        terminal.feed(text: "\u{1B}[9;1H\(rule)")
        terminal.feed(text: "\u{1B}[10;1H  GPT-6.3 Astra default · /repo")
        terminal.feed(text: "\u{1B}[8;3H")
        #expect(try CodexQuestionPrompt(terminal: terminal).count == 1)

        // Idle bordered composer resets queue count to 0.
        terminal.feed(text: "\u{1B}[2;1H\u{1B}[2K\u{1B}[3;1H\u{1B}[2K\u{1B}[4;1H\u{1B}[2K\u{1B}[5;1H\u{1B}[2K\u{1B}[8;3H")
        #expect(try CodexQuestionPrompt(terminal: terminal).count == 0)
    }

    @Test("Detached bordered composer fails closed on drafts, mismatched rules and stray footer text")
    func detachedBorderedComposerFailClosed() {
        let rule = String(repeating: "─", count: 80)
        // Multi-line draft starting with an empty first line (`› `) lacks bottom rule on cursorRow + 1.
        let multilineDraft = [
            "• Queued follow-up inputs",
            "  ? 1 question",
            "    ⇧← to answer",
            rule,
            "› ",
            "  second line of draft",
            rule,
        ]
        #expect(throws: CodexQuestionPrompt.RecognitionError.unrecognizedFooter) {
            try CodexQuestionPrompt(validating: multilineDraft, cursorRow: 4, cursorColumn: 2)
        }

        // Indented horizontal rule inside a multi-line draft is not a composer border.
        let indentedRuleDraft = [
            "• Queued follow-up inputs",
            "  ? 1 question",
            "    ⇧← to answer",
            rule,
            "› ",
            "  " + String(repeating: "─", count: 78),
            rule,
        ]
        #expect(throws: CodexQuestionPrompt.RecognitionError.unrecognizedFooter) {
            try CodexQuestionPrompt(validating: indentedRuleDraft, cursorRow: 4, cursorColumn: 2)
        }

        // Mismatched border widths fail closed.
        let mismatchedRules = [
            "• Queued follow-up inputs",
            "  ? 1 question",
            "    ⇧← to answer",
            rule,
            "› Ask Codex to do anything",
            String(repeating: "─", count: 60),
        ]
        #expect(throws: CodexQuestionPrompt.RecognitionError.unrecognizedFooter) {
            try CodexQuestionPrompt(validating: mismatchedRules, cursorRow: 4, cursorColumn: 2)
        }

        // Stray text between answer hint and top border fails closed.
        let strayText = [
            "• Queued follow-up inputs",
            "  ? 1 question",
            "    ⇧← to answer",
            "  unexpected notice",
            rule,
            "› Ask Codex to do anything",
            rule,
        ]
        #expect(throws: CodexQuestionPrompt.RecognitionError.unrecognizedFooter) {
            try CodexQuestionPrompt(validating: strayText, cursorRow: 5, cursorColumn: 2)
        }

        // Single-line draft inside borders fails closed.
        let singleLineDraft = [
            "• Queued follow-up inputs",
            "  ? 1 question",
            "    ⇧← to answer",
            rule,
            "› hello",
            rule,
        ]
        #expect(throws: CodexQuestionPrompt.RecognitionError.unrecognizedComposer) {
            try CodexQuestionPrompt(validating: singleLineDraft, cursorRow: 4, cursorColumn: 2)
        }
    }
}
