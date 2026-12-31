import CtrlxServerCore
import CtrlxServerWorkflows
import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies

extension AppCoordinator {
    package static func forkPromptLaunch(
        pluginID: String,
        preparation: RoomLaunchPreparation,
        agentLaunchPresent: Bool,
        trustLease: AgentPromptFolderTrustLease? = nil
    ) -> TmuxService.AgentPromptLaunchContext? {
        guard
            agentLaunchPresent,
            let directory = preparation.workingDirectory,
            let mode = preparation.folderTrustLaunchMode(isFork: true) else { return nil }
        return .init(pluginID: pluginID, mode: mode, directory: directory, trustLease: trustLease)
    }

    package func agentForkSourceInvocation(
        _ source: AgentForkSource,
        scanMode: AgentCommandScanMode = .fresh,
        includeLiveModels: Bool = true
    ) async throws -> AgentResumeInvocation {
        let (identity, invocation, _, _, _) = try await forkSourceInvocation(
            source,
            scanMode: scanMode,
            includeLiveModels: includeLiveModels
        )
        // Always re-verify active conversation identity after reading startup
        // invocation (which can await version resolution), even when skipping
        // live model discovery for `.targetDefault` / `.custom` requests (R01).
        try await validateForkProcess(identity)
        return invocation
    }

    package func prepareAgentForkSourceContext(
        _ source: AgentForkSource,
        scanMode: AgentCommandScanMode = .fresh,
        awaitModelCatalog: Bool = true
    ) async throws -> AgentForkService.PreparedSourceContext {
        let (identity, invocation, modelName, modelSource, modelOptions) = try await forkSourceInvocation(
            source,
            scanMode: scanMode,
            includeLiveModels: true,
            nonBlockingColdCatalog: !awaitModelCatalog
        )
        try await validateForkProcess(identity)
        return .init(
            settings: .init(
                providerID: invocation.providerID,
                modelSelection: invocation.modelSelection,
                modelName: modelName,
                modelSource: modelSource,
                modelOptions: modelOptions
            ),
            invocation: invocation
        )
    }

    package func prepareAgentForkSourceSettings(_ source: AgentForkSource) async throws -> AgentForkPreparation.SourceSettings {
        try await prepareAgentForkSourceContext(source, scanMode: .fresh, awaitModelCatalog: true).settings
    }

    package func inheritedAgentForkLaunch(
        _ source: AgentForkSource,
        projectPath: String,
        scanMode: AgentCommandScanMode = .fresh
    ) async throws -> AgentForkLaunch {
        let identity: AgentSessionIdentity
        let invocation: AgentResumeInvocation
        do {
            (identity, invocation, _, _, _) = try await forkSourceInvocation(
                source,
                scanMode: scanMode,
                includeLiveModels: true
            )
            // Re-verify process, window/session, and live conversation identity
            // BEFORE mutating native history (e.g. `acp.fork`), preserving
            // pre-copy retry classification (R01).
            try await validateForkProcess(identity)
        } catch {
            throw AgentForkPreflightError(error)
        }
        guard
            let agent = pluginRegistry?.core(source.pluginID) as? any AgentSessionForking,
            identity.source.workspaceIdentity != nil else {
            throw AgentForkPreflightError(AgentForkError("This Agent cannot inherit its source configuration."))
        }
        // R5: Re-verify Workflow Room membership and Run authorization right after async
        // `forkSourceInvocation` and immediately before `commandForFork` mutates native history.
        if let verifyBeforeCopy = AgentForkService.workflowVerifyBeforeCopy {
            do {
                try await verifyBeforeCopy()
            } catch {
                throw AgentForkPreflightError(error)
            }
        }
        let launch = try await agent.commandForFork(sessionID: source.sessionID, projectPath: projectPath, inheriting: invocation)
        do {
            try await validateForkProcess(identity)
        } catch {
            // R7: If `commandForFork` already materialized a native child session, preserve
            // its recovery metadata across a post-copy `validateForkProcess` failure so neither
            // Workflow nor manual Fork silently drops the created session.
            if let created = launch.createdSession {
                throw AgentForkService.WorkflowForkCreatedSessionError(
                    underlyingMessage: error.localizedDescription,
                    createdSession: .init(
                        sessionID: created.sessionID,
                        targetAccountLabel: created.targetAccountLabel,
                        recoveryCommand: created.recoveryCommand
                    )
                )
            }
            throw error
        }
        return launch
    }

    private func forkSourceInvocation(
        _ source: AgentForkSource,
        scanMode: AgentCommandScanMode = .fresh,
        includeLiveModels: Bool = true,
        nonBlockingColdCatalog: Bool = false
    ) async throws -> (
        identity: AgentSessionIdentity,
        invocation: AgentResumeInvocation,
        modelName: String?,
        modelSource: AgentForkPreparation.SourceSettings.ModelSource?,
        modelOptions: [AgentModelOption]?
    ) {
        let identity = try await captureAgentForkIdentity(source, scanMode: scanMode)
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        var invocation = try await processes.invocation(identity.processID, identity.runtimeID)
        invocation.workingDirectory = identity.source.workingDirectory
        var modelName: String?
        var modelSource: AgentForkPreparation.SourceSettings.ModelSource?
        var modelOptions: [AgentModelOption]?
        if includeLiveModels, let workspace = identity.source.workspaceIdentity, pluginRegistry?.core(source.pluginID) is any AgentModelProviding {
            // A CLI can lack live model reporting. Its recorded startup options
            // remain available for the inherited launch.
            let models = try? await handleAgentModels(
                .init(workspacePane: workspace),
                paneID: source.paneID,
                expectedConversationID: source.sessionID,
                nonBlockingColdCatalog: nonBlockingColdCatalog
            )
            try Task.checkCancellation()
            if let models {
                guard models.runtimeID == identity.runtimeID else {
                    throw AgentForkError("The source Agent changed while reading its model.")
                }
                if !models.models.isEmpty {
                    modelOptions = models.models
                }
                if let selection = models.selection {
                    invocation.modelSelection = selection
                    modelSource = .live
                    modelName = models.models.first { $0.id == selection.model }?.name
                }
            }
        }
        if invocation.modelSelection == nil {
            let startupSelection: AgentModelSelection? = switch source.pluginID {
            case CodexPluginCore.pluginID:
                CodexPluginCore.extractStartupModelSelection(from: invocation.arguments)
            case ClaudeCodePluginCore.pluginID:
                ClaudeCodePluginCore.extractStartupModelSelection(from: invocation.arguments)
            case AntigravityPluginCore.pluginID:
                AntigravityPluginCore.extractStartupModelSelection(from: invocation.arguments)
            default:
                nil
            }
            if let startupSelection {
                invocation.modelSelection = startupSelection
                modelSource = .startup
                modelName = modelOptions?.first { $0.id == startupSelection.model }?.name
            }
        }
        return (identity, invocation, modelName, modelSource, modelOptions)
    }

    private func validateForkProcess(_ identity: AgentSessionIdentity) async throws {
        let source = identity.source
        // Prefer single-pane targeted verification (1 tmux `display-message` +
        // in-process process tree walk) instead of a full-server `list-clients`
        // + 2x `list-panes -a` refresh, while enforcing full live window/session/
        // workspace identity (R02), sole-outermost-PID, runtimeID, cwd, and live
        // native conversation checks for both Codex and Antigravity (R01).
        if let registry = pluginRegistry,
           let single = try await tmuxService.detectSingleAgentPane(
               target: source.paneID,
               processNamesByPlugin: registry.processNamesByPlugin,
               expectedServerID: source.workspaceIdentity?.serverID
           ) {
            @Dependency(AgentSessionIdentityClient.self) var identities
            guard
                let state = windowManager.paneStates[source.paneID],
                let native = await identities.currentIdentity(in: state, detected: single.detected),
                source.matches(native.source),
                native.runtimeID == identity.runtimeID,
                native.processID == identity.processID,
                single.info.paneId == native.source.paneID,
                single.info.sessionName == native.source.sessionName,
                single.info.stableWindowId == native.source.windowID,
                source.workspaceIdentity == nil || source.workspaceIdentity == single.identity,
                let binding = AgentProcessBinding(
                    paneID: source.paneID,
                    workspacePane: single.identity,
                    detected: single.detected,
                    runtimeID: identities.runtimeID
                ),
                binding.matches(native),
                single.info.currentPath == native.source.workingDirectory,
                identities.runtimeID(native.processID) == native.runtimeID,
                windowManager.paneStates[source.paneID].flatMap(AgentForkSource.init(pane:)) == native.source else {
                throw AgentForkError("The source Agent changed while preparing Fork.")
            }
            try await verifyLiveNativeConversation(
                pluginID: single.detected.pluginID,
                native: native,
                registry: registry,
                identities: identities,
                postAwaitMismatchError: { AgentForkError("The source Agent changed while preparing Fork.") }
            )
            return
        }
        let current = try await captureAgentForkIdentity(source, runtimeID: identity.runtimeID)
        guard current.processID == identity.processID else {
            throw AgentForkError("The source Agent changed while preparing Fork.")
        }
    }

    package func verifyLiveNativeConversation(
        pluginID: String,
        native: AgentSessionIdentity,
        registry: PluginRegistry,
        identities: AgentSessionIdentityClient,
        postAwaitMismatchError: () -> Error
    ) async throws {
        if CodexProcessSessionReader.supports(pluginID: pluginID) {
            let writerID = await identities.codexSessionID(native.processID, native.runtimeID)
            guard let writerID else {
                throw AgentRestartError("Could not verify the active conversation. Wait for the Agent to finish starting or switching conversations, then try again.")
            }
            if writerID != native.source.sessionID {
                await windowManager.refreshVerifiedConversation(
                    writerID,
                    replacing: native,
                    processNamesByPlugin: registry.processNamesByPlugin
                )
                throw AgentRestartError("The active conversation changed. Reopen its tab's menu.")
            }
        } else if pluginID == "antigravity" {
            let liveID = await identities.nativeSessionID(
                pluginID: pluginID,
                processID: native.processID,
                runtimeID: native.runtimeID
            )
            if let liveID {
                if liveID != native.source.sessionID {
                    await windowManager.refreshVerifiedConversation(
                        liveID,
                        replacing: native,
                        processNamesByPlugin: registry.processNamesByPlugin
                    )
                    throw AgentRestartError("The active conversation changed. Reopen its tab's menu.")
                }
            } else if windowManager.isProcessDetectedAgentPane(native.source.paneID) {
                throw AgentRestartError("Could not verify the active conversation. Wait for the Agent to finish starting or switching conversations, then try again.")
            }
        }
        // R01/R02: Re-verify process runtime and full Host pane state AFTER
        // awaiting external conversation probes so any pane move, cwd change,
        // process replacement, or state update during the await fails closed.
        guard
            identities.runtimeID(native.processID) == native.runtimeID,
            windowManager.paneStates[native.source.paneID].flatMap(AgentForkSource.init(pane:)) == native.source else {
            throw postAwaitMismatchError()
        }
    }
}
