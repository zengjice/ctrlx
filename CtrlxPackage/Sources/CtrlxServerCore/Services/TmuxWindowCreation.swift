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
package enum TmuxWindowCreation {
    /// Resolves the effective plugin ID whenever the caller explicitly requests
    /// an Agent launch (via plugin, provider, or Git worktree). Returns `nil`
    /// for a plain shell window.
    package static func effectiveLaunchPluginID(for request: CreateTmuxWindow) -> String? {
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

    package static func prepare(_ request: CreateTmuxWindow, core: (any PluginCore)?) async throws -> RoomLaunchPreparation {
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
    package static func create(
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

    package struct CreatedWindow: Sendable {
        package let paneID: String
        package let resolvedProviderID: String?
        package let routedToDirectorySession: Bool
        package let sessionName: String
        package let serverID: String?
    }

    /// Returns true when creating a window in `workingDirectory` inside `sessionName`
    /// would mix two distinct directories (or Git worktrees) into one physical tmux session.
    @MainActor
    package static func routesToDistinctDirectory(
        sessionName: String,
        workingDirectory: String?,
        resourceSessionID: UUID?,
        tmux: TmuxService
    ) -> Bool {
        guard
            let rawDir = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawDir.isEmpty else { return false }
        let targetCanonical = HostDirectoryPath.canonicalize(rawDir)
        let sessionPanes = tmux.panes.filter { $0.sessionName == sessionName }
        if sessionPanes.contains(where: { $0.orbieHostID != nil }) {
            return false
        }
        if !sessionPanes.isEmpty {
            let anchors = Set(sessionPanes.compactMap(\.directoryPath).map { HostDirectoryPath.canonicalize($0) })
            if !anchors.isEmpty {
                return anchors != [targetCanonical]
            }
            let livePaths = Set(
                sessionPanes.compactMap { pane -> String? in
                    let trimmed = pane.currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : HostDirectoryPath.canonicalize(trimmed)
                }
            )
            return !livePaths.isEmpty && livePaths != [targetCanonical]
        }
        if
            let resourceID = resourceSessionID,
            let resource = tmux.resourceRooms.first(where: { $0.id == resourceID && $0.orbieHostID == nil }) {
            let trimmed = resource.directory.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return HostDirectoryPath.canonicalize(trimmed) != targetCanonical
            }
        }
        return false
    }

    @MainActor
    private static func verifySourceSession(
        sessionName: String,
        identity: WorkspacePaneIdentity?,
        resourceSessionID: UUID?,
        tmux: TmuxService
    ) async throws {
        if let resourceSessionID {
            guard
                tmux.resourceRooms.contains(where: { $0.id == resourceSessionID && $0.name == sessionName }),
                identity == nil || identity?.sessionID == resourceSessionID else {
                throw TmuxError.commandFailed(message: "The room changed. Select it again.")
            }
            if let identity {
                try await tmux.checkWorkspaceSession(sessionName, identity: identity)
            } else if await tmux.sessionExists(named: sessionName) {
                let captured = try await tmux.captureWorkspacePane(target: TmuxService.sessionTarget(sessionName))
                guard captured.identity.sessionID == resourceSessionID else {
                    throw TmuxError.commandFailed(message: "The room changed. Select it again.")
                }
            }
        } else if let identity {
            try await tmux.checkWorkspaceSession(sessionName, identity: identity)
        } else {
            guard await tmux.sessionExists(named: sessionName) else {
                throw APIError.notFound("Room '\(sessionName)' not found.")
            }
        }
    }

    @MainActor
    package static func createWithResolvedProvider(
        _ request: CreateTmuxWindow,
        core: (any PluginCore)?,
        tmux: TmuxService,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        windowName: String? = nil,
        fallbackWindowName: String? = nil,
        extraPluginPlaceholderNames: Set<String> = [],
        creationID: UUID? = nil,
        extraLaunchEnvironment: [String: String] = [:],
        trustLease: AgentPromptFolderTrustLease? = nil,
        beforeCreate: (@Sendable () async throws -> Void)? = nil
    ) async throws -> CreatedWindow {
        let identity = expectedWorkspacePane ?? tmux.panes.first { $0.sessionName == request.sessionName }?.workspaceIdentity
        // Validate the destination Room (and bound workspace / resource session identity)
        // against live tmux BEFORE preparing any Git worktree so missing or replaced
        // Rooms never leave orphaned worktrees/branches behind (R48, #7a).
        try await verifySourceSession(
            sessionName: request.sessionName,
            identity: identity,
            resourceSessionID: request.resourceSessionID,
            tmux: tmux
        )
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
            launch: effectivePrepared.launch,
            fallbackName: fallbackWindowName,
            extraPluginNames: extraPluginPlaceholderNames
        )
        let promptLaunch: TmuxService.AgentPromptLaunchContext? = if
            let launchPluginID = effectiveLaunchPluginID(for: request),
            agentLaunch != nil,
            let launchDirectory = effectivePrepared.workingDirectory {
            .init(pluginID: launchPluginID, mode: .fresh, directory: launchDirectory, trustLease: trustLease)
        } else {
            nil
        }
        let routesToDistinctDirectory = Self.routesToDistinctDirectory(
            sessionName: request.sessionName,
            workingDirectory: effectivePrepared.workingDirectory,
            resourceSessionID: request.resourceSessionID,
            tmux: tmux
        )
        // Always supply a creationID whenever pre-launch checks (`verifySourceSession` /
        // `beforeCreate`) can abort after creating the target pane so `retireUnlaunchedPane`
        // cleans up the unlaunched pane instead of leaving an orphan session/window (#7a).
        let effectiveCreationID = creationID ?? ((routesToDistinctDirectory || beforeCreate != nil) ? UUID() : nil)
        do {
            let paneID: String
            let targetSessionName: String
            let targetServerID: String?
            if routesToDistinctDirectory, let resolvedDir = effectivePrepared.workingDirectory {
                let verifySourceSession: @Sendable () async throws -> Void = { [tmux, sessionName = request.sessionName, identity, resourceSessionID = request.resourceSessionID, beforeCreate] in
                    try await Self.verifySourceSession(
                        sessionName: sessionName,
                        identity: identity,
                        resourceSessionID: resourceSessionID,
                        tmux: tmux
                    )
                    try await beforeCreate?()
                }
                try await verifySourceSession()
                let created = try await tmux.createOrReuseDirectoryPane(
                    workingDirectory: resolvedDir,
                    preferredBaseName: nil,
                    width: 120,
                    height: 40,
                    runCommand: agentLaunch?.command,
                    launchPayload: agentLaunch?.payload,
                    firstWindowName: initialTitle.name ?? "terminal 1",
                    firstWindowTitleOrigin: initialTitle.origin,
                    creationID: effectiveCreationID,
                    promptLaunch: promptLaunch,
                    beforeCreate: verifySourceSession
                )
                paneID = created.paneId
                targetSessionName = created.sessionName
                targetServerID = created.serverID.isEmpty ? nil : created.serverID
            } else {
                paneID = try await tmux.newWindow(
                    sessionName: request.sessionName,
                    workingDirectory: effectivePrepared.workingDirectory,
                    windowName: initialTitle.name,
                    titleOrigin: initialTitle.origin,
                    runCommand: agentLaunch?.command,
                    launchPayload: agentLaunch?.payload,
                    expectedWorkspacePane: identity,
                    resourceSessionID: request.resourceSessionID,
                    creationID: effectiveCreationID,
                    promptLaunch: promptLaunch,
                    beforeCreate: beforeCreate
                )
                targetSessionName = request.sessionName
                targetServerID = identity?.serverID
            }
            #if os(macOS)
                try await vaultLaunch.awaitReady()
            #endif
            return CreatedWindow(
                paneID: paneID,
                resolvedProviderID: resolvedProviderID,
                routedToDirectorySession: routesToDistinctDirectory,
                sessionName: targetSessionName,
                serverID: targetServerID
            )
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
