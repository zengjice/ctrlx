import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct AgentApprovalRecoveryTests {
    let workspace = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())

    func binding(pid: String = "101", runtime: String = "born-1", workspace: WorkspacePaneIdentity? = nil) throws -> AgentProcessBinding {
        try #require(AgentProcessBinding(
            paneID: "%5",
            workspacePane: workspace ?? self.workspace,
            detected: .init(path: "/fixture", pluginID: "codex", processIDs: [pid]),
            runtimeID: { _ in runtime }
        ))
    }

    func request(id: String = UUID().uuidString, command: String = "echo ok", bridgeBirth: UInt64 = 200, toolID: String? = "tool-1") throws -> NativePermissionRequest {
        let process = PluginIngressPeer.Process(processID: 102, parentProcessID: 101, userID: 501, startSeconds: bridgeBirth, startMicroseconds: 0)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 102, userID: 501, inspect: { $0 == 102 ? process : nil }))
        var object: [String: Any] = ["hook_event_name": "PermissionRequest", "session_id": "c", "turn_id": "turn-1", "cwd": "/fixture", "tool_name": "Bash", "tool_input": ["command": command]]
        if let toolID {
            object["tool_use_id"] = toolID
        }
        let payload = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
        return try #require(NativePermissionRequest(.init(pluginID: "codex", context: ["TMUX_PANE": "%5", "CTRLX_NATIVE_PERMISSION": "1", "CTRLX_PERMISSION_REQUEST_ID": id], payload: payload), peer: peer))
    }

    @Test("Restart reattaches only the same waiting hook and exact payload")
    func restart() throws {
        try withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let owner = try binding()
            let permission = try request()
            let first = AgentApprovalRecovery()
            #expect(first.decide(permission, binding: owner, conversationID: "c", enabled: true, yolo: true))
            let restarted = AgentApprovalRecovery()
            #expect(restarted.restored(owner)?.yolo == true)
            #expect(restarted.decide(permission, binding: owner, conversationID: "c", enabled: true, yolo: true))
            #expect(restarted.restored(owner)?.requests.count == 1)
            #expect(try !restarted.decide(request(id: permission.id, command: "different"), binding: owner, conversationID: "c", enabled: true, yolo: true))
            #expect(try !restarted.decide(request(id: permission.id, bridgeBirth: 201), binding: owner, conversationID: "c", enabled: true, yolo: true))
            #expect(!restarted.decide(permission, binding: owner, conversationID: "other", enabled: true, yolo: true))
            #expect(!restarted.decide(permission, binding: owner, conversationID: "c", enabled: false, yolo: false))
            #expect(try restarted.restored(binding(runtime: "born-2")) == nil)
            #expect(try restarted.restored(binding(pid: "103")) == nil)
        }
    }

    @Test("Fallthrough and completed approvals cannot become a later automatic allow")
    func completionAndPolicy() throws {
        try withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let store = AgentApprovalRecovery()
            let owner = try binding()
            let manual = try request(toolID: "manual-tool")
            #expect(!store.decide(manual, binding: owner, conversationID: "c", enabled: false, yolo: true))
            #expect(store.restored(owner)?.yolo == true)
            #expect(!store.decide(manual, binding: owner, conversationID: "c", enabled: true, yolo: true))
            let automatic = try request()
            #expect(store.decide(automatic, binding: owner, conversationID: "c", enabled: true, yolo: true))
            store.complete(binding: owner, conversationID: "c", toolID: "unrelated")
            #expect(store.restored(owner)?.requests.last?.completedAt == nil)
            store.complete(binding: owner, conversationID: "c", toolID: "tool-1")
            #expect(store.restored(owner)?.requests.last?.completedAt != nil)
            #expect(!store.decide(automatic, binding: owner, conversationID: "c", enabled: true, yolo: true))
            store.remove(owner)
            #expect(AgentApprovalRecovery().restored(owner) == nil)
        }
    }

    @Test("Identical calls without native IDs remain ambiguous until the turn ends")
    func ambiguousResults() throws {
        try withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let store = AgentApprovalRecovery()
            let owner = try binding()
            let first = try request(toolID: nil)
            let second = try request(toolID: nil)
            #expect(store.decide(first, binding: owner, conversationID: "c", enabled: true, yolo: true))
            #expect(store.decide(second, binding: owner, conversationID: "c", enabled: true, yolo: true))
            store.complete(binding: owner, conversationID: "c", toolFingerprint: first.toolFingerprint)
            #expect(store.restored(owner)?.requests.allSatisfy { $0.completedAt == nil } == true)
            store.retireOtherConversations(binding: owner, keeping: "next")
            #expect(store.restored(owner)?.requests.allSatisfy { $0.resolution == "conversation-changed" } == true)
            #expect(!store.decide(first, binding: owner, conversationID: "c", enabled: true, yolo: true))
        }
    }

    @Test("Yolo overrides and native recovery forms survive Host restart but reject terminal input", arguments: [false, true])
    func managerRecovery(manual: Bool) throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "born-1" }
        } operation: {
            let owner = try binding()
            let store = AgentApprovalRecovery()
            #expect(try store.decide(request(), binding: owner, conversationID: "c", enabled: false, yolo: manual) == false)
            let settings = AppSettings()
            settings.yoloModeDefaultPluginIDs = manual ? [] : ["codex"]
            let tmux = TmuxService()
            let manager = MirrorWindowManager(settings: settings, tmuxService: tmux, paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()), editorSessionManager: EditorSessionManager())
            manager.setPaneStatesForPreview([.init(paneId: "%5", workspaceIdentity: workspace)])
            manager.reconcileDetectedAgentSessions(["%5": .init(path: "/fixture", pluginID: "codex", processIDs: ["101"])])
            #expect(manager.isYoloModeEnabled(for: "%5") == manual)
            let pane = try #require(manager.paneStates["%5"])
            let form = try #require(pane.agentSession?.state.openForm)
            if case let .permission(request) = form.request {
                #expect(request.requiresNativeApproval == true)
            } else {
                Issue.record("Expected native approval notice")
            }
            #expect(throws: (any Error).self) { try PluginResponseContext(pluginID: "codex", pane: pane, requestID: form.requestID) }
            var discovered = pane
            discovered.claudeSessionID = "c"
            manager.setPaneStatesForPreview([discovered])
            #expect(!manager.reconcileRecoveredApproval(forPane: "%5"))
            #expect(manager.paneStates["%5"]?.agentSession?.state.openForm != nil)
            discovered.claudeSessionID = "next-conversation"
            manager.setPaneStatesForPreview([discovered])
            #expect(manager.reconcileRecoveredApproval(forPane: "%5"))
            #expect(manager.paneStates["%5"]?.agentSession?.state == .idle)
            #expect(manager.isYoloModeEnabled(for: "%5") == manual)
            #expect(AgentApprovalRecovery().restored(owner)?.requests.last?.resolution == "conversation-changed")
        }
    }

    @Test("Automatic decisions recheck both live process instances after the ingress actor hop")
    func liveDecision() throws {
        let permission = try request()
        let liveBridge = LockIsolated(true)
        let liveAgent = LockIsolated(true)
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = {
                if $0 == "102" {
                    return liveBridge.value ? permission.bridgeRuntimeID : nil
                }
                return liveAgent.value ? "born-1" : "born-2"
            }
        } operation: {
            let tmux = TmuxService()
            let manager = MirrorWindowManager(settings: AppSettings(), tmuxService: tmux, paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()), editorSessionManager: EditorSessionManager())
            manager.setPaneStatesForPreview([.init(paneId: "%5", workspaceIdentity: workspace)])
            manager.reconcileDetectedAgentSessions(["%5": .init(path: "/fixture", pluginID: "codex", processIDs: ["101"])])
            manager.applyState(pluginID: "codex", sessionID: "c", state: .working, tmuxPane: "%5", projectPath: nil)
            manager.setYoloMode(enabled: true, for: "%5")
            let owner = try #require(manager.currentAgentBinding(forPane: "%5"))
            let event = PluginEvent(pluginID: "codex", sessionID: "c", state: .awaitingPermission(.init(title: "Bash", description: "echo", isAutoApprovable: true), requestID: permission.id), tmuxPane: "%5")
            AgentEventContext.$current.withValue(.init(binding: owner, conversationID: "c")) {
                #expect(manager.nativePermissionDecision(event, request: permission, eligible: true))
                liveBridge.setValue(false)
                #expect(!manager.nativePermissionDecision(event, request: permission, eligible: true))
                liveBridge.setValue(true)
                liveAgent.setValue(false)
                #expect(!manager.nativePermissionDecision(event, request: permission, eligible: true))
            }
        }
    }
}
