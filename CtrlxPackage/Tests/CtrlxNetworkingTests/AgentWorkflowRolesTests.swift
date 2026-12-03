import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentWorkflowRolesTests {
    @Test
    func quickTemplateHasTwoStableRolesBeforeChoosingAnyAgents() throws {
        var definition = AgentWorkflowDefinition(name: "Review", hostID: UUID(), nodes: [], edges: [], entryNodeID: UUID())
        AgentWorkflowReviewTemplate.apply(to: &definition)
        #expect(definition.usesRoles == true)
        #expect(definition.agents.map(\.name) == ["Developer", "Reviewer"])
        #expect(definition.agentTargets == nil)
        #expect(definition.agentInstanceIDs == Set(definition.agents.map(\.id)))
        try AgentWorkflowWire.validate(definition)
        let role = try #require(definition.agents.first)
        let target = AgentWorkflowTarget(hostID: definition.hostID, windowID: UUID(), paneID: UUID())
        definition.bind(target, to: role.id)
        definition.migrateToRoles(from: [])
        #expect(definition.agents.first == role)
        #expect(definition.agentTargets?[role.id] == target)
        let command = ManageAgentWorkflows(.start(definitionID: definition.id, expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: Date(), roleBindings: [role.id: target]), expectedHostID: definition.hostID)
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(command)) == command)
    }

    @Test
    func unboundRoleCannotBorrowAnAgentWithTheSameLegacyInstanceID() throws {
        var definition = AgentWorkflowDefinition(name: "Roles", hostID: UUID(), nodes: [], edges: [], entryNodeID: UUID())
        AgentWorkflowReviewTemplate.apply(to: &definition)
        let role = try #require(definition.agents.first)
        let agent = AgentWorkflowInstance(id: role.id, hostID: definition.hostID, pluginID: "codex", processID: 42, processRuntimeID: "runtime", workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "native", displayName: "Agent", workingDirectory: "/work", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
        definition.rememberTargets(from: [agent])
        #expect(definition.instance(for: role.id, in: [agent]) == nil)
        definition.bind(agent.target, to: role.id)
        #expect(definition.instance(for: role.id, in: [agent])?.id == agent.id)
    }
}
