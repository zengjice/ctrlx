import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentStartupUpdateSkipperTests {
    private let prompt = """
    Update available · 0.175.0 → 0.176.0
    Release notes: https://github.com/openai/codex/releases/latest
    › 1. Update now (runs `npm install -g @openai/codex`)
    2. Skip
    3. Skip until next version
    enter continue · esc skip
    """

    @MainActor
    final private class Fixture {
        var captures = 0
        var sends = 0
    }

    private func binding(_ original: AgentWorkflowInstance, runtime: String = "new", pluginID: String = "codex", workspace: WorkspacePaneIdentity? = nil) throws -> AgentProcessBinding {
        try #require(.init(paneID: original.paneID, workspacePane: workspace ?? original.workspacePane, detected: .init(path: "/project", pluginID: pluginID, processIDs: ["43"]), runtimeID: { _ in runtime }))
    }

    @Test(arguments: ["skip", "old-process", "wrong-pane", "wrong-plugin", "wrong-directory", "visible-cursor", "copy-mode", "other-prompt", "screen-changed", "process-changed", "human-input", "human-during-capture", "newer-message", "lost-write"])
    func onlyNewOwnedProcessAndCompleteUnchangedMenuCanReceiveEscape(kind: String) async throws {
        let original = AgentWorkflowInstance(hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "old", workspacePane: .init(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "original", displayName: "Orbie", workingDirectory: "/project", capabilities: nil, readiness: .ready)
        let f = Fixture(), gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: original.paneID)
        let process = try binding(original, runtime: kind == "old-process" ? "old" : "new", pluginID: kind == "wrong-plugin" ? "claude-code" : "codex", workspace: kind == "wrong-pane" ? .init(serverID: "1:2", sessionID: UUID(), windowID: UUID(), paneID: UUID()) : nil)
        let url = "https://github.com/openai/codex/releases/latest"
        let styledPrompt = "\u{1b}[1m" + prompt.replacingOccurrences(of: url, with: "\u{1b}]8;;\(url)\u{1b}\\\(url)\u{1b}]8;;\u{1b}\\") + "\u{1b}[0m"
        let terminal = AgentWorkflowTerminalCapture(ansi: (kind == "other-prompt" ? "Please log in" : styledPrompt) + String(repeating: "\n", count: 12), width: 80, height: 12, cursorX: 0, cursorY: 0, cursorVisible: kind == "visible-cursor", bracketedPaste: true, inCopyMode: kind == "copy-mode", foregroundCommand: "codex")
        if kind == "human-input" {
            _ = try await gate.human(paneID: original.paneID) { }
        }
        do {
            let action = try await AgentPromptAction.handleIfPresent(original: original, provider: CodexPluginCore(), pending: [.skipUpdate], gate: gate, claim: claim, validate: {
                if kind == "newer-message" {
                    throw AgentRestartError("The latest message changed")
                }
            }, capture: {
                f.captures += 1
                if kind == "human-during-capture", f.captures == 1 {
                    _ = try await gate.human(paneID: original.paneID) { }
                }
                let changed = f.captures > 1
                let live = try kind == "process-changed" && changed ? binding(original, runtime: "another-process") : process
                let screen = kind == "screen-changed" && changed ? AgentWorkflowTerminalCapture(ansi: "Please log in", width: 80, height: 12, cursorX: 0, cursorY: 0, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex") : terminal
                return .init(binding: live, directory: kind == "wrong-directory" ? "/other" : "/project", terminal: screen)
            }, send: { action, _, inputClaim, _ in
                #expect(action == .skipUpdate)
                try gate.perform(inputClaim) { }
                f.sends += 1
                if kind == "lost-write" {
                    throw AgentRestartError("The write result is unknown")
                }
            })
            #expect(action == (kind == "skip" ? .skipUpdate : nil))
        } catch {
            #expect(["human-input", "human-during-capture", "newer-message", "lost-write"].contains(kind))
        }
        #expect(f.sends == (["skip", "lost-write"].contains(kind) ? 1 : 0))
    }

    @Test(arguments: ["\u{7}", "\u{1b}\\"])
    func nativeHyperlinksDoNotHideVisiblePromptText(terminator: String) {
        let ansi = "Release notes: \u{1b}]8;;https://example.com\(terminator)visible link\u{1b}]8;;\(terminator)"
        let screen = AgentWorkflowTerminalCapture(ansi: ansi, width: 80, height: 1, cursorX: 0, cursorY: 0, cursorVisible: false, bracketedPaste: nil, inCopyMode: false, foregroundCommand: "codex")
        #expect(screen.plainLines == ["Release notes: visible link"])
    }

    @Test(arguments: [0, 2])
    func startupCanBeSkippedBeforeConversationDiscoveryAndOnlyOnceDespiteStaleScreen(delay: Int) async throws {
        let f = try await AgentInteractionTestSupport()
        _ = try f.create(UUID(), pluginID: "codex", title: "Orbie", directory: f.root.path)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        f.observations[0].processID += 100
        f.observations[0].processRuntimeID = "resumed"
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        let checks = LockIsolated(0), skips = LockIsolated(0)
        let live = try await AgentMessageAutoResume.waitForReady(original, timeout: .seconds(2), validate: { }, handleStartup: { pending in
            #expect(pending == [.skipUpdate])
            skips.withValue { $0 += 1 }
            return skips.value > delay ? .skipUpdate : nil
        }, snapshot: {
            checks.withValue { $0 += 1 }
            return checks.value < delay + 3 ? [] : [current]
        }, inspect: { $0 })
        #expect(live.matchesBinding(current) && skips.value == delay + 1 && checks.value == delay + 3)
        try await f.cleanup()
    }
}
