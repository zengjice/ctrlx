import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct WorkflowAgentBindingTests {
    @Test("Process snapshot races are retryable without bypassing identity checks", arguments: ["stable", "missing", "vanished", "replaced", "ambiguous", "terminal-error"])
    func snapshotRace(scenario: String) async throws {
        let reads = LockIsolated(0)
        let commands = LockIsolated<[[String]]>([])
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let row = [
            "%5", "work", "0", "0", "codex", "/repo", "80", "24", "1",
            "", "", "dev", "1", "", "", "", "@7", workspace.serverID,
            workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString,
        ].joined(separator: String(PaneInfo.fieldSeparator))
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in
                let count = reads.withValue { $0 += 1
                    return $0
                }
                if scenario == "missing" || (scenario == "vanished" && count > 1) {
                    return nil
                }
                return scenario == "replaced" && count > 1 ? "new-start" : "start"
            }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                commands.withValue { $0.append(arguments) }
                if scenario == "terminal-error" {
                    throw TmuxError.invalidPane(target: "%5")
                }
                try #require(arguments.contains("display-message"))
                return .init(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let detected = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "codex", processIDs: scenario == "ambiguous" ? ["101", "102"] : ["101"])
            if scenario == "stable" {
                let captured = try await coordinator.captureWorkflowAgentBinding(paneID: "%5", detected: detected)
                #expect(captured.binding.processID == "101" && captured.binding.runtimeID == "start")
                #expect(captured.binding.workspacePane == workspace)
            } else if scenario == "terminal-error" {
                await #expect(throws: TmuxError.self) {
                    try await coordinator.captureWorkflowAgentBinding(paneID: "%5", detected: detected)
                }
            } else {
                await #expect(throws: AgentWorkflowInspectionUnavailable.self) {
                    try await coordinator.captureWorkflowAgentBinding(paneID: "%5", detected: detected)
                }
            }
            #expect(commands.value.allSatisfy { $0.contains("display-message") })
            #expect(commands.value.isEmpty == ["missing", "ambiguous"].contains(scenario))
        }
    }
}
