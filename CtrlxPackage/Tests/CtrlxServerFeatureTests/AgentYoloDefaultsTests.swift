import ConcurrencyExtras
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct AgentYoloDefaultsTests {
    @Test("Yolo defaults start off, persist per plugin and tolerate old preferences")
    func persistence() {
        let preferences = PreferencesService.inMemory()
        withDependencies {
            $0[PreferencesService.self] = preferences
            $0[LoginItemService.self] = .previewValue
        } operation: {
            let settings = AppSettings()
            #expect(settings.yoloModeDefaultPluginIDs.isEmpty)
            settings.yoloModeDefaultPluginIDs.insert("codex")
            settings.yoloModeDefaultPluginIDs.insert("custom-agent")
            #expect(AppSettings().yoloModeDefaultPluginIDs == ["codex", "custom-agent"])
            settings.yoloModeDefaultPluginIDs.remove("codex")
            #expect(AppSettings().yoloModeDefaultPluginIDs == ["custom-agent"])
            preferences.setData(Data("invalid".utf8), AppSettings.Keys.yoloModeDefaultPluginIDs.rawValue)
            #expect(AppSettings().yoloModeDefaultPluginIDs.isEmpty)
        }
    }

    @Test("New hook and process sessions adopt their own default once", arguments: ["codex", "claude-code", "antigravity", "opencode", "pi", "traex", "omp", "custom-agent"], [false, true])
    func newSessions(pluginID: String, fromProcess: Bool) {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { $0 }
        } operation: {
            let settings = AppSettings()
            settings.yoloModeDefaultPluginIDs = [pluginID]
            let manager = manager(settings)
            let update = {
                if fromProcess {
                    manager.reconcileDetectedAgentSessions(self.detected(pluginID))
                } else {
                    manager.applyState(pluginID: pluginID, sessionID: "conversation", state: .working, tmuxPane: "%5", projectPath: nil)
                }
            }
            update()
            #expect(manager.isYoloModeEnabled(for: "%5"))
            manager.setYoloMode(enabled: false, for: "%5")
            update()
            #expect(!manager.isYoloModeEnabled(for: "%5"))
            manager.setYoloMode(enabled: true, for: "%5")
            settings.yoloModeDefaultPluginIDs.remove(pluginID)
            update()
            #expect(manager.isYoloModeEnabled(for: "%5"))
            #expect(manager.endAgentSession(forPane: "%5"))
            #expect(!manager.isYoloModeEnabled(for: "%5"))
            manager.reconcileDetectedAgentSessions(detected(pluginID, pid: "102"))
            #expect(!manager.isYoloModeEnabled(for: "%5"))
            settings.yoloModeDefaultPluginIDs.insert(pluginID)
            manager.reconcileDetectedAgentSessions(detected(pluginID, pid: "103"))
            #expect(manager.isYoloModeEnabled(for: "%5"))
            manager.reconcileDetectedAgentSessions(detected("another-agent", pid: "104"))
            #expect(!manager.isYoloModeEnabled(for: "%5"))
        }
    }

    @Test("Native conversation discovery and /new retain a running Agent's manual override", arguments: [false, true])
    func conversationChanges(manual: Bool) throws {
        let process = PluginIngressPeer.Process(processID: 101, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501, inspect: { _ in process }))
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in process.runtimeID }
        } operation: {
            let settings = AppSettings()
            settings.yoloModeDefaultPluginIDs = manual ? [] : ["codex"]
            let manager = manager(settings)
            manager.reconcileDetectedAgentSessions(detected("codex"))
            manager.setYoloMode(enabled: manual, for: "%5")
            for _ in 0..<2 {
                let binding = try #require(manager.currentAgentBinding(forPane: "%5"))
                let event = PluginEvent(pluginID: "codex", sessionID: UUID().uuidString, state: .working, tmuxPane: "%5", conversationStarted: true)
                #expect(manager.acceptCurrentEvent(event, binding: binding, peer: peer, nativeConversationID: event.sessionID) != nil)
                manager.applyState(pluginID: "codex", sessionID: event.sessionID, state: .working, tmuxPane: "%5", projectPath: nil)
                #expect(manager.isYoloModeEnabled(for: "%5") == manual)
                #expect(AgentApprovalRecovery().restored(binding)?.yolo == manual)
            }
        }
    }

    @Test("The first permission uses the default before dispatch and preserves plugin approval limits", arguments: [false, true], [false, true])
    func firstPermission(enabled: Bool, autoApprovable: Bool) async throws {
        let process = PluginIngressPeer.Process(processID: 101, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501, inspect: { _ in process }))
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in process.runtimeID }
        } operation: {
            let settings = AppSettings()
            settings.yoloModeDefaultPluginIDs = enabled ? ["codex"] : []
            let manager = manager(settings)
            manager.reconcileDetectedAgentSessions(detected("codex"))
            let binding = try #require(manager.currentAgentBinding(forPane: "%5"))
            let approvals = LockIsolated<[String]>([])
            let dispatcher = PluginEventDispatcher(
                onState: { plugin, session, state, pane, path, _ in
                    await manager.applyState(pluginID: plugin, sessionID: session, state: state, tmuxPane: pane, projectPath: path)
                },
                onAutoApprove: { _, _, requestID in
                    approvals.withValue { $0.append(requestID) }
                    return true
                },
                isYoloModeEnabled: { await manager.isYoloModeEnabled(for: $0) },
                withCurrentEvent: { event, _, recordSequence, operation in
                    guard await manager.acceptCurrentEvent(event, binding: binding, peer: peer, nativeConversationID: event.sessionID, recordSequence: recordSequence) != nil else { return false }
                    await operation()
                    return true
                }
            )
            let state = AgentState.awaitingPermission(.init(title: "Tool", description: "Request", isAutoApprovable: autoApprovable), requestID: "request")
            await dispatcher.dispatch(.init(pluginID: "codex", sessionID: UUID().uuidString, state: state, tmuxPane: "%5"), ingressPeer: peer)
            let approved = enabled && autoApprovable
            #expect(approvals.value == (approved ? ["request"] : []))
            #expect(manager.paneStates["%5"]?.agentSession?.state == (approved ? .working : state))
        }
    }

    private func manager(_ settings: AppSettings) -> MirrorWindowManager {
        let tmux = TmuxService()
        let manager = MirrorWindowManager(
            settings: settings, tmuxService: tmux,
            paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
            editorSessionManager: EditorSessionManager()
        )
        manager.setPaneStatesForPreview([.init(
            paneId: "%5", sessionName: "work", tmuxWindowId: "@1",
            workspaceIdentity: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        )])
        return manager
    }

    private func detected(_ pluginID: String, pid: String = "101") -> [String: TmuxService.DetectedAgentPane] {
        ["%5": .init(path: "/fixture", pluginID: pluginID, processIDs: [pid])]
    }
}
