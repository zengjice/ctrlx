import Crypto
import CtrlxEncryption
import CtrlxNetworking
import Foundation
import Testing

struct AgentWorkflowWireTests {
    @Test
    func listParticipationIsOptionalAndDoesNotExpandOrdinarySummaries() throws {
        let hostID = UUID(), roleID = UUID(), unusedID = UUID()
        let target = AgentWorkflowTarget(hostID: hostID, windowID: UUID(), paneID: UUID())
        let node = AgentWorkflowNode(name: "Developer", agentInstanceID: roleID)
        var definition = AgentWorkflowDefinition(name: "Role workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
        definition.participants = [.init(agentInstanceID: roleID, name: "Developer"), .init(agentInstanceID: unusedID, name: "Unused")]
        definition.agentTargets = [roleID: target, unusedID: .init(hostID: hostID, windowID: UUID(), paneID: UUID())]
        let ordinary = AgentWorkflowDefinitionSummary(definition)
        let listed = AgentWorkflowDefinitionSummary(definition, includingAgents: true)
        #expect(ordinary.agentIDs == nil && listed.agentIDs == [target.agentID])
        #expect(try JSONDecoder().decode(AgentWorkflowDefinitionSummary.self, from: JSONEncoder().encode(ordinary)).agentIDs == nil)
        #expect(try JSONDecoder().decode(AgentWorkflowDefinitionSummary.self, from: JSONEncoder().encode(listed)) == listed)
        let run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        #expect(AgentWorkflowRunSummary(run).agentIDs == nil)
        let summary = AgentWorkflowRunSummary(run, includingAgents: true)
        #expect(summary.agentIDs == [])
        #expect(try JSONDecoder().decode(AgentWorkflowRunSummary.self, from: JSONEncoder().encode(summary)) == summary)
    }

    @Test(arguments: [false, true])
    func runSummariesIncludeAgentsAndDecodeOlderHosts(contentOnly: Bool) throws {
        let hostID = UUID()
        let agents = ["Workspace · Developer", "Workspace · Reviewer"].enumerated().map { index, name in
            AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: Int32(100 + index), processRuntimeID: "runtime-\(index)",
                workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index)", conversationID: "native-\(index)", displayName: name, workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let nodes = contentOnly
            ? [AgentWorkflowNode(name: "Brief", content: .init(text: "Task"))]
            : [0, 1, 0].enumerated().map { step, agent in AgentWorkflowNode(name: "Step \(step)", agentInstanceID: agents[agent].id) }
        let edges = zip(nodes, nodes.dropFirst()).map { AgentWorkflowEdge(source: $0.0.id, target: $0.1.id) }
        let definition = AgentWorkflowDefinition(name: "Work", hostID: hostID, nodes: nodes, edges: edges, entryNodeID: nodes[0].id)
        try definition.validate()
        let run = AgentWorkflowRun(definition: definition, instances: contentOnly ? [] : agents, createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        let summary = AgentWorkflowRunSummary(run)
        #expect(summary.agentNames == (contentOnly ? [] : ["Workspace · Developer", "Workspace · Reviewer"]))
        let data = try JSONEncoder().encode(summary)
        #expect(try JSONDecoder().decode(AgentWorkflowRunSummary.self, from: data) == summary)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "agentNames")
        legacy.removeValue(forKey: "initialTaskPreview")
        let old = try JSONDecoder().decode(AgentWorkflowRunSummary.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.agentNames == nil && old.id == summary.id && old.status == summary.status)
        #expect(old.initialTaskPreview == nil)
    }

    @Test(arguments: ["", "First line\n\nSecond line", "  # Heading\n- **Task**\n```swift\nlet value = 1\n```\n", String(repeating: "修复工作流 🛠️ ", count: 500)])
    func runTaskPreviewsKeepVerbatimPrefixesAndRoundTrip(text: String) throws {
        let node = AgentWorkflowNode(name: "Brief", content: .init(text: "Step instructions"))
        let definition = AgentWorkflowDefinition(name: "Task preview", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: text))
        let run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: .distantFuture)
        let summary = AgentWorkflowRunSummary(run)
        let preview = try #require(summary.initialTaskPreview)
        #expect(preview.utf8.count <= 4 * 1_024)
        if text.utf8.count <= 4 * 1_024 {
            #expect(preview == text)
        } else {
            #expect(preview.utf8.count > 4 * 1_024 - 64)
            #expect(preview.hasSuffix("…"))
            #expect(text.hasPrefix(String(preview.dropLast())))
        }
        #expect(try JSONDecoder().decode(AgentWorkflowRunSummary.self, from: JSONEncoder().encode(summary)) == summary)
    }

    @Test
    func startRejectionRoundTripsAndAbsentFieldRemainsUnconfirmed() throws {
        let hostID = UUID()
        let node = AgentWorkflowNode(name: "Developer", agentInstanceID: UUID())
        let definition = AgentWorkflowDefinition(name: "Existing workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
        var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        run.status = .paused
        var response = AgentWorkflowResponse(hostID: hostID)
        response.startRejection = .init("Occupied", conflicts: [.init(run: .init(run), agentNames: ["global · dev"])])
        let message = CommandResponseMessage(commandId: UUID(), success: true, agentWorkflow: response)
        let decoded = try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(message))
        #expect(decoded.success && decoded.agentWorkflow == response)
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any])
        legacy.removeValue(forKey: "startRejection")
        let old = try JSONDecoder().decode(AgentWorkflowResponse.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.startRejection == nil && old.run == nil && old.version == response.version)
    }

    @Test(arguments: [false, true])
    func runtimeIssueRoundTripsAndOlderInstancesStillDecode(temporary: Bool) throws {
        let instance = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "runtime",
            workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "native", displayName: "Developer", workingDirectory: "/work",
            capabilities: temporary ? .init(maximumInputBytes: 100_000) : nil, readiness: .unavailable,
            capabilityIssue: temporary ? nil : "CLI version is not verified.",
            inputIssue: temporary ? "Exit tmux copy mode." : nil
        )
        let data = try JSONEncoder().encode(instance)
        #expect(try JSONDecoder().decode(AgentWorkflowInstance.self, from: data) == instance)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "capabilityIssue")
        legacy.removeValue(forKey: "inputIssue")
        let decoded = try JSONDecoder().decode(AgentWorkflowInstance.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.id == instance.id && decoded.capabilityIssue == nil)
        #expect(decoded.inputIssue == nil && decoded.capabilities == instance.capabilities)
    }

    @Test(arguments: [1, AgentWorkflowWire.version])
    func capabilitySurvivesPairRoutingAndOldHostDecodeDefaultsToUnavailable(version: Int) throws {
        let message = SessionStateMessage(pairId: "one", paneStates: [:], agentWorkflowVersion: version, workflowAgentPluginIDs: ["codex", "claude-code"])
        let routed = message.withPairId("two")
        #expect(routed.agentWorkflowVersion == version)
        #expect(routed.workflowAgentPluginIDs == ["codex", "claude-code"])
        #expect(routed.pairId == "two")
        let decoded = try JSONDecoder().decode(SessionStateMessage.self, from: Data(#"{"pairId":"old","paneStates":{},"homeDirectory":""}"#.utf8))
        #expect(decoded.agentWorkflowVersion == nil)
        #expect(decoded.workflowAgentPluginIDs == nil)
    }

    @Test
    func commandAndOptionalResponseRoundTrip() throws {
        let renewal = ManageAgentWorkflows(.renewAndResume(UUID(), expectedRevision: 3, roundLimit: 100, authorizationExpiresAt: .init(timeIntervalSince1970: 2_000_000_000)), expectedHostID: UUID())
        #expect(renewal.operation.isMutation)
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(renewal)) == renewal)
        let command = ManageAgentWorkflows(.start(definitionID: UUID(), expectedRevision: 3, requestID: UUID(), authorizationExpiresAt: .init(timeIntervalSince1970: 100)), expectedHostID: UUID())
        #expect(try JSONDecoder().decode(CommandType.self, from: JSONEncoder().encode(command.commandType)) == command.commandType)
        #expect(command.commandType.requiresResponse)
        let id = UUID()
        let legacy = CommandResponseMessage(commandId: id, success: true)
        #expect(try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(legacy)).agentWorkflow == nil)
        let response = AgentWorkflowResponse(hostID: UUID())
        let current = CommandResponseMessage(commandId: id, success: true, agentWorkflow: response)
        #expect(try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(current)).agentWorkflow == response)
    }

    @Test
    func largestEscapedTextPageFitsTheEncryptedRelayEnvelope() throws {
        var response = AgentWorkflowResponse(hostID: UUID())
        let text = String(repeating: "\u{0000}", count: AgentWorkflowWire.textPageBytes)
        response.text = .init(text: text, nextOffset: AgentWorkflowWire.textPageBytes, totalBytes: 1_000_000)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        #expect(try encoder.encode(response).count <= AgentWorkflowWire.maximumEncodedBytes)
        let message = WebSocketMessage.commandResponse(.init(commandId: UUID(), success: true, agentWorkflow: response))
        let inner = try encoder.encode(message)
        let key = SymmetricKey(size: .bits256)
        let sealed = try ChaChaPoly.seal(inner, using: key)
        let envelope = WebSocketMessage.encrypted(.init(payload: EncryptedPayload(ciphertext: sealed.combined, senderKeyId: UUID().uuidString)))
        #expect(try encoder.encode(envelope).count < RelayPayloadLimits.maxWebSocketFrameBytes)
        #expect(try ChaChaPoly.open(sealed, using: key) == inner)
    }
}
