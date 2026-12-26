import CtrlxNetworking
import CtrlxPluginProtocol
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif
import Dependencies
import Foundation

/// One Host-side entry point for local UI and Viewer requests. Plugin commands
/// and environment never come from the Viewer. Validate before creating a pane.
enum TmuxWindowCreation {
    /// Resolves the effective plugin ID whenever the caller explicitly requests
    /// an Agent launch (via plugin, provider, or Git worktree). Returns `nil`
    /// for a plain shell window.
    static func effectiveLaunchPluginID(for request: CreateTmuxWindow) -> String? {
        if let pluginID = request.pluginID?.trimmingCharacters(in: .whitespacesAndNewlines), !pluginID.isEmpty {
            return pluginID
        }
        if
            let providerID = request.providerID?.trimmingCharacters(in: .whitespacesAndNewlines), !providerID.isEmpty {
            return AgentLaunchDefaults.pluginID
        }
        if request.worktree != nil {
            return AgentLaunchDefaults.pluginID
        }
        return nil
    }

    static func prepare(_ request: CreateTmuxWindow, core: (any PluginCore)?) async throws -> RoomLaunchPreparation {
        guard let pluginID = effectiveLaunchPluginID(for: request) else {
            return RoomLaunchPreparation(workingDirectory: request.workingDirectory, launch: nil)
        }
        let path = request.workingDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let provider = request.providerID?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await RoomLaunchPreparation.prepare(
            path: path,
            pluginID: pluginID,
            requireAgentLaunch: true,
            core: core,
            worktree: request.worktree,
            providerID: provider?.isEmpty == false ? provider : nil,
            overridingArguments: request.extraArgs,
            modelSelection: request.modelSelection
        )
    }

    @MainActor
    static func create(
        _ request: CreateTmuxWindow,
        core: (any PluginCore)?,
        tmux: TmuxService,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        windowName: String? = nil,
        creationID: UUID? = nil,
        extraLaunchEnvironment: [String: String] = [:],
        trustLease: AgentPromptFolderTrustLease? = nil,
        beforeCreate: (@Sendable () async throws -> Void)? = nil
    ) async throws -> String {
        try await createWithResolvedProvider(
            request,
            core: core,
            tmux: tmux,
            expectedWorkspacePane: expectedWorkspacePane,
            windowName: windowName,
            creationID: creationID,
            extraLaunchEnvironment: extraLaunchEnvironment,
            trustLease: trustLease,
            beforeCreate: beforeCreate
        ).paneID
    }

    @MainActor
    static func createWithResolvedProvider(
        _ request: CreateTmuxWindow,
        core: (any PluginCore)?,
        tmux: TmuxService,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        windowName: String? = nil,
        creationID: UUID? = nil,
        extraLaunchEnvironment: [String: String] = [:],
        trustLease: AgentPromptFolderTrustLease? = nil,
        beforeCreate: (@Sendable () async throws -> Void)? = nil
    ) async throws -> (paneID: String, resolvedProviderID: String?) {
        let identity = expectedWorkspacePane ?? tmux.panes.first { $0.sessionName == request.sessionName }?.workspaceIdentity
        // Validate the destination Room (and bound workspace identity when present)
        // against live tmux BEFORE preparing any Git worktree so missing or replaced
        // Rooms never leave orphaned worktrees/branches behind (R48).
        if request.resourceSessionID == nil {
            if let identity {
                try await tmux.checkWorkspaceSession(request.sessionName, identity: identity)
            } else {
                guard await tmux.sessionExists(named: request.sessionName) else {
                    throw APIError.notFound("Room '\(request.sessionName)' not found.")
                }
            }
        }
        try await beforeCreate?()
        let prepared = try await prepare(request, core: core).addingLaunchEnvironment(extraLaunchEnvironment)
        try await beforeCreate?()
        let resolvedProviderID = prepared.launch?.env[AgentProviderEnvironment.markerKey] ?? request.providerID
        #if os(macOS)
            let vaultLaunch: TmuxService.PreparedVaultLaunch
            do {
                vaultLaunch = try await tmux.prepareVaultLaunch(prepared)
            } catch {
                throw prepared.worktreeAwareError(error)
            }
            let effectivePrepared = vaultLaunch.preparation
            let agentLaunch = vaultLaunch.agentLaunch
        #else
            let effectivePrepared = prepared
            let agentLaunch = try tmux.agentLaunch(effectivePrepared)
        #endif
        let explicitName = (windowName?.isEmpty == false ? windowName : nil) ?? request.windowName
        let initialTitle = AgentTabAutoTitle.resolvedInitialWindowTitle(
            explicitName: explicitName,
            worktreeName: request.worktree?.name,
            hasWorktree: request.worktree != nil,
            launch: effectivePrepared.launch
        )
        let promptLaunch: TmuxService.AgentPromptLaunchContext? = if
            let launchPluginID = effectiveLaunchPluginID(for: request),
            agentLaunch != nil,
            let launchDirectory = effectivePrepared.workingDirectory {
            .init(pluginID: launchPluginID, mode: .fresh, directory: launchDirectory, trustLease: trustLease)
        } else {
            nil
        }
        do {
            let paneID = try await tmux.newWindow(
                sessionName: request.sessionName,
                workingDirectory: effectivePrepared.workingDirectory,
                windowName: initialTitle.name,
                titleOrigin: initialTitle.origin,
                runCommand: agentLaunch?.command,
                launchPayload: agentLaunch?.payload,
                expectedWorkspacePane: identity,
                resourceSessionID: request.resourceSessionID,
                creationID: creationID,
                promptLaunch: promptLaunch,
                beforeCreate: beforeCreate
            )
            #if os(macOS)
                try await vaultLaunch.awaitReady()
            #endif
            return (paneID, resolvedProviderID)
        } catch is CancellationError {
            #if os(macOS)
                vaultLaunch.cleanup()
            #endif
            throw CancellationError()
        } catch {
            #if os(macOS)
                vaultLaunch.cleanup()
            #endif
            throw effectivePrepared.worktreeAwareError(error)
        }
    }
}
