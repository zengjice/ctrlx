import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import OpenCodePluginCore

extension AppCoordinator {
    package func autoTitlePluginPlaceholderNames() -> Set<String> {
        var names: Set<String> = []
        guard let registry = pluginRegistry else { return names }
        for (id, manifest) in registry.manifests {
            names.insert(id.lowercased())
            names.insert(manifest.shortName.lowercased())
            names.insert(manifest.displayName.lowercased())
            for processName in manifest.processNames {
                names.insert(processName.lowercased())
            }
        }
        return names
    }

    package func setupAgentTabAutoTitle() {
        stopAgentTabAutoTitle()

        let coordinator = AgentTabAutoTitleCoordinator(
            isEnabled: { [weak self] in
                self?.settings.autoSyncAgentSessionTitle == true
            },
            extraPluginPlaceholderNames: { [weak self] in
                self?.autoTitlePluginPlaceholderNames() ?? []
            },
            livePanes: { [weak self] in
                self?.tmuxService.panes ?? []
            },
            readFreshPanes: { [weak self] in
                guard let self else { return nil }
                return try? await self.tmuxService.readWorkspacePanes()
            },
            detectFreshAgentPaneIDs: { [weak self] in
                guard let self, let registry = self.pluginRegistry else { return nil }
                guard let detected = await self.tmuxService.detectAgentPanesIfAvailable(
                    processNamesByPlugin: registry.processNamesByPlugin,
                    refreshSnapshot: true
                ) else {
                    return nil
                }
                return Set(detected.keys)
            },
            agentPaneCountInWindow: { [weak self] windowPanes in
                guard let self else { return 0 }
                return windowPanes.count { pane in
                    self.windowManager.hasDetectedAgentProcess(inPane: pane.paneId)
                        || self.windowManager.paneStates[pane.paneId]?.agentSession != nil
                }
            },
            isExcludedRolePane: { pane in
                pane.orbieHostID != nil
            },
            currentAgentBinding: { [weak self] paneID in
                self?.windowManager.currentAgentBinding(forPane: paneID)
            },
            verifiedConversationID: { [weak self] paneID, binding in
                await self?.verifiedAutoTitleConversationID(forPane: paneID, binding: binding)
            },
            currentSyncConversationMatches: { [weak self] paneID, binding, expectedConversationID in
                self?.matchesCurrentSyncAutoTitleConversationID(
                    forPane: paneID,
                    binding: binding,
                    expectedConversationID: expectedConversationID
                ) == true
            },
            liveProcessRuntimeID: { processID in
                @Dependency(AgentSessionIdentityClient.self) var identities
                return identities.runtimeID(processID)
            },
            manualRenameRevision: { [weak self] windowID in
                self?.windowRenameRevisions[windowID] ?? 0
            },
            titleProvider: { [weak self] pluginID in
                self?.pluginRegistry?.core(pluginID) as? any AgentSessionTitleProviding
            },
            captureInvocation: { processID, runtimeID in
                @Dependency(WorkspaceAgentProcessClient.self) var processes
                return try? await processes.invocation(processID, runtimeID)
            },
            applyAutoRename: { [weak self] sourcePaneTarget, newTitle, expectedWindowName, expectedAutoTitle, expectedPaneCount, identity in
                guard let self else { return false }
                return try await self.tmuxService.renameWindowForAutoTitle(
                    sourcePaneTarget: sourcePaneTarget,
                    name: newTitle,
                    expectedWindowName: expectedWindowName,
                    expectedAutoTitle: expectedAutoTitle,
                    expectedWorkspacePane: identity,
                    expectedPaneCount: expectedPaneCount
                )
            },
            lockExternallyRenamed: { [weak self] target, expectedAutoTitle, identity in
                guard let self else { return false }
                return try await self.tmuxService.lockExternallyRenamedWindow(
                    target: target,
                    expectedAutoTitle: expectedAutoTitle,
                    expectedWorkspacePane: identity
                )
            },
            onDidMutateTmux: { [weak self] in
                guard let self else { return }
                let refreshed = await self.tmuxService.refreshPanes()
                self.windowManager.updatePaneStates(from: refreshed, observedAt: self.tmuxService.lastRefreshStartedAt)
                await self.connectedViewerManager?.pushSessionStateToAll()
            }
        )
        agentTabAutoTitleCoordinator = coordinator

        settings.onAutoSyncAgentSessionTitleChanged = { [weak self] enabled in
            guard let self else { return }
            if enabled {
                self.agentTabAutoTitleCoordinator?.sweepEligibleWindows()
            } else {
                self.agentTabAutoTitleCoordinator?.cancelAll()
            }
        }
    }

    package func stopAgentTabAutoTitle() {
        settings.onAutoSyncAgentSessionTitleChanged = nil
        agentTabAutoTitleCoordinator?.cancelAll()
        agentTabAutoTitleCoordinator = nil
    }

    package func handleAdvisorySessionTitleChanged(_ event: PluginEvent, peer: PluginIngressPeer?) async {
        guard settings.autoSyncAgentSessionTitle else { return }
        guard let paneID = event.tmuxPane, !paneID.isEmpty, let peer else { return }
        guard
            let binding = windowManager.currentAgentBinding(forPane: paneID),
            binding.pluginID == event.pluginID,
            let pid = Int32(binding.processID),
            peer.contains(processID: pid, runtimeID: binding.runtimeID) else {
            return
        }
        agentTabAutoTitleCoordinator?.scheduleForPane(paneID, withFollowUpRechecks: false)
    }

    /// Authoritatively verifies the live conversation ID for automatic tab title
    /// syncing, matching the control-plane identity rules (`resolveAgentControlIdentity`):
    /// - Native control bindings require `.verified` state and agreement with cached/live OpenCode state.
    /// - OpenCode queries its live control socket when available and fails closed on `.unknown` or mismatch.
    /// - Native-discovery plugins (non-native Codex / Traex rollout writer and Antigravity
    ///   exclusive presence lock) verify live process-owned conversation identity and reject
    ///   missing or mismatched cached IDs instead of trusting cached `claudeSessionID` alone (R2).
    package func verifiedAutoTitleConversationID(forPane paneID: String, binding: AgentProcessBinding) async -> String? {
        guard let pane = windowManager.paneStates[paneID] else { return nil }
        if let session = pane.agentSession, session.pluginID != binding.pluginID {
            return nil
        }
        if
            let native = nativeControlIdentity(
                pluginID: binding.pluginID,
                paneID: paneID,
                processID: binding.processID,
                runtimeID: binding.runtimeID
            ) {
            guard
                case let .verified(nativeID) = native.state,
                AgentControlConversationValidation.isVerifiedConversationID(
                    nativeID,
                    pluginID: binding.pluginID,
                    paneID: paneID
                ) else {
                return nil
            }
            if binding.pluginID == "opencode", let pid = Int32(binding.processID) {
                switch await queryOpenCodeActiveSession(paneID: paneID, processID: pid, runtimeID: binding.runtimeID) {
                case let .verified(liveID) where liveID != nativeID:
                    return nil
                case .unknown:
                    return nil
                case .verified,
                     .unavailable:
                    break
                }
            }
            if
                let claudeID = windowManager.paneStates[paneID]?.claudeSessionID,
                AgentControlConversationValidation.isVerifiedConversationID(
                    claudeID,
                    pluginID: binding.pluginID,
                    paneID: paneID
                ),
                claudeID != nativeID {
                return nil
            }
            return nativeID
        }

        if binding.pluginID == "opencode", let pid = Int32(binding.processID) {
            switch await queryOpenCodeActiveSession(paneID: paneID, processID: pid, runtimeID: binding.runtimeID) {
            case let .verified(liveID):
                guard AgentControlConversationValidation.isVerifiedConversationID(
                    liveID,
                    pluginID: "opencode",
                    paneID: paneID
                ) else {
                    return nil
                }
                if
                    let claudeID = windowManager.paneStates[paneID]?.claudeSessionID,
                    AgentControlConversationValidation.isVerifiedConversationID(
                        claudeID,
                        pluginID: "opencode",
                        paneID: paneID
                    ),
                    claudeID != liveID {
                    return nil
                }
                return liveID
            case .unknown:
                return nil
            case .unavailable:
                break
            }
        }

        if AgentSessionIdentityClient.supportsNativeDiscovery(pluginID: binding.pluginID) {
            @Dependency(AgentSessionIdentityClient.self) var identities
            let isCodexFamily = CodexProcessSessionReader.supports(pluginID: binding.pluginID)
            let pid = binding.processID
            let runtime = binding.runtimeID
            let liveSessionID = await identities.nativeSessionID(
                pluginID: binding.pluginID,
                processID: pid,
                runtimeID: runtime
            )
            guard
                identities.runtimeID(pid) == runtime,
                let verifiedID = liveSessionID,
                AgentControlConversationValidation.isVerifiedConversationID(
                    verifiedID,
                    pluginID: binding.pluginID,
                    paneID: paneID
                ) else {
                if isCodexFamily {
                    windowManager.clearVerifiedWriter(forPane: paneID)
                }
                return nil
            }
            if
                let currentPane = windowManager.paneStates[paneID],
                let session = currentPane.agentSession,
                session.pluginID != binding.pluginID {
                if isCodexFamily {
                    windowManager.clearVerifiedWriter(forPane: paneID)
                }
                return nil
            }
            let cachedID = windowManager.paneStates[paneID]?.claudeSessionID
            if binding.pluginID == "antigravity" {
                guard
                    let cachedID,
                    !cachedID.isEmpty,
                    cachedID.caseInsensitiveCompare(verifiedID) == .orderedSame else {
                    return nil
                }
            } else if let cachedID, !cachedID.isEmpty, cachedID.caseInsensitiveCompare(verifiedID) != .orderedSame {
                if isCodexFamily {
                    windowManager.clearVerifiedWriter(forPane: paneID)
                }
                return nil
            }
            if isCodexFamily {
                windowManager.recordVerifiedWriter(paneID: paneID, runtimeID: runtime, sessionID: verifiedID)
            }
            return verifiedID
        }

        guard
            let claudeID = windowManager.paneStates[paneID]?.claudeSessionID,
            AgentControlConversationValidation.isVerifiedConversationID(
                claudeID,
                pluginID: binding.pluginID,
                paneID: paneID
            ) else {
            return nil
        }
        return claudeID
    }

    /// Synchronous post-async conversation check executed immediately before
    /// tmux write (after any multi-pane fresh process scan) so a Host-observed
    /// `/new` or `/resume` switch during the final scan aborts with zero writes (R2).
    package func matchesCurrentSyncAutoTitleConversationID(
        forPane paneID: String,
        binding: AgentProcessBinding,
        expectedConversationID: String
    ) -> Bool {
        guard let pane = windowManager.paneStates[paneID] else { return false }
        if let session = pane.agentSession, session.pluginID != binding.pluginID {
            return false
        }
        let native = nativeControlIdentity(
            pluginID: binding.pluginID,
            paneID: paneID,
            processID: binding.processID,
            runtimeID: binding.runtimeID
        )
        if let native {
            guard
                case let .verified(nativeID) = native.state,
                nativeID.caseInsensitiveCompare(expectedConversationID) == .orderedSame else {
                return false
            }
        }
        if
            let effectiveID = pane.effectiveControlConversationID,
            AgentControlConversationValidation.isVerifiedConversationID(
                effectiveID,
                pluginID: binding.pluginID,
                paneID: paneID
            ),
            effectiveID.caseInsensitiveCompare(expectedConversationID) != .orderedSame {
            return false
        }
        if binding.pluginID == "opencode" {
            var verifiedByLaunchSnapshot = false
            if let pid = Int32(binding.processID) {
                @Dependency(OpenCodeNativeControlClient.self) var openCodeControl
                switch openCodeControl.activeSessionAtLaunch(pid, binding.runtimeID) {
                case let .verified(liveID):
                    openCodeControlRuntimeByPane[paneID] = binding.runtimeID
                    guard liveID.caseInsensitiveCompare(expectedConversationID) == .orderedSame else {
                        return false
                    }
                    verifiedByLaunchSnapshot = true
                case .unknown:
                    openCodeControlRuntimeByPane[paneID] = binding.runtimeID
                    return false
                case .unavailable:
                    if openCodeControlRuntimeByPane[paneID] == binding.runtimeID {
                        return false
                    }
                }
            }
            if
                let cachedID = pane.claudeSessionID,
                AgentControlConversationValidation.isVerifiedConversationID(
                    cachedID,
                    pluginID: "opencode",
                    paneID: paneID
                ) {
                guard cachedID.caseInsensitiveCompare(expectedConversationID) == .orderedSame else {
                    return false
                }
            } else if native == nil, !verifiedByLaunchSnapshot {
                return false
            }
        } else if binding.pluginID == "antigravity" {
            // Antigravity reconciliation clears `claudeSessionID` to `nil` when
            // the presence lock becomes invalid while preserving the process binding (R2).
            guard
                let cachedID = pane.claudeSessionID,
                !cachedID.isEmpty,
                cachedID.caseInsensitiveCompare(expectedConversationID) == .orderedSame else {
                return false
            }
        } else if AgentSessionIdentityClient.supportsNativeDiscovery(pluginID: binding.pluginID) {
            if
                let cachedID = pane.claudeSessionID,
                !cachedID.isEmpty,
                cachedID.caseInsensitiveCompare(expectedConversationID) != .orderedSame {
                return false
            }
            if native == nil, CodexProcessSessionReader.supports(pluginID: binding.pluginID) {
                guard
                    let writerID = windowManager.verifiedWriterSessionID(forPane: paneID, runtimeID: binding.runtimeID),
                    writerID.caseInsensitiveCompare(expectedConversationID) == .orderedSame else {
                    return false
                }
            }
        } else {
            guard
                let cachedID = pane.claudeSessionID,
                AgentControlConversationValidation.isVerifiedConversationID(
                    cachedID,
                    pluginID: binding.pluginID,
                    paneID: paneID
                ),
                cachedID.caseInsensitiveCompare(expectedConversationID) == .orderedSame else {
                return false
            }
        }
        return true
    }
}
