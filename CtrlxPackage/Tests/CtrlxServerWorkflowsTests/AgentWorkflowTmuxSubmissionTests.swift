@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentWorkflowTmuxSubmissionTests {
    private let tmux = ProcessInfo.processInfo.environment["CTRLX_TMUX_COMPAT_EXECUTABLE"] ?? "/opt/homebrew/bin/tmux"

    private func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "TMUX")
        environment.removeValue(forKey: "TMUX_PANE")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw AgentWorkflowError(text) }
        return text
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/tmux")), arguments: [false, true])
    func privateTmuxReceivesOneLiteralPasteAndSubmitAndRejectsChangedProcess(questionInput: Bool) async throws {
        // Darwin's Unix socket path is limited to 104 bytes.
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("ctrlx-workflow-tmux-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let socket = root.appendingPathComponent("tmux.sock").path
        let received = root.appendingPathComponent("received")
        let script = root.appendingPathComponent("receiver.py")
        try """
        import os, sys, tty
        tty.setraw(0)
        os.write(1, b'\u{1b}[?2004h\u{1b}[2J\u{1b}[2;3H')
        with open(sys.argv[1], 'ab', buffering=0) as output:
            while True:
                data = os.read(0, 65536)
                if not data: break
                output.write(data)
        """.write(to: script, atomically: true, encoding: .utf8)
        _ = try run(tmux, ["-S", socket, "-f", "/dev/null", "new-session", "-d", "-s", "test", "-x", "80", "-y", "20", "/usr/bin/python3", script.path, received.path])
        defer { _ = try? run(tmux, ["-S", socket, "kill-server"]) }
        var metadata: [String] = []
        for _ in 0..<100 {
            metadata = try run(tmux, ["-S", socket, "display-message", "-p", "-t", "test", "#{pane_id}|#{pane_current_command}|#{bracket_paste_flag}|#{cursor_x}|#{cursor_y}"])
                .trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "|")
            if metadata.count == 5, metadata[3] == "2", metadata[4] == "1", FileManager.default.fileExists(atPath: received.path) {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let unknown = ProcessInfo.processInfo.environment["CTRLX_TMUX_COMPAT_EXPECT_UNKNOWN"] == "1"
        try #require(metadata.count == 5 && metadata[2] == (unknown ? "" : "1") && metadata[3] == "2" && metadata[4] == "1")
        let instance = AgentWorkflowInstance(
            hostID: UUID(),
            pluginID: "test",
            processID: 42,
            processRuntimeID: "test",
            workspacePane: .init(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: metadata[0],
            conversationID: "test",
            displayName: "Test",
            workingDirectory: root.path,
            capabilities: nil,
            readiness: .ready
        )
        let input = "$review-changes\n审查 `literal` $(literal); 'quoted'"
        let file = root.appendingPathComponent("input 'quoted'.txt")
        try input.write(to: file, atomically: true, encoding: .utf8)
        let capture = AgentWorkflowTerminalCapture(
            ansi: "",
            width: 80,
            height: 20,
            cursorX: 2,
            cursorY: 1,
            cursorVisible: true,
            bracketedPaste: unknown ? nil : true,
            inCopyMode: false,
            foregroundCommand: metadata[1]
        )
        let commands = try questionInput ? AgentWorkflowTmuxSubmission.guardedCommands([
            ["send-keys", "-t", instance.paneID, "-l", "--", "\u{1b}[200~\(input)\u{1b}[201~"],
            ["send-keys", "-t", instance.paneID, "Enter"],
        ], paneID: instance.paneID, capture: capture) : AgentWorkflowTmuxSubmission.commands(instance: instance, file: file, capture: capture)
        #expect(try !(run(tmux, ["-S", socket] + commands.flatMap { $0 }).contains(AgentWorkflowTmuxSubmission.rejection)))
        let expected = Data("\u{1b}[200~\(input)\u{1b}[201~\r".utf8)
        for _ in 0..<100 {
            if try Data(contentsOf: received).count >= expected.count {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try Data(contentsOf: received) == expected)
        for field in ["command", "cursor", "size", "paste", "copy", "visibility"] {
            let changed = AgentWorkflowTerminalCapture(
                ansi: "",
                width: field == "size" ? 81 : 80,
                height: 20,
                cursorX: field == "cursor" ? 3 : 2,
                cursorY: 1,
                cursorVisible: field != "visibility",
                bracketedPaste: field == "paste" ? false : capture.bracketedPaste,
                inCopyMode: field == "copy",
                foregroundCommand: field == "command" ? "exited-agent" : capture.foregroundCommand
            )
            if field == "paste" || field == "copy" {
                #expect(throws: AgentWorkflowError.self) { try AgentWorkflowTmuxSubmission.commands(instance: instance, file: file, capture: changed) }
            } else {
                let denied = try AgentWorkflowTmuxSubmission.commands(instance: instance, file: file, capture: changed)
                #expect(try run(tmux, ["-S", socket] + denied.flatMap { $0 }).trimmingCharacters(in: .whitespacesAndNewlines) == AgentWorkflowTmuxSubmission.rejection)
            }
        }
        _ = try run(tmux, ["-S", socket, "copy-mode", "-t", instance.paneID])
        #expect(try run(tmux, ["-S", socket] + commands.flatMap { $0 }).trimmingCharacters(in: .whitespacesAndNewlines) == AgentWorkflowTmuxSubmission.rejection)
        #expect(try Data(contentsOf: received) == expected)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/tmux")), arguments: ["feedback", "update", "folder"])
    func startupSendsOnlyOneKeyAndRejectsAVisibleComposer(kind: String) async throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("ctrlx-skip-update-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let socket = root.appendingPathComponent("tmux.sock").path
        let received = root.appendingPathComponent("received"), script = root.appendingPathComponent("receiver.py")
        try """
        import os, sys, tty
        tty.setraw(0)
        os.write(1, b'\u{1b}[?1049h\u{1b}[?2004h\u{1b}[?25l\u{1b}[2J\u{1b}[1;1H')
        with open(sys.argv[1], 'ab', buffering=0) as output:
            while True:
                data = os.read(0, 65536)
                if not data: break
                output.write(data)
                if b'v' in data: os.write(1, b'\u{1b}[?25h')
        """.write(to: script, atomically: true, encoding: .utf8)
        _ = try run(tmux, ["-S", socket, "-f", "/dev/null", "new-session", "-d", "-s", "test", "-x", "80", "-y", "20", "/usr/bin/python3", script.path, received.path])
        defer { _ = try? run(tmux, ["-S", socket, "kill-server"]) }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: received.path), try run(tmux, ["-S", socket, "display-message", "-p", "-t", "test", "#{cursor_flag}"]).trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let pane = try run(tmux, ["-S", socket, "display-message", "-p", "-t", "test", "#{pane_id}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let command = try run(tmux, ["-S", socket, "display-message", "-p", "-t", pane, "#{pane_current_command}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let pasteMode = try run(tmux, ["-S", socket, "display-message", "-p", "-t", pane, "#{bracket_paste_flag}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let capture = AgentWorkflowTerminalCapture(ansi: "", width: 80, height: 20, cursorX: 0, cursorY: 0, cursorVisible: false, bracketedPaste: pasteMode.isEmpty ? nil : pasteMode == "1", inCopyMode: false, foregroundCommand: command)
        let feedback = kind == "feedback"
        let commands = if feedback {
            try AgentPromptAction.skipFeedback.commands(paneID: pane, capture: capture)
        } else {
            try (kind == "folder" ? AgentPromptAction.trustFolder : .skipUpdate).commands(paneID: pane, capture: capture)
        }
        let expected: UInt8 = feedback ? 48 : (kind == "folder" ? 13 : 27)
        _ = try run(tmux, ["-S", socket] + commands.flatMap { $0 })
        for _ in 0..<100 {
            if try Data(contentsOf: received) == Data([expected]) {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try Data(contentsOf: received) == Data([expected]))
        _ = try run(tmux, ["-S", socket, "send-keys", "-t", pane, "v"])
        for _ in 0..<100 {
            if try run(tmux, ["-S", socket, "display-message", "-p", "-t", pane, "#{cursor_flag}"]).trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let rejected = try run(tmux, ["-S", socket] + commands.flatMap { $0 })
        #expect(rejected.trimmingCharacters(in: .whitespacesAndNewlines) == (feedback ? AgentWorkflowTmuxSubmission.rejection : WorkspaceTerminalInputGuard.rejection))
        #expect(try Data(contentsOf: received) == Data([expected, 118]))
    }
}
