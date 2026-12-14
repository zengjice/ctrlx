import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct ChatQuestionScreenTests {
    @Test("ANSI capture isolates the native input surface and dim placeholder", arguments: ["57;57;57", "230;230;230"])
    func nativeSurface(background: String) {
        let color = "\u{1b}[48;2;\(background)m"
        let rows = ["Ordinary Agent history", "", color + "\u{1b}[2K  Share details.", color + "\u{1b}[2K", color + "\u{1b}[2K  \u{1b}[2mType your answer\u{1b}[22m", color + "\u{1b}[2K", color + "\u{1b}[2K  enter submit   ⌃] skip   ⇧→ main prompt", "\u{1b}[0m\u{1b}[2K"]
        let capture = AgentWorkflowTerminalCapture(ansi: rows.joined(separator: "\n"), width: 69, height: rows.count, cursorX: 2, cursorY: 4, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex")
        let screen = AgentWorkflowComposerInspection.questionScreen(capture)
        #expect(screen.inputSurface == 2..<7)
        #expect(screen.dimmedInput)
        #expect(screen.lines[4].trimmingCharacters(in: .whitespaces) == "Type your answer")
        var changed = capture.ansi
        changed = changed.replacingOccurrences(of: "\u{1b}[2m", with: "")
        let draft = AgentWorkflowTerminalCapture(ansi: changed, width: capture.width, height: capture.height, cursorX: 2, cursorY: 4, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex")
        #expect(!AgentWorkflowComposerInspection.questionScreen(draft).dimmedInput)
        let hidden = AgentWorkflowTerminalCapture(ansi: capture.ansi, width: capture.width, height: capture.height, cursorX: 0, cursorY: 0, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex")
        let hiddenScreen = AgentWorkflowComposerInspection.questionScreen(hidden)
        #expect(hiddenScreen.inputSurface == 2..<7)
        #expect(!hiddenScreen.cursorVisible && !hiddenScreen.dimmedInput)
    }

    @Test("Progress outside the native surface cannot invalidate an otherwise identical answer")
    func comparison() {
        let expected = PluginQuestionTerminal.Screen(lines: ["Working", "Question", "Answer", "Footer"], cursorX: 2, cursorY: 2, inputSurface: 1..<4)
        let next = PluginQuestionTerminal.Screen(lines: ["More progress", "Question", "Answer", "Footer"], cursorX: 2, cursorY: 2, inputSurface: 1..<4)
        #expect(expected.matchesInput(next))
        let changed = PluginQuestionTerminal.Screen(lines: ["Working", "Question", "Draft changed", "Footer"], cursorX: 2, cursorY: 2, inputSurface: 1..<4)
        #expect(!expected.matchesInput(changed))
    }
}
