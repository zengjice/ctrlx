#if os(macOS)
    import CtrlxNetworking
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import Foundation

    /// Builds the Host→Viewer pane snapshot without refreshing tmux or mutating
    /// either observable Host model. Topology refresh and UI publication belong
    /// to the existing discovery paths; a Viewer read must stay a read.
    @MainActor
    package enum HostRoomStateSnapshot {
        package static func orbieChatTargets(orbie: OrbieRecord?, orbiters: [OrbiterRecord]) -> [OrbieChatTarget] {
            var targets: [OrbieChatTarget] = []
            if let agentID = orbie?.target?.agentID {
                targets.append(.init(agentID: agentID, conversationID: OrbieChatWire.mainConversation))
            }
            for record in orbiters {
                if let agentID = record.agentID, !targets.contains(where: { $0.agentID == agentID }) {
                    targets.append(.init(agentID: agentID, conversationID: record.vocabularyBotID.map { OrbiterBot(id: $0).conversationID } ?? record.id))
                }
            }
            return targets
        }

        package static func isAuthoritative(_ panes: [String: PaneState], tmux: TmuxService?) -> Bool {
            guard let tmux, tmux.hasAuthoritativePaneSnapshot, panes.count == tmux.panes.count else { return false }
            return tmux.panes.allSatisfy { pane in
                pane.workspaceIdentity != nil && panes[pane.paneId]?.workspaceIdentity == pane.workspaceIdentity
            }
        }

        package nonisolated static func workspaceIdentity(hostID: UUID?, panes: [String: PaneState]) -> WorkspaceIdentityScope? {
            guard let hostID else { return nil }
            let servers = Set(panes.values.compactMap { $0.workspaceIdentity?.serverID })
            guard servers.count <= 1 else { return nil }
            if servers.isEmpty && !panes.isEmpty {
                return nil
            }
            return .init(hostID: hostID, serverID: servers.first)
        }

        package struct WindowSnapshot: Sendable {
            package let paneStates: [String: PaneState]
            package let authoritativePanes: Bool
            package let unreadCompletedWorkflows: [AgentWorkflowCompletedAlert]
            package let unreadCompletedWorkflowWatermark: UInt64?
        }

        package static func capture(
            windowManager: MirrorWindowManager,
            editorManager: EditorSessionManager,
            recovery: WorkspaceRecoveryController? = nil,
            tmux: TmuxService? = nil
        ) -> WindowSnapshot {
            let paneStates = make(
                windowManager: windowManager,
                editorManager: editorManager,
                recovery: recovery
            )
            let authoritativePanes = isAuthoritative(paneStates, tmux: tmux)
            return WindowSnapshot(
                paneStates: paneStates,
                authoritativePanes: authoritativePanes,
                unreadCompletedWorkflows: windowManager.unreadCompletedWorkflows,
                unreadCompletedWorkflowWatermark: windowManager.unreadCompletedWorkflowWatermark
            )
        }

        package static func make(
            windowManager: MirrorWindowManager,
            editorManager: EditorSessionManager,
            recovery: WorkspaceRecoveryController? = nil
        ) -> [String: PaneState] {
            var paneStates = windowManager.paneStates.filter { !$0.value.sessionName.isEmpty }
            for (paneId, var state) in paneStates {
                state.editorSession = editorManager.editorSessionInfo(for: paneId)
                state.workspaceRecovery = recovery?.recoveryState(for: state)
                state.workflow = windowManager.workflowStatus(for: state)
                state.handoff = windowManager.handoffStatus(for: state)
                if
                    let paneUUID = state.workspaceIdentity?.paneID,
                    let latestPaneInteractionMs = windowManager.lastPaneInteractionMs(forPaneUUID: paneUUID),
                    latestPaneInteractionMs > (state.lastPaneInteractionAtMs ?? .min) {
                    state.lastPaneInteractionAtMs = latestPaneInteractionMs
                }
                if windowManager.currentAgentBinding(forPane: paneId) != nil {
                    state.agentControlTarget = windowManager.liveAgentControlTarget(forPane: paneId)
                }
                paneStates[paneId] = state
            }
            return paneStates
        }
    }
#endif
