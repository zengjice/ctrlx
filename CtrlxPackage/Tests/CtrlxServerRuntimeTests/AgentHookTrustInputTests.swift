import CtrlxLoopbackTestSupport
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct AgentHookTrustInputTests {
    private nonisolated static func startupMenu(_ count: String) -> String {
        """
        Hooks need review
          \(count) new or changed.
          Hooks can run outside the sandbox
          after you trust them.

        › 1. Review hooks
          2. Trust all and continue
          3. Continue without trusting (hooks
             won't run)

          enter confirm · esc skip
        """
    }

    @Test("Only the untouched Codex startup review can receive a single Escape", arguments: ["1 hook is", "10 hooks are"])
    func skipStartupReview(count: String) throws {
        let review = Self.startupMenu(count)
        func commands(_ body: String, cursor: String = "0", copy: String = "0") throws -> [[String]]? {
            let metadata = ["42", "24", "1", "22", cursor, "1", copy, "codex"].joined(separator: "\u{1f}")
            let screen = try AgentWorkflowTerminalCapture.parse(metadata + "\n\n" + body + "\n")
            return try AgentHookTrustTmuxSubmission.skipCodexStartupReview(paneID: "%4", capture: screen)
        }
        let guarded = try #require(try commands(review))
        #expect(guarded.count == 1)
        #expect(guarded.first?.dropLast().last == "'send-keys' '-t' '%4' 'Escape'")
        #expect(try commands(review, cursor: "1") == nil)
        #expect(throws: AgentHookTrustError.self) { try commands(review, copy: "1") }
        for other in [
            "Trust this folder?\n› 1. Trust and continue", "Hooks\nEvent Active/Installed\nt trust all · enter review · esc close",
            review.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "› 2."),
            review.replacingOccurrences(of: "esc skip", with: "esc cancel"), review + "\n› Ask Codex",
        ] {
            #expect(try commands(other) == nil)
        }
    }

    @Test("Only the current private bypassed resume can skip once", arguments: ["resume", "unmanaged", "no-bypass", "selected", "replaced", "human"])
    func startupReviewGate(scenario: String) async throws {
        let gate = AgentWorkflowInputGate()
        let writes = LockIsolated(0)
        let changed = LockIsolated(false)
        let separator = String(PaneInfo.fieldSeparator)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in
                changed.value && pid == "102" ? nil : "runtime-" + pid
            }
            $0[CodexNativeChatClient.self].binding = { pid, runtime in
                guard scenario != "unmanaged", pid == 101, runtime == "runtime-101" else { return nil }
                return .init(
                    runtimeID: runtime,
                    serverPID: 102,
                    serverRuntimeID: "runtime-102",
                    socketPath: "/fixture",
                    conversationID: scenario == "selected" ? "thread" : nil,
                    resumingWithHookBypass: scenario == "no-bypass" ? nil : true
                )
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n101 100 codex\n102 101 codex\n"
                    if scenario == "human" {
                        try await gate.human(paneID: "%4") { }
                    }
                } else if args.contains("list-panes") {
                    output = ["%4", "100", "/fixture"].joined(separator: separator)
                } else if args.contains(where: { $0.contains("capture-pane") }) {
                    output = ["80", "24", "1", "22", "0", "1", "0", "codex"].joined(separator: separator) + "\n" + Self.startupMenu("10 hooks are")
                } else {
                    throw AgentHookTrustError("Unexpected test command")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                #expect(args.contains { $0.contains("Escape") })
                changed.setValue(scenario == "replaced")
                try await launch { writes.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.tmuxService.workflowInputGate = gate
            let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            coordinator.windowManager.setPaneStatesForPreview([.init(paneId: "%4", workspaceIdentity: identity)])
            let registry = PluginRegistry()
            coordinator.pluginRegistry = registry
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: root))
            if scenario == "human" || scenario == "replaced" {
                await #expect(throws: (any Error).self) { try await coordinator.skipCodexStartupHookReview(paneID: "%4") }
            } else {
                try await coordinator.skipCodexStartupHookReview(paneID: "%4")
                try await coordinator.skipCodexStartupHookReview(paneID: "%4")
            }
            await registry.disable("codex")
            #expect(writes.value == (scenario == "resume" ? 1 : 0))
        }
    }

    @Test("Native completion bypasses only stale Working, never other input checks", arguments: ["complete", "active", "busy-footer", "draft", "question", "copy"])
    func staleWorking(_ scenario: String) throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            let state: AgentState = scenario == "question" ? .awaitingReplies(.init(questions: []), requestID: "fixture") : .working
            coordinator.windowManager.setPaneStatesForPreview([.init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex", state: state))])
            let metadata = ["80", "5", "2", "1", "1", "1", scenario == "copy" ? "1" : "0", "codex"].joined(separator: "\u{1f}")
            let body = scenario == "draft" ? "unsent draft" : "\u{1b}[2mAsk Codex to do anything\u{1b}[0m"
            let footer = scenario == "busy-footer" ? "esc to interrupt" : ""
            let screen = try AgentWorkflowTerminalCapture.parse(metadata + "\n\n› \(body)\n\(footer)\n\n\n")
            let issue = coordinator.hookTrustInputIssue(paneID: "%1", screen: screen, composer: CodexPluginCore().hookTrustComposer, nativeTurnCompleted: scenario != "active")
            #expect((issue == nil) == (scenario == "complete"))
            #expect(coordinator.windowManager.paneStates["%1"]?.agentSession?.state == state)
        }
    }

    @Test("Legacy paste metadata does not bypass composer or Agent state checks", arguments: ["", "0", "1"], ["empty", "draft", "working", "copy", "question", "busy-footer", "unknown-screen"])
    func inputChecks(paste: String, scenario: String) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            var session = AgentSession(paneId: "%1", pluginID: "codex")
            if scenario == "working" {
                session.state = .working
            } else if scenario == "question" {
                session.state = .awaitingReplies(.init(questions: []), requestID: "fixture")
            }
            coordinator.windowManager.setPaneStatesForPreview([PaneState(paneId: "%1", agentSession: session)])
            let metadata = ["80", "5", "2", "1", "1", paste, scenario == "copy" ? "1" : "0", "codex"].joined(separator: "\u{1f}")
            let body = scenario == "draft" ? "my draft" : "\u{1b}[2mAsk Codex to do anything\u{1b}[0m"
            let prompt = scenario == "unknown-screen" ? "$ " : "› "
            let footer = scenario == "busy-footer" ? "esc to interrupt" : ""
            let screen = try AgentWorkflowTerminalCapture.parse(metadata + "\n\n\(prompt)\(body)\n\(footer)\n\n\n")
            let issue = coordinator.hookTrustInputIssue(paneID: "%1", screen: screen, composer: CodexPluginCore().hookTrustComposer)
            #expect((issue == nil) == (scenario == "empty" && paste != "0"))
        }
    }
}
