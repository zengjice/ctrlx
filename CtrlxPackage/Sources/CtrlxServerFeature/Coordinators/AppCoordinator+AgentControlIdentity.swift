import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

struct ResolvedAgentControlIdentity: Sendable {
    let binding: AgentProcessBinding
    let info: PaneInfo
    let identityState: AgentConversationIdentityState
    let supportsWorkingModelSwitch: Bool
    let supportsNativeRename: Bool
    let isNativeBindingAuthoritative: Bool
}

extension AgentSessionRenameFeedback {
    /// Legacy single-string warning for older Viewers that only inspect `agentSessionRenameWarning`.
    var legacyWarning: String? {
        switch outcome {
        case .applied,
             .sent:
            return nil
        case .unsupported,
             .notSent,
             .deferred,
             .rejected,
             .uncertain:
            guard let message, !message.isEmpty else { return nil }
            return message.hasPrefix("Tab renamed.") ? message : "Tab renamed. \(message)"
        }
    }
}

extension AppCoordinator {
    func nativeControlIdentity(pluginID: String, paneID: String, processID: String, runtimeID: String) -> AgentNativeControlIdentity? {
        guard
            let pid = Int32(processID),
            let provider = pluginRegistry?.core(pluginID) as? any AgentNativeControlIdentityProviding else {
            return nil
        }
        return provider.nativeControlIdentity(paneID: paneID, processID: pid, runtimeID: runtimeID)
    }

    func resolveAgentControlIdentity(paneID: String, detected: TmuxService.DetectedAgentPane) async throws -> ResolvedAgentControlIdentity {
        let captured = try await captureAgentBinding(paneID: paneID, detected: detected)
        let pane = windowManager.paneStates[paneID]
        if
            let native = nativeControlIdentity(
                pluginID: detected.pluginID,
                paneID: paneID,
                processID: captured.binding.processID,
                runtimeID: captured.binding.runtimeID
            ) {
            switch native.state {
            case let .verified(nativeID):
                // If claudeSessionID is also populated, both sources must agree.
                if let claudeID = pane?.claudeSessionID, !claudeID.isEmpty, claudeID != nativeID {
                    return ResolvedAgentControlIdentity(
                        binding: captured.binding,
                        info: captured.info,
                        identityState: .unknown,
                        supportsWorkingModelSwitch: false,
                        supportsNativeRename: false,
                        isNativeBindingAuthoritative: true
                    )
                }
                return ResolvedAgentControlIdentity(
                    binding: captured.binding,
                    info: captured.info,
                    identityState: .verified(nativeID),
                    supportsWorkingModelSwitch: native.supportsWorkingModelSwitch,
                    supportsNativeRename: native.supportsNativeRename,
                    isNativeBindingAuthoritative: true
                )
            case .initialUnbound,
                 .switching,
                 .unknown:
                return ResolvedAgentControlIdentity(
                    binding: captured.binding,
                    info: captured.info,
                    identityState: native.state,
                    supportsWorkingModelSwitch: false,
                    supportsNativeRename: false,
                    isNativeBindingAuthoritative: true
                )
            }
        }
        if let claudeID = pane?.claudeSessionID, !claudeID.isEmpty {
            return ResolvedAgentControlIdentity(
                binding: captured.binding,
                info: captured.info,
                identityState: .verified(claudeID),
                supportsWorkingModelSwitch: false,
                supportsNativeRename: false,
                isNativeBindingAuthoritative: false
            )
        }
        return ResolvedAgentControlIdentity(
            binding: captured.binding,
            info: captured.info,
            identityState: .unknown,
            supportsWorkingModelSwitch: false,
            supportsNativeRename: false,
            isNativeBindingAuthoritative: false
        )
    }

    /// Synchronously resolves the current verified conversation ID for control-plane checks.
    func currentVerifiedControlConversationID(
        paneID: String,
        pluginID: String,
        processID: String,
        runtimeID: String
    ) -> String? {
        guard let pane = windowManager.paneStates[paneID], pane.agentSession?.pluginID == pluginID else {
            return nil
        }
        if let native = nativeControlIdentity(pluginID: pluginID, paneID: paneID, processID: processID, runtimeID: runtimeID) {
            guard case let .verified(nativeID) = native.state else { return nil }
            if let claudeID = pane.claudeSessionID, !claudeID.isEmpty, claudeID != nativeID {
                return nil
            }
            return nativeID
        }
        guard let claudeID = pane.claudeSessionID, !claudeID.isEmpty else { return nil }
        return claudeID
    }

    /// Validates conversation identity at the control-plane boundary without relaxing
    /// the shared `PluginResponseContext` used by approvals, questions, and Chat.
    func validateControlConversation(
        paneID: String,
        pluginID: String,
        expectedWorkspacePane: WorkspacePaneIdentity,
        processID: String,
        runtimeID: String,
        expectedConversationID: String?,
        responseContext: PluginResponseContext?
    ) throws {
        @Dependency(AgentSessionIdentityClient.self) var identities
        guard identities.runtimeID(processID) == runtimeID else {
            throw AgentModelError("The Agent process changed.")
        }
        guard let pane = windowManager.paneStates[paneID] else {
            throw AgentModelError("The Agent is no longer available.")
        }
        guard pane.workspaceIdentity?.isSamePane(as: expectedWorkspacePane) == true else {
            throw AgentModelError("The terminal changed. Reopen its controls.")
        }
        guard pane.agentSession?.pluginID == pluginID else {
            throw AgentModelError("The Agent changed.")
        }
        if let native = nativeControlIdentity(pluginID: pluginID, paneID: paneID, processID: processID, runtimeID: runtimeID) {
            if let expectedConversationID, !expectedConversationID.isEmpty {
                guard case let .verified(nativeID) = native.state, nativeID == expectedConversationID else {
                    throw AgentModelError("The active conversation changed. Reopen its controls.")
                }
                if let claudeID = pane.claudeSessionID, !claudeID.isEmpty, claudeID != expectedConversationID {
                    throw AgentModelError("The active conversation changed. Reopen its controls.")
                }
            }
            return
        }
        if let responseContext {
            try responseContext.validate(pluginID: pluginID, paneID: paneID, pane: pane)
        }
        if let expectedConversationID, !expectedConversationID.isEmpty {
            guard pane.claudeSessionID == expectedConversationID else {
                throw AgentModelError("The active conversation changed. Reopen its controls.")
            }
        }
    }

    func supportsWorkingModelSwitch(forPane paneID: String) -> Bool {
        guard
            let pane = windowManager.paneStates[paneID],
            let session = pane.agentSession,
            !session.needsHumanResponse else {
            return false
        }
        if let gate = tmuxService.workflowInputGate, gate.isWorkflowReserved(agentID(forPane: paneID)) {
            return false
        }
        guard
            let binding = windowManager.currentAgentBinding(forPane: paneID),
            binding.pluginID == session.pluginID,
            let native = nativeControlIdentity(
                pluginID: session.pluginID,
                paneID: paneID,
                processID: binding.processID,
                runtimeID: binding.runtimeID
            ),
            case let .verified(conversationID) = native.state,
            native.supportsWorkingModelSwitch else {
            return false
        }
        if let claudeID = pane.claudeSessionID, !claudeID.isEmpty, claudeID != conversationID {
            return false
        }
        return true
    }
}
