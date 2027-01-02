import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxServerCore
import CtrlxServerWorkflows
import Dependencies
import Foundation

package extension AppCoordinator {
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
                    core: core, providerID: request.providerID, modelSelection: request.modelSelection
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
                    let promptLaunch: TmuxService.AgentPromptLaunchContext? = if launch != nil, let directory = prepared.workingDirectory {
                        .init(pluginID: pluginID, mode: .fresh, directory: directory)
                    } else {
                        nil
                    }
                    let created = try await tmuxService.createSession(
                        baseName: request.sessionName, width: 120, height: 40,
                        workingDirectory: prepared.workingDirectory,
                        runCommand: launch?.command, launchPayload: launch?.payload,
                        firstWindowName: firstWindowName ?? (creationID == nil ? (pluginRegistry?.manifest(pluginID)?.shortName ?? pluginID) : "Orbie"),
                        firstWindowTitleOrigin: (firstWindowName != nil || creationID != nil) ? .explicitManual : .automaticDefault,
                        creationID: creationID, sessionOptions: sessionOptions,
                        promptLaunch: promptLaunch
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

    func workflowLaunchCatalog(
        pluginID: String?,
        providerID: String?,
        workingDirectory: String? = nil,
        refresh: Bool
    ) async throws -> AgentWorkflowLaunchCatalog {
        let launchOptions = workflowAgentLaunchOptions()
        let supportsModelsByID: [String: Bool] = Dictionary(uniqueKeysWithValues: launchOptions.map { option in
            let core = pluginRegistry?.core(option.id)
            return (option.id, (core as? any AgentModelProviding)?.supportsLaunchModelSelection == true)
        })
        async let readinessByID: [String: String?] = withTaskGroup(of: (String, String?).self) { group in
            for option in launchOptions {
                let id = option.id
                group.addTask {
                    let readiness = await self.inspectOrbieEngineReadiness(pluginID: id, refresh: refresh)
                    return (id, readiness.launchIssue)
                }
            }
            var issues: [String: String?] = [:]
            issues.reserveCapacity(launchOptions.count)
            for await (id, issue) in group {
                issues[id] = issue
            }
            return issues
        }
        let sessionPanes: [PaneInfo]
        if refresh {
            sessionPanes = try await tmuxService.readWorkspacePanes()
        } else if let liveRoutes = try? await tmuxService.readWorkspacePanes() {
            sessionPanes = liveRoutes
        } else {
            sessionPanes = tmuxService.panes
        }
        let resolvedIssues = await readinessByID
        let engines: [AgentWorkflowLaunchCatalog.Engine] = launchOptions.map { option in
            let core = pluginRegistry?.core(option.id)
            let supportsFork = core is any AgentSessionForking
            let supportsForkProviderOverride = core is any AgentProviderForking
            let supportsForkModelCustomization = Self.supportsForkModelCustomization(pluginID: option.id)
            let forkRequiresCurrentDirectory = option.id == "opencode"
            return .init(
                id: option.id,
                name: option.name,
                providers: option.providers.map { .init(id: $0.id, name: $0.name) },
                defaultProviderID: option.defaultProviderID,
                supportsLaunchModelSelection: supportsModelsByID[option.id] == true,
                unavailableReason: resolvedIssues[option.id] ?? nil,
                supportsFork: supportsFork,
                supportsForkProviderOverride: supportsForkProviderOverride,
                supportsForkModelCustomization: supportsForkModelCustomization,
                forkRequiresCurrentDirectory: forkRequiresCurrentDirectory
            )
        }
        let sessions = Self.workflowLaunchSessions(from: sessionPanes)

        var models: [AgentModelOption]?
        var modelsUnavailableReason: String?
        if let pluginID, !pluginID.isEmpty {
            let core = pluginRegistry?.core(pluginID)
            if (core as? any AgentModelProviding)?.supportsLaunchModelSelection == true {
                do {
                    let resolvedProvider = try resolvedPrelaunchModelProviderID(
                        pluginID: pluginID,
                        requestedProviderID: providerID,
                        workingDirectory: workingDirectory
                    )
                    models = try await cachedOrbieProviderModels(pluginID: pluginID, providerID: resolvedProvider, refresh: refresh)
                } catch {
                    modelsUnavailableReason = error.localizedDescription
                }
            } else {
                modelsUnavailableReason = "Engine '\(pluginID)' does not support launch-time model selection."
            }
        }
        return AgentWorkflowLaunchCatalog(
            engines: engines,
            sessions: sessions,
            models: models,
            modelsUnavailableReason: modelsUnavailableReason
        )
    }

    static func workflowLaunchSessions(from panes: [PaneInfo]) -> [AgentWorkflowLaunchCatalog.Session] {
        var seen: Set<AgentWorkflowSessionReference> = []
        return panes.compactMap { pane -> AgentWorkflowLaunchCatalog.Session? in
            guard let identity = pane.workspaceIdentity else { return nil }
            let ref = AgentWorkflowSessionReference(identity)
            guard seen.insert(ref).inserted else { return nil }
            return .init(name: pane.sessionName, identity: identity, directory: pane.currentPath)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func workflowLivePaneSnapshot(from panes: [PaneInfo]) -> AgentWorkflowLivePaneSnapshot {
        var sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
        for session in workflowLaunchSessions(from: panes) {
            sessionDirectories[AgentWorkflowSessionReference(session.identity)] = session.directory
        }
        var paneDirectories: [AgentWorkflowLivePaneSnapshot.PaneKey: String] = [:]
        for pane in panes {
            guard let identity = pane.workspaceIdentity else { continue }
            let key = AgentWorkflowLivePaneSnapshot.PaneKey(workspacePane: identity, paneID: pane.paneId)
            if paneDirectories[key] == nil {
                paneDirectories[key] = pane.currentPath
            }
        }
        return AgentWorkflowLivePaneSnapshot(
            sessionDirectories: sessionDirectories,
            paneDirectories: paneDirectories
        )
    }

    func workflowLivePaneSnapshot() async throws -> AgentWorkflowLivePaneSnapshot {
        let livePanes: [PaneInfo]
        do {
            livePanes = try await tmuxService.readWorkspacePanes()
        } catch {
            throw AgentWorkflowStartRejection(
                "Could not verify live working folders from tmux (\(error.localizedDescription)). Retry once tmux responds."
            )
        }
        return Self.workflowLivePaneSnapshot(from: livePanes)
    }

    static func supportsForkModelCustomization(pluginID: String) -> Bool {
        ["codex", "claude-code", "antigravity"].contains(pluginID)
    }

    func validateWorkflowAutoCreateRoles(
        _ definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        panes: [PaneInfo]? = nil
    ) async throws -> [UUID: AgentWorkflowCapabilities] {
        guard let specs = definition.agentLaunchSpecs, !specs.isEmpty else { return [:] }
        let usedRoleIDs = definition.agentInstanceIDs
        let needsLivePanes = panes == nil && definition.agents.contains { role in
            guard usedRoleIDs.contains(role.id), let spec = specs[role.id] else { return false }
            switch spec.destination {
            case .existingRoom:
                return true
            case .followBoundRole:
                if case .existingRoom = definition.followDestinationSource(for: role.id, in: instances) {
                    return true
                }
                return false
            case .newRoom:
                return false
            }
        }
        let livePanes: [PaneInfo]
        if let panes {
            livePanes = panes
        } else if needsLivePanes {
            do {
                livePanes = try await tmuxService.readWorkspacePanes()
            } catch {
                throw AgentWorkflowStartRejection(
                    "Could not verify live Room state from tmux (\(error.localizedDescription)). Retry once tmux responds."
                )
            }
        } else {
            livePanes = tmuxService.panes
        }
        @Dependency(RoomDirectoryClient.self) var directories
        let workflowTargetDir = definition.normalizedWorkingDirectoryInput
        var capabilitiesByRole: [UUID: AgentWorkflowCapabilities] = [:]
        for role in definition.agents where usedRoleIDs.contains(role.id) {
            guard let spec = specs[role.id] else { continue }
            // #6: Remote Participant Host auto-create specs are validated on the target
            // Participant Host during `.provisionRole` rather than against the Coordinator's
            // local plugins, rooms, and filesystem, except capability gating for enhancements.
            if let targetHostID = spec.hostID, targetHostID != definition.hostID {
                if spec.usesEnhancementsFeature {
                    try validateRemoteHostWorkflowEnhancements(hostID: targetHostID)
                }
                let fallbackCapabilities = (pluginRegistry?.core(spec.pluginID) as? any AgentWorkflowProviding)?.workflowCapabilities
                    ?? AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024)
                capabilitiesByRole[role.id] = fallbackCapabilities
                continue
            }
            guard
                let core = pluginRegistry?.core(spec.pluginID),
                let workflowCore = core as? any AgentWorkflowProviding else {
                throw AgentWorkflowStartRejection("\(role.name): Agent plugin '\(spec.pluginID)' is not available for workflows.")
            }
            let readiness = await inspectOrbieEngineReadiness(pluginID: spec.pluginID)
            if let issue = readiness.launchIssue {
                throw AgentWorkflowStartRejection("\(role.name) (\(spec.pluginID)): \(issue)")
            }
            if let providerID = spec.providerID {
                if spec.effectiveMode == .fork, !(core is any AgentProviderForking) {
                    throw AgentWorkflowStartRejection("\(role.name) (\(spec.pluginID)): Engine does not support overriding Provider when Forking.")
                }
                guard let selector = core as? any AgentProviderSelecting else {
                    throw AgentWorkflowStartRejection("\(role.name) (\(spec.pluginID)): Engine does not support Provider selection.")
                }
                let options = await selector.providerOptions()
                // D02 / ADC compat: Preserve saved Antigravity workflows that
                // recorded legacy `"cli"` (mapped to `"google"`) or explicit
                // `"adc"` even when ADC is hidden from default provider pickers.
                let normalizedProviderID = (spec.pluginID == "antigravity" && providerID == "cli") ? "google" : providerID
                let isLegacyAntigravityADC = spec.pluginID == "antigravity" && providerID == "adc"
                guard isLegacyAntigravityADC || options.contains(where: { $0.id == providerID || $0.id == normalizedProviderID }) else {
                    throw AgentWorkflowStartRejection("\(role.name) (\(spec.pluginID)): Selected Provider '\(providerID)' is no longer available.")
                }
            }
            let isFork = spec.effectiveMode == .fork
            var resolvedForkSourceInstance: AgentWorkflowInstance?
            if isFork {
                guard core is any AgentSessionForking else {
                    throw AgentWorkflowStartRejection("\(role.name) (\(spec.pluginID)): This Agent engine does not support native Fork.")
                }
                guard let forkSource = spec.forkSource else {
                    throw AgentWorkflowStartRejection("\(role.name): Choose a source Agent or earlier role to fork from.")
                }
                let customizesForkModel = spec.forkModelPolicy == .targetDefault
                    || spec.forkModelPolicy == .custom
                    || spec.modelSelection != nil
                if customizesForkModel, !Self.supportsForkModelCustomization(pluginID: spec.pluginID) {
                    throw AgentWorkflowStartRejection("\(role.name) (\(spec.pluginID)): This Agent does not support customizing Model or Effort when Forking.")
                }
                switch forkSource {
                case let .agent(target):
                    guard target.hostID == definition.hostID else {
                        throw AgentWorkflowStartRejection("\(role.name): Fork source must be on the same Host as this auto-created role.")
                    }
                    guard let liveSource = instances.first(where: { $0.agentID == target.agentID }) else {
                        throw AgentWorkflowStartRejection("\(role.name): The selected Fork source Agent is no longer available. Refresh Agents and try again.")
                    }
                    guard liveSource.pluginID == spec.pluginID else {
                        throw AgentWorkflowStartRejection("\(role.name): Fork source engine '\(liveSource.pluginID)' does not match '\(spec.pluginID)'.")
                    }
                    guard AgentForkSource.isValidSessionID(liveSource.conversationID, pluginID: liveSource.pluginID) else {
                        throw AgentWorkflowStartRejection("\(role.name): Fork source '\(liveSource.displayName)' does not have a verified native conversation yet.")
                    }
                    resolvedForkSourceInstance = liveSource
                case let .role(sourceRoleID):
                    if let liveSource = definition.instance(for: sourceRoleID, in: instances) {
                        guard liveSource.hostID == definition.hostID else {
                            throw AgentWorkflowStartRejection("\(role.name): Fork source role must run on the same Host.")
                        }
                        guard liveSource.pluginID == spec.pluginID else {
                            throw AgentWorkflowStartRejection("\(role.name): Fork source role uses '\(liveSource.pluginID)' instead of '\(spec.pluginID)'.")
                        }
                        guard AgentForkSource.isValidSessionID(liveSource.conversationID, pluginID: liveSource.pluginID) else {
                            throw AgentWorkflowStartRejection("\(role.name): Fork source role '\(liveSource.displayName)' does not have a verified native conversation yet.")
                        }
                        resolvedForkSourceInstance = liveSource
                    }
                }
            }
            // R11: Unify Fork directory priority with `AgentWorkflow.resolvedWorkingDirectory`
            // and `AgentWorkflowDirectoryCheck.resolveAutoCreateDirectory`:
            // explicit role directory -> Fork source directory (or existing room for .existingRoom)
            // -> workflow target directory -> destination fallback.
            let explicitSpecDir = spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            let liveSessionDirs = Self.workflowLivePaneSnapshot(from: livePanes).sessionDirectories
            let forkInheritedDir: String? = if isFork {
                resolvedForkSourceInstance?.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                    ?? definition.resolvedForkSourceWorkingDirectory(
                        for: spec,
                        in: instances,
                        sessionDirectories: liveSessionDirs
                    )?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            } else {
                nil
            }
            let explicitOrTargetDir = explicitSpecDir ?? workflowTargetDir
            let resolvedTargetDir: String?
            switch spec.destination {
            case .followBoundRole:
                if let explicit = explicitSpecDir {
                    do {
                        resolvedTargetDir = try await directories.resolve(explicit)
                    } catch {
                        throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                    }
                } else if isFork, let sourceDir = forkInheritedDir {
                    do {
                        resolvedTargetDir = try await directories.resolve(sourceDir)
                    } catch {
                        throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                    }
                } else if let targetDir = workflowTargetDir {
                    do {
                        resolvedTargetDir = try await directories.resolve(targetDir)
                    } catch {
                        throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                    }
                } else {
                    guard let source = definition.followDestinationSource(for: role.id, in: instances) else {
                        throw AgentWorkflowStartRejection("\(role.name): Follow-bound-role destination requires another active role with a bound Agent or an explicit folder.")
                    }
                    switch source {
                    case let .boundInstance(bound):
                        resolvedTargetDir = bound.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                    case let .existingRoom(sessionRef, otherDir):
                        guard
                            let pane = livePanes.first(where: {
                                $0.workspaceIdentity?.serverID == sessionRef.serverID && $0.workspaceIdentity?.sessionID == sessionRef.sessionID
                            }) else {
                            throw AgentWorkflowStartRejection("\(role.name): The folder referenced by the followed role is no longer available.")
                        }
                        do {
                            resolvedTargetDir = try await directories.resolve(otherDir ?? pane.currentPath)
                        } catch {
                            throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                        }
                    case let .explicitDirectory(otherDir):
                        do {
                            resolvedTargetDir = try await directories.resolve(otherDir)
                        } catch {
                            throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                        }
                    }
                }
            case .existingRoom:
                guard let sessionRef = spec.session else {
                    throw AgentWorkflowStartRejection("\(role.name): Choose an existing folder before starting.")
                }
                guard
                    let pane = livePanes.first(where: {
                        $0.workspaceIdentity?.serverID == sessionRef.serverID && $0.workspaceIdentity?.sessionID == sessionRef.sessionID
                    }) else {
                    throw AgentWorkflowStartRejection("\(role.name): The configured folder is no longer available. Choose another folder or switch to New folder session.")
                }
                let roomDir = isFork
                    ? (explicitSpecDir ?? pane.currentPath)
                    : (explicitOrTargetDir ?? pane.currentPath)
                do {
                    resolvedTargetDir = try await directories.resolve(roomDir)
                } catch {
                    throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                }
            case .newRoom:
                let candidateDir = isFork
                    ? (explicitSpecDir ?? forkInheritedDir ?? workflowTargetDir)
                    : explicitOrTargetDir
                if let dir = candidateDir {
                    do {
                        resolvedTargetDir = try await directories.resolve(dir)
                    } catch {
                        throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                    }
                } else if isFork, case let .role(sourceRoleID) = spec.forkSource, definition.launchSpec(for: sourceRoleID) != nil {
                    resolvedTargetDir = nil
                } else {
                    throw AgentWorkflowStartRejection("\(role.name): Specify a working folder for the new folder session.")
                }
            }
            if isFork, spec.pluginID == "opencode", let targetDir = resolvedTargetDir {
                if let sourceDirRaw = forkInheritedDir, !sourceDirRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let normSource = HostDirectoryPath.canonicalize(sourceDirRaw)
                    let normTarget = HostDirectoryPath.canonicalize(targetDir)
                    if normSource != normTarget {
                        throw AgentWorkflowStartRejection("\(role.name) (opencode): OpenCode Fork only supports the source Agent's current working folder.")
                    }
                }
            }
            func resolveUpstreamInheritedProvider(
                for targetRoleID: UUID,
                visited: inout Set<UUID>
            ) -> (known: Bool, providerID: String?, workingDirectory: String?) {
                guard visited.insert(targetRoleID).inserted else { return (false, nil, nil) }
                guard let currentSpec = definition.launchSpec(for: targetRoleID) else {
                    return (false, nil, nil)
                }
                if let explicit = currentSpec.providerID {
                    return (true, explicit, nil)
                }
                if currentSpec.effectiveMode != .fork {
                    // R8: An upstream Fresh role with `providerID == nil` resolves its default
                    // Provider from its own launch directory (project binding or global default),
                    // never from the downstream Fork role's directory.
                    let upstreamDir = definition.resolvedWorkingDirectory(
                        for: targetRoleID,
                        in: instances,
                        sessionDirectories: liveSessionDirs
                    )?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                    guard let upstreamDir else {
                        return (false, nil, nil)
                    }
                    return (true, nil, upstreamDir)
                }
                guard case let .role(sourceRoleID) = currentSpec.forkSource else {
                    return (false, nil, nil)
                }
                if definition.instance(for: sourceRoleID, in: instances) != nil {
                    return (false, nil, nil)
                }
                return resolveUpstreamInheritedProvider(for: sourceRoleID, visited: &visited)
            }
            var effectiveValidationProviderID = spec.providerID
            var effectiveValidationWorkingDirectory = resolvedTargetDir
            var canValidateModelsAtStart = true
            if isFork, let liveSource = resolvedForkSourceInstance, let targetDir = resolvedTargetDir {
                guard
                    let paneForkSource = windowManager.paneStates[liveSource.paneID].flatMap(AgentForkSource.init(pane:)),
                    paneForkSource.pluginID == liveSource.pluginID,
                    paneForkSource.sessionID == liveSource.conversationID else {
                    throw AgentWorkflowStartRejection("\(role.name): Could not verify live Fork source '\(liveSource.displayName)'. Refresh Agents and try again.")
                }
                do {
                    try await agentForkService.validateWorkflowFork(
                        source: paneForkSource,
                        expectedWorkspacePane: liveSource.workspacePane,
                        projectPath: targetDir,
                        targetProviderID: spec.providerID,
                        modelPolicy: spec.forkModelPolicy,
                        modelSelection: spec.forkModelPolicy == .custom ? spec.modelSelection : nil
                    )
                } catch {
                    throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                }
                if effectiveValidationProviderID == nil, core is any AgentProviderForking {
                    if
                        let sourceInvocation = try? await agentForkSourceInvocation(
                            paneForkSource,
                            scanMode: .fresh,
                            includeLiveModels: false
                        ) {
                        effectiveValidationProviderID = sourceInvocation.providerID
                        // Avoid resolving a downstream directory's project binding when inheriting
                        // the live source's provider (including nil / default built-in provider).
                        effectiveValidationWorkingDirectory = nil
                    } else {
                        effectiveValidationWorkingDirectory = liveSource.workingDirectory
                    }
                }
            } else if isFork, effectiveValidationProviderID == nil, core is any AgentProviderForking {
                // R8: When upstream `.role` is itself auto-created and not yet bound,
                // inherit its explicit providerID or resolve its default Provider against the
                // upstream role's own directory; otherwise defer validation until launch time.
                var visited: Set<UUID> = []
                let inherited = resolveUpstreamInheritedProvider(for: role.id, visited: &visited)
                if inherited.known {
                    effectiveValidationProviderID = inherited.providerID
                    if let upstreamRawDir = inherited.workingDirectory {
                        effectiveValidationWorkingDirectory = (try? await directories.resolve(upstreamRawDir)) ?? upstreamRawDir
                    }
                } else {
                    canValidateModelsAtStart = false
                }
            }
            var selectionsToValidate: [AgentModelSelection] = []
            if let selection = spec.modelSelection, !isFork || spec.forkModelPolicy == .custom {
                selectionsToValidate.append(selection)
            }
            for node in definition.nodes where node.kind == .agent && node.agentInstanceID == role.id {
                if let selection = node.modelSelection, !selectionsToValidate.contains(selection) {
                    selectionsToValidate.append(selection)
                }
            }
            if canValidateModelsAtStart {
                for selection in selectionsToValidate {
                    do {
                        _ = try await validateOrbieLaunchModel(
                            pluginID: spec.pluginID,
                            providerID: effectiveValidationProviderID,
                            workingDirectory: effectiveValidationWorkingDirectory,
                            selection: selection
                        )
                    } catch {
                        throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                    }
                }
            }
            capabilitiesByRole[role.id] = workflowCore.workflowCapabilities
        }
        return capabilitiesByRole
    }

    /// Builds the synthetic run and adjusted local launch spec for delegated remote Auto-create,
    /// carrying Coordinator-resolved working directory and followed-session context (#6a).
    func makeDelegatedProvisioningContext(
        _ provision: RemoteWorkflowProvisionRequest,
        localHostID: UUID,
        panes: [PaneInfo]? = nil
    ) -> (run: AgentWorkflowRun, spec: AgentWorkflowAgentLaunchSpec) {
        var localSpec = provision.spec
        localSpec.hostID = nil
        let livePanes = panes ?? tmuxService.panes
        if localSpec.destination == .followBoundRole {
            if
                let followed = provision.followedSession,
                livePanes.contains(where: {
                    $0.workspaceIdentity?.serverID == followed.serverID
                        && $0.workspaceIdentity?.sessionID == followed.sessionID
                }) {
                localSpec.destination = .existingRoom
                localSpec.session = followed
            } else {
                localSpec.destination = .newRoom
                localSpec.session = nil
            }
        }
        let syntheticNode = AgentWorkflowNode(name: provision.roleName, agentInstanceID: provision.roleID)
        var participants = [AgentWorkflowParticipant(agentInstanceID: provision.roleID, name: provision.roleName)]
        var syntheticTargets: [UUID: AgentWorkflowTarget] = [:]
        var syntheticInstances: [AgentWorkflowInstance] = []
        var pinnedForkSources: [UUID: AgentWorkflowPinnedForkSource]?
        if localSpec.effectiveMode == .fork {
            switch localSpec.forkSource {
            case let .role(sourceRoleID):
                if let forkSource = provision.forkSource, sourceRoleID != provision.roleID {
                    participants.append(AgentWorkflowParticipant(agentInstanceID: sourceRoleID, name: forkSource.displayName))
                    syntheticTargets[sourceRoleID] = forkSource.target
                    syntheticInstances.append(forkSource)
                }
                if let pinned = provision.pinnedForkSource {
                    pinnedForkSources = [provision.roleID: pinned]
                }
            case .agent:
                if let pinned = provision.pinnedForkSource {
                    pinnedForkSources = [provision.roleID: pinned]
                }
            case nil:
                break
            }
        }
        var syntheticDef = AgentWorkflowDefinition(
            name: provision.roleName,
            hostID: localHostID,
            nodes: [syntheticNode],
            edges: [],
            entryNodeID: syntheticNode.id,
            participants: participants
        )
        syntheticDef.usesRoles = true
        syntheticDef.agentTargets = syntheticTargets.isEmpty ? nil : syntheticTargets
        syntheticDef.agentLaunchSpecs = [provision.roleID: localSpec]
        let expiresAt = provision.authorizationExpiresAt ?? Date().addingTimeInterval(3_600)
        let rawResolvedDir = provision.resolvedWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSpecDir = localSpec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenDir = (rawResolvedDir?.isEmpty == false ? rawResolvedDir : nil)
            ?? (rawSpecDir?.isEmpty == false ? rawSpecDir : nil)
        let pinnedDirs: [UUID: String]? = if let chosenDir {
            [provision.roleID: AgentWorkflowDirectoryPath.normalize(chosenDir, homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path)]
        } else {
            nil
        }
        var syntheticRun = AgentWorkflowRun(
            id: provision.runID,
            definition: syntheticDef,
            instances: syntheticInstances,
            createdAt: Date(),
            authorizationExpiresAt: expiresAt,
            roomID: provision.roomID
        )
        syntheticRun.pinnedAutoCreateDirectories = pinnedDirs
        syntheticRun.pinnedForkSources = pinnedForkSources
        return (syntheticRun, localSpec)
    }

    /// Provisions an auto-created workflow role on this Participant Host for a delegated
    /// cross-Host Room workflow, reusing `provisionWorkflowRole` with a tracked revocable
    /// write permit and Coordinator-resolved directory context.
    func provisionDelegatedWorkflowRole(
        _ provision: RemoteWorkflowProvisionRequest,
        localHostID: UUID,
        folderTrustAuthorization: AgentWorkflowWriteAuthorization? = nil,
        verifyBeforeLaunch: @escaping @Sendable () async throws -> Void = { },
        onPaneCreated: @escaping @Sendable (String, String, String?) async throws -> Void = { _, _, _ in },
        onForkSessionCreated: (@Sendable (AgentWorkflowForkRecoverySession) async throws -> Void)? = nil,
        onForkCopyStarting: (@Sendable (String) async throws -> Void)? = nil,
        onForkCopyRolledBack: (@Sendable () async -> Void)? = nil,
        onProcessObserved: (@Sendable (String) async -> Void)? = nil,
        onProcessChanged: (@Sendable () async -> Void)? = nil
    ) async throws -> AgentWorkflowProvisionedResult {
        let context = makeDelegatedProvisioningContext(provision, localHostID: localHostID)
        let expiresAt = provision.authorizationExpiresAt ?? Date().addingTimeInterval(3_600)
        let trustAuth = folderTrustAuthorization ?? AgentWorkflowWriteAuthorization(expiresAt: expiresAt)
        let activeWAL = AgentWorkflowDelegatedRuntime.activeForkCopyWAL
        return try await provisionWorkflowRole(
            run: context.run,
            roleID: provision.roleID,
            spec: context.spec,
            record: provision.record,
            folderTrustAuthorization: trustAuth,
            verifyForkSourceRoomMembership: false,
            allowSavedPaneIDFallback: false,
            verifyBeforeLaunch: verifyBeforeLaunch,
            onPaneCreated: onPaneCreated,
            onForkSessionCreated: onForkSessionCreated ?? activeWAL?.onSessionCreated ?? { _ in },
            onForkCopyStarting: onForkCopyStarting ?? activeWAL?.onStarting ?? { _ in },
            onForkCopyRolledBack: onForkCopyRolledBack ?? activeWAL?.onRolledBack ?? { },
            onProcessObserved: onProcessObserved ?? { _ in },
            onProcessChanged: onProcessChanged ?? { }
        )
    }

    /// Verifies that Room storage is online/mutable AND that `roomID` still exists before
    /// executing any tmux creation or native Fork side effect (D6 / #4).
    package func verifyMutableRoomExistsBeforeCreate(
        roomID: UUID,
        fallbackRoomName: String?,
        roleName: String
    ) async throws {
        let roomName = workspaceRoomStore.room(id: roomID)?.name ?? fallbackRoomName ?? "Room"
        if workspaceRoomStore.isReadOnlyCache || !workspaceRoomStore.canMutate {
            throw AgentWorkflowError(
                "Room '\(roomName)' is currently offline (read-only cache). Reconnect before creating or forking \(roleName), then click Continue."
            )
        }
        guard let fresh = await workspaceRoomStore.refresh(forceFresh: true) else {
            throw AgentWorkflowError(
                "Room '\(roomName)' is currently offline (read-only cache). Reconnect before creating or forking \(roleName), then click Continue."
            )
        }
        guard fresh.room(id: roomID) != nil else {
            throw AgentWorkflowError(
                "Room '\(roomName)' no longer exists. Cannot create or fork \(roleName)."
            )
        }
    }

    package func bindAutoCreatedAgentToRoom(roomID: UUID, instance: AgentWorkflowInstance) async throws {
        let fallbackName = workspaceRoomStore.room(id: roomID)?.name ?? "Room"
        guard let fresh = await workspaceRoomStore.refresh(forceFresh: true) else {
            let offlineError = WorkspaceRoomError(
                code: .offline,
                message: "Room storage is offline."
            )
            workspaceRoomStore.recordPendingBind(
                roomID: roomID,
                roomName: fallbackName,
                hostID: instance.hostID,
                paneID: instance.workspacePane.paneID,
                agentDisplayName: instance.displayName,
                error: offlineError
            )
            throw AgentWorkflowError(
                "Created '\(instance.displayName)', but Room '\(fallbackName)' is currently offline. Reconnect and bind it into '\(fallbackName)' before continuing."
            )
        }
        guard let targetRoom = fresh.room(id: roomID) else {
            throw AgentWorkflowError(
                "Room '\(fallbackName)' no longer exists. Cannot bind '\(instance.displayName)' or continue this run."
            )
        }
        if targetRoom.contains(agentID: instance.agentID) {
            for pending in workspaceRoomStore.pendingBinds
                where pending.hostID == instance.hostID && pending.paneID == instance.workspacePane.paneID {
                workspaceRoomStore.dismissPendingBind(id: pending.id)
            }
            return
        }
        if let otherRoom = fresh.room(containing: instance.agentID), otherRoom.id != roomID {
            for pending in workspaceRoomStore.pendingBinds
                where pending.hostID == instance.hostID && pending.paneID == instance.workspacePane.paneID {
                workspaceRoomStore.dismissPendingBind(id: pending.id)
            }
            throw AgentWorkflowError(
                "'\(instance.displayName)' now belongs to Room '\(otherRoom.name)' instead of '\(targetRoom.name)'. Move it back before continuing."
            )
        }
        do {
            try await workspaceRoomStore.assignMember(
                hostID: instance.hostID,
                paneID: instance.workspacePane.paneID,
                to: roomID,
                enforceCurrentSource: true
            )
        } catch {
            workspaceRoomStore.recordPendingBind(
                roomID: roomID,
                roomName: targetRoom.name,
                hostID: instance.hostID,
                paneID: instance.workspacePane.paneID,
                agentDisplayName: instance.displayName,
                error: error
            )
            // Keep the live Agent in its Host Directory with a pending-bind retry notice, but throw
            // so the Workflow pauses instead of executing an unbound Agent outside the Room.
            throw AgentWorkflowError(
                "Created '\(instance.displayName)', but adding it to Room '\(targetRoom.name)' failed (\(error.localizedDescription)). Bind it into the Room before continuing."
            )
        }
    }

    func provisionWorkflowRole(
        run: AgentWorkflowRun,
        roleID: UUID,
        spec: AgentWorkflowAgentLaunchSpec,
        record: AgentWorkflowProvisionedRole,
        readyComposerSettleDelay: Duration = AgentStartupComposerSettleTracker.defaultDelay,
        readinessPollInterval: Duration = .seconds(1),
        folderTrustAuthorization: AgentWorkflowWriteAuthorization? = nil,
        verifyForkSourceRoomMembership: Bool = true,
        allowSavedPaneIDFallback: Bool = true,
        requireMutableRoomBeforeCreate: Bool = false,
        verifyBeforeLaunch: @escaping @Sendable () async throws -> Void = { },
        onPaneCreated: @escaping @Sendable (String, String, String?) async throws -> Void,
        onForkSessionCreated: (@Sendable (AgentWorkflowForkRecoverySession) async throws -> Void)? = nil,
        onForkCopyStarting: (@Sendable (String) async throws -> Void)? = nil,
        onForkCopyRolledBack: (@Sendable () async -> Void)? = nil,
        onProcessObserved: (@Sendable (String) async -> Void)? = nil,
        onProcessChanged: (@Sendable () async -> Void)? = nil
    ) async throws -> AgentWorkflowProvisionedResult {
        let roleName = run.definition.agents.first { $0.id == roleID }?.name ?? spec.pluginID
        guard let core = pluginRegistry?.core(spec.pluginID), core is any AgentWorkflowProviding else {
            throw AgentWorkflowError("\(roleName): Agent plugin '\(spec.pluginID)' is not available for workflows.")
        }
        let hostID = run.definition.hostID
        guard agentRuntimeCatalog?.hostID == hostID else {
            throw AgentWorkflowError("The Host changed while launching \(roleName).")
        }

        let pinnedDirectory = run.pinnedAutoCreateDirectories?[roleID]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        // Authoritative atomic tmux lookup: distinguishes confirmed absence from query
        // failures or ambiguous matches so restarts/Continue never spawn duplicate Agents.
        let lookup = try await lookupExistingWorkflowPane(
            creationID: record.creationID,
            savedPaneID: allowSavedPaneIDFallback ? record.paneID : nil,
            savedServerID: allowSavedPaneIDFallback ? record.serverID : nil
        )
        var targetPaneID: String?
        var targetServerID: String?
        switch lookup {
        case let .found(match):
            try AgentWorkflowExecution.verifyPinnedDirectory(
                roleName: roleName,
                actualDirectory: match.workingDirectory,
                pinnedDirectory: pinnedDirectory
            )
            targetPaneID = match.paneID
            targetServerID = match.serverID
            if record.paneID != match.paneID || record.serverID != match.serverID {
                try await onPaneCreated(match.paneID, match.serverID, match.workingDirectory)
            }
        case .notFound:
            break
        }

        var trustLease: AgentPromptFolderTrustLease?
        defer {
            trustLease?.revoke()
        }

        var activeForkRecoverySession = record.forkRecoverySession
        let createdNewPane = (targetPaneID == nil)
        if targetPaneID == nil {
            if let recovery = record.forkRecoverySession {
                throw AgentForkService.WorkflowForkCreatedSessionError(
                    underlyingMessage: "\(roleName): A forked session was already created before the tab could finish starting. CtrlX will not create a duplicate fork automatically.",
                    createdSession: recovery
                )
            }
            if let blockedReason = record.forkCopyBlockedReason {
                throw AgentForkService.WorkflowForkOutcomeUnknownError(reason: blockedReason)
            }
            if
                let roomID = run.effectiveRoomID,
                workspaceRoomStore.isReadOnlyCache || (requireMutableRoomBeforeCreate && !workspaceRoomStore.canMutate) {
                let roomName = workspaceRoomStore.room(id: roomID)?.name ?? run.roomName ?? "Room"
                throw AgentWorkflowError(
                    "Room '\(roomName)' is currently offline (read-only cache). Reconnect before creating or forking \(roleName), then click Continue."
                )
            }
            let effectiveVerifyBeforeLaunch: @Sendable () async throws -> Void = { [self] in
                try await verifyBeforeLaunch()
                if requireMutableRoomBeforeCreate, let roomID = run.effectiveRoomID {
                    try await self.verifyMutableRoomExistsBeforeCreate(
                        roomID: roomID,
                        fallbackRoomName: run.roomName,
                        roleName: roleName
                    )
                    try await verifyBeforeLaunch()
                }
            }
            try await effectiveVerifyBeforeLaunch()
            let writeAuthorization: AgentWorkflowWriteAuthorization
            if let folderTrustAuthorization {
                writeAuthorization = folderTrustAuthorization
            } else {
                guard let store = agentWorkflowStore else {
                    throw AgentWorkflowError("Workflow store is unavailable while launching \(roleName).")
                }
                writeAuthorization = try await store.authorizeProvisioningFolderTrust(
                    runID: run.id,
                    roleID: roleID,
                    creationID: record.creationID,
                    expectedControlRevision: run.controlRevision ?? 0
                )
            }
            let launchTrustLease = AgentPromptFolderTrustLease(
                deadline: ContinuousClock.now.advanced(by: .seconds(45)),
                verify: effectiveVerifyBeforeLaunch,
                writeAuthorization: writeAuthorization
            )
            trustLease = launchTrustLease
            let provisioningPanes: [PaneInfo]? = switch spec.destination {
            case .existingRoom,
                 .followBoundRole:
                try? await tmuxService.readWorkspacePanes()
            case .newRoom:
                nil
            }
            let resolved = try resolveWorkflowLaunchDestination(
                run: run,
                roleID: roleID,
                roleName: roleName,
                spec: spec,
                panes: provisioningPanes
            )
            let orbieDirectory = (ctrlxPaths ?? CtrlxPaths()).orbieDirectory.path
            // Re-enforce the Orbie role directory guard at the true new-launch boundary
            // (after existing-pane recovery is ruled out) so delayed provisioning, pause/resume,
            // or symlink swaps cannot create a new workflow tab inside Orbie's role directory.
            try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
                resolved.workingDirectory,
                orbieDirectory: orbieDirectory,
                roleName: roleName
            )
            let fallbackTitle = pluginRegistry?.manifest(spec.pluginID)?.shortName ?? spec.pluginID
            let placeholderNames = autoTitlePluginPlaceholderNames()
            if spec.effectiveMode == .fork {
                guard core is any AgentSessionForking else {
                    throw AgentWorkflowError("\(roleName) (\(spec.pluginID)): This Agent engine does not support native Fork.")
                }
                let liveSource = try await resolveLiveForkSourceInstance(
                    run: run,
                    roleID: roleID,
                    roleName: roleName,
                    spec: spec,
                    localHostID: hostID,
                    verifyRoomMembership: verifyForkSourceRoomMembership
                )
                guard
                    let paneForkSource = windowManager.paneStates[liveSource.paneID].flatMap(AgentForkSource.init(pane:)),
                    paneForkSource.pluginID == spec.pluginID,
                    paneForkSource.sessionID == liveSource.conversationID,
                    paneForkSource.workspaceIdentity?.isSamePane(as: liveSource.workspacePane) == true else {
                    throw AgentWorkflowError("\(roleName): The Fork source Agent '\(liveSource.displayName)' changed or its native conversation could not be verified.")
                }
                if spec.pluginID == "opencode" {
                    let normSource = HostDirectoryPath.canonicalize(liveSource.workingDirectory)
                    let normTarget = HostDirectoryPath.canonicalize(resolved.workingDirectory)
                    guard normSource == normTarget else {
                        throw AgentWorkflowError("\(roleName) (opencode): OpenCode Fork only supports the source Agent's current working folder.")
                    }
                }
                var effectiveForkModelProviderID = spec.providerID
                var effectiveForkModelWorkingDirectory: String? = resolved.workingDirectory
                if effectiveForkModelProviderID == nil, spec.forkModelPolicy == .custom, spec.modelSelection != nil, core is any AgentProviderForking {
                    if
                        let sourceInvocation = try? await agentForkSourceInvocation(
                            paneForkSource,
                            scanMode: .fresh,
                            includeLiveModels: false
                        ) {
                        effectiveForkModelProviderID = sourceInvocation.providerID
                        // R8: Match preflight (`validateWorkflowAutoCreateRoles`) — avoid resolving
                        // downstream directory project bindings when inheriting a live source's provider.
                        effectiveForkModelWorkingDirectory = nil
                    } else {
                        effectiveForkModelWorkingDirectory = liveSource.workingDirectory
                    }
                }
                let forkCustomModel: AgentModelSelection? = if spec.forkModelPolicy == .custom, let selection = spec.modelSelection {
                    try await validateOrbieLaunchModel(
                        pluginID: spec.pluginID,
                        providerID: effectiveForkModelProviderID,
                        workingDirectory: effectiveForkModelWorkingDirectory,
                        selection: selection
                    )
                } else {
                    nil
                }
                let launchedModel = forkCustomModel == nil ? nil : spec.modelSelection
                var workflowLaunchEnv: [String: String] = [:]
                if
                    let launchedModel,
                    RoomLaunchPreparation.supportsPayloadShell(tmuxService.loginShellPath),
                    let encoded = WorkflowProvisionedPaneLookup.encodeLaunchedModel(launchedModel) {
                    workflowLaunchEnv[WorkflowProvisionedPaneLookup.launchIDEnvKey] = record.creationID.uuidString
                    workflowLaunchEnv[WorkflowProvisionedPaneLookup.launchModelEnvKey] = encoded
                }
                // R5: Re-verify local Room membership immediately before native Fork copy and
                // tmux launch, then re-verify Run authorization/controlRevision AFTER the async
                // Room membership query returns so revocation during `verifyRoomWorkflowMembership`
                // cannot proceed to native Fork dispatch.
                let forkVerifyBeforeLaunch: @Sendable () async throws -> Void = { [self] in
                    try await effectiveVerifyBeforeLaunch()
                    if verifyForkSourceRoomMembership, let roomID = run.effectiveRoomID {
                        try await self.verifyRoomWorkflowMembership(
                            roomID: roomID,
                            members: [WorkspaceRoomMember(hostID: liveSource.hostID, paneID: liveSource.workspacePane.paneID)]
                        )
                        try await effectiveVerifyBeforeLaunch()
                    }
                }
                let walBlockedReason = "\(roleName): Native Fork copy started before this Host could confirm the result. Check saved conversations before creating another Fork manually."
                let checkCopyStillAuthorized: @Sendable () throws -> Void = {
                    guard writeAuthorization.isUnused else {
                        throw AgentWorkflowError("The workflow is no longer authorized to start native Fork.")
                    }
                }
                let clearMutatingCopyGuardOnRollback: @Sendable () async -> Void = { [agentWorkflowStore] in
                    if let onForkCopyRolledBack {
                        await onForkCopyRolledBack()
                    } else if let agentWorkflowStore {
                        try? await agentWorkflowStore.clearForkCopyBlocked(
                            runID: run.id,
                            roleID: roleID,
                            expectedCreationID: record.creationID
                        )
                    }
                }
                let prepareForMutatingCopy: @Sendable () async throws -> Void = { [agentWorkflowStore] in
                    if let onForkCopyStarting {
                        try await onForkCopyStarting(walBlockedReason)
                    } else if let agentWorkflowStore {
                        try await agentWorkflowStore.recordForkCopyStartingIfActive(
                            runID: run.id,
                            roleID: roleID,
                            expectedCreationID: record.creationID,
                            expectedControlRevision: run.controlRevision ?? 0,
                            now: Date(),
                            reason: walBlockedReason
                        )
                    }
                    // R5: Re-verify authorization and Room membership AFTER the async WAL
                    // write completes (and synchronously confirm `writeAuthorization` is
                    // still active); roll back the WAL guard if revoked during the write.
                    do {
                        try await forkVerifyBeforeLaunch()
                        try checkCopyStillAuthorized()
                    } catch {
                        await clearMutatingCopyGuardOnRollback()
                        throw error
                    }
                }
                let forkResult = try await agentForkService.forkForWorkflow(
                    source: paneForkSource,
                    expectedWorkspacePane: liveSource.workspacePane,
                    options: .init(
                        creationID: record.creationID,
                        workingDirectory: resolved.workingDirectory,
                        targetSession: resolved.session,
                        preferredRoomName: resolved.roomName,
                        targetProviderID: spec.providerID,
                        modelPolicy: spec.forkModelPolicy,
                        modelSelection: forkCustomModel,
                        extraLaunchEnvironment: workflowLaunchEnv,
                        trustLease: launchTrustLease,
                        verifyBeforeLaunch: forkVerifyBeforeLaunch,
                        prepareForMutatingCopy: prepareForMutatingCopy,
                        clearMutatingCopyGuardOnRollback: clearMutatingCopyGuardOnRollback,
                        checkCopyStillAuthorized: checkCopyStillAuthorized,
                        fallbackTitleName: fallbackTitle,
                        extraPluginPlaceholderNames: placeholderNames
                    )
                )
                targetPaneID = forkResult.paneID
                targetServerID = forkResult.serverID
                if let createdSession = forkResult.createdSession {
                    activeForkRecoverySession = createdSession
                    do {
                        try await onPaneCreated(forkResult.paneID, forkResult.serverID, forkResult.workingDirectory)
                        if let onForkSessionCreated {
                            try await onForkSessionCreated(createdSession)
                        } else if let agentWorkflowStore {
                            try await agentWorkflowStore.recordForkRecoverySession(
                                runID: run.id,
                                roleID: roleID,
                                expectedCreationID: record.creationID,
                                session: createdSession
                            )
                        }
                    } catch {
                        // R7: Never silently lose `createdSession` if either initial pane persistence
                        // (`onPaneCreated`) or recovery-session persistence fails; surface as
                        // `WorkflowForkCreatedSessionError` so Runner / DelegatedRuntime latches
                        // and persists the anti-duplicate guard before pausing.
                        throw AgentForkService.WorkflowForkCreatedSessionError(
                            underlyingMessage: "Created forked session \(createdSession.sessionID), but saving its launch/recovery record failed (\(error.localizedDescription)).",
                            createdSession: createdSession
                        )
                    }
                } else {
                    try await onPaneCreated(forkResult.paneID, forkResult.serverID, forkResult.workingDirectory)
                }
            } else {
                let validatedModel: AgentModelSelection? = if let selection = spec.modelSelection {
                    try await validateOrbieLaunchModel(
                        pluginID: spec.pluginID,
                        providerID: spec.providerID,
                        workingDirectory: resolved.workingDirectory,
                        selection: selection
                    )
                } else {
                    nil
                }
                let launchedModel = validatedModel == nil ? nil : spec.modelSelection
                var workflowLaunchEnv: [String: String] = [:]
                if
                    let launchedModel,
                    RoomLaunchPreparation.supportsPayloadShell(tmuxService.loginShellPath),
                    let encoded = WorkflowProvisionedPaneLookup.encodeLaunchedModel(launchedModel) {
                    workflowLaunchEnv[WorkflowProvisionedPaneLookup.launchIDEnvKey] = record.creationID.uuidString
                    workflowLaunchEnv[WorkflowProvisionedPaneLookup.launchModelEnvKey] = encoded
                }
                let shortcutDefaults: AgentModelShortcuts
                let createdPaneID: String
                let createdServerID: String
                let createdDir: String?
                try await effectiveVerifyBeforeLaunch()
                if let session = resolved.session {
                    @Dependency(RoomDirectoryClient.self) var directories
                    let verifiedDir: String
                    do {
                        verifiedDir = try await directories.resolve(resolved.workingDirectory)
                    } catch {
                        throw AgentWorkflowError("\(roleName): The pinned start folder is unavailable (\(error.localizedDescription)).")
                    }
                    try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
                        verifiedDir,
                        orbieDirectory: orbieDirectory,
                        roleName: roleName
                    )
                    // D1: Omit explicit windowName so Auto-created tabs use default
                    // placeholder titles and remain eligible for AgentTabAutoTitle sync.
                    let request = CreateTmuxWindow(
                        sessionName: session.sessionName,
                        workingDirectory: verifiedDir,
                        pluginID: spec.pluginID,
                        providerID: spec.providerID,
                        windowName: nil,
                        modelSelection: validatedModel
                    )
                    let created = try await TmuxWindowCreation.createWithResolvedProvider(
                        request,
                        core: core,
                        tmux: tmuxService,
                        expectedWorkspacePane: session.identity,
                        windowName: nil,
                        fallbackWindowName: fallbackTitle,
                        extraPluginPlaceholderNames: placeholderNames,
                        creationID: record.creationID,
                        extraLaunchEnvironment: workflowLaunchEnv,
                        trustLease: launchTrustLease,
                        beforeCreate: effectiveVerifyBeforeLaunch
                    )
                    createdPaneID = created.paneID
                    createdServerID = session.identity.serverID
                    createdDir = verifiedDir
                    shortcutDefaults = newAgentModelShortcuts(
                        pluginID: spec.pluginID,
                        providerID: created.resolvedProviderID ?? spec.providerID,
                        workingDirectory: verifiedDir
                    )
                } else {
                    let prepared = try await RoomLaunchPreparation.prepare(
                        path: resolved.workingDirectory,
                        pluginID: spec.pluginID,
                        requireAgentLaunch: true,
                        core: core,
                        providerID: spec.providerID,
                        modelSelection: validatedModel
                    ).addingLaunchEnvironment(workflowLaunchEnv)
                    if let preparedDir = prepared.workingDirectory {
                        try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
                            preparedDir,
                            orbieDirectory: orbieDirectory,
                            roleName: roleName
                        )
                    }
                    shortcutDefaults = newAgentModelShortcuts(
                        pluginID: spec.pluginID,
                        providerID: spec.providerID,
                        workingDirectory: prepared.workingDirectory ?? resolved.workingDirectory,
                        prepared: prepared
                    )
                    try await effectiveVerifyBeforeLaunch()
                    let launch = try tmuxService.agentLaunch(prepared)
                    let promptLaunch: TmuxService.AgentPromptLaunchContext? = if launch != nil, let directory = prepared.workingDirectory {
                        .init(pluginID: spec.pluginID, mode: .fresh, directory: directory, trustLease: launchTrustLease)
                    } else {
                        nil
                    }
                    // D1: Derive default placeholder title + auto-eligible origin instead of roleName.
                    let initialTitle = AgentTabAutoTitle.resolvedInitialWindowTitle(
                        explicitName: nil,
                        launch: prepared.launch,
                        fallbackName: fallbackTitle,
                        extraPluginNames: placeholderNames
                    )
                    let created = try await tmuxService.createOrReuseDirectoryPane(
                        workingDirectory: prepared.workingDirectory,
                        preferredBaseName: resolved.roomName,
                        width: 120,
                        height: 40,
                        runCommand: launch?.command,
                        launchPayload: launch?.payload,
                        firstWindowName: initialTitle.name ?? fallbackTitle,
                        firstWindowTitleOrigin: initialTitle.origin,
                        creationID: record.creationID,
                        promptLaunch: promptLaunch,
                        beforeCreate: effectiveVerifyBeforeLaunch
                    )
                    createdPaneID = created.paneId
                    createdServerID = created.serverID
                    createdDir = prepared.workingDirectory
                }
                _ = await tmuxService.refreshPanes()
                if let captured = try? await tmuxService.captureWorkspacePane(target: createdPaneID), captured.identity.serverID == createdServerID {
                    agentModelPreferences.initialize(.init(pane: captured.identity, defaults: shortcutDefaults), hostID: "local")
                    await connectedViewerManager?.pushSessionStateToAll()
                }
                targetPaneID = createdPaneID
                targetServerID = createdServerID
                try await onPaneCreated(createdPaneID, createdServerID, createdDir)
            }
        } else if spec.effectiveMode == .fork, activeForkRecoverySession == nil, let blockedReason = record.forkCopyBlockedReason {
            // R7: Refuse to adopt a surviving forked pane across a restart/retry when only the
            // write-ahead copy guard exists and the expected child session ID was never recorded;
            // otherwise a switched conversation in that pane could be bound and clear the guard.
            let prefix = "\(roleName): Found an existing forked tab, but its expected child session ID was never recorded."
            let reason = blockedReason.hasPrefix(prefix)
                ? blockedReason
                : "\(prefix) Verify the tab manually before continuing. (\(blockedReason))"
            throw AgentForkService.WorkflowForkOutcomeUnknownError(reason: reason)
        }

        guard let paneID = targetPaneID, let serverID = targetServerID else {
            throw AgentWorkflowError("\(roleName): Could not confirm the newly created Agent tab.")
        }
        guard let service = agentWorkflowService else {
            throw AgentWorkflowError("Workflow service is unavailable while waiting for \(roleName).")
        }
        let expected = AgentWorkflowCreatedAgent(paneID: paneID, scope: .init(hostID: hostID, serverID: serverID), pluginID: spec.pluginID)
        let deadline = Date().addingTimeInterval(45)
        var startupReadiness = AgentStartupComposerSettleTracker(delay: readyComposerSettleDelay)
        // R1: Preserve previously observed process provenance when adopting the same pane across
        // retries; start fresh when Fresh legitimately recreated a new pane after the old one exited.
        var observedRuntimeID = createdNewPane ? nil : record.observedProcessRuntimeID
        func persistObservedProcess(_ runtimeID: String) async {
            guard !runtimeID.isEmpty, observedRuntimeID == nil else { return }
            observedRuntimeID = runtimeID
            if let onProcessObserved {
                await onProcessObserved(runtimeID)
            } else {
                try? await agentWorkflowStore?.recordObservedProvisionedProcessIfLaunching(
                    runID: run.id,
                    roleID: roleID,
                    expectedCreationID: record.creationID,
                    processRuntimeID: runtimeID
                )
            }
        }
        func persistProcessChanged() async {
            if let onProcessChanged {
                await onProcessChanged()
            } else {
                try? await agentWorkflowStore?.markProvisionedRoleProcessChanged(
                    runID: run.id,
                    roleID: roleID,
                    expectedCreationID: record.creationID
                )
            }
        }
        var lastIssue: String?
        while Date() < deadline {
            try Task.checkCancellation()
            try await verifyBeforeLaunch()
            let entries: [AgentRuntimeCatalog.SnapshotEntry]
            do {
                entries = try await service.refreshInstancesCatalogEntries()
            } catch let changed as AgentWorkflowCatalogChanged {
                if let observed = changed.observedByPane[paneID] {
                    if let expected = observedRuntimeID, !observed.processRuntimeID.isEmpty, observed.processRuntimeID != expected {
                        await persistProcessChanged()
                        throw AgentWorkflowError("\(roleName): The newly created Agent process changed before becoming ready. Check its tab, then click Continue.")
                    }
                    await persistObservedProcess(observed.processRuntimeID)
                    if
                        startupReadiness.recordObservedProcess(
                            processID: observed.processID,
                            processRuntimeID: observed.processRuntimeID
                        ) == .processChanged {
                        await persistProcessChanged()
                        throw AgentWorkflowError("\(roleName): The newly created Agent process changed before becoming ready. Check its tab, then click Continue.")
                    }
                }
                startupReadiness.reset()
                lastIssue = "Re-verifying the Agent's startup state."
                let sleepDuration: Duration = min(readinessPollInterval, .milliseconds(250))
                try await Task.sleep(for: sleepDuration)
                continue
            }
            if let entry = entries.first(where: { expected.matches($0.instance) }) {
                let match = entry.instance
                if match.capabilityIssue == nil {
                    if let expected = observedRuntimeID, !match.processRuntimeID.isEmpty, match.processRuntimeID != expected {
                        await persistProcessChanged()
                        throw AgentWorkflowError("\(roleName): The newly created Agent process changed before becoming ready. Check its tab, then click Continue.")
                    }
                    await persistObservedProcess(match.processRuntimeID)
                }
                // R7: When native Fork already materialized a child session, require the ready
                // process to open that exact session and reject a switched conversation without
                // clearing persisted recovery evidence.
                if let recovery = activeForkRecoverySession, !recovery.sessionID.isEmpty {
                    if !match.conversationID.isEmpty, match.conversationID != recovery.sessionID {
                        throw AgentForkService.WorkflowForkCreatedSessionError(
                            underlyingMessage: "\(roleName): The forked tab opened conversation '\(match.conversationID)' instead of the created fork session '\(recovery.sessionID)'.",
                            createdSession: recovery
                        )
                    }
                }
                let hasConversation: Bool = if let recovery = activeForkRecoverySession, !recovery.sessionID.isEmpty {
                    match.conversationID == recovery.sessionID
                } else {
                    !match.conversationID.isEmpty || AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: match.pluginID)
                }
                let readyForProvision = match.capabilityIssue == nil && match.readiness == .ready && hasConversation && (match.capabilities?.maximumInputBytes ?? 0) > 0
                let observedReadiness: AgentWorkflowReadiness = readyForProvision ? .ready : .unavailable
                switch startupReadiness.observeForReadinessWait(
                    processID: match.processID,
                    processRuntimeID: match.processRuntimeID,
                    readiness: observedReadiness,
                    isStartupSplashSkeleton: entry.isStartupSplashSkeleton,
                    canPinProcess: match.capabilityIssue == nil
                ) {
                case .processChanged:
                    await persistProcessChanged()
                    throw AgentWorkflowError("\(roleName): The newly created Agent process changed before becoming ready. Check its tab, then click Continue.")
                case .settled:
                    try AgentWorkflowExecution.verifyPinnedDirectory(
                        roleName: roleName,
                        actualDirectory: match.workingDirectory,
                        pinnedDirectory: pinnedDirectory
                    )
                    // Verify process-bound launch evidence directly from the live OS process
                    // environment (`KERN_PROCARGS2`) so a manually restarted replacement process
                    // in the same pane can never inherit the initial launch model bypass.
                    @Dependency(WorkspaceAgentProcessClient.self) var processClient
                    let environment = await processClient.environment(String(match.processID), match.processRuntimeID)
                    let verifiedModel = WorkflowProvisionedPaneLookup.verifiedLaunchedModel(
                        environment: environment,
                        expectedCreationID: record.creationID
                    )
                    return AgentWorkflowProvisionedResult(instance: match, launchedModelSelection: verifiedModel)
                case .settlingSplash:
                    lastIssue = "Waiting for the Agent startup prompt to settle."
                case .notReady:
                    if let issue = match.capabilityIssue {
                        throw AgentWorkflowError("\(roleName) (\(match.displayName)): \(issue)")
                    }
                    lastIssue = match.inputIssue ?? match.readiness.rawValue
                }
            } else {
                startupReadiness.reset()
                _ = await tmuxService.refreshPanes()
                if
                    tmuxService.hasAuthoritativePaneSnapshot,
                    !WorkflowProvisionedPaneLookup.paneExists(paneID, serverID: serverID, in: tmuxService.panes) {
                    if let recovery = activeForkRecoverySession {
                        throw AgentForkService.WorkflowForkCreatedSessionError(
                            underlyingMessage: "\(roleName): The newly created Agent tab closed before becoming ready.",
                            createdSession: recovery
                        )
                    }
                    throw AgentWorkflowError("\(roleName): The newly created Agent tab closed before becoming ready.")
                }
            }
            let sleepDuration: Duration = startupReadiness.isSettlingSplash
                ? min(readinessPollInterval, .milliseconds(250))
                : readinessPollInterval
            try await Task.sleep(for: sleepDuration)
        }
        let detail = lastIssue.map { " (\($0))" } ?? ""
        throw AgentWorkflowError("\(roleName): Created \(spec.pluginID) tab in \(paneID), but the Agent is not ready yet\(detail). Complete any login or trust prompt in its terminal, then click Continue.")
    }

    private func resolveLiveForkSourceInstance(
        run: AgentWorkflowRun,
        roleID: UUID,
        roleName: String,
        spec: AgentWorkflowAgentLaunchSpec,
        localHostID: UUID,
        verifyRoomMembership: Bool = true
    ) async throws -> AgentWorkflowInstance {
        guard let forkSource = spec.forkSource else {
            throw AgentWorkflowError("\(roleName): Missing Fork source configuration.")
        }
        guard let service = agentWorkflowService else {
            throw AgentWorkflowError("Workflow service is unavailable while resolving Fork source for \(roleName).")
        }
        let catalog = try await service.refreshInstancesCatalog()
        let live: AgentWorkflowInstance
        switch forkSource {
        case let .role(sourceRoleID):
            guard let bound = run.definition.instance(for: sourceRoleID, in: run.instances) else {
                throw AgentWorkflowError("\(roleName): The upstream Fork source role has not been provisioned yet.")
            }
            guard bound.hostID == localHostID else {
                throw AgentWorkflowError("\(roleName): Fork source role must run on the same Host.")
            }
            guard let matched = catalog.first(where: { $0.agentID == bound.agentID && $0.pluginID == spec.pluginID }) else {
                throw AgentWorkflowError("\(roleName): The Fork source role Agent '\(bound.displayName)' is no longer running.")
            }
            guard matched.matchesProcess(bound) else {
                throw AgentWorkflowError("\(roleName): The Fork source role Agent '\(bound.displayName)' restarted before Fork. Check its tab before continuing.")
            }
            guard AgentForkSource.isValidSessionID(matched.conversationID, pluginID: matched.pluginID) else {
                throw AgentWorkflowError("\(roleName): The Fork source role Agent '\(matched.displayName)' does not have a verified native conversation yet.")
            }
            if !bound.conversationID.isEmpty, matched.conversationID != bound.conversationID {
                throw AgentWorkflowError("\(roleName): The Fork source role Agent '\(matched.displayName)' switched conversations before Fork. Check its tab before continuing.")
            }
            live = matched

        case let .agent(target):
            guard target.hostID == localHostID else {
                throw AgentWorkflowError("\(roleName): Fork source Agent must be on the same Host.")
            }
            guard let matched = catalog.first(where: { $0.agentID == target.agentID && $0.pluginID == spec.pluginID }) else {
                throw AgentWorkflowError("\(roleName): The Fork source Agent is no longer running.")
            }
            guard let pinned = run.pinnedForkSources?[roleID] else {
                throw AgentWorkflowError("\(roleName): The Start-time Fork source identity was not pinned for this run. Start a new run.")
            }
            guard pinned.matches(matched) else {
                throw AgentWorkflowError("\(roleName): The Fork source Agent '\(matched.displayName)' restarted or switched conversations since the workflow started. Start a new run or verify the source Agent.")
            }
            live = matched
        }
        if verifyRoomMembership, let roomID = run.effectiveRoomID {
            try await verifyRoomWorkflowMembership(
                roomID: roomID,
                members: [WorkspaceRoomMember(hostID: live.hostID, paneID: live.workspacePane.paneID)]
            )
        }
        return live
    }

    private func lookupExistingWorkflowPane(
        creationID: UUID,
        savedPaneID: String?,
        savedServerID: String?
    ) async throws -> WorkflowProvisionedPaneLookup.Result {
        let listing = try await tmuxService.runTmuxCommand(["list-panes", "-a", "-F", WorkflowProvisionedPaneLookup.listFormat])
        return try WorkflowProvisionedPaneLookup.resolve(
            listing: listing,
            confirmedNoServer: tmuxService.confirmedNoServer(listing),
            creationID: creationID,
            savedPaneID: savedPaneID,
            savedServerID: savedServerID
        )
    }

    func resolveWorkflowLaunchDestination(
        run: AgentWorkflowRun,
        roleID: UUID,
        roleName: String,
        spec: AgentWorkflowAgentLaunchSpec,
        panes: [PaneInfo]? = nil
    ) throws -> (session: (sessionName: String, identity: WorkspacePaneIdentity)?, workingDirectory: String, roomName: String) {
        let livePanes = panes ?? tmuxService.panes
        let defaultRoomName = spec.roomName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? run.definition.name.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? roleName
        let pinnedDir = run.pinnedAutoCreateDirectories?[roleID]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let explicitSpecDir = spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let workflowTargetDir = run.definition.normalizedWorkingDirectoryInput
        let pinnedOrSpecDir = pinnedDir ?? explicitSpecDir
        let explicitDir = pinnedOrSpecDir ?? workflowTargetDir
        func sessionIfSameDirectory(
            pane: PaneInfo,
            identity: WorkspacePaneIdentity,
            targetDirectory: String
        ) -> (sessionName: String, identity: WorkspacePaneIdentity)? {
            let trimmedTarget = targetDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            let sessionAnchor = (pane.directoryPath ?? pane.currentPath).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTarget.isEmpty, !sessionAnchor.isEmpty else {
                return (pane.sessionName, identity)
            }
            if HostDirectoryPath.canonicalize(trimmedTarget) != HostDirectoryPath.canonicalize(sessionAnchor) {
                return nil
            }
            return (pane.sessionName, identity)
        }
        switch spec.destination {
        case .followBoundRole:
            if
                spec.effectiveMode == .fork,
                case let .role(sourceRoleID) = spec.forkSource,
                let sourceBound = run.definition.instance(for: sourceRoleID, in: run.instances) {
                let targetDir = pinnedOrSpecDir ?? sourceBound.workingDirectory
                if
                    let pane = livePanes.first(where: {
                        $0.workspaceIdentity?.serverID == sourceBound.workspacePane.serverID
                            && $0.workspaceIdentity?.sessionID == sourceBound.workspacePane.sessionID
                    }),
                    let identity = pane.workspaceIdentity {
                    return (sessionIfSameDirectory(pane: pane, identity: identity, targetDirectory: targetDir), targetDir, defaultRoomName)
                }
                return (nil, targetDir, defaultRoomName)
            }
            if
                spec.effectiveMode == .fork,
                let pinned = run.pinnedForkSources?[roleID] {
                let targetDir = pinnedOrSpecDir ?? pinned.workingDirectory
                if
                    let pinnedWorkspace = pinned.workspacePane,
                    let pane = livePanes.first(where: {
                        $0.workspaceIdentity?.serverID == pinnedWorkspace.serverID
                            && $0.workspaceIdentity?.sessionID == pinnedWorkspace.sessionID
                    }),
                    let identity = pane.workspaceIdentity {
                    return (sessionIfSameDirectory(pane: pane, identity: identity, targetDirectory: targetDir), targetDir, defaultRoomName)
                }
                return (nil, targetDir, defaultRoomName)
            }
            switch run.definition.followDestinationSource(for: roleID, in: run.instances) {
            case let .boundInstance(bound):
                let targetDir = explicitDir ?? bound.workingDirectory
                if
                    let pane = livePanes.first(where: {
                        $0.workspaceIdentity?.serverID == bound.workspacePane.serverID
                            && $0.workspaceIdentity?.sessionID == bound.workspacePane.sessionID
                    }),
                    let identity = pane.workspaceIdentity {
                    return (sessionIfSameDirectory(pane: pane, identity: identity, targetDirectory: targetDir), targetDir, defaultRoomName)
                }
                return (nil, targetDir, defaultRoomName)
            case let .existingRoom(sessionRef, otherDir):
                if
                    let pane = livePanes.first(where: {
                        $0.workspaceIdentity?.serverID == sessionRef.serverID
                            && $0.workspaceIdentity?.sessionID == sessionRef.sessionID
                    }),
                    let identity = pane.workspaceIdentity {
                    let targetDir = explicitDir ?? otherDir ?? pane.currentPath
                    let resolvedSession = sessionIfSameDirectory(pane: pane, identity: identity, targetDirectory: targetDir)
                    return (resolvedSession, targetDir, resolvedSession == nil ? defaultRoomName : pane.sessionName)
                }
                if let dir = explicitDir ?? otherDir {
                    return (nil, dir, defaultRoomName)
                }
                throw AgentWorkflowError("\(roleName): The folder referenced by the followed role is no longer available.")
            case let .explicitDirectory(otherDir):
                return (nil, explicitDir ?? otherDir, defaultRoomName)
            case nil:
                if let dir = explicitDir {
                    return (nil, dir, defaultRoomName)
                }
                throw AgentWorkflowError("\(roleName): Could not determine a folder or working folder from active workflow roles.")
            }
        case .existingRoom:
            guard
                let sessionRef = spec.session,
                let pane = livePanes.first(where: {
                    $0.workspaceIdentity?.serverID == sessionRef.serverID && $0.workspaceIdentity?.sessionID == sessionRef.sessionID
                }),
                let identity = pane.workspaceIdentity else {
                throw AgentWorkflowError("\(roleName): The configured folder is no longer available.")
            }
            let effectiveDir = spec.effectiveMode == .fork
                ? (pinnedOrSpecDir ?? pane.currentPath)
                : (explicitDir ?? pane.currentPath)
            let resolvedSession = sessionIfSameDirectory(pane: pane, identity: identity, targetDirectory: effectiveDir)
            return (resolvedSession, effectiveDir, resolvedSession == nil ? defaultRoomName : pane.sessionName)
        case .newRoom:
            let forkSourceDir: String? = if spec.effectiveMode == .fork {
                switch spec.forkSource {
                case let .role(sourceRoleID):
                    run.definition.instance(for: sourceRoleID, in: run.instances)?.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                case .agent:
                    run.pinnedForkSources?[roleID]?.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                case nil:
                    nil
                }
            } else {
                nil
            }
            let chosenDir = spec.effectiveMode == .fork
                ? (pinnedOrSpecDir ?? forkSourceDir ?? workflowTargetDir)
                : explicitDir
            guard let dir = chosenDir else {
                throw AgentWorkflowError("\(roleName): A working folder is required for a new folder session.")
            }
            return (nil, dir, defaultRoomName)
        }
    }
}

package enum WorkflowProvisionedPaneLookup {
    package struct Match: Equatable, Sendable {
        package let paneID: String
        package let serverID: String
        package let workingDirectory: String?

        package init(
            paneID: String,
            serverID: String,
            workingDirectory: String?
        ) {
            self.paneID = paneID
            self.serverID = serverID
            self.workingDirectory = workingDirectory
        }
    }

    package enum Result: Equatable, Sendable {
        case notFound
        case found(Match)
    }

    package static let launchIDEnvKey = "CTRLX_WORKFLOW_LAUNCH_ID"
    package static let launchModelEnvKey = "CTRLX_WORKFLOW_LAUNCH_MODEL"
    package static let listFormat = "\(TmuxCreatedPane.format)\u{1f}#{@ctrlx-creation-id}\u{1f}#{pane_current_path}"

    package static func encodeLaunchedModel(_ selection: AgentModelSelection) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(selection) else { return nil }
        return data.base64EncodedString()
    }

    package static func decodeLaunchedModel(_ raw: String) -> AgentModelSelection? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = Data(base64Encoded: trimmed) else { return nil }
        return try? JSONDecoder().decode(AgentModelSelection.self, from: data)
    }

    /// Confirms from a live OS process's kernel environment that this exact process
    /// was launched for `expectedCreationID` with the recorded model selection.
    package static func verifiedLaunchedModel(
        environment: [String: String]?,
        expectedCreationID: UUID
    ) -> AgentModelSelection? {
        guard
            let environment,
            environment[launchIDEnvKey] == expectedCreationID.uuidString,
            let rawModel = environment[launchModelEnvKey] else {
            return nil
        }
        return decodeLaunchedModel(rawModel)
    }

    package static func resolve(
        listing: ProcessResult,
        confirmedNoServer: Bool,
        creationID: UUID,
        savedPaneID: String?,
        savedServerID: String?
    ) throws -> Result {
        if confirmedNoServer {
            return .notFound
        }
        guard listing.isSuccess else {
            let detail = listing.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AgentWorkflowError("Could not verify existing tmux panes before launching: \(detail.isEmpty ? "tmux exited \(listing.exitCode)" : detail)")
        }
        let expectedCreationID = creationID.uuidString
        var creationMatches: [Match] = []
        var savedMatches: [Match] = []
        var seenCreationKeys = Set<String>()
        var seenSavedKeys = Set<String>()
        for line in listing.stdoutString.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\u{1f}", omittingEmptySubsequences: false)
            guard fields.count >= 4 else { continue }
            let serverID = String(fields[0])
            let paneID = String(fields[1])
            let rowCreationID = String(fields[2])
            let path = String(fields[3]).trimmingCharacters(in: .whitespacesAndNewlines)
            let dir = path.isEmpty ? nil : path
            let key = "\(serverID)\u{1f}\(paneID)"
            if rowCreationID == expectedCreationID, seenCreationKeys.insert(key).inserted {
                creationMatches.append(.init(paneID: paneID, serverID: serverID, workingDirectory: dir))
            }
            if
                rowCreationID.isEmpty,
                let savedPaneID, let savedServerID,
                paneID == savedPaneID, serverID == savedServerID,
                seenSavedKeys.insert(key).inserted {
                savedMatches.append(.init(paneID: paneID, serverID: serverID, workingDirectory: dir))
            }
        }
        if creationMatches.count > 1 {
            throw AgentWorkflowError("Multiple tmux panes matched workflow creation ID \(expectedCreationID). Inspect open tabs before continuing.")
        }
        if let match = creationMatches.first {
            return .found(match)
        }
        if savedMatches.count > 1 {
            throw AgentWorkflowError("Multiple tmux panes matched saved pane \(savedPaneID ?? ""). Inspect open tabs before continuing.")
        }
        if let match = savedMatches.first {
            return .found(match)
        }
        return .notFound
    }

    package static func paneExists(_ paneID: String, serverID: String, in panes: [PaneInfo]) -> Bool {
        panes.contains { pane in
            pane.paneId == paneID && (pane.workspaceIdentity?.serverID ?? pane.tmuxServerID) == serverID
        }
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
