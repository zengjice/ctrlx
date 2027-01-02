import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

@Suite("Terminal close confirmation")
struct TerminalCloseConfirmationTests {
    @Test("The final tab always explains room closure, including an idle shell", arguments: [false, true])
    func lastWindow(hasProcesses: Bool) {
        let confirmation = TerminalCloseConfirmation(
            target: "last", runningProcesses: hasProcesses ? [process(paneIndex: 0, name: "codex")] : [],
            inputBinding: .legacy(pairID: "office"), closesSession: true
        )
        #expect(confirmation.title == "Close Folder?")
        #expect(confirmation.actionTitle == "Close Folder")
        #expect(confirmation.message.contains("close the entire folder"))
        #expect(confirmation.message.contains("codex") == hasProcesses)
        #expect(confirmation.message.contains("still running") == hasProcesses)
    }

    @Test("Closing a resource room explains which tabs will close")
    func resourceRoom() {
        let confirmation = TerminalCloseConfirmation(
            target: "files", runningProcesses: [], inputBinding: .legacy(pairID: "office"),
            closesSession: true, resourceSessionID: UUID()
        )
        #expect(confirmation.message == "Close this folder and all of its terminal, Files, Browser and iOS Simulator tabs?")
    }

    @Test("Confirmation preserves the selected host and session")
    func targetSnapshot() {
        let confirmation = TerminalCloseConfirmation(
            target: (hostId: "office", sessionName: "coding"),
            runningProcesses: [process(paneIndex: 0, name: "codex")],
            inputBinding: .legacy(pairID: "office")
        )

        #expect(confirmation.title == "Close Tab?")
        #expect(confirmation.target.hostId == "office")
        #expect(confirmation.target.sessionName == "coding")
        #expect(confirmation.message == "The following processes are still running:\nTerminal 0: codex")
    }

    @Test("A renewed confirmation can describe an idle tab without a process warning")
    func idleTab() {
        let confirmation = TerminalCloseConfirmation(target: "window", runningProcesses: [], inputBinding: .legacy(pairID: "office"))
        #expect(confirmation.title == "Close Tab?")
        #expect(confirmation.message == "Close this terminal tab?")
    }

    @Test("Process warnings are grouped, sorted, and deduplicated")
    func processMessage() {
        let confirmation = TerminalCloseConfirmation(
            target: "window",
            runningProcesses: [
                process(paneIndex: 2, name: "sleep"),
                process(paneIndex: 0, name: "node"),
                process(paneIndex: 0, name: "codex"),
                process(paneIndex: 0, name: "node"),
            ],
            inputBinding: .legacy(pairID: "office")
        )

        #expect(confirmation.message == "The following processes are still running:\nTerminal 0: codex, node\nTerminal 2: sleep")
    }

    private func process(paneIndex: Int, name: String) -> RunningProcessInfo {
        RunningProcessInfo(paneIndex: paneIndex, name: name, isForeground: true)
    }
}
