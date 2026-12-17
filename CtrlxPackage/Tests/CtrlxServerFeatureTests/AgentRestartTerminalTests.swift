import CtrlxCommon
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct AgentRestartTerminalTests {
    @Test(arguments: ["", "101"])
    func deadPaneMayLoseItsRootPID(_ processID: String) throws {
        let original = try snapshot(pid: "101", dead: false, command: "sleep")
        let ready = try snapshot(pid: processID, dead: true, command: "sleep")
        #expect(ready.processID == processID)
        let missingTTY = ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("ps: No such file or directory\n".utf8))
        #expect(try AgentRestartTerminal.isFree(ready, occupants: missingTTY))
        #expect(throws: Never.self) { try launch(original, ready) }
        #expect(throws: Never.self) { try launch(ready, ready) }
        let occupied = ProcessResult(exitCode: 0, stdout: Data("202\n".utf8), stderr: Data())
        #expect(try !AgentRestartTerminal.isFree(ready, occupants: occupied))
    }

    @Test(arguments: ["", "0", "1", "-1", "101x", " ", "2147483648"], [false, true])
    func rejectsInvalidPID(_ pid: String, dead: Bool) {
        if pid.isEmpty, dead {
            return
        }
        #expect(throws: AgentRestartError.self) { try snapshot(pid: pid, dead: dead) }
    }

    @Test(arguments: ["202", ""])
    func deadPaneStillRejectsAChangedTerminal(_ pid: String) throws {
        let original = try snapshot(pid: "101", dead: false)
        if !pid.isEmpty {
            #expect(throws: AgentRestartError.self) { try launch(original, snapshot(pid: pid, dead: true)) }
        }
        #expect(throws: AgentRestartError.self) { try launch(original, snapshot(pid: pid, dead: true, tty: "/dev/ttys998")) }
    }

    @Test
    func deadPaneCannotBecomeALiveSuccessor() throws {
        let original = try snapshot(pid: "", dead: true)
        #expect(throws: AgentRestartError.self) { try launch(original, snapshot(pid: "202", dead: false)) }
    }

    private func snapshot(pid: String, dead: Bool, tty: String = "/dev/ttys999", command: String = "zsh") throws -> AgentRestartTerminal.Snapshot {
        try AgentRestartTerminal.Snapshot(output: "\(pid)\u{1f}\(tty)\u{1f}\(dead ? 1 : 0)\u{1f}\(command)\nremain-on-exit on")
    }

    @discardableResult
    private func launch(_ original: AgentRestartTerminal.Snapshot, _ ready: AgentRestartTerminal.Snapshot) throws -> [[String]] {
        try AgentRestartTerminal.launchCommands(paneID: "%0", original: original, ready: ready, directory: "/tmp", process: ["/bin/cat"], environment: [], payload: nil)
    }
}
