import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies

extension AppCoordinator {
    package func agentID(forPane paneID: String?) -> AgentID? {
        guard
            let hostID = workspaceRecovery?.hostID, let paneID,
            let pane = windowManager.paneStates[paneID]?.workspaceIdentity else { return nil }
        return .init(hostID: hostID, paneID: pane.paneID)
    }

    package var currentPluginEventIsValid: Bool {
        guard let context = AgentEventContext.current else { return true }
        @Dependency(AgentSessionIdentityClient.self) var identities
        return context.matches(windowManager.paneStates[context.binding.paneID], runtimeID: identities.runtimeID)
    }

    package func withCurrentPluginEvent(
        _ event: PluginEvent,
        peer: PluginIngressPeer?,
        recordSequence: Bool = true,
        operation: @escaping @Sendable () async -> Void
    ) async -> Bool {
        guard let peer, let paneID = event.tmuxPane, let registry = pluginRegistry else { return false }
        guard windowManager.paneStates[paneID] != nil else { return false }
        let previous = windowManager.currentAgentBinding(forPane: paneID)
        if
            previous?.pluginID != event.pluginID || previous.flatMap({ binding in
                Int32(binding.processID).map { peer.contains(processID: $0, runtimeID: binding.runtimeID) }
            }) != true {
            await windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: registry.processNamesByPlugin,
                refreshSnapshot: event.conversationStarted == true || event.workflow?.kind == .submitted
            )
        }
        guard
            let binding = windowManager.currentAgentBinding(forPane: paneID),
            binding.pluginID == event.pluginID, let pid = Int32(binding.processID),
            peer.contains(processID: pid, runtimeID: binding.runtimeID) else { return false }
        @Dependency(AgentSessionIdentityClient.self) var identities
        var nativeConversationID: String?
        let currentPaneConversation = windowManager.paneStates[paneID]?.claudeSessionID
        if CodexProcessSessionReader.supports(pluginID: event.pluginID), currentPaneConversation != event.sessionID {
            nativeConversationID = await identities.codexSessionID(binding.processID, binding.runtimeID)
        }
        if event.pluginID == "antigravity", currentPaneConversation != event.sessionID {
            // R3: Read-only prechecks (recordSequence == false) must never establish
            // or switch a pane's conversation binding.
            guard recordSequence else { return false }
            @Dependency(AntigravityProcessSessionClient.self) var antigravity
            let presence = await antigravity.livePresence(binding.processID, binding.runtimeID)
            let refreshedConversation = windowManager.paneStates[paneID]?.claudeSessionID
            if refreshedConversation != event.sessionID {
                switch presence {
                case let .verified(liveID, _):
                    // R3: Check ownership conflict without setting nativeConversationID,
                    // so ordinary events cannot bypass start/submit switch semantics.
                    guard liveID.caseInsensitiveCompare(event.sessionID) == .orderedSame else { return false }
                case .unknown,
                     .absent:
                    // R1 & R3: Without verified top-level presence ownership, neither
                    // SessionStart nor ordinary events may claim an unbound pane or switch.
                    // Only an explicit USER_EXPLICIT submission (.submitted) may proceed.
                    guard event.workflow?.kind == .submitted else { return false }
                case .unavailable:
                    break
                }
            }
        }
        guard
            let context = windowManager.acceptCurrentEvent(
                event,
                binding: binding,
                peer: peer,
                nativeConversationID: nativeConversationID,
                recordSequence: recordSequence
            ) else { return false }
        if recordSequence {
            windowManager.recordNativeApprovalCompletion(event, context: context)
            windowManager.recordLocalRound(event, runtimeID: binding.runtimeID)
        }
        await AgentEventContext.$current.withValue(context) { await operation() }
        return true
    }

    package func capturePluginEventOrigin(pluginID: String, paneID: String) -> PluginEventOrigin? {
        guard
            let binding = windowManager.recordedAgentBinding(forPane: paneID), binding.pluginID == pluginID,
            let conversationID = windowManager.paneStates[paneID]?.claudeSessionID else { return nil }
        return .init(pluginID: pluginID, paneID: paneID, workspacePane: binding.workspacePane, conversationID: conversationID, processID: binding.processID, runtimeID: binding.runtimeID)
    }

    package func captureObservedPluginPeer(_ origin: PluginEventOrigin) -> PluginIngressPeer? {
        guard
            let current = capturePluginEventOrigin(pluginID: origin.pluginID, paneID: origin.paneID),
            current.workspacePane.isSamePane(as: origin.workspacePane), current.conversationID == origin.conversationID,
            current.processID == origin.processID, current.runtimeID == origin.runtimeID,
            let pid = Int32(origin.processID) else { return nil }
        @Dependency(PluginIngressPeerClient.self) var peers
        guard let peer = peers.captureProcess(pid), peer.contains(processID: pid, runtimeID: origin.runtimeID) else { return nil }
        return peer
    }

    package func capturePluginProcessInvocation(_ origin: PluginEventOrigin) async -> AgentResumeInvocation? {
        guard captureObservedPluginPeer(origin) != nil else { return nil }
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        guard
            let invocation = try? await processes.invocation(origin.processID, origin.runtimeID),
            captureObservedPluginPeer(origin) != nil else { return nil }
        return invocation
    }

    package func acceptsSessionEnd(_ context: AgentSessionEndContext, peer: PluginIngressPeer?) async -> Bool {
        @Dependency(AgentSessionIdentityClient.self) var identities
        guard let registry = pluginRegistry, context.matches(windowManager.paneStates[context.pane.paneId]) else { return false }
        guard
            let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: registry.processNamesByPlugin, refreshSnapshot: true),
            context.accepts(detected: detected[context.pane.paneId], peer: peer, runtimeID: identities.runtimeID) else { return false }
        return context.matches(windowManager.paneStates[context.pane.paneId])
    }

    package func captureAgentBinding(paneID: String, detected: TmuxService.DetectedAgentPane) async throws -> (binding: AgentProcessBinding, info: PaneInfo) {
        @Dependency(AgentSessionIdentityClient.self) var identities
        guard
            detected.processIDs.count == 1, let pid = detected.processIDs.first,
            let runtime = identities.runtimeID(pid) else {
            throw AgentForkError("Cannot verify the Agent's current process.")
        }
        let captured = try await tmuxService.captureWorkspacePane(target: paneID)
        guard
            let binding = AgentProcessBinding(paneID: paneID, workspacePane: captured.identity, detected: detected, runtimeID: identities.runtimeID),
            binding.runtimeID == runtime else {
            throw AgentForkError("The Agent process changed.")
        }
        return (binding, captured.info)
    }
}
