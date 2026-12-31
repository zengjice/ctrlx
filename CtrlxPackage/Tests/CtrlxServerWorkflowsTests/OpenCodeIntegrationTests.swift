@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import OpenCodePluginCore
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct OpenCodeIntegrationTests {
    @Test @MainActor
    func bundledCoreOwnsItsNativeCapabilities() throws {
        let registry = PluginRegistry()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-oc-\(UUID())")
        registry.attachPaths(CtrlxPaths(stateRootOverride: root))
        let core = try #require(registry.makeCore("opencode"))
        #expect(core is any AgentWorkflowProviding)
        #expect(core is any AgentSessionResuming)
        #expect(core is any AgentSourceSessionForking)
        #expect(core is any AgentModelProviding)
    }

    @Test @MainActor
    func nativeComposerRejectsDraftsAndAcceptsBothCenteredAndSessionInputs() {
        let core = OpenCodePluginCore(sidecar: EchoPluginCore())
        for inset in [0, 13] {
            let prefix = String(repeating: " ", count: inset) + "┃  "
            func capture(_ content: String) -> AgentWorkflowTerminalCapture {
                let rows = ["Previous answer", prefix, prefix + content, prefix, prefix + "Build · Fixture One Fixture", String(repeating: " ", count: inset) + "╹" + String(repeating: "▀", count: 99 - inset), ""]
                return .init(ansi: rows.joined(separator: "\n") + "\n", width: 100, height: rows.count, cursorX: inset + 3, cursorY: 2, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "opencode")
            }
            #expect(AgentWorkflowComposerInspection.readiness(capture("\u{1b}[38;5;8mAsk anything... \"Fix a TODO\"\u{1b}[39m"), composer: core.workflowComposer) == .ready)
            #expect(AgentWorkflowComposerInspection.readiness(capture(""), composer: core.workflowComposer) == .ready)
            #expect(AgentWorkflowComposerInspection.readiness(capture("Ask anything... \"Fix a TODO\""), composer: core.workflowComposer) == .draft)
            #expect(AgentWorkflowComposerInspection.readiness(capture("unsent draft"), composer: core.workflowComposer) == .draft)
        }
    }

    @Test @MainActor
    func recordedNative11821ComposersPreserveDraftSafety() throws {
        struct Capture: Decodable {
            let ansi: String
            let width: Int
            let height: Int
            let cursorX: Int
            let cursorY: Int
            let cursorVisible: Bool
            let bracketedPaste: Bool?
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let core = OpenCodePluginCore(sidecar: EchoPluginCore())
        for name in ["empty-home", "empty-session", "draft-home", "multiline-home"] {
            let file = root.appendingPathComponent("plugins/opencode/tests/fixtures/\(name).json")
            let captured = try JSONDecoder().decode(Capture.self, from: Data(contentsOf: file))
            let terminal = AgentWorkflowTerminalCapture(ansi: captured.ansi, width: captured.width, height: captured.height, cursorX: captured.cursorX, cursorY: captured.cursorY, cursorVisible: captured.cursorVisible, bracketedPaste: captured.bracketedPaste, inCopyMode: false, foregroundCommand: "opencode")
            #expect((AgentWorkflowComposerInspection.readiness(terminal, composer: core.workflowComposer) == .ready) == (name.hasPrefix("empty-")))
        }
    }

    @Test @MainActor
    func fullInputAreaRejectsVisibleAndScrolledMultilineDrafts() {
        let core = OpenCodePluginCore(sidecar: EchoPluginCore())
        for inset in [2, 13] {
            let prefix = String(repeating: " ", count: inset) + "┃  "
            for (input, caret) in [(["Unsent draft", ""], 1), (["", "Unsent below caret"], 0), (["Wrapped first line", "Continuation", ""], 2), (Array(repeating: "", count: 6), 5)] {
                let rows = ["┃  Already submitted text", "", prefix] + input.map { prefix + $0 } + [prefix, prefix + "Build · Fixture Model", String(repeating: " ", count: inset) + "╹" + String(repeating: "▀", count: 99 - inset), ""]
                let capture = AgentWorkflowTerminalCapture(ansi: rows.joined(separator: "\n") + "\n", width: 100, height: rows.count, cursorX: inset + 3, cursorY: 3 + caret, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "opencode")
                #expect(AgentWorkflowComposerInspection.readiness(capture, composer: core.workflowComposer) == .draft)
            }
        }
    }

    @Test
    func nativeMessageIDsAndTextSurviveTheSharedTranscriptScanner() async throws {
        let header = #"{"type":"session","id":"ses_fixture","version":1}"#
        let user = #"{"type":"user","id":"msg_fixture","sessionId":"ses_fixture","timestamp":"2026-12-01T09:27:26Z","content":"Exact task"}"#
        let result = #"{"type":"result","sessionId":"ses_fixture","parentId":"msg_fixture","content":"Answer","status":"succeeded"}"#
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-oc-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: path) }
        try Data((header + "\n" + user + "\n" + result + "\n").utf8).write(to: path)
        let parser = OpenCodeWorkflowTranscript(conversationID: "ses_fixture", nativeTurnID: "msg_fixture", candidate: "Answer")
        let reader = try AgentWorkflowTranscriptFile(path: path.path, parser: parser)
        let turn = PluginWorkflowTurn(nativeTurnID: "msg_fixture", transcriptPath: path.path)
        let proof = try #require(await reader.verifyDelivery(turn, input: "Exact task"))
        #expect(proof.nativeStart?.timestamp == AgentTurnActivity.parseTimestamp("2026-12-01T09:27:26Z"))
        let completion = try AgentWorkflowTranscriptFile(path: path.path, parser: parser)
        #expect(try await completion.start(at: proof))
        #expect(try await completion.verifiedOutcome(at: path.path, hasStop: true)?.0 == .succeeded("Answer"))
    }
}
