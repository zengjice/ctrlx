import Foundation
import Testing
@testable import CtrlxNetworking

@Suite("Agent Session Control Plane Wire Protocol")
struct AgentSessionControlWireTests {
    private let workspacePane = WorkspacePaneIdentity(
        serverID: "1:1",
        sessionID: UUID(),
        windowID: UUID(),
        paneID: UUID()
    )

    @Test("SetWindowName, SyncAgentSessionTitle, and AgentSessionRenameFeedback round-trip with legacy compatibility")
    func renameAndSyncWireCompatibility() throws {
        let target = AgentSessionControlTarget(
            workspacePane: workspacePane,
            pluginID: "codex",
            runtimeID: "100:200",
            conversationID: "thr-123"
        )
        let rename = SetWindowName(windowId: "@1", name: "API Refactor", expectedAgentTarget: target)
        #expect(rename.commandType.usesFileRequestQueue)
        #expect(rename.commandType.requiresResponse)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let decodedRename = try decoder.decode(CommandType.self, from: encoder.encode(rename.commandType))
        #expect(decodedRename == .setWindowName(rename))

        // Legacy Viewer omits expectedAgentTarget -> decodes cleanly as nil.
        let legacyRename = try decoder.decode(
            SetWindowName.self,
            from: Data(#"{"windowId":"@1","name":"Legacy Tab"}"#.utf8)
        )
        #expect(legacyRename.expectedAgentTarget == nil)

        let sync = SyncAgentSessionTitle(windowId: "@1", expectedTitle: "API Refactor", target: target)
        #expect(sync.commandType.usesFileRequestQueue)
        #expect(sync.commandType.requiresResponse)
        let decodedSync = try decoder.decode(CommandType.self, from: encoder.encode(sync.commandType))
        #expect(decodedSync == .syncAgentSessionTitle(sync))

        let outcomes: [AgentSessionRenameFeedback.Outcome] = [
            .applied, .sent, .unsupported, .notSent, .deferred, .rejected, .uncertain,
        ]
        for outcome in outcomes {
            let feedback = AgentSessionRenameFeedback(outcome: outcome, message: "msg-\(outcome.rawValue)", canRetry: outcome == .deferred)
            let response = CommandResponseMessage(commandId: UUID(), success: true, agentSessionRenameFeedback: feedback)
            let decoded = try decoder.decode(CommandResponseMessage.self, from: encoder.encode(response))
            #expect(decoded.agentSessionRenameFeedback == feedback)
        }
    }

    @Test("SessionStateMessage protocol version and PaneState.agentControlTarget preserve legacy decoding and withPairId")
    func sessionStateAndPaneTarget() throws {
        let target = AgentSessionControlTarget(
            workspacePane: workspacePane,
            pluginID: "codex",
            runtimeID: "100:200",
            conversationID: "thr-pre-turn-1"
        )
        let pane = PaneState(
            paneId: "%1",
            sessionName: "work",
            tmuxWindowId: "@1",
            agentSession: .init(paneId: "%1", pluginID: "codex"),
            agentControlTarget: target,
            claudeSessionID: nil,
            workspaceIdentity: workspacePane
        )
        let state = SessionStateMessage(
            pairId: "pair-1",
            paneStates: ["%1": pane],
            agentControlProtocolVersion: AgentControlWire.protocolVersion
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(state)
        let decoded = try decoder.decode(SessionStateMessage.self, from: data)
        #expect(decoded.agentControlProtocolVersion == AgentControlWire.protocolVersion)
        #expect(decoded.withPairId("pair-2").agentControlProtocolVersion == AgentControlWire.protocolVersion)
        #expect(decoded.paneStates["%1"]?.agentControlTarget == target)
        #expect(decoded.paneStates["%1"]?.claudeSessionID == nil)

        // Legacy Host payload omits agentControlProtocolVersion.
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "agentControlProtocolVersion")
        let legacy = try decoder.decode(SessionStateMessage.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(legacy.agentControlProtocolVersion == nil)
    }

    @Test("AgentModelSnapshot, AgentModelControls, ManageAgentChat, and ManageOrbieChat preserve additive control fields")
    func modelAndChatWireFields() throws {
        let snapshot = AgentModelSnapshot(
            runtimeID: "100:200",
            models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium")],
            selection: .init(model: "gpt-5.4", effort: "medium"),
            unavailableReason: nil,
            conversationID: "thr-A",
            controlTransport: .nativeControl,
            allowsSwitchWhileWorking: true
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let decodedSnap = try decoder.decode(AgentModelSnapshot.self, from: encoder.encode(snapshot))
        #expect(decodedSnap == snapshot)

        // Legacy snapshot omits new fields.
        let legacySnap = try decoder.decode(
            AgentModelSnapshot.self,
            from: Data(#"{"runtimeID":"100:200","models":[]}"#.utf8)
        )
        #expect(legacySnap.conversationID == nil)
        #expect(legacySnap.controlTransport == nil)
        #expect(legacySnap.allowsSwitchWhileWorking == nil)

        let controls = AgentModelControls(
            workspacePane: workspacePane,
            runtimeID: "100:200",
            selection: .init(model: "gpt-5.4", effort: "high"),
            expectedSelection: .init(model: "gpt-5.4", effort: "medium"),
            expectedConversationID: "thr-A"
        )
        let decodedControls = try decoder.decode(AgentModelControls.self, from: encoder.encode(controls))
        #expect(decodedControls.expectedConversationID == "thr-A")

        let agentChat = ManageAgentChat(
            .models(refresh: false, selection: controls.selection, expectedSelection: controls.expectedSelection, runtimeID: "100:200"),
            target: .init(workspacePane: workspacePane, pluginID: "codex", conversationID: nil),
            expectedModelConversationID: "thr-A"
        )
        let decodedAgentChat = try decoder.decode(ManageAgentChat.self, from: encoder.encode(agentChat))
        #expect(decodedAgentChat.expectedModelConversationID == "thr-A")

        let orbieChat = ManageOrbieChat(
            .models(conversationID: "orbiter-1", refresh: false, selection: controls.selection, expectedSelection: controls.expectedSelection, runtimeID: "100:200"),
            expectedModelConversationID: "thr-A"
        )
        let decodedOrbieChat = try decoder.decode(ManageOrbieChat.self, from: encoder.encode(orbieChat))
        #expect(decodedOrbieChat.expectedModelConversationID == "thr-A")
    }
}
