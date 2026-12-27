import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Logging

extension AppCoordinator {
    func makeAgentRestartService(
        inputClaim: AgentWorkflowInputGate.Claim? = nil,
        manualFolderTrust: Bool = false,
        extraEnvironment: [String: String] = [:],
        validate: @escaping @MainActor @Sendable () async throws -> Void = { }
    ) -> AgentRestartService {
        AgentRestartService(
            capture: { [weak self] request, workspace in
                guard let self else { throw AgentRestartError("Host is shutting down.") }
                try await validate()
                return try await captureAgentRestartIdentity(request, workspace: workspace)
            },
            core: { [weak self] in self?.pluginRegistry?.core($0) as? any AgentSessionResuming },
            models: { [weak self] proof in
                guard let self else { throw AgentRestartError("Host is shutting down.") }
                guard
                    let workspace = proof.source.workspaceIdentity,
                    pluginRegistry?.core(proof.source.pluginID) is any AgentModelProviding else { return nil }
                // CLIs with no readable live model retain their recorded startup options.
                let snapshot = try? await handleAgentModels(.init(workspacePane: workspace), paneID: proof.source.paneID, expectedConversationID: proof.source.sessionID)
                try Task.checkCancellation()
                return snapshot
            },
            resume: { [weak self] proof, command in
                guard let self else { throw AgentRestartError("Host is shutting down.") }
                let gate = tmuxService.workflowInputGate
                var folderTrust: AgentPromptMonitor.FolderTrust?
                if manualFolderTrust, !command.logoutBeforeResume, let monitor = agentPromptMonitor, let gate {
                    let savedOrbie: OrbieRecord? = if let paths = ctrlxPaths, let hostID = agentRuntimeCatalog?.hostID {
                        try? await OrbieStore(paths: paths, hostID: hostID).load()
                    } else {
                        nil
                    }
                    let isOrbiePane = ctrlxPaths.map { paths in
                        OrbieResumeFolderTrust.isOrbiePane(
                            workspace: proof.source.workspaceIdentity,
                            directory: proof.source.workingDirectory,
                            paths: paths,
                            liveRecord: orbie?.record,
                            savedRecord: savedOrbie
                        )
                    } ?? false
                    if isOrbiePane {
                        // Orbie requires its dedicated managed-role authorization; never degrade to ordinary folder trust.
                        if let paths = ctrlxPaths, let role = orbie, let hostID = role.record?.hostID {
                            do {
                                folderTrust = try await OrbieResumeFolderTrust.prepare(proof, store: OrbieStore(paths: paths, hostID: hostID)) { [weak self, weak role, weak monitor] in
                                    guard
                                        let self, let role, let monitor,
                                        orbie === role, agentPromptMonitor === monitor, tmuxService.workflowInputGate === gate,
                                        !role.isBusy, !role.isRestoring else { return nil }
                                    return role.record
                                }
                            } catch {
                                Logger(label: "com.ctrlx.agent-prompts").notice("Orbie folder trust requires manual confirmation: \(error.localizedDescription)")
                            }
                        }
                    } else if
                        let hostID = agentRuntimeCatalog?.hostID,
                        pluginRegistry?.core(proof.source.pluginID) is any AgentStartupFolderTrustProviding {
                        folderTrust = await OrbieResumeFolderTrust.prepareManualResume(proof, hostID: hostID)
                    }
                }
                let handlePrompts: (@MainActor @Sendable (AgentWorkflowInputGate.Claim) -> Void)?
                if let folderTrust, let workspace = proof.source.workspaceIdentity {
                    handlePrompts = { [weak self] claim in
                        self?.agentPromptMonitor?.start(workspace: workspace, directory: proof.source.workingDirectory, claim: claim, previousRuntime: proof.runtimeID, pluginID: proof.source.pluginID, folderTrust: folderTrust)
                    }
                } else {
                    handlePrompts = nil
                }
                try await tmuxService.restartAgent(proof, command: command, inputClaim: inputClaim, extraEnvironment: extraEnvironment, handleStartupPrompts: handlePrompts) { [weak self] in
                    guard let self else { throw AgentRestartError("Host is shutting down.") }
                    let current = try await captureAgentRestartIdentity(.init(source: proof.source, runtimeID: proof.runtimeID), workspace: proof.source.workspaceIdentity)
                    guard current.processID == proof.processID, current.runtimeID == proof.runtimeID else {
                        throw AgentRestartError("The Agent process changed before exit.")
                    }
                    try await validate()
                }
                windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
                await refreshAgentCommandIdentity()
                await connectedViewerManager?.pushSessionStateToAll()
            }
        )
    }

    func restartAgentSession(_ request: RestartAgentSession, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        try await agentRestartService.restart(request, expectedWorkspacePane: expectedWorkspacePane)
    }

    private func captureAgentRestartIdentity(_ request: RestartAgentSession, workspace: WorkspacePaneIdentity?) async throws -> AgentSessionIdentity {
        try await captureAgentCommandIdentity(request.source, workspace: workspace) { request.matches($0, runtimeID: $1) }
    }

    func captureAgentForkIdentity(
        _ source: AgentForkSource,
        runtimeID: String? = nil,
        scanMode: AgentCommandScanMode = .fresh
    ) async throws -> AgentSessionIdentity {
        try await captureAgentCommandIdentity(
            source,
            workspace: source.workspaceIdentity,
            scanMode: scanMode
        ) {
            source.matches($0) && (runtimeID == nil || runtimeID == $1)
        }
    }

    private func captureAgentCommandIdentity(
        _ source: AgentForkSource,
        workspace: WorkspacePaneIdentity?,
        scanMode: AgentCommandScanMode = .fresh,
        matches: (AgentForkSource, String) -> Bool
    ) async throws -> AgentSessionIdentity {
        @Dependency(AgentSessionIdentityClient.self) var identities
        let detected: [String: TmuxService.DetectedAgentPane]?
        switch scanMode {
        case let .preloaded(scanned):
            // Consume only the scan produced by this request's immediately
            // preceding forced refresh; `nil` fails closed without ever falling
            // back to `TmuxService`'s 1s cached snapshot or racing concurrent requests (R02).
            detected = scanned
        case .fresh:
            windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
            detected = await refreshAgentCommandIdentity()
        }
        guard
            let registry = pluginRegistry,
            let detected,
            let process = detected[source.paneID], let state = windowManager.paneStates[source.paneID],
            let native = await identities.currentIdentity(in: state, detected: process), matches(native.source, native.runtimeID),
            workspace == nil || workspace?.isSamePane(as: native.source.workspaceIdentity) == true else {
            throw AgentRestartError("The Agent conversation or terminal changed, or its identity is unverified. Reopen the current tab's menu.")
        }
        let captured = try await captureAgentBinding(paneID: native.source.paneID, detected: process)
        let writerID: String? = if CodexProcessSessionReader.supports(pluginID: process.pluginID) {
            await identities.codexSessionID(native.processID, native.runtimeID)
        } else {
            native.source.sessionID
        }
        guard
            captured.binding.matches(native), captured.info.currentPath == native.source.workingDirectory,
            identities.runtimeID(native.processID) == native.runtimeID,
            windowManager.paneStates[native.source.paneID].flatMap(AgentForkSource.init(pane:)) == native.source else {
            throw AgentRestartError("The Agent process or directory changed before restart.")
        }
        guard let writerID else {
            throw AgentRestartError("Could not verify the active conversation. Wait for the Agent to finish starting or switching conversations, then try again.")
        }
        if writerID != native.source.sessionID {
            await windowManager.refreshVerifiedConversation(writerID, replacing: native, processNamesByPlugin: registry.processNamesByPlugin)
            throw AgentRestartError("The active conversation changed. Reopen its tab's menu.")
        }
        return native
    }
}
