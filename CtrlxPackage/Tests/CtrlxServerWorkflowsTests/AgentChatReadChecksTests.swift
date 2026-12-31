@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentChatReadChecksTests {
    let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
    let host = UUID()

    @Test
    func lookupSelectsOnlyTheRequestedPaneAndRejectsAmbiguity() throws {
        var panes = (0..<41).map { i -> PaneState in
            let id = "%\(i)"
            var pane = PaneState(paneId: id, agentSession: .init(paneId: id, pluginID: "codex"), claudeSessionID: "native")
            pane.workspaceIdentity = .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            return pane
        }
        panes[16].workspaceIdentity = workspace
        let target = AgentChatTarget(workspacePane: workspace, pluginID: "codex", conversationID: "native")
        #expect(try AgentChatReadChecks.pane(for: target, hostID: host, in: panes).paneId == "%16")
        panes[20].workspaceIdentity = workspace
        #expect(throws: AgentWorkflowError.self) { try AgentChatReadChecks.pane(for: target, hostID: host, in: panes) }
        panes[20].workspaceIdentity = nil
        panes[16].claudeSessionID = "replacement"
        #expect(throws: AgentWorkflowError.self) { try AgentChatReadChecks.pane(for: target, hostID: host, in: panes) }
        panes[16].claudeSessionID = "native"
        panes[16].workspaceIdentity?.serverID = "new server"
        #expect(throws: AgentWorkflowError.self) { try AgentChatReadChecks.pane(for: target, hostID: host, in: panes) }
    }

    @Test
    func overlappingRequestsShareOnlyLiveDiscovery() async throws {
        let checks = AgentChatReadChecks()
        let target = AgentChatTarget(workspacePane: workspace, pluginID: "codex", conversationID: "native")
        var calls = 0
        let inspect: @MainActor () async throws -> AgentWorkflowInstance = {
            calls += 1
            try await Task.sleep(for: .milliseconds(50))
            return .init(hostID: host, pluginID: "codex", processID: 12, processRuntimeID: "one", workspacePane: workspace, paneID: "%1", conversationID: "native", displayName: "chat", workingDirectory: "/repo", capabilities: nil, readiness: .ready)
        }
        let history = Task { try await checks.resolve(hostID: host, target: target, inspect: inspect) }
        let controls = Task { try await checks.resolve(hostID: host, target: target, inspect: inspect) }
        let a = try await history.value
        let b = try await controls.value
        #expect(a == b && calls == 1)
        let next = try await checks.resolve(hostID: host, target: target, inspect: inspect)
        #expect(a.id != next.id && calls == 2)
    }
}
