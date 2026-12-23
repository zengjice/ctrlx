import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    func workflowAgentPluginIDs() -> [String] {
        workflowAgentLaunchOptions().map(\.id)
    }

    func workflowAgentLaunchOptions() -> [RoomLaunchAgent] {
        localAgentLaunchAgents().filter { pluginRegistry?.core($0.id) is any AgentWorkflowProviding }
    }

    var workflowAgentDirectorySource: RoomDirectorySource {
        .init(id: "local", create: { request in
            @Dependency(RoomDirectoryClient.self) var client
            return try await client.create(request)
        }) { request in
            @Dependency(RoomDirectoryClient.self) var client
            return try await client.list(request)
        }
    }

    func workflowAgentCreation(hostID: UUID, creationID: UUID? = nil, firstWindowName: String? = nil, sessionOptions: [String: String] = [:]) async throws -> AgentWorkflowAgentCreation {
        guard await agentRuntimeCatalog?.hostID == hostID else {
            throw AgentWorkflowError(agentWorkflowStartupError ?? "The Host is unavailable or changed. Reload before creating an Agent.")
        }
        var seen: Set<UUID> = []
        let sessions = tmuxService.panes.compactMap { pane -> AgentWorkflowAgentCreation.Session? in
            guard let identity = pane.workspaceIdentity, seen.insert(identity.sessionID).inserted else { return nil }
            return .init(name: pane.sessionName, identity: identity, directory: pane.currentPath)
        }
        return AgentWorkflowAgentCreation(
            hostID: hostID, sessions: sessions,
            agents: workflowAgentLaunchOptions(),
            directorySource: workflowAgentDirectorySource
        ) { [weak self] session, request in
            guard
                let self, let pluginID = request.pluginID,
                let core = pluginRegistry?.core(pluginID), core is any AgentWorkflowProviding else {
                throw AgentWorkflowError("The workflow Agent plugin is no longer available.")
            }
            guard await agentRuntimeCatalog?.hostID == hostID else {
                throw AgentWorkflowError("The Host is unavailable or changed. Reload before creating an Agent.")
            }
            let paneID: String
            let serverID: String
            let shortcutDefaults: AgentModelShortcuts
            if let session {
                let created = try await TmuxWindowCreation.createWithResolvedProvider(
                    request, core: core, tmux: tmuxService, expectedWorkspacePane: session.identity,
                    windowName: firstWindowName, creationID: creationID
                )
                paneID = created.paneID
                serverID = session.identity.serverID
                shortcutDefaults = newAgentModelShortcuts(
                    pluginID: pluginID,
                    providerID: created.resolvedProviderID,
                    workingDirectory: request.workingDirectory
                )
            } else {
                let prepared = try await RoomLaunchPreparation.prepare(
                    path: request.workingDirectory, pluginID: pluginID, requireAgentLaunch: true,
                    core: core, providerID: request.providerID
                )
                shortcutDefaults = newAgentModelShortcuts(
                    pluginID: pluginID,
                    providerID: request.providerID,
                    workingDirectory: prepared.workingDirectory,
                    prepared: prepared
                )
                #if os(macOS)
                    let vaultLaunch = try await tmuxService.prepareVaultLaunch(prepared)
                    let launch = vaultLaunch.agentLaunch
                #else
                    let launch = try tmuxService.agentLaunch(prepared)
                #endif
                do {
                    let created = try await tmuxService.createSession(
                        baseName: request.sessionName, width: 120, height: 40,
                        workingDirectory: prepared.workingDirectory,
                        runCommand: launch?.command, launchPayload: launch?.payload,
                        firstWindowName: firstWindowName ?? (creationID == nil ? (pluginRegistry?.manifest(pluginID)?.shortName ?? pluginID) : "Orbie"),
                        creationID: creationID, sessionOptions: sessionOptions
                    )
                    #if os(macOS)
                        try await vaultLaunch.awaitReady()
                    #endif
                    paneID = created.paneId
                    serverID = created.serverID
                } catch {
                    #if os(macOS)
                        vaultLaunch.cleanup()
                    #endif
                    throw error
                }
            }
            _ = await tmuxService.refreshPanes()
            if let captured = try? await tmuxService.captureWorkspacePane(target: paneID), captured.identity.serverID == serverID {
                agentModelPreferences.initialize(.init(pane: captured.identity, defaults: shortcutDefaults), hostID: "local")
                await connectedViewerManager?.pushSessionStateToAll()
            }
            return .init(paneID: paneID, scope: .init(hostID: hostID, serverID: serverID), pluginID: pluginID)
        }
    }
}
