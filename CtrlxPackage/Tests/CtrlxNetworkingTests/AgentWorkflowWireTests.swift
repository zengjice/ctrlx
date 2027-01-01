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
        #expect(decoded.unreadCompletedWorkflows == nil)
        #expect(decoded.unreadCompletedWorkflowCount == nil)
    }

    @Test("Unread completed workflow alerts round-trip, survive withPairId, and normalize deterministically")
    func unreadCompletedWorkflowAlertsRoundTripAndNormalize() throws {
        let hostID = UUID()
        let olderRunID = UUID()
        let newerRunID = UUID()
        let blockedRunID = UUID()
        let older = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: olderRunID, eventID: UUID()),
            name: "Older Flow",
            round: 1,
            completedAt: Date(timeIntervalSince1970: 1_792_000_100)
        )
        let newer = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: newerRunID, eventID: UUID()),
            name: "Newer Flow",
            round: 3,
            completedAt: Date(timeIntervalSince1970: 1_792_000_200)
        )
        let duplicateOlder = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: olderRunID, eventID: UUID()),
            name: "Older Flow Duplicate",
            round: 1,
            completedAt: Date(timeIntervalSince1970: 1_792_000_050)
        )
        let blocked = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: blockedRunID, eventID: UUID()),
            name: "Blocked Flow",
            round: 2,
            completedAt: Date(timeIntervalSince1970: 1_792_000_300)
        )

        let normalized = [older, duplicateOlder, newer, blocked].normalizedCompletedWorkflowAlerts(excludingRunIDs: [blockedRunID])
        #expect(normalized == [newer, older])
        let partitioned = [older, duplicateOlder, newer, blocked].partitionedCompletedWorkflowAlerts(excludingRunIDs: [blockedRunID])
        #expect(partitioned.eligible == [newer, older] && partitioned.excludedCount == 1)

        let snapshot = SessionStateMessage(
            pairId: "host-a",
            paneStates: [:],
            unreadCompletedWorkflows: [newer, older],
            unreadCompletedWorkflowCount: 120
        )
        let routed = try JSONDecoder().decode(
            SessionStateMessage.self,
            from: JSONEncoder().encode(snapshot.withPairId("host-b"))
        )
        #expect(routed.pairId == "host-b")
        #expect(routed.unreadCompletedWorkflows == [newer, older])
        #expect(routed.unreadCompletedWorkflowCount == 120)
    }

    @Test("Large unread workflow completion backlogs and near-full pane snapshots stay within transport frame limits")
    func unreadCompletedWorkflowsStayWithinTransportLimit() throws {
        let hostID = UUID()
        let longName = String(repeating: "w", count: AgentWorkflowWire.maximumNameBytes)
        let backlog = (0..<2_500).map { index in
            AgentWorkflowCompletedAlert(
                target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
                name: longName,
                round: index + 1,
                completedAt: Date(timeIntervalSince1970: 1_792_000_000 + Double(index))
            )
        }
        let basePane = PaneState(paneId: "%1", sessionName: "work", windowName: "dev")
        let bounded = SessionStateMessage(pairId: "", paneStates: ["%1": basePane])
            .fittingUnreadCompletedWorkflows(backlog)
            .withPairId(UUID().uuidString)

        #expect(bounded.paneStates["%1"]?.sessionName == "work")
        #expect(bounded.unreadCompletedWorkflowCount == 2_500)
        let kept = try #require(bounded.unreadCompletedWorkflows)
        #expect(!kept.isEmpty && kept.count <= AgentWorkflowCompletedAlert.maximumSnapshotItems)
        #expect(kept.first?.round == 2_500)
        let frameData = try RelayPayloadLimits.encodeFrame(.sessionState(bounded))
        #expect(frameData.count <= RelayPlaintextCodec.maximumBytes)
        var wireCache = SessionStateWireCache()
        _ = try wireCache.encodeSnapshot(frameData)

        // When paneStates already fills almost the entire frame, completion details
        // shrink or omit cleanly without blocking base pane synchronization.
        let largeDescription = String(repeating: "p", count: 8_000)
        let densePanes = Dictionary(uniqueKeysWithValues: (0..<125).map { idx in
            (
                "%\(idx)",
                PaneState(paneId: "%\(idx)", sessionName: "work", customDescription: largeDescription)
            )
        })
        let tightSnapshot = SessionStateMessage(pairId: "", paneStates: densePanes)
        let tightBaseBytes = try RelayPayloadLimits.encodeFrame(.sessionState(tightSnapshot)).count
        #expect(tightBaseBytes < RelayPlaintextCodec.maximumBytes)
        let customFrameLimit = tightBaseBytes + AgentWorkflowCompletedAlert.frameHeadroomMarginBytes + 1_200
        let tightFitted = tightSnapshot
            .fittingUnreadCompletedWorkflows(Array(backlog.prefix(50)), maximumFrameBytes: customFrameLimit)
            .withPairId(UUID().uuidString)
        let tightFrame = try RelayPayloadLimits.encodeFrame(.sessionState(tightFitted))
        #expect(tightFrame.count <= customFrameLimit)
        #expect(tightFitted.paneStates.count == densePanes.count)
        #expect(tightFitted.unreadCompletedWorkflowCount == 50)
        #expect((tightFitted.unreadCompletedWorkflows?.count ?? 0) < 50)

        // With room only for the scalar count, details are omitted while count and panes survive.
        let countOnlyLimit = tightBaseBytes + AgentWorkflowCompletedAlert.frameHeadroomMarginBytes + 120
        let countOnlyFitted = tightSnapshot
            .fittingUnreadCompletedWorkflows(Array(backlog.prefix(50)), maximumFrameBytes: countOnlyLimit)
            .withPairId(UUID().uuidString)
        let countOnlyFrame = try RelayPayloadLimits.encodeFrame(.sessionState(countOnlyFitted))
        #expect(countOnlyFrame.count <= countOnlyLimit)
        #expect(countOnlyFitted.paneStates.count == densePanes.count)
        #expect(countOnlyFitted.unreadCompletedWorkflows == nil)
        #expect(countOnlyFitted.unreadCompletedWorkflowCount == 50)

        // Legacy single-frame Relay expands plaintext via encryption + Base64 (~4/3x):
        // a ~780 KiB base snapshot fits, adding 40x256B alerts passes plaintext budget
        // but exceeds 1 MiB after Base64; legacy fitting trims details to restore delivery.
        let legacyPanes = Dictionary(uniqueKeysWithValues: (0..<95).map { idx in
            (
                "%\(idx)",
                PaneState(paneId: "%\(idx)", sessionName: "work", customDescription: largeDescription)
            )
        })
        let legacySenderKeyID = UUID().uuidString
        let legacyBase = SessionStateMessage(pairId: UUID().uuidString, paneStates: legacyPanes)
        let legacyBaseEncryptedBytes = try RelayPayloadLimits.encryptedFrameBytes(.sessionState(legacyBase), senderKeyID: legacySenderKeyID)
        #expect(legacyBaseEncryptedBytes <= RelayPayloadLimits.maxWebSocketFrameBytes)

        let v2Fitted = legacyBase.fittingUnreadCompletedWorkflows(backlog)
        #expect(v2Fitted.unreadCompletedWorkflows?.count == AgentWorkflowCompletedAlert.maximumSnapshotItems)
        #expect(v2Fitted.unreadCompletedWorkflowCount == 2_500)
        #expect(try RelayPayloadLimits.encodeFrame(.sessionState(v2Fitted)).count <= RelayPlaintextCodec.maximumBytes)
        let preLegacyEncryptedBytes = try RelayPayloadLimits.encryptedFrameBytes(.sessionState(v2Fitted), senderKeyID: legacySenderKeyID)
        #expect(preLegacyEncryptedBytes > RelayPayloadLimits.maxWebSocketFrameBytes)

        let legacyFitted = v2Fitted.fittingUnreadCompletedWorkflowsForLegacyFrame(senderKeyID: legacySenderKeyID)
        let postLegacyEncryptedBytes = try RelayPayloadLimits.encryptedFrameBytes(.sessionState(legacyFitted), senderKeyID: legacySenderKeyID)
        #expect(postLegacyEncryptedBytes <= RelayPayloadLimits.maxWebSocketFrameBytes)
        #expect(legacyFitted.paneStates.count == legacyPanes.count)
        #expect(legacyFitted.unreadCompletedWorkflowCount == 2_500)
        #expect((legacyFitted.unreadCompletedWorkflows?.count ?? 0) < AgentWorkflowCompletedAlert.maximumSnapshotItems)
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

    @Test("Bulk completed workflow acknowledgement, watermark budgeting, and completedAttentionOnly guards round-trip cleanly")
    func acknowledgeCompletedNotificationsAndWatermarkRoundTrip() throws {
        let hostID = UUID()
        let command = ManageAgentWorkflows(.acknowledgeCompletedNotifications(upToSequence: 42), expectedHostID: hostID)
        #expect(command.version == AgentWorkflowWire.version)
        #expect(AgentWorkflowWire.version == 16)
        #expect(command.operation.isMutation)
        #expect(command.operation.requiresAcknowledgeCompletedCapability)
        #expect(command.commandType.requiresResponse)
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(command)) == command)

        var response = AgentWorkflowResponse(hostID: hostID)
        response.acknowledgedNotificationCount = 99
        let decodedResponse = try JSONDecoder().decode(AgentWorkflowResponse.self, from: JSONEncoder().encode(response))
        #expect(decodedResponse.acknowledgedNotificationCount == 99)
        let legacyResponse = try JSONDecoder().decode(
            AgentWorkflowResponse.self,
            from: Data("{\"version\":16,\"hostID\":\"\(hostID.uuidString)\"}".utf8)
        )
        #expect(legacyResponse.acknowledgedNotificationCount == nil)

        // SessionStateMessage capability + watermark round-trip, withPairId forwarding, and legacy decode.
        let now = Date(timeIntervalSince1970: 1_792_232_400)
        let alert = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Bugfix",
            round: 2,
            completedAt: now
        )
        let state = SessionStateMessage(
            pairId: "",
            paneStates: [:],
            supportsAcknowledgeCompletedWorkflows: true,
            unreadCompletedWorkflows: [alert],
            unreadCompletedWorkflowCount: 99,
            unreadCompletedWorkflowWatermark: 99
        ).withPairId("office")
        let decodedState = try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state))
        #expect(decodedState.pairId == "office")
        #expect(decodedState.supportsAcknowledgeCompletedWorkflows == true)
        #expect(decodedState.unreadCompletedWorkflowWatermark == 99)
        let legacyState = try JSONDecoder().decode(
            SessionStateMessage.self,
            from: Data("{\"pairId\":\"legacy\",\"paneStates\":{},\"homeDirectory\":\"\"}".utf8)
        )
        #expect(legacyState.supportsAcknowledgeCompletedWorkflows == nil)
        #expect(legacyState.unreadCompletedWorkflowWatermark == nil)

        // V2 and legacy frame budgeting preserve watermark even in count-only snapshots.
        let backlog = (0..<60).map { index in
            AgentWorkflowCompletedAlert(
                target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
                name: String(repeating: "W", count: 220) + "-\(index)",
                round: 1,
                completedAt: now.addingTimeInterval(Double(index))
            )
        }
        let baseState = SessionStateMessage(
            pairId: "office",
            paneStates: [:],
            supportsAcknowledgeCompletedWorkflows: true
        )
        let fullFitted = baseState.fittingUnreadCompletedWorkflows(backlog, watermark: 120)
        #expect(fullFitted.unreadCompletedWorkflows?.count == AgentWorkflowCompletedAlert.maximumSnapshotItems)
        #expect(fullFitted.unreadCompletedWorkflowCount == 60)
        #expect(fullFitted.unreadCompletedWorkflowWatermark == 120)

        let baseBytes = try RelayPayloadLimits.encodeFrame(.sessionState(baseState)).count
        let countOnlyBudget = baseBytes + AgentWorkflowCompletedAlert.frameHeadroomMarginBytes + 140
        let countOnlyFitted = baseState.fittingUnreadCompletedWorkflows(
            backlog,
            watermark: 120,
            maximumFrameBytes: countOnlyBudget
        )
        #expect(countOnlyFitted.unreadCompletedWorkflows == nil)
        #expect(countOnlyFitted.unreadCompletedWorkflowCount == 60)
        #expect(countOnlyFitted.unreadCompletedWorkflowWatermark == 120)

        let clearedFitted = countOnlyFitted.fittingUnreadCompletedWorkflows([], watermark: 120)
        #expect(clearedFitted.unreadCompletedWorkflows == nil)
        #expect(clearedFitted.unreadCompletedWorkflowCount == nil)
        #expect(clearedFitted.unreadCompletedWorkflowWatermark == nil)

        let senderKeyID = UUID().uuidString
        let legacyEncryptedBase = try RelayPayloadLimits.encryptedFrameBytes(.sessionState(baseState), senderKeyID: senderKeyID)
        let legacyCountOnly = fullFitted.fittingUnreadCompletedWorkflowsForLegacyFrame(
            senderKeyID: senderKeyID,
            maximumEncryptedFrameBytes: legacyEncryptedBase + 200
        )
        #expect(legacyCountOnly.unreadCompletedWorkflows == nil)
        #expect(legacyCountOnly.unreadCompletedWorkflowCount == 60)
        #expect(legacyCountOnly.unreadCompletedWorkflowWatermark == 120)

        // MarkHandled(completedAttentionOnly: true) stays non-conditional for legacy Hosts while excluding manual Waiting (P2-4).
        let completedOnly = MarkHandled(completedAttentionOnly: true)
        #expect(!completedOnly.isConditional)
        let decodedMark = try JSONDecoder().decode(MarkHandled.self, from: JSONEncoder().encode(completedOnly))
        #expect(decodedMark == completedOnly)
        #expect(try JSONDecoder().decode(MarkHandled.self, from: Data("{}".utf8)).completedAttentionOnly == nil)

        var donePane = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .doneWorking(summary: "Done")))
        #expect(donePane.isCompletedAgentAttention)
        #expect(completedOnly.matches(donePane))

        donePane.cliSessionState = .waiting
        #expect(!donePane.isCompletedAgentAttention)
        #expect(!completedOnly.matches(donePane))

        donePane.cliSessionState = nil
        donePane.agentSession?.recordQuestion("q1")
        #expect(!donePane.isCompletedAgentAttention)
        #expect(!completedOnly.matches(donePane))

        // P2-3: Host-assigned completionID distinguishes turn-less stops (e.g. OMP) across wire round-trips.
        let completionA = UUID()
        let completionB = UUID()
        var ompSession = AgentSession(paneId: "%2", pluginID: "omp", state: .doneWorking(summary: "First"), completionID: completionA)
        let decodedSession = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(ompSession))
        #expect(decodedSession.completionID == completionA)
        let legacySession = try JSONDecoder().decode(AgentSession.self, from: Data("{\"paneId\":\"%2\"}".utf8))
        #expect(legacySession.completionID == nil)

        let statusMsg = AgentSessionStatusMessage(
            pairId: "",
            sessionId: "%2",
            pluginId: "omp",
            state: .doneWorking(summary: "First"),
            timestamp: now,
            completionID: completionA
        ).withPairId("office")
        let decodedStatus = try JSONDecoder().decode(AgentSessionStatusMessage.self, from: JSONEncoder().encode(statusMsg))
        #expect(decodedStatus.pairId == "office" && decodedStatus.completionID == completionA)

        let completionGuard = MarkHandled(expectedCompletionID: completionA, completedAttentionOnly: true)
        #expect(!completionGuard.isConditional)
        #expect(completionGuard.requiresCompletionIDCapability)
        #expect(try JSONDecoder().decode(MarkHandled.self, from: JSONEncoder().encode(completionGuard)) == completionGuard)

        var ompPane = PaneState(paneId: "%2", sessionName: "work", agentSession: ompSession)
        #expect(completionGuard.matches(ompPane))
        ompPane.agentSession?.completionID = completionB
        #expect(!completionGuard.matches(ompPane))
        ompSession.markHandled()
        #expect(ompSession.state == .idle && ompSession.completionID == nil)
    }

    @Test("Workflow UI reads and responses schedule at state priority with independent read ordering while bulk attachments stay background")
    func workflowTrafficPriorityAndOrdering() {
        let hostID = UUID()
        let runID = UUID()
        let pane = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let readOps: [ManageAgentWorkflows.Operation] = [
            .definitions(offset: 0),
            .runs(offset: 0),
            .run(runID),
            .catalog(offset: 0),
            .launchCatalog(pluginID: nil, providerID: nil, refresh: false),
            .models(instanceID: UUID(), refresh: false),
            .terminal(pane),
            .invocations(runID: runID, offset: 0),
            .attachments([UUID()]),
        ]
        for op in readOps {
            let cmd = CommandMessage(paneId: "", command: .manageAgentWorkflows(.init(op, expectedHostID: hostID)))
            let msg = WebSocketMessage.command(cmd)
            #expect(msg.transportSchedulingPriority == RelayTrafficClass.state.priority)
            #expect(msg.transportOrderingKey == "read:\(cmd.id.uuidString)")
        }

        let attachmentRead = CommandMessage(paneId: "", command: .manageAgentWorkflows(.init(.attachmentChunk(id: UUID(), offset: 0), expectedHostID: hostID)))
        #expect(WebSocketMessage.command(attachmentRead).transportSchedulingPriority == RelayTrafficClass.background.priority)
        #expect(WebSocketMessage.command(attachmentRead).transportOrderingKey == "read:\(attachmentRead.id.uuidString)")

        let uploadID = UUID()
        let attachmentUpload = CommandMessage(
            paneId: "",
            command: .manageAgentWorkflows(.init(.uploadAttachment(.append(id: uploadID, offset: 0, data: Data([1, 2, 3]))), expectedHostID: hostID))
        )
        let uploadMessage = WebSocketMessage.command(attachmentUpload)
        #expect(uploadMessage.trafficClass == .background)
        #expect(uploadMessage.transportSchedulingPriority == RelayTrafficClass.background.priority)
        #expect(uploadMessage.transportOrderingKey == "workflow-upload:\(uploadID.uuidString)")

        let mutation = CommandMessage(paneId: "", command: .manageAgentWorkflows(.init(.pause(runID, expectedRevision: 1), expectedHostID: hostID)))
        #expect(WebSocketMessage.command(mutation).trafficClass == .interactive)
        #expect(WebSocketMessage.command(mutation).transportSchedulingPriority == RelayTrafficClass.interactive.priority)
        #expect(WebSocketMessage.command(mutation).transportOrderingKey == "commands")

        let uiResponse = WebSocketMessage.commandResponse(.init(commandId: UUID(), success: true, agentWorkflow: .init(hostID: hostID)))
        #expect(uiResponse.transportSchedulingPriority == RelayTrafficClass.state.priority)

        var chunkPayload = AgentWorkflowResponse(hostID: hostID)
        chunkPayload.attachmentChunk = .init(id: UUID(), offset: 0, data: Data([1, 2, 3]))
        let chunkResponse = WebSocketMessage.commandResponse(.init(commandId: UUID(), success: true, agentWorkflow: chunkPayload))
        #expect(chunkResponse.transportSchedulingPriority == RelayTrafficClass.background.priority)

        #expect(ManageAgentWorkflows.Operation.catalog(offset: 0).isFixedSizeRead)
        #expect(ManageAgentWorkflows.Operation.runs(offset: 0).isFixedSizeRead)
        #expect(!ManageAgentWorkflows.Operation.launchCatalog(pluginID: nil, providerID: nil, refresh: false).isFixedSizeRead)
        #expect(!ManageAgentWorkflows.Operation.models(instanceID: UUID(), refresh: false).isFixedSizeRead)
        #expect(!ManageAgentWorkflows.Operation.terminal(pane).isFixedSizeRead)
        #expect(!ManageAgentWorkflows.Operation.pause(runID, expectedRevision: 1).isFixedSizeRead)
    }

    @Test
    func r03LaunchCatalogWorkingDirectoryWireCompatibility() throws {
        let hostID = UUID()
        let withDir = ManageAgentWorkflows(
            .launchCatalog(pluginID: "codex", providerID: nil, refresh: true, workingDirectory: "/work/bound"),
            expectedHostID: hostID
        )
        let encoded = try JSONEncoder().encode(withDir)
        let decoded = try JSONDecoder().decode(ManageAgentWorkflows.self, from: encoded)
        #expect(decoded == withDir)
        if case let .launchCatalog(pluginID, providerID, refresh, workingDirectory) = decoded.operation {
            #expect(pluginID == "codex")
            #expect(providerID == nil)
            #expect(refresh == true)
            #expect(workingDirectory == "/work/bound")
        } else {
            Issue.record("Expected launchCatalog operation")
        }

        // Legacy Viewer wire payload omitting `workingDirectory` must decode cleanly with `nil`.
        var raw = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var op = try #require(raw["operation"] as? [String: Any])
        var payload = try #require(op["launchCatalog"] as? [String: Any])
        payload.removeValue(forKey: "workingDirectory")
        op["launchCatalog"] = payload
        raw["operation"] = op
        let legacyData = try JSONSerialization.data(withJSONObject: raw)
        let decodedLegacy = try JSONDecoder().decode(ManageAgentWorkflows.self, from: legacyData)
        if case let .launchCatalog(pluginID, providerID, refresh, workingDirectory) = decodedLegacy.operation {
            #expect(pluginID == "codex")
            #expect(providerID == nil)
            #expect(refresh == true)
            #expect(workingDirectory == nil)
        } else {
            Issue.record("Expected legacy launchCatalog operation to decode cleanly")
        }
    }

    @Test
    func crossHostRemoteModelsWireCompatibilityAndCapabilityDefaults() throws {
        let hostA = UUID()
        let hostB = UUID()
        let roomID = UUID()
        let instanceID = UUID()

        let launchOp = ManageAgentWorkflows.Operation.remoteLaunchModelCatalog(
            roomID: roomID,
            targetHostID: hostB,
            pluginID: "codex",
            providerID: nil,
            refresh: true,
            workingDirectory: "/work/shared"
        )
        let instanceOp = ManageAgentWorkflows.Operation.remoteInstanceModels(
            roomID: roomID,
            targetHostID: hostB,
            instanceID: instanceID,
            refresh: false,
            expectedConversationID: "conv-x"
        )
        #expect(!launchOp.isMutation)
        #expect(!instanceOp.isMutation)
        #expect(launchOp.requiresRoomWorkflowCapability)
        #expect(instanceOp.requiresRoomWorkflowCapability)
        #expect(launchOp.requiresRemoteWorkflowModelsCapability)
        #expect(instanceOp.requiresRemoteWorkflowModelsCapability)
        #expect(!ManageAgentWorkflows.Operation.models(instanceID: instanceID, refresh: false).requiresRoomWorkflowCapability)
        #expect(!ManageAgentWorkflows.Operation.models(instanceID: instanceID, refresh: false).requiresRemoteWorkflowModelsCapability)
        #expect(!ManageAgentWorkflows.Operation.launchCatalog(pluginID: "codex", providerID: nil, refresh: false).requiresRoomWorkflowCapability)
        #expect(!ManageAgentWorkflows.Operation.roomCatalog(roomID: roomID).requiresRemoteWorkflowModelsCapability)

        let launchCmd = ManageAgentWorkflows(launchOp, expectedHostID: hostA, roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion)
        let instanceCmd = ManageAgentWorkflows(instanceOp, expectedHostID: hostA, roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion)
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(launchCmd)) == launchCmd)
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.self, from: JSONEncoder().encode(instanceCmd)) == instanceCmd)

        // Legacy remoteInstanceModels omitting `expectedConversationID` decodes cleanly as nil.
        let encodedInstance = try JSONEncoder().encode(instanceCmd)
        var rawInstance = try #require(try JSONSerialization.jsonObject(with: encodedInstance) as? [String: Any])
        var rawOp = try #require(rawInstance["operation"] as? [String: Any])
        var rawPayload = try #require(rawOp["remoteInstanceModels"] as? [String: Any])
        rawPayload.removeValue(forKey: "expectedConversationID")
        rawOp["remoteInstanceModels"] = rawPayload
        rawInstance["operation"] = rawOp
        let decodedLegacyInstance = try JSONDecoder().decode(ManageAgentWorkflows.self, from: try JSONSerialization.data(withJSONObject: rawInstance))
        if case let .remoteInstanceModels(_, _, _, _, expectedConv) = decodedLegacyInstance.operation {
            #expect(expectedConv == nil)
        } else {
            Issue.record("Expected remoteInstanceModels operation")
        }

        let remoteLaunchReq = RemoteWorkflowRequest.launchModelCatalog(
            roomID: roomID,
            pluginID: "codex",
            providerID: "custom",
            refresh: false,
            workingDirectory: "/work/shared"
        )
        let pane = WorkspacePaneIdentity(serverID: "srv-b", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instB = AgentWorkflowInstance(
            hostID: hostB,
            pluginID: "codex",
            processID: 123,
            processRuntimeID: "rt-b",
            workspacePane: pane,
            paneID: "%2",
            conversationID: "conv-b",
            displayName: "Agent B",
            workingDirectory: "/work/shared",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let remoteInstanceReq = RemoteWorkflowRequest.instanceModels(roomID: roomID, instance: instB, refresh: true)
        #expect(!remoteLaunchReq.isMutation)
        #expect(!remoteInstanceReq.isMutation)
        #expect(remoteLaunchReq.requiresRemoteModelsCapability)
        #expect(remoteInstanceReq.requiresRemoteModelsCapability)
        #expect(!RemoteWorkflowRequest.catalog(roomID: roomID, runID: nil).requiresRemoteModelsCapability)
        #expect(ManageAgentWorkflows.Operation.remoteWorkflow(remoteLaunchReq).requiresRemoteWorkflowModelsCapability)
        #expect(ManageAgentWorkflows.Operation.remoteWorkflow(remoteInstanceReq).requiresRemoteWorkflowModelsCapability)
        #expect(!ManageAgentWorkflows.Operation.remoteWorkflow(.catalog(roomID: roomID, runID: nil)).requiresRemoteWorkflowModelsCapability)
        #expect(try JSONDecoder().decode(RemoteWorkflowRequest.self, from: JSONEncoder().encode(remoteLaunchReq)) == remoteLaunchReq)
        #expect(try JSONDecoder().decode(RemoteWorkflowRequest.self, from: JSONEncoder().encode(remoteInstanceReq)) == remoteInstanceReq)

        // SessionStateMessage `supportsRemoteWorkflowModels` defaults to nil on legacy Host and round-trips through `withPairId`.
        let legacyState = try JSONDecoder().decode(
            SessionStateMessage.self,
            from: JSONEncoder().encode(SessionStateMessage(pairId: "p", paneStates: [:], roomWorkflowProtocolVersion: 1))
        )
        #expect(legacyState.roomWorkflowProtocolVersion == 1)
        #expect(legacyState.supportsRemoteWorkflowModels == nil)
        let modernState = SessionStateMessage(
            pairId: "",
            paneStates: [:],
            roomWorkflowProtocolVersion: 1,
            supportsRemoteWorkflowModels: true
        ).withPairId("pair-b")
        let decodedModernState = try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(modernState))
        #expect(decodedModernState.pairId == "pair-b")
        #expect(decodedModernState.supportsRemoteWorkflowModels == true)

        // Legacy HostStatus / RemoteWorkflowResponse JSON omitting `supportsRemoteModels` decodes cleanly with `nil`.
        let legacyHostJSON = """
        {"hostID":"\(hostB.uuidString)","hostName":"Mac B","isConnected":true,"isAuthorized":true}
        """
        let decodedLegacyHost = try JSONDecoder().decode(
            AgentWorkflowRoomCatalog.HostStatus.self,
            from: Data(legacyHostJSON.utf8)
        )
        #expect(decodedLegacyHost.supportsRemoteModels == nil)

        let legacyRemoteRespJSON = """
        {"homeDirectory":"/Users/bob"}
        """
        let decodedLegacyRemoteResp = try JSONDecoder().decode(
            RemoteWorkflowResponse.self,
            from: Data(legacyRemoteRespJSON.utf8)
        )
        #expect(decodedLegacyRemoteResp.supportsRemoteModels == nil)
        #expect(decodedLegacyRemoteResp.modelSnapshot == nil)

        let newResp = RemoteWorkflowResponse(
            modelSnapshot: .init(
                runtimeID: "rt-b",
                models: [.init(id: "model-b", name: "Model B", efforts: ["high"], defaultEffort: "high")],
                selection: .init(model: "model-b", effort: "high"),
                unavailableReason: nil
            ),
            supportsRemoteModels: true
        )
        #expect(try JSONDecoder().decode(RemoteWorkflowResponse.self, from: JSONEncoder().encode(newResp)) == newResp)
    }

    @Test("AgentWorkflowDefinition fails closed when decoding retired trial projectID instead of silently downgrading to single-Host")
    func workflowDefinitionFailsClosedOnRetiredLegacyProjectID() throws {
        let node = AgentWorkflowNode(name: "Step", content: .init(text: "Hello"))
        let valid = AgentWorkflowDefinition(
            name: "Single Host",
            hostID: UUID(),
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        )
        let encoded = try JSONEncoder().encode(valid)
        var raw = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        raw["projectID"] = UUID().uuidString
        let legacyProjectData = try JSONSerialization.data(withJSONObject: raw)

        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: legacyProjectData)
        }

        // Single-Host definition without legacy projectID continues to decode cleanly.
        let decodedValid = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: encoded)
        #expect(decodedValid.id == valid.id)
        #expect(decodedValid.legacyRoomID == nil)

        // Legacy v18 definition JSON with `"roomID"` decodes `legacyRoomID` for migration, never re-encodes `"roomID"`,
        // and `strippingLegacyRoomOwnership()` strips remote-Host bindings while preserving graph & local bindings.
        let legacyRoomID = UUID()
        var withLegacyRoom = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        withLegacyRoom["roomID"] = legacyRoomID.uuidString
        let legacyRoomData = try JSONSerialization.data(withJSONObject: withLegacyRoom)
        let decodedLegacyRoom = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: legacyRoomData)
        #expect(decodedLegacyRoom.legacyRoomID == legacyRoomID)
        let reencoded = try JSONEncoder().encode(decodedLegacyRoom)
        let reencodedObj = try #require(try JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        #expect(reencodedObj["roomID"] == nil)

        let stripped = decodedLegacyRoom.strippingLegacyRoomOwnership()
        #expect(stripped.legacyRoomID == nil)
        #expect(stripped.nodes == valid.nodes)
    }

    @Test("ManageRoomNotes.workspaceSourceKey/pinExternalWorkspaceSource (#11) and close guard fields (#2/#3) round-trip and stay backwards-compatible")
    func roomNotesSourceKeyAndKillWindowPaneCountWireCompat() throws {
        let roomID = UUID()
        let notesWithPin = ManageRoomNotes(
            roomID: roomID,
            operation: .list,
            workspaceSourceKey: "local:\(UUID().uuidString)",
            pinExternalWorkspaceSource: true
        )
        let decodedNotes = try JSONDecoder().decode(ManageRoomNotes.self, from: JSONEncoder().encode(notesWithPin))
        #expect(decodedNotes == notesWithPin)
        #expect(decodedNotes.pinExternalWorkspaceSource == true)

        let legacyNotesJSON = #"{"roomID":"\#(roomID.uuidString)","operation":{"list":{}}}"#
        let decodedLegacyNotes = try JSONDecoder().decode(ManageRoomNotes.self, from: Data(legacyNotesJSON.utf8))
        #expect(decodedLegacyNotes.roomID == roomID)
        #expect(decodedLegacyNotes.workspaceSourceKey == nil)
        #expect(decodedLegacyNotes.pinExternalWorkspaceSource == nil)

        let killWithPanes = KillTmuxWindow(
            windowId: "@1",
            skipArchive: false,
            archiveNote: nil,
            expectedPaneCount: 2,
            expectedPaneIDs: ["%1", "%2"]
        )
        let decodedKill = try JSONDecoder().decode(KillTmuxWindow.self, from: JSONEncoder().encode(killWithPanes))
        #expect(decodedKill == killWithPanes)

        let legacyKillJSON = #"{"windowId":"@1"}"#
        let decodedLegacyKill = try JSONDecoder().decode(KillTmuxWindow.self, from: Data(legacyKillJSON.utf8))
        #expect(decodedLegacyKill.windowId == "@1")
        #expect(decodedLegacyKill.expectedPaneCount == nil)
        #expect(decodedLegacyKill.expectedPaneIDs == nil)

        let killSession = KillTmuxSession(sessionName: "work", skipArchive: false, expectedPaneIDs: ["%0", "%1"])
        let decodedKillSession = try JSONDecoder().decode(KillTmuxSession.self, from: JSONEncoder().encode(killSession))
        #expect(decodedKillSession == killSession)

        let legacyKillSessionJSON = #"{"sessionName":"work"}"#
        let decodedLegacySession = try JSONDecoder().decode(KillTmuxSession.self, from: Data(legacyKillSessionJSON.utf8))
        #expect(decodedLegacySession.expectedPaneIDs == nil)

        let closeTab = CloseTerminalTab(
            sessionName: "work",
            windowID: "@1",
            scope: .window,
            requireSinglePane: nil,
            expectedPaneIDs: ["%1", "%2"],
            expectedWorkspaceRoomID: roomID,
            requireUnclaimedMembership: true
        )
        let decodedCloseTab = try JSONDecoder().decode(CloseTerminalTab.self, from: JSONEncoder().encode(closeTab))
        #expect(decodedCloseTab == closeTab)

        let legacyCloseTabJSON = #"{"sessionName":"work","windowID":"@1","scope":"window"}"#
        let decodedLegacyTab = try JSONDecoder().decode(CloseTerminalTab.self, from: Data(legacyCloseTabJSON.utf8))
        #expect(decodedLegacyTab.expectedPaneIDs == nil)
        #expect(decodedLegacyTab.expectedWorkspaceRoomID == nil)
        #expect(decodedLegacyTab.requireUnclaimedMembership == nil)
        #expect(decodedLegacyTab.workspaceSourceKey == nil)

        // Round 6 wire contracts: explicit promotion pin/unpin operations & reply,
        // ResourceTabRequest frozen pane set, and close command workspaceSourceKey (#2/#3/#11).
        let sourceKey = "local:\(UUID().uuidString)"
        let pinID = UUID()
        let pinReq = ManageRoomNotes(roomID: roomID, operation: .pinPromotionSource(sourceKey: sourceKey, pinID: pinID), workspaceSourceKey: sourceKey)
        #expect(try JSONDecoder().decode(ManageRoomNotes.self, from: JSONEncoder().encode(pinReq)) == pinReq)
        #expect(pinReq.operation.isMutation)

        let unpinReq = ManageRoomNotes(roomID: roomID, operation: .unpinPromotionSource(sourceKey: sourceKey, pinID: pinID), workspaceSourceKey: sourceKey)
        #expect(try JSONDecoder().decode(ManageRoomNotes.self, from: JSONEncoder().encode(unpinReq)) == unpinReq)
        #expect(unpinReq.operation.isMutation)

        let legacyPinJSON = #"{"roomID":"\#(roomID.uuidString)","operation":{"pinPromotionSource":{"sourceKey":"\#(sourceKey)"}}}"#
        let decodedLegacyPin = try JSONDecoder().decode(ManageRoomNotes.self, from: Data(legacyPinJSON.utf8))
        #expect(decodedLegacyPin.operation == .pinPromotionSource(sourceKey: sourceKey, pinID: nil))

        let pinReplyCreated = RoomNotesReply.promotionPin(created: true)
        let pinReplyExisting = RoomNotesReply.promotionPin(created: false)
        #expect(try JSONDecoder().decode(RoomNotesReply.self, from: JSONEncoder().encode(pinReplyCreated)) == pinReplyCreated)
        #expect(try JSONDecoder().decode(RoomNotesReply.self, from: JSONEncoder().encode(pinReplyExisting)) == pinReplyExisting)

        let resourceClose = ResourceTabRequest(
            sessionID: roomID,
            operation: .closeSession,
            skipArchive: true,
            expectedPaneIDs: ["%0", "%1"],
            workspaceSourceKey: sourceKey
        )
        #expect(try JSONDecoder().decode(ResourceTabRequest.self, from: JSONEncoder().encode(resourceClose)) == resourceClose)
        let legacyResourceJSON = #"{"sessionID":"\#(roomID.uuidString)","operation":{"closeSession":{}}}"#
        let decodedLegacyResource = try JSONDecoder().decode(ResourceTabRequest.self, from: Data(legacyResourceJSON.utf8))
        #expect(decodedLegacyResource.expectedPaneIDs == nil)
        #expect(decodedLegacyResource.workspaceSourceKey == nil)

        let closeTabWithSource = CloseTerminalTab(
            sessionName: "work",
            windowID: "@1",
            scope: .pane,
            paneID: "%0",
            expectedWorkspaceRoomID: roomID,
            workspaceSourceKey: sourceKey
        )
        #expect(try JSONDecoder().decode(CloseTerminalTab.self, from: JSONEncoder().encode(closeTabWithSource)) == closeTabWithSource)
    }
}
