@testable import CtrlxCore
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore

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

    @Test("Detached unshaded expanded async question ignores earlier shaded user message bubbles")
    func detachedUnshadedExpandedAsyncQuestion() {
        let width = 120
        func makeRows(workingSeconds: Int, input: String) -> [String] {
            var rows = Array(repeating: "", count: 25)
            rows[4] = "\u{1b}[48;2;68;68;68m" + String(repeating: " ", count: width)
            rows[5] = "\u{1b}[1;2m\u{1b}[38;2;238;238;238m› \u{1b}[0m\u{1b}[38;2;238;238;238m\u{1b}[48;2;68;68;68mhello\u{1b}[39m" + String(repeating: " ", count: width - 7)
            rows[11] = "\u{1b}[1m\u{1b}[38;2;138;138;138m•\u{1b}[0m \u{1b}[2mWorking\u{1b}[0m \u{1b}[2m(\(workingSeconds)s • \u{1b}[0;1mesc\u{1b}[0;2m to interrupt)\u{1b}[0m"
            rows[13] = "\u{1b}[2m• \u{1b}[0mQueued follow-up inputs"
            rows[15] = "  \u{1b}[38;2;99;168;248m如果手边有报价单，能发张照片，或补充两套各多少钱、换前轮还是后轮或四轮、第一套哪个品牌是盘哪个是片吗？有产品型号更\u{1b}[39m"
            rows[16] = "  \u{1b}[38;2;99;168;248m好，车牌和车架号可遮住。我先按现有信息查。\u{1b}[39m"
            rows[18] = input
            rows[20] = "  \u{1b}[1menter\u{1b}[0m submit   \u{1b}[1m⌃]\u{1b}[0m skip   \u{1b}[1m⇧→\u{1b}[0m main prompt"
            return rows
        }

        let emptyCapture = AgentWorkflowTerminalCapture(
            ansi: makeRows(workingSeconds: 1, input: "  \u{1b}[2mType your answer\u{1b}[0m").joined(separator: "\n"),
            width: width, height: 25, cursorX: 2, cursorY: 18, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        )
        let emptyScreen = AgentWorkflowComposerInspection.questionScreen(emptyCapture)
        #expect(emptyScreen.inputSurface == 14..<21)
        #expect(emptyScreen.dimmedInput)

        let tickedCapture = AgentWorkflowTerminalCapture(
            ansi: makeRows(workingSeconds: 2, input: "  \u{1b}[2mType your answer\u{1b}[0m").joined(separator: "\n"),
            width: width, height: 25, cursorX: 2, cursorY: 18, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        )
        #expect(emptyScreen.matchesInput(AgentWorkflowComposerInspection.questionScreen(tickedCapture)))

        let pastedCapture = AgentWorkflowTerminalCapture(
            ansi: makeRows(workingSeconds: 2, input: "  不用考虑报价").joined(separator: "\n"),
            width: width, height: 25, cursorX: 14, cursorY: 18, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        )
        let pastedScreen = AgentWorkflowComposerInspection.questionScreen(pastedCapture)
        #expect(pastedScreen.inputSurface == 14..<21)
        #expect(!pastedScreen.dimmedInput)
        #expect(!emptyScreen.matchesInput(pastedScreen))
    }

    @Test("Detached bordered collapsed composer isolates its rule-wrapped input band")
    func detachedBorderedCollapsedComposer() {
        let width = 120
        let rule = "\u{1b}[38;2;128;128;128m" + String(repeating: "─", count: width) + "\u{1b}[0m"
        func makeRows(workingSeconds: Int, composer: String) -> [String] {
            var rows = Array(repeating: "", count: 24)
            rows[4] = "\u{1b}[48;2;68;68;68m" + String(repeating: " ", count: width)
            rows[5] = "\u{1b}[1;2m\u{1b}[38;2;238;238;238m› \u{1b}[0m\u{1b}[38;2;238;238;238m\u{1b}[48;2;68;68;68mhello\u{1b}[39m" + String(repeating: " ", count: width - 7)
            rows[11] = "• Working (\(workingSeconds)s • esc to interrupt)"
            rows[13] = "\u{1b}[2m• \u{1b}[0mQueued follow-up inputs"
            rows[14] = "  ? 1 question"
            rows[15] = "    ⇧← to answer"
            rows[16] = rule
            rows[17] = composer
            rows[18] = rule
            rows[19] = "  GPT-6.3 Astra default · /repo"
            rows[20] = "  ← for agents · ? for shortcuts"
            return rows
        }

        let initial = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: makeRows(workingSeconds: 0, composer: "\u{1b}[1m\u{1b}[39m›\u{1b}[0m \u{1b}[2mAsk Codex to do anything\u{1b}[0m").joined(separator: "\n"),
            width: width, height: 24, cursorX: 2, cursorY: 17, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(initial.inputSurface == 16..<19)
        #expect(initial.dimmedInput)

        let ticked = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: makeRows(workingSeconds: 1, composer: "\u{1b}[1m\u{1b}[39m›\u{1b}[0m \u{1b}[2mAsk Codex to do anything\u{1b}[0m").joined(separator: "\n"),
            width: width, height: 24, cursorX: 2, cursorY: 17, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(initial.matchesInput(ticked))

        let draft = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: makeRows(workingSeconds: 1, composer: "› draft").joined(separator: "\n"),
            width: width, height: 24, cursorX: 7, cursorY: 17, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(!initial.matchesInput(draft))
    }

    @Test("Detached unshaded async options and Other placeholder produce the active surface")
    func detachedUnshadedAsyncOptionsAndOther() {
        let width = 120
        var base = Array(repeating: "", count: 26)
        base[4] = "\u{1b}[48;2;68;68;68m" + String(repeating: " ", count: width)
        base[5] = "\u{1b}[1;2m› \u{1b}[0m\u{1b}[48;2;68;68;68mhello" + String(repeating: " ", count: width - 7)
        base[13] = "• Working (1s • esc to interrupt)"
        base[15] = "\u{1b}[2m• \u{1b}[0mQueued follow-up inputs"
        base[17] = "  \u{1b}[38;2;99;168;248mChoose an option?\u{1b}[39m"
        base[23] = "  \u{1b}[1menter\u{1b}[0m submit   \u{1b}[1m⌃]\u{1b}[0m skip   \u{1b}[1m⇧→\u{1b}[0m main prompt"

        var optionOne = base
        optionOne[19] = "  \u{1b}[1;7m› 1. First" + String(repeating: " ", count: 106) + "\u{1b}[0m  "
        optionOne[20] = "    2. Second"
        optionOne[21] = "    3. Other"
        let optionScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: optionOne.joined(separator: "\n"),
            width: width, height: 26, cursorX: 1, cursorY: 13, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(optionScreen.inputSurface == 16..<24)
        #expect(!optionScreen.cursorVisible && !optionScreen.dimmedInput)

        var otherRow = base
        otherRow[19] = "    1. First"
        otherRow[20] = "    2. Second"
        otherRow[21] = "  \u{1b}[1m\u{1b}[38;2;99;168;248m› 3. \u{1b}[0;2mOther\u{1b}[0m"
        let otherScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: otherRow.joined(separator: "\n"),
            width: width, height: 26, cursorX: 7, cursorY: 21, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(otherScreen.inputSurface == 16..<24)
        #expect(otherScreen.cursorVisible && otherScreen.dimmedInput)

        var pastedOtherRow = otherRow
        pastedOtherRow[21] = "  \u{1b}[1m\u{1b}[38;2;99;168;248m› 3. \u{1b}[0m不用考虑报价"
        let pastedOtherScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: pastedOtherRow.joined(separator: "\n"),
            width: width, height: 26, cursorX: 19, cursorY: 21, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(pastedOtherScreen.inputSurface == 16..<24)
        #expect(pastedOtherScreen.cursorVisible && !pastedOtherScreen.dimmedInput)
    }

    @Test("Detached unshaded synchronous Plan-mode questions produce the active surface")
    func detachedUnshadedSyncPlanQuestion() {
        let width = 120
        var rows = Array(repeating: "", count: 22)
        rows[6] = "\u{1b}[48;2;68;68;68m" + String(repeating: " ", count: width)
        rows[7] = "\u{1b}[1;2m› \u{1b}[0m\u{1b}[48;2;68;68;68mhello" + String(repeating: " ", count: width - 7)
        rows[11] = "  \u{1b}[2mQuestion 1/1 (1 unanswered)\u{1b}[0m"
        rows[12] = "  \u{1b}[38;2;99;168;248mChoose one?\u{1b}[39m"
        rows[14] = "  \u{1b}[1;7m› 1. Opt A              \u{1b}[0;7mDesc A" + String(repeating: " ", count: 86) + "\u{1b}[0m  "
        rows[15] = "    2. Opt B              \u{1b}[2mDesc B\u{1b}[0m"
        rows[16] = "    3. None of the above  \u{1b}[2mOptionally, add details in notes (tab)\u{1b}[0m"
        rows[18] = "  \u{1b}[1mtab\u{1b}[0m to add notes\u{1b}[2m | \u{1b}[0;1menter\u{1b}[0m to submit answer\u{1b}[2m | \u{1b}[0;1mesc\u{1b}[0m to interrupt"

        let optionsScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: rows.joined(separator: "\n"),
            width: width, height: 22, cursorX: 1, cursorY: 19, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(optionsScreen.inputSurface == 11..<19)
        #expect(!optionsScreen.cursorVisible)

        var freeRows = Array(repeating: "", count: 20)
        freeRows[6] = rows[6]
        freeRows[7] = rows[7]
        freeRows[11] = "  \u{1b}[2mQuestion 1/1 (1 unanswered)\u{1b}[0m"
        freeRows[12] = "  Share details."
        freeRows[14] = "  › \u{1b}[2mType your answer (optional)\u{1b}[0m"
        freeRows[16] = "  enter to submit answer | esc to interrupt"
        let freeScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: freeRows.joined(separator: "\n"),
            width: width, height: 20, cursorX: 4, cursorY: 14, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(freeScreen.inputSurface == 11..<17)
        #expect(freeScreen.dimmedInput)
    }

    @Test("Transcript text, stale shaded bubbles and shaded questions with status footers fail closed or stay accurate")
    func detachedUnshadedFailClosedAndShadedPreservation() {
        let width = 80
        let rule = String(repeating: "─", count: width)
        // Transcript text mimicking a question above a bordered composer must NOT override the composer.
        let transcriptRows = [
            "• Queued follow-up inputs",
            "",
            "  Fake question?",
            "",
            "  Type your answer",
            "",
            "  enter submit   ⌃] skip   ⇧→ main prompt",
            "",
            rule,
            "› Ask Codex to do anything",
            rule,
        ]
        let transcriptScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: transcriptRows.joined(separator: "\n"),
            width: width, height: transcriptRows.count, cursorX: 2, cursorY: 9, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(transcriptScreen.inputSurface == 8..<11)

        // Stale shaded user bubble above non-question output with hidden cursor must return nil.
        let staleBubbleRows = [
            "\u{1b}[48;2;68;68;68m" + String(repeating: " ", count: width),
            "\u{1b}[1;2m› \u{1b}[0m\u{1b}[48;2;68;68;68mhello" + String(repeating: " ", count: width - 7),
            "",
            "• Working (1s • esc to interrupt)",
        ]
        let staleBubbleScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: staleBubbleRows.joined(separator: "\n"),
            width: width, height: staleBubbleRows.count, cursorX: 0, cursorY: 0, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(staleBubbleScreen.inputSurface == nil)

        // Shaded options question with cursorVisible == false and an unshaded status line below remains preserved.
        let color = "\u{1b}[48;2;57;57;57m"
        let shadedWithStatus = [
            "Ordinary Agent history",
            "",
            color + "\u{1b}[2K  Choose an option?",
            color + "\u{1b}[2K",
            color + "\u{1b}[2K  › 1. First",
            color + "\u{1b}[2K    2. Second",
            color + "\u{1b}[2K",
            color + "\u{1b}[2K  enter submit   ⌃] skip   ⇧→ main prompt",
            "\u{1b}[0m\u{1b}[2K  gpt-5.3 · 98% left",
        ]
        let shadedStatusScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: shadedWithStatus.joined(separator: "\n"),
            width: width, height: shadedWithStatus.count, cursorX: 0, cursorY: 0, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(shadedStatusScreen.inputSurface == 2..<8)
    }

    @Test("Detached unshaded narrow terminals support wrapped and bulletless headers without matching indented body text")
    func detachedUnshadedNarrowWrappedHeaders() {
        // 1. Width 20 with bullet-wrapped header (`• Queued follow-up` / `  inputs`) and 3-line wrapped footer.
        let wrappedWithBullet = [
            "• Working (1s)",
            "",
            "• Queued follow-up",
            "  inputs",
            "",
            "  Share details.",
            "",
            "  \u{1b}[2mType your answer\u{1b}[0m",
            "",
            "  enter submit",
            "  ⌃] skip",
            "  ⇧→ main prompt",
        ]
        let bulletScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: wrappedWithBullet.joined(separator: "\n"),
            width: 20, height: wrappedWithBullet.count, cursorX: 2, cursorY: 7, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(bulletScreen.inputSurface == 4..<12)
        #expect(bulletScreen.dimmedInput)

        // 2. Width 22 without leading bullet (`Queued follow-up` / `inputs`).
        let wrappedNoBullet = [
            "• Working (1s)",
            "",
            "Queued follow-up",
            "inputs",
            "",
            "  Share details.",
            "",
            "  \u{1b}[2mType your answer\u{1b}[0m",
            "",
            "  enter submit",
            "  ⌃] skip",
            "  ⇧→ main prompt",
        ]
        let noBulletScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: wrappedNoBullet.joined(separator: "\n"),
            width: 22, height: wrappedNoBullet.count, cursorX: 2, cursorY: 7, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(noBulletScreen.inputSurface == 4..<12)

        // 3. Single-line bulletless header (`Queued follow-up inputs`).
        let singleNoBullet = [
            "• Working (1s)",
            "",
            "Queued follow-up inputs",
            "",
            "  Share details.",
            "",
            "  \u{1b}[2mType your answer\u{1b}[0m",
            "",
            "  enter submit   ⌃] skip   ⇧→ main prompt",
        ]
        let singleScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: singleNoBullet.joined(separator: "\n"),
            width: 60, height: singleNoBullet.count, cursorX: 2, cursorY: 6, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(singleScreen.inputSurface == 3..<9)

        // 4. Indented body lines mimicking the header must not hijack or fabricate a surface.
        let indentedOnly = [
            "• Working (1s)",
            "",
            "  • Queued follow-up",
            "  inputs",
            "",
            "  Fake question?",
            "",
            "  \u{1b}[2mType your answer\u{1b}[0m",
            "",
            "  enter submit   ⌃] skip   ⇧→ main prompt",
        ]
        let indentedScreen = AgentWorkflowComposerInspection.questionScreen(.init(
            ansi: indentedOnly.joined(separator: "\n"),
            width: 60, height: indentedOnly.count, cursorX: 2, cursorY: 7, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        ))
        #expect(indentedScreen.inputSurface == nil)
    }
}
