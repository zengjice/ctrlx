import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import OpenCodePluginCore

enum AgentControlConversationValidation {
    /// Rejects synthetic pane placeholders (such as OpenCode's `%1` launch frame)
    /// so unverified startup placeholders are never published or treated as writable.
    static func isVerifiedConversationID(_ conversationID: String?, pluginID: String, paneID: String) -> Bool {
        guard let id = conversationID, !id.isEmpty else { return false }
        if pluginID == "opencode" {
            return AgentForkSource.isValidSessionID(id, pluginID: "opencode")
        }
        if id == paneID || id.hasPrefix("%") {
            return false
        }
        return true
    }
}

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
                if detected.pluginID == "opencode", let pid = Int32(captured.binding.processID) {
                    switch await queryOpenCodeActiveSession(paneID: paneID, processID: pid, runtimeID: captured.binding.runtimeID) {
                    case let .verified(liveID) where liveID != nativeID:
                        return ResolvedAgentControlIdentity(
                            binding: captured.binding,
                            info: captured.info,
                            identityState: .unknown,
                            supportsWorkingModelSwitch: false,
                            supportsNativeRename: false,
                            isNativeBindingAuthoritative: true
                        )
                    case .unknown:
                        return ResolvedAgentControlIdentity(
                            binding: captured.binding,
                            info: captured.info,
                            identityState: .unknown,
                            supportsWorkingModelSwitch: false,
                            supportsNativeRename: false,
                            isNativeBindingAuthoritative: true
                        )
                    case .verified,
                         .unavailable:
                        break
                    }
                }
                // If claudeSessionID holds a verified conversation ID, both sources must agree.
                if
                    let claudeID = pane?.claudeSessionID,
                    AgentControlConversationValidation.isVerifiedConversationID(claudeID, pluginID: detected.pluginID, paneID: paneID),
                    claudeID != nativeID {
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
        if detected.pluginID == "opencode", let pid = Int32(captured.binding.processID) {
            switch await queryOpenCodeActiveSession(paneID: paneID, processID: pid, runtimeID: captured.binding.runtimeID) {
            case let .verified(liveID):
                if
                    let claudeID = pane?.claudeSessionID,
                    AgentControlConversationValidation.isVerifiedConversationID(claudeID, pluginID: "opencode", paneID: paneID),
                    claudeID != liveID {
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
                    identityState: .verified(liveID),
                    supportsWorkingModelSwitch: false,
                    supportsNativeRename: true,
                    isNativeBindingAuthoritative: true
                )
            case .unknown:
                return ResolvedAgentControlIdentity(
                    binding: captured.binding,
                    info: captured.info,
                    identityState: .unknown,
                    supportsWorkingModelSwitch: false,
                    supportsNativeRename: false,
                    isNativeBindingAuthoritative: true
                )
            case .unavailable:
                break
            }
        }
        if CodexProcessSessionReader.supports(pluginID: detected.pluginID) {
            @Dependency(AgentSessionIdentityClient.self) var identities
            let pid = captured.binding.processID
            let runtime = captured.binding.runtimeID
            let liveWriter = await identities.codexSessionID(pid, runtime)
            guard
                identities.runtimeID(pid) == runtime,
                let writerID = liveWriter,
                AgentControlConversationValidation.isVerifiedConversationID(writerID, pluginID: detected.pluginID, paneID: paneID) else {
                windowManager.clearVerifiedWriter(forPane: paneID)
                return ResolvedAgentControlIdentity(
                    binding: captured.binding,
                    info: captured.info,
                    identityState: .unknown,
                    supportsWorkingModelSwitch: false,
                    supportsNativeRename: false,
                    isNativeBindingAuthoritative: false
                )
            }
            let cachedID = windowManager.paneStates[paneID]?.claudeSessionID
            if let cachedID, !cachedID.isEmpty, cachedID != writerID {
                windowManager.clearVerifiedWriter(forPane: paneID)
                return ResolvedAgentControlIdentity(
                    binding: captured.binding,
                    info: captured.info,
                    identityState: .unknown,
                    supportsWorkingModelSwitch: false,
                    supportsNativeRename: false,
                    isNativeBindingAuthoritative: false
                )
            }
            windowManager.recordVerifiedWriter(paneID: paneID, runtimeID: runtime, sessionID: writerID)
            return ResolvedAgentControlIdentity(
                binding: captured.binding,
                info: captured.info,
                identityState: .verified(writerID),
                supportsWorkingModelSwitch: false,
                supportsNativeRename: false,
                isNativeBindingAuthoritative: false
            )
        }
        if detected.pluginID == "antigravity" {
            @Dependency(AntigravityProcessSessionClient.self) var antigravity
            @Dependency(AgentSessionIdentityClient.self) var identities
            let pid = captured.binding.processID
            let runtime = captured.binding.runtimeID
            switch await antigravity.livePresence(pid, runtime) {
            case let .verified(liveID, configurationRoot):
                guard
                    identities.runtimeID(pid) == runtime,
                    AgentControlConversationValidation.isVerifiedConversationID(liveID, pluginID: "antigravity", paneID: paneID) else {
                    return ResolvedAgentControlIdentity(
                        binding: captured.binding,
                        info: captured.info,
                        identityState: .unknown,
                        supportsWorkingModelSwitch: false,
                        supportsNativeRename: false,
                        isNativeBindingAuthoritative: false
                    )
                }
                if let configurationRoot {
                    antigravityPresenceRootByPane[paneID] = (runtimeID: runtime, root: configurationRoot)
                }
                if
                    let claudeID = windowManager.paneStates[paneID]?.claudeSessionID,
                    AgentControlConversationValidation.isVerifiedConversationID(claudeID, pluginID: "antigravity", paneID: paneID),
                    claudeID.caseInsensitiveCompare(liveID) != .orderedSame {
                    return ResolvedAgentControlIdentity(
                        binding: captured.binding,
                        info: captured.info,
                        identityState: .unknown,
                        supportsWorkingModelSwitch: false,
                        supportsNativeRename: false,
                        isNativeBindingAuthoritative: false
                    )
                }
                return ResolvedAgentControlIdentity(
                    binding: captured.binding,
                    info: captured.info,
                    identityState: .verified(liveID),
                    supportsWorkingModelSwitch: false,
                    supportsNativeRename: false,
                    isNativeBindingAuthoritative: false
                )
            case let .absent(configurationRoot):
                if identities.runtimeID(pid) == runtime {
                    antigravityPresenceRootByPane[paneID] = (runtimeID: runtime, root: configurationRoot)
                }
                return ResolvedAgentControlIdentity(
                    binding: captured.binding,
                    info: captured.info,
                    identityState: .unknown,
                    supportsWorkingModelSwitch: false,
                    supportsNativeRename: false,
                    isNativeBindingAuthoritative: false
                )
            case .unknown:
                return ResolvedAgentControlIdentity(
                    binding: captured.binding,
                    info: captured.info,
                    identityState: .unknown,
                    supportsWorkingModelSwitch: false,
                    supportsNativeRename: false,
                    isNativeBindingAuthoritative: false
                )
            case .unavailable:
                if antigravityPresenceRootByPane[paneID]?.runtimeID == runtime {
                    return ResolvedAgentControlIdentity(
                        binding: captured.binding,
                        info: captured.info,
                        identityState: .unknown,
                        supportsWorkingModelSwitch: false,
                        supportsNativeRename: false,
                        isNativeBindingAuthoritative: false
                    )
                }
            }
        }
        if
            let claudeID = pane?.claudeSessionID,
            AgentControlConversationValidation.isVerifiedConversationID(claudeID, pluginID: detected.pluginID, paneID: paneID) {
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

    func queryOpenCodeActiveSession(
        paneID: String,
        processID: Int32,
        runtimeID: String,
        timeout: TimeInterval = 1.5
    ) async -> OpenCodeActiveSessionState {
        @Dependency(OpenCodeNativeControlClient.self) var openCodeControl
        let state = await openCodeControl.activeSession(processID, runtimeID, timeout)
        switch state {
        case .verified,
             .unknown:
            openCodeControlRuntimeByPane[paneID] = runtimeID
            return state
        case .unavailable:
            // Once a process incarnation has answered live control queries,
            // a subsequently missing control channel must fail closed.
            return openCodeControlRuntimeByPane[paneID] == runtimeID ? .unknown : .unavailable
        }
    }

    /// Re-verifies the live open rollout writer for non-native Codex / Traex
    /// (and live OpenCode root session via control socket when available)
    /// immediately before submitting any terminal keystrokes.
    func verifyNonNativeConversationWriter(
        paneID: String,
        pluginID: String,
        processID: String,
        runtimeID: String,
        expectedConversationID: String?,
        isNativeAuthoritative: Bool
    ) async throws {
        if pluginID == "opencode", let pid = Int32(processID) {
            switch await queryOpenCodeActiveSession(paneID: paneID, processID: pid, runtimeID: runtimeID) {
            case let .verified(liveID):
                if let expectedConversationID, !expectedConversationID.isEmpty, liveID != expectedConversationID {
                    throw AgentModelError("The active conversation changed. Reopen its controls.")
                }
                if
                    let cachedID = windowManager.paneStates[paneID]?.claudeSessionID,
                    AgentControlConversationValidation.isVerifiedConversationID(cachedID, pluginID: "opencode", paneID: paneID),
                    cachedID != liveID {
                    throw AgentModelError("The active conversation changed. Reopen its controls.")
                }
            case .unknown:
                throw AgentModelError("Could not verify the active conversation. Wait for the Agent to finish starting or switching conversations, then try again.")
            case .unavailable:
                break
            }
            return
        }
        if pluginID == "antigravity" {
            @Dependency(AntigravityProcessSessionClient.self) var antigravity
            @Dependency(AgentSessionIdentityClient.self) var identities
            let state = await antigravity.livePresence(processID, runtimeID)
            guard identities.runtimeID(processID) == runtimeID else {
                throw AgentModelError("The Agent process changed.")
            }
            let verifiedCachedID = windowManager.paneStates[paneID]?.claudeSessionID.flatMap {
                AgentControlConversationValidation.isVerifiedConversationID($0, pluginID: "antigravity", paneID: paneID) ? $0 : nil
            }
            let requiresVerifiedConversation = (expectedConversationID?.isEmpty == false) || verifiedCachedID != nil
            switch state {
            case let .verified(liveID, configurationRoot):
                if let configurationRoot {
                    antigravityPresenceRootByPane[paneID] = (runtimeID: runtimeID, root: configurationRoot)
                }
                if
                    let expectedConversationID, !expectedConversationID.isEmpty,
                    liveID.caseInsensitiveCompare(expectedConversationID) != .orderedSame {
                    throw AgentModelError("The active conversation changed. Reopen its controls.")
                }
                if
                    let verifiedCachedID,
                    verifiedCachedID.caseInsensitiveCompare(liveID) != .orderedSame {
                    throw AgentModelError("The active conversation changed. Reopen its controls.")
                }
            case let .absent(configurationRoot):
                antigravityPresenceRootByPane[paneID] = (runtimeID: runtimeID, root: configurationRoot)
                if requiresVerifiedConversation {
                    throw AgentModelError("Could not verify the active conversation. Wait for the Agent to finish starting or switching conversations, then try again.")
                }
            case .unknown:
                throw AgentModelError("Could not verify the active conversation. Wait for the Agent to finish starting or switching conversations, then try again.")
            case .unavailable:
                if antigravityPresenceRootByPane[paneID]?.runtimeID == runtimeID {
                    throw AgentModelError("Could not verify the active conversation. Wait for the Agent to finish starting or switching conversations, then try again.")
                }
            }
            return
        }
        guard !isNativeAuthoritative, CodexProcessSessionReader.supports(pluginID: pluginID) else {
            return
        }
        @Dependency(AgentSessionIdentityClient.self) var identities
        let liveWriter = await identities.codexSessionID(processID, runtimeID)
        guard identities.runtimeID(processID) == runtimeID else {
            windowManager.clearVerifiedWriter(forPane: paneID)
            throw AgentModelError("The Agent process changed.")
        }
        guard
            let liveWriter,
            AgentControlConversationValidation.isVerifiedConversationID(liveWriter, pluginID: pluginID, paneID: paneID) else {
            windowManager.clearVerifiedWriter(forPane: paneID)
            throw AgentModelError("Could not verify the active conversation. Wait for the Agent to finish starting or switching conversations, then try again.")
        }
        if let expectedConversationID, !expectedConversationID.isEmpty, liveWriter != expectedConversationID {
            windowManager.clearVerifiedWriter(forPane: paneID)
            throw AgentModelError("The active conversation changed. Reopen its controls.")
        }
        if let cachedID = windowManager.paneStates[paneID]?.claudeSessionID, !cachedID.isEmpty, cachedID != liveWriter {
            windowManager.clearVerifiedWriter(forPane: paneID)
            throw AgentModelError("The active conversation changed. Reopen its controls.")
        }
        windowManager.recordVerifiedWriter(paneID: paneID, runtimeID: runtimeID, sessionID: liveWriter)
    }

    /// Synchronous launch-boundary check for non-native Codex / Traex AND OpenCode
    /// terminal writes. Runs inside the `runWorkspaceCommand` launch closure (under
    /// `gate.perform`) so a session switch between the last async check and
    /// `process.run()` cannot send terminal commands to a different conversation.
    func verifyNonNativeConversationWriterAtLaunch(
        paneID: String,
        pluginID: String,
        processID: String,
        runtimeID: String,
        expectedConversationID: String?,
        isNativeAuthoritative: Bool
    ) throws {
        if pluginID == "opencode" {
            guard
                let expectedConversationID,
                AgentControlConversationValidation.isVerifiedConversationID(expectedConversationID, pluginID: "opencode", paneID: paneID) else {
                throw AgentModelError("Could not verify the active conversation. Refresh before trying again.")
            }
            @Dependency(AgentSessionIdentityClient.self) var identities
            guard identities.runtimeID(processID) == runtimeID else {
                throw AgentModelError("The Agent process changed.")
            }
            if let pid = Int32(processID) {
                @Dependency(OpenCodeNativeControlClient.self) var openCodeControl
                switch openCodeControl.activeSessionAtLaunch(pid, runtimeID) {
                case let .verified(liveID):
                    openCodeControlRuntimeByPane[paneID] = runtimeID
                    guard liveID == expectedConversationID else {
                        throw AgentModelError("The active conversation changed before terminal input was sent.")
                    }
                case .unknown:
                    openCodeControlRuntimeByPane[paneID] = runtimeID
                    throw AgentModelError("The active conversation changed before terminal input was sent.")
                case .unavailable:
                    if openCodeControlRuntimeByPane[paneID] == runtimeID {
                        throw AgentModelError("Could not verify the active conversation before terminal input was sent.")
                    }
                }
            }
            return
        }
        if pluginID == "antigravity" {
            @Dependency(AgentSessionIdentityClient.self) var identities
            guard identities.runtimeID(processID) == runtimeID else {
                throw AgentModelError("The Agent process changed.")
            }
            if let expectedConversationID, !expectedConversationID.isEmpty {
                guard AgentControlConversationValidation.isVerifiedConversationID(expectedConversationID, pluginID: "antigravity", paneID: paneID) else {
                    throw AgentModelError("Could not verify the active conversation. Refresh before trying again.")
                }
            }
            let verifiedCachedID = windowManager.paneStates[paneID]?.claudeSessionID.flatMap {
                AgentControlConversationValidation.isVerifiedConversationID($0, pluginID: "antigravity", paneID: paneID) ? $0 : nil
            }
            let requiresVerifiedConversation = (expectedConversationID?.isEmpty == false) || verifiedCachedID != nil
            @Dependency(AntigravityProcessSessionClient.self) var antigravity
            let cached = antigravityPresenceRootByPane[paneID]
            let root = cached?.runtimeID == runtimeID ? cached?.root : nil
            switch antigravity.livePresenceAtLaunch(processID, runtimeID, root) {
            case let .verified(liveID, _):
                if
                    let expectedConversationID, !expectedConversationID.isEmpty,
                    liveID.caseInsensitiveCompare(expectedConversationID) != .orderedSame {
                    throw AgentModelError("The active conversation changed before terminal input was sent.")
                }
                if
                    let verifiedCachedID,
                    verifiedCachedID.caseInsensitiveCompare(liveID) != .orderedSame {
                    throw AgentModelError("The active conversation changed before terminal input was sent.")
                }
            case .absent:
                if requiresVerifiedConversation {
                    throw AgentModelError("Could not verify the active conversation before terminal input was sent.")
                }
            case .unknown:
                throw AgentModelError("The active conversation changed before terminal input was sent.")
            case .unavailable:
                if root != nil {
                    throw AgentModelError("Could not verify the active conversation before terminal input was sent.")
                }
            }
            return
        }
        guard !isNativeAuthoritative, CodexProcessSessionReader.supports(pluginID: pluginID) else {
            return
        }
        guard
            let expectedConversationID,
            AgentControlConversationValidation.isVerifiedConversationID(expectedConversationID, pluginID: pluginID, paneID: paneID) else {
            windowManager.clearVerifiedWriter(forPane: paneID)
            throw AgentModelError("Could not verify the active conversation. Refresh before trying again.")
        }
        @Dependency(AgentSessionIdentityClient.self) var identities
        guard identities.runtimeID(processID) == runtimeID else {
            windowManager.clearVerifiedWriter(forPane: paneID)
            throw AgentModelError("The Agent process changed.")
        }
        let liveWriter = identities.codexNavigationSessionIDAtLaunch(processID, runtimeID)
        guard liveWriter == expectedConversationID else {
            windowManager.clearVerifiedWriter(forPane: paneID)
            throw AgentModelError("The active conversation changed before terminal input was sent.")
        }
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
            if
                let claudeID = pane.claudeSessionID,
                AgentControlConversationValidation.isVerifiedConversationID(claudeID, pluginID: pluginID, paneID: paneID),
                claudeID != nativeID {
                return nil
            }
            return nativeID
        }
        guard
            let claudeID = pane.claudeSessionID,
            AgentControlConversationValidation.isVerifiedConversationID(claudeID, pluginID: pluginID, paneID: paneID) else {
            return nil
        }
        if CodexProcessSessionReader.supports(pluginID: pluginID) {
            guard windowManager.verifiedWriterSessionID(forPane: paneID, runtimeID: runtimeID) == claudeID else {
                return nil
            }
        }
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
                if
                    let claudeID = pane.claudeSessionID,
                    AgentControlConversationValidation.isVerifiedConversationID(claudeID, pluginID: pluginID, paneID: paneID),
                    claudeID != expectedConversationID {
                    throw AgentModelError("The active conversation changed. Reopen its controls.")
                }
            }
            return
        }
        if let responseContext {
            try responseContext.validate(pluginID: pluginID, paneID: paneID, pane: pane)
        }
        if let expectedConversationID, !expectedConversationID.isEmpty {
            guard
                AgentControlConversationValidation.isVerifiedConversationID(expectedConversationID, pluginID: pluginID, paneID: paneID),
                pane.claudeSessionID == expectedConversationID else {
                throw AgentModelError("The active conversation changed. Reopen its controls.")
            }
            if CodexProcessSessionReader.supports(pluginID: pluginID) {
                guard windowManager.verifiedWriterSessionID(forPane: paneID, runtimeID: runtimeID) == expectedConversationID else {
                    throw AgentModelError("Could not verify the active conversation. Refresh before trying again.")
                }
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
        if let gate = tmuxService.workflowInputGate, gate.isStepModelDeliveryActive(paneID: paneID) {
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

    func pruneClosedPaneCaches(closedPanes: [ClosedPanePruneTarget], prunedWindowIDs: Set<UUID>) async {
        let activeClosedTargets = closedPanes.filter { windowManager.paneStates[$0.paneID] == nil }
        let liveWindowIDs = Set(windowManager.paneStates.values.compactMap { $0.workspaceIdentity?.windowID })
        let activePrunedWindowIDs = prunedWindowIDs.subtracting(liveWindowIDs)
        for target in activeClosedTargets {
            openCodeControlRuntimeByPane.removeValue(forKey: target.paneID)
            antigravityPresenceRootByPane.removeValue(forKey: target.paneID)
            agentModelCatalogs.removeValue(forKey: target.paneID)
            skippedCodexHookReviews.removeValue(forKey: target.paneID)
            await clearWorkflowApprovalNotificationsIfNeeded(forPane: target.paneID)
        }
        for windowID in activePrunedWindowIDs {
            windowRenameRevisions.removeValue(forKey: windowID)
            windowRenameTitles.removeValue(forKey: windowID)
            agentTabAutoTitleCoordinator?.cancel(windowID: windowID)
        }
        agentModelDisplayCache.prune(
            hostID: "local",
            identities: windowManager.paneStates.values.compactMap(\.workspaceIdentity)
        )
        if !activeClosedTargets.isEmpty {
            @Dependency(AgentSessionIdentityClient.self) var identityClient
            let isProcessAlive: @Sendable (Int32, String) -> Bool = { pid, runtimeID in
                identityClient.runtimeID(String(pid)) == runtimeID
            }
            await pluginRegistry?.pruneClosedPanes(
                activeClosedTargets,
                livePaneIDs: { [weak windowManager] in windowManager.map { Set($0.paneStates.keys) } ?? [] },
                isProcessAlive: isProcessAlive
            )
        }
    }
}
