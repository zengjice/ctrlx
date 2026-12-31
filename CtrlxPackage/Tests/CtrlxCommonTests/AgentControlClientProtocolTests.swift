import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
@Suite("Agent Control Client Protocol & Endpoints")
struct AgentControlClientProtocolTests {
    private let workspacePane = WorkspacePaneIdentity(
        serverID: "1:1",
        sessionID: UUID(),
        windowID: UUID(),
        paneID: UUID()
    )

    private func makeInstance(hostID: UUID, conversationID: String = "", readiness: AgentWorkflowReadiness = .busy) -> AgentWorkflowInstance {
        AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "42:100",
            workspacePane: workspacePane,
            paneID: "%1",
            conversationID: conversationID,
            displayName: "Codex",
            workingDirectory: "/repo",
            capabilities: nil,
            readiness: readiness
        )
    }

    @Test("Agent Chat, Orbie negotiated, and Orbie legacy endpoints encode expectedModelConversationID even when instance conversationID is empty")
    func endpointModelTargetEncodingAcrossAllThreePaths() async throws {
        let hostID = UUID()
        let creationID = UUID()
        let instance = makeInstance(hostID: hostID, conversationID: "")
        let snapshot = AgentModelSnapshot(
            runtimeID: "42:100",
            models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium")],
            selection: .init(model: "gpt-5.4", effort: "high"),
            unavailableReason: nil,
            conversationID: "thr-A",
            controlTransport: .nativeControl,
            allowsSwitchWhileWorking: true
        )
        let controls = AgentModelControls(
            workspacePane: workspacePane,
            runtimeID: "42:100",
            selection: .init(model: "gpt-5.4", effort: "high"),
            expectedSelection: .init(model: "gpt-5.4", effort: "medium"),
            expectedConversationID: "thr-A"
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // 1. Agent Chat endpoint
        var capturedAgentData: Data?
        let agentEndpoint = AgentChatEndpoint(
            id: "local",
            title: "Codex",
            target: .init(workspacePane: workspacePane, pluginID: "codex", conversationID: nil),
            connected: { true },
            supported: { true }
        ) { request in
            capturedAgentData = try encoder.encode(request)
            var response = AgentChatResponse(hostID: hostID)
            response.models = snapshot
            return response
        }
        let agentAdapter = ChatSessionAdapter.agentChat(
            endpoint: agentEndpoint,
            artifactReader: AgentChatArtifactReader(),
            fileSource: nil,
            openTerminal: { }
        )
        _ = try await agentAdapter.models(controls, instance, hostID, nil)
        let decodedAgent = try decoder.decode(ManageAgentChat.self, from: #require(capturedAgentData))
        #expect(decodedAgent.expectedModelConversationID == "thr-A")
        #expect(decodedAgent.expectedInstance?.conversationID == "")

        // 2. Orbie negotiated (.writeControls) endpoint
        var capturedOrbieNegotiated: Data?
        let negotiation = OrbieChatNegotiation()
        var capSnap = OrbieChatSnapshot(hostID: hostID)
        capSnap.sharedChatVersion = AgentChatWire.version
        capSnap.capabilities = [.readOnlyHistory, .writeControls]
        negotiation.record(snapshot: capSnap, generation: nil)

        let negotiatedEndpoint = OrbieChatEndpoint(
            id: "local",
            name: "Host",
            connected: { true },
            supported: { true }
        ) { request in
            capturedOrbieNegotiated = try encoder.encode(request)
            var response = OrbieChatResponse(hostID: hostID)
            response.models = snapshot
            return response
        }
        let negotiatedAdapter = ChatSessionAdapter.orbieChat(
            endpoint: negotiatedEndpoint,
            conversationID: "orbiter-role-1",
            expectedHostID: hostID,
            expectedCreationID: creationID,
            title: "Orbiter",
            modelSwitchHostID: "local",
            negotiation: negotiation,
            loadArtifact: { _, _, _, _ in Data() }
        )
        _ = try await negotiatedAdapter.models(controls, instance, hostID, creationID)
        let decodedNeg = try decoder.decode(ManageOrbieChat.self, from: #require(capturedOrbieNegotiated))
        #expect(decodedNeg.expectedModelConversationID == "thr-A")
        #expect(decodedNeg.expectedInstance?.conversationID == "")
        if case let .chat(roleID, .models(_, _, _, _)) = decodedNeg.operation {
            #expect(roleID == "orbiter-role-1")
        } else {
            Issue.record("Expected negotiated .chat(.models) operation")
        }

        // 3. Orbie legacy (without .writeControls) endpoint
        var capturedOrbieLegacy: Data?
        let legacyNegotiation = OrbieChatNegotiation()
        let legacyEndpoint = OrbieChatEndpoint(
            id: "local",
            name: "Host",
            connected: { true },
            supported: { true }
        ) { request in
            capturedOrbieLegacy = try encoder.encode(request)
            var response = OrbieChatResponse(hostID: hostID)
            response.models = snapshot
            return response
        }
        let legacyAdapter = ChatSessionAdapter.orbieChat(
            endpoint: legacyEndpoint,
            conversationID: OrbieChatWire.mainConversation,
            expectedHostID: hostID,
            expectedCreationID: creationID,
            title: "Orbie",
            modelSwitchHostID: "local",
            negotiation: legacyNegotiation,
            loadArtifact: { _, _, _, _ in Data() }
        )
        _ = try await legacyAdapter.models(controls, instance, hostID, creationID)
        let decodedLegacy = try decoder.decode(ManageOrbieChat.self, from: #require(capturedOrbieLegacy))
        #expect(decodedLegacy.expectedModelConversationID == "thr-A")
        #expect(decodedLegacy.expectedInstance?.conversationID == "")
        if case let .models(roleID, _, _, _, _) = decodedLegacy.operation {
            #expect(roleID == OrbieChatWire.mainConversation)
        } else {
            Issue.record("Expected legacy .models operation")
        }
    }

    @Test("ChatPageSnapshot maps supportsWorkingModelSwitch for Agent Chat, negotiated Orbie, and legacy Orbie")
    func chatPageSnapshotWorkingModelSwitchMapping() {
        let hostID = UUID()
        let busyInstance = makeInstance(hostID: hostID, conversationID: "thr-A", readiness: .busy)

        var agentSnap = AgentChatSnapshot(hostID: hostID, instance: busyInstance)
        agentSnap.supportsWorkingModelSwitch = true
        let agentPage = ChatPageSnapshot.from(agent: agentSnap, title: "Codex")
        #expect(agentPage.supportsWorkingModelSwitch == true)

        // Negotiated Orbie (.native branch)
        var negotiatedOrbie = OrbieChatSnapshot(hostID: hostID)
        negotiatedOrbie.sharedChatVersion = AgentChatWire.version
        negotiatedOrbie.historySource = .native
        negotiatedOrbie.chat = agentSnap
        let negotiatedPage = ChatPageSnapshot.from(orbie: negotiatedOrbie, requested: "orbie")
        #expect(negotiatedPage.supportsWorkingModelSwitch == true)

        // Saved/legacy Orbie branch
        var legacyOrbie = OrbieChatSnapshot(hostID: hostID)
        legacyOrbie.instance = busyInstance
        legacyOrbie.supportsWorkingModelSwitch = true
        let legacyPage = ChatPageSnapshot.from(orbie: legacyOrbie, requested: "orbie")
        #expect(legacyPage.supportsWorkingModelSwitch == true)

        // Disabled when flag is absent or awaiting human
        var awaitingInstance = busyInstance
        awaitingInstance.readiness = .awaitingHuman
        let awaitingAgent = AgentChatSnapshot(hostID: hostID, instance: awaitingInstance)
        let awaitingPage = ChatPageSnapshot.from(agent: awaitingAgent, title: "Codex")
        #expect(awaitingPage.supportsWorkingModelSwitch == false)
    }

    @Test("ViewerWorkspaceInputState tracks agentControlProtocolVersion and gates old Hosts")
    func workspaceInputProtocolVersionGating() {
        var state = ViewerWorkspaceInputState()
        let pane = PaneState(paneId: "%1", sessionName: "work", tmuxWindowId: "@1", workspaceIdentity: workspacePane)

        // Old Host (nil version) -> supportsGuardedAgentControl == false
        state.update(SessionStateMessage(
            pairId: "pair",
            paneStates: ["%1": pane],
            workspaceIdentity: .init(hostID: UUID(), serverID: workspacePane.serverID),
            supportsWorkspaceInputIdentity: true
        ))
        #expect(state.agentControlProtocolVersion == 0)
        #expect(!state.supportsGuardedAgentControl)

        // v2 Host -> supportsGuardedAgentControl == true
        state.update(SessionStateMessage(
            pairId: "pair",
            paneStates: ["%1": pane],
            agentControlProtocolVersion: AgentControlWire.protocolVersion,
            workspaceIdentity: .init(hostID: UUID(), serverID: workspacePane.serverID),
            supportsWorkspaceInputIdentity: true
        ))
        #expect(state.agentControlProtocolVersion == AgentControlWire.protocolVersion)
        #expect(state.supportsGuardedAgentControl)

        // Disconnect / invalidate resets protocol version
        state.invalidate()
        #expect(state.agentControlProtocolVersion == 0)
        #expect(!state.supportsGuardedAgentControl)
    }

    @Test("AgentSessionRenameNotice offers Retry Sync only when canRetry is true and original target exists")
    func renameNoticeRetryGating() {
        let target = AgentSessionControlTarget(
            workspacePane: workspacePane,
            pluginID: "codex",
            runtimeID: "42:100",
            conversationID: "thr-A"
        )
        #expect(AgentSessionRenameNotice.make(
            feedback: .init(outcome: .applied, message: nil, canRetry: false),
            windowID: "@1", expectedTitle: "New", target: target
        ) == nil)
        #expect(AgentSessionRenameNotice.make(
            feedback: .init(outcome: .sent, message: nil, canRetry: false),
            windowID: "@1", expectedTitle: "New", target: target
        ) == nil)

        let retryable = AgentSessionRenameNotice.make(
            feedback: .init(outcome: .deferred, message: "Busy", canRetry: true),
            windowID: "@1", expectedTitle: "New", target: target
        )
        #expect(retryable?.retryRequest == SyncAgentSessionTitle(windowId: "@1", expectedTitle: "New", target: target))

        // Without original captured target, NEVER expose a retry button.
        let noTarget = AgentSessionRenameNotice.make(
            feedback: .init(outcome: .deferred, message: "Busy", canRetry: true),
            windowID: "@1", expectedTitle: "New", target: nil
        )
        #expect(noTarget?.retryRequest == nil)

        // Uncertain writes are never auto-retryable via SyncAgentSessionTitle.
        let uncertain = AgentSessionRenameNotice.make(
            feedback: .init(outcome: .uncertain, message: "Check title", canRetry: false),
            windowID: "@1", expectedTitle: "New", target: target
        )
        #expect(uncertain?.retryRequest == nil)
        #expect(uncertain?.outcome == .uncertain)
    }
}
