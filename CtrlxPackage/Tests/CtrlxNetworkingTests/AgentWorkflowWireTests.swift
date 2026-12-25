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

    @Test
    func autoCreateLaunchSpecsValidateAndRoundTripAcrossWireV14() throws {
        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let pane = WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sessionRef = AgentWorkflowSessionReference(pane)
        let devNode = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole)
        let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
        var definition = AgentWorkflowDefinition(
            name: "Auto-create review",
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [.init(source: devNode.id, target: revNode.id)],
            entryNodeID: devNode.id
        )
        definition.participants = [
            .init(agentInstanceID: devRole, name: "Developer"),
            .init(agentInstanceID: revRole, name: "Reviewer"),
        ]
        definition.usesRoles = true
        let devTarget = AgentWorkflowTarget(hostID: hostID, windowID: pane.windowID, paneID: pane.paneID)
        definition.bind(devTarget, to: devRole)

        let spec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            providerID: "openai",
            modelSelection: .init(model: "gpt-5.4", effort: "high"),
            destination: .followBoundRole
        )
        definition.setLaunchSpec(spec, for: revRole)
        try definition.validate()
        #expect(definition.launchSpec(for: revRole) == spec)
        #expect(spec.summaryText == "codex · openai · gpt-5.4 (high)")

        // Binding a live target clears launchSpec; setting launchSpec clears agentTarget.
        definition.bind(devTarget, to: revRole)
        #expect(definition.launchSpec(for: revRole) == nil && definition.agentLaunchSpecs == nil)
        definition.setLaunchSpec(spec, for: revRole)
        #expect(definition.agentTargets?[revRole] == nil && definition.launchSpec(for: revRole) == spec)

        // Direct mutation breaking mutual exclusivity fails validation.
        var invalidMutual = definition
        invalidMutual.agentTargets?[revRole] = devTarget
        #expect(throws: AgentWorkflowError.self) { try invalidMutual.validate() }

        // Destination-specific validation.
        #expect(throws: AgentWorkflowError.self) {
            try AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .existingRoom, session: nil).validate()
        }
        #expect(throws: AgentWorkflowError.self) {
            try AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "   ").validate()
        }
        try AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .existingRoom, session: sessionRef).validate()
        try AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo", roomName: "Review").validate()

        // Wire v14 start command with roleLaunchSpecs and launchCatalog response round-trip.
        let startCmd = ManageAgentWorkflows(
            .start(
                definitionID: definition.id,
                expectedRevision: 1,
                requestID: UUID(),
                authorizationExpiresAt: .init(timeIntervalSince1970: 2_000_000_000),
                roleLaunchSpecs: [revRole: spec]
            ),
            expectedHostID: hostID
        )
        #expect(startCmd.version == 16)
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(startCmd)) == startCmd)

        let checkInCmd = ManageAgentWorkflows(.checkInStep(runID: UUID(), invocationID: UUID(), expectedRevision: 3), expectedHostID: hostID)
        #expect(checkInCmd.version == 16 && checkInCmd.operation.isMutation)
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(checkInCmd)) == checkInCmd)

        let catalogCmd = ManageAgentWorkflows(.launchCatalog(pluginID: "codex", providerID: "openai", refresh: true), expectedHostID: hostID)
        #expect(!catalogCmd.operation.isMutation)
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(catalogCmd)) == catalogCmd)

        var catalogResp = AgentWorkflowResponse(hostID: hostID)
        catalogResp.launchCatalog = .init(
            engines: [.init(id: "codex", name: "Codex", providers: [.init(id: "openai", name: "OpenAI")], defaultProviderID: "openai", supportsLaunchModelSelection: true)],
            sessions: [.init(name: "Main", identity: pane, directory: "/work/repo")],
            models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high")]
        )
        #expect(try JSONDecoder().decode(AgentWorkflowResponse.self, from: JSONEncoder().encode(catalogResp)) == catalogResp)

        // Run summary & state surface auto-create roles clearly before provisioning.
        let devInstance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 100, processRuntimeID: "rt-1",
            workspacePane: pane, paneID: "%1", conversationID: "conv-1", displayName: "Dev Tab",
            workingDirectory: "/work/repo", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        var run = AgentWorkflowRun(definition: definition, instances: [devInstance], createdAt: Date(), authorizationExpiresAt: .distantFuture)
        let summary = AgentWorkflowRunSummary(run)
        #expect(summary.agentNames == ["Dev Tab", "Reviewer (codex)"])
        let stateBefore = AgentWorkflowRunState(run, currentInstances: [devInstance])
        #expect(stateBefore.nodes.first(where: { $0.id == revNode.id })?.autoCreateSummary == "Auto-create · codex · openai · gpt-5.4 (high)")
        run.provisionedRoles = [
            revRole: .init(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", status: .launching, startedAt: Date()),
        ]
        let stateLaunching = AgentWorkflowRunState(run, currentInstances: [devInstance])
        #expect(stateLaunching.nodes.first(where: { $0.id == revNode.id })?.autoCreateSummary == "Launching codex · openai · gpt-5.4 (high)…")
    }

    @Test
    func followDestinationSourceIgnoresUnusedRolesAndRoleOverridesSupportSwapsAndRemoval() throws {
        let hostID = UUID(), roleA = UUID(), roleB = UUID(), unusedRole = UUID()
        let paneA = WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let paneB = WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sessionB = AgentWorkflowSessionReference(paneB)
        let nodeA = AgentWorkflowNode(name: "Step A", agentInstanceID: roleA)
        let nodeB = AgentWorkflowNode(name: "Step B", agentInstanceID: roleB)
        var definition = AgentWorkflowDefinition(
            name: "Follow & Swap",
            hostID: hostID,
            nodes: [nodeA, nodeB],
            edges: [.init(source: nodeA.id, target: nodeB.id)],
            entryNodeID: nodeA.id,
            participants: [
                .init(agentInstanceID: roleA, name: "Role A"),
                .init(agentInstanceID: roleB, name: "Role B"),
                .init(agentInstanceID: unusedRole, name: "Unused Role"),
            ]
        )
        definition.usesRoles = true
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole), for: roleA)
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: sessionB), for: roleB)
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/unused"), for: unusedRole)
        try definition.validate()

        // R5: Unused role's directory must NEVER be picked; active roleB's existingRoom is selected deterministically.
        #expect(definition.resolvedWorkingDirectory(for: roleA, in: []) == nil)
        #expect(definition.followDestinationSource(for: roleA, in: []) == .existingRoom(session: sessionB, workingDirectory: nil))

        // When roleB has a bound instance, followDestinationSource prefers it deterministically over launch specs.
        let instanceB = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 12, processRuntimeID: "rt-b",
            workspacePane: paneB, paneID: "%2", conversationID: "conv-b", displayName: "B",
            workingDirectory: "/work/b", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        var boundDef = definition
        boundDef.bind(instanceB.target, to: roleB)
        #expect(boundDef.followDestinationSource(for: roleA, in: [instanceB]) == .boundInstance(instanceB))
        #expect(boundDef.resolvedWorkingDirectory(for: roleA, in: [instanceB]) == "/work/b")

        // R9: Swapping A=targetX / B=auto <-> A=auto / B=targetX succeeds in both directions.
        let targetX = AgentWorkflowTarget(hostID: hostID, windowID: paneA.windowID, paneID: paneA.paneID)
        var saved = definition
        saved.bind(targetX, to: roleA)
        saved.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/b"), for: roleB)
        try saved.validate()

        let swapped = try saved.applyingRoleOverrides(
            bindings: [roleB: targetX],
            launchSpecs: [roleA: .init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/a")]
        )
        #expect(swapped.agentTargets?[roleB] == targetX && swapped.agentTargets?[roleA] == nil)
        #expect(swapped.launchSpec(for: roleA)?.workingDirectory == "/work/a" && swapped.launchSpec(for: roleB) == nil)

        let swappedBack = try swapped.applyingRoleOverrides(
            bindings: [roleA: targetX],
            launchSpecs: [roleB: .init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/b")]
        )
        #expect(swappedBack.agentTargets?[roleA] == targetX && swappedBack.launchSpec(for: roleB)?.workingDirectory == "/work/b")

        // Overlapping keys and genuinely duplicate final live bindings are still rejected.
        #expect(throws: AgentWorkflowError.self) {
            _ = try saved.applyingRoleOverrides(
                bindings: [roleA: targetX],
                launchSpecs: [roleA: .init(pluginID: "codex", destination: .followBoundRole)]
            )
        }
        #expect(throws: AgentWorkflowError.self) {
            _ = try saved.applyingRoleOverrides(bindings: [roleB: targetX], launchSpecs: nil)
        }

        // R10: Removing an auto-create role (even if participants array was mutated first) clears its spec cleanly.
        var removable = definition
        removable.participants?.removeAll { $0.id == unusedRole }
        removable.setLaunchSpec(nil, for: unusedRole)
        try removable.validate()
        #expect(removable.agentLaunchSpecs?[unusedRole] == nil)
        #expect(removable.agentLaunchSpecs?[roleA] != nil && removable.agentLaunchSpecs?[roleB] != nil)
    }

    @Test
    func wireV16OperatorRecoveryOperationsAndResponseRoundTrip() throws {
        let hostID = UUID(), runID = UUID(), callID = UUID()
        let retryCmd = ManageAgentWorkflows(.retryUncertainStep(runID: runID, invocationID: callID, expectedRevision: 4), expectedHostID: hostID)
        let previewCmd = ManageAgentWorkflows(.latestReply(runID: runID, invocationID: callID, offset: 32), expectedHostID: hostID)
        let acceptCmd = ManageAgentWorkflows(.acceptLatestReply(runID: runID, invocationID: callID, expectedRevision: 4, turnID: "step-12", sha256: "abc123"), expectedHostID: hostID)
        #expect(retryCmd.version == 16 && retryCmd.operation.isMutation)
        #expect(previewCmd.version == 16 && !previewCmd.operation.isMutation)
        #expect(acceptCmd.version == 16 && acceptCmd.operation.isMutation)
        for command in [retryCmd, previewCmd, acceptCmd] {
            #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(command)) == command)
        }
        var response = AgentWorkflowResponse(hostID: hostID)
        response.recoverableUncertainInvocationIDs = [callID]
        response.latestReplyInvocationIDs = [callID]
        response.latestReply = .init(
            invocationID: callID,
            revision: 4,
            turnID: "step-12",
            isFollowUpTurn: true,
            sha256: "abc123",
            completionNotRequested: true,
            hasBackgroundReply: true
        )
        response.backgroundResult = .init(
            invocationID: callID,
            revision: 4,
            sha256: "def456",
            turnID: "turn-1",
            originalProcessStillRunning: true,
            hasLaterConversationTurns: true,
            completionNotRequested: true
        )
        #expect(response.backgroundResult?.requiresElevatedConfirmation == true)
        #expect(response.version == 16)
        let decoded = try JSONDecoder().decode(AgentWorkflowResponse.self, from: JSONEncoder().encode(response))
        #expect(decoded == response)

        // Elevated acceptLatestReply round-trip AND legacy v16 JSON without confirmedUnrequestedCompletion.
        let elevatedLatestAccept = ManageAgentWorkflows(
            .acceptLatestReply(
                runID: runID,
                invocationID: callID,
                expectedRevision: 4,
                turnID: "step-12",
                sha256: "abc123",
                confirmedUnrequestedCompletion: true
            ),
            expectedHostID: hostID
        )
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(elevatedLatestAccept)) == elevatedLatestAccept)
        let legacyLatestJSON = """
        {"acceptLatestReply":{"runID":"\(runID.uuidString)","invocationID":"\(callID.uuidString)","expectedRevision":4,"turnID":"step-12","sha256":"abc123"}}
        """
        let decodedLegacyLatest = try JSONDecoder().decode(ManageAgentWorkflows.Operation.self, from: Data(legacyLatestJSON.utf8))
        #expect(decodedLegacyLatest == .acceptLatestReply(runID: runID, invocationID: callID, expectedRevision: 4, turnID: "step-12", sha256: "abc123"))

        // Elevated acceptBackgroundResult round-trip AND legacy v16 JSON without new optional keys.
        let elevatedAccept = ManageAgentWorkflows(
            .acceptBackgroundResult(
                runID: runID,
                invocationID: callID,
                expectedRevision: 4,
                sha256: "def456",
                expectedTurnID: "turn-1",
                confirmedLiveProcess: true,
                confirmedLaterConversation: true,
                confirmedUnrequestedCompletion: true
            ),
            expectedHostID: hostID
        )
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(elevatedAccept)) == elevatedAccept)
        let legacyJSON = """
        {"acceptBackgroundResult":{"runID":"\(runID.uuidString)","invocationID":"\(callID.uuidString)","expectedRevision":4,"sha256":"def456"}}
        """
        let decodedLegacy = try JSONDecoder().decode(ManageAgentWorkflows.Operation.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy == .acceptBackgroundResult(runID: runID, invocationID: callID, expectedRevision: 4, sha256: "def456"))

        // R1 (round 2): Explicit `false` confirmation metadata survives wire round-trip distinctly from `nil`.
        let explicitFalseReply = AgentWorkflowLatestReply(
            invocationID: callID,
            revision: 4,
            turnID: "turn-2",
            isFollowUpTurn: true,
            sha256: "abc123",
            completionNotRequested: false,
            hasBackgroundReply: nil
        )
        let decodedExplicitFalseReply = try JSONDecoder().decode(AgentWorkflowLatestReply.self, from: JSONEncoder().encode(explicitFalseReply))
        #expect(decodedExplicitFalseReply == explicitFalseReply)
        #expect(decodedExplicitFalseReply.completionNotRequested == false)
        let explicitFalseAccept = ManageAgentWorkflows(
            .acceptLatestReply(
                runID: runID,
                invocationID: callID,
                expectedRevision: 4,
                turnID: "turn-2",
                sha256: "abc123",
                confirmedUnrequestedCompletion: false
            ),
            expectedHostID: hostID
        )
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(explicitFalseAccept)) == explicitFalseAccept)

        // R6 (round 2): Pane status `canCheckStalledProgress` round-trips and remains nil when decoded from legacy JSON.
        let legacyPaneJSON = """
        {"hostID":"\(hostID.uuidString)","runID":"\(runID.uuidString)","name":"Flow","status":"running","round":1,"verifying":false,"needsAttention":true,"stalled":true}
        """
        let decodedLegacyPane = try JSONDecoder().decode(AgentWorkflowPaneStatus.self, from: Data(legacyPaneJSON.utf8))
        #expect(decodedLegacyPane.stalled == true && decodedLegacyPane.canCheckStalledProgress == nil)
    }
}
