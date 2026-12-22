import CodexPluginCore
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct AgentTabRenameIdentityTests {
    @Test("Renaming hydrates missing pane metadata and verifies a recovered conversation", arguments: ["ready", "metadata", "conversation", "replacement", "draft"])
    func refreshBeforeRename(scenario: String) async throws {
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sessionID = UUID().uuidString
        let live = PaneState(paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo", agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: sessionID, workspaceIdentity: workspace)
        let proof = try AgentSessionIdentity(source: #require(AgentForkSource(pane: live)), processID: "123", runtimeID: "runtime")
        let stored = LockIsolated<AgentSessionIdentity?>(proof)
        let writes = LockIsolated(0)
        let windowTitle = LockIsolated("")
        let separator = String(PaneInfo.fieldSeparator)
        let makeRow: @Sendable () -> String = {
            ["%1", "work", "0", "0", "codex", "/repo", "80", "5", "1", "", "", windowTitle.value, "1", "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1"].joined(separator: separator)
        }
        let result: @Sendable (String, [String]) throws -> ProcessResult = { executable, arguments in
            let output: String
            if executable == "/bin/ps" {
                output = "100 1 zsh\n123 100 codex"
            } else if arguments.joined(separator: " ").contains("capture-pane") {
                let input = scenario == "draft" ? "unsent draft" : "\u{1b}[2mAsk Codex to do anything\u{1b}[0m"
                output = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: "\u{1f}") + "\n\n› \(input)\n\nTest Model · /repo\n"
            } else if arguments.last?.contains("#{pane_pid}") == true {
                output = ["%1", "100", "/repo"].joined(separator: separator)
            } else if arguments.joined(separator: " ").contains("rename-window") {
                windowTitle.setValue("renamed")
                output = ""
            } else if arguments.contains("list-panes") || arguments.contains("display-message") {
                output = makeRow()
            } else if arguments.contains("list-clients") {
                output = ""
            } else {
                throw AgentWorkflowError("Unexpected fixture command: \(arguments)")
            }
            return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
        }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].load = { _ in stored.value }
            $0[AgentSessionIdentityClient.self].save = { stored.setValue($0)
                return true
            }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in scenario == "replacement" ? "replacement" : "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in scenario == "replacement" ? nil : sessionID }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in scenario == "replacement" ? nil : sessionID }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in .init(executable: "/codex", arguments: [], version: "codex-cli 0.175.0") }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in try result(executable, arguments) }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                try await launch { writes.withValue { $0 += 1 } }
                #expect(arguments.joined(separator: " ").contains("send-keys"))
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("rename-identity-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: root))
            coordinator.pluginRegistry = registry
            var cached = live
            if scenario == "metadata" {
                cached.currentPath = ""
            }
            if scenario == "conversation" {
                cached.agentSession = nil
                cached.claudeSessionID = nil
            }
            coordinator.windowManager.setPaneStatesForPreview([cached])
            let target = AgentSessionControlTarget(
                workspacePane: workspace,
                pluginID: "codex",
                runtimeID: "runtime",
                conversationID: sessionID
            )
            let feedback = try await coordinator.renameTerminalWindow("@1", name: "renamed", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            if scenario == "replacement" || scenario == "draft" {
                #expect(feedback?.outcome != .applied && feedback?.outcome != .sent)
                #expect(writes.value == 0)
            } else {
                #expect(feedback?.outcome == .sent)
                #expect(writes.value == 1)
                #expect(coordinator.windowManager.paneStates["%1"]?.claudeSessionID == sessionID)
            }
            await registry.disable("codex")
        }
    }
}
