import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    package func workflowAgentPluginIDs() -> [String] {
        workflowAgentLaunchOptions().map(\.id)
    }

    package func workflowAgentLaunchOptions() -> [RoomLaunchAgent] {
        localAgentLaunchAgents().filter { pluginRegistry?.core($0.id) is any AgentWorkflowProviding }
    }

    package var workflowAgentDirectorySource: RoomDirectorySource {
        .init(id: "local", create: { request in
            @Dependency(RoomDirectoryClient.self) var client
            return try await client.create(request)
        }) { request in
            @Dependency(RoomDirectoryClient.self) var client
            return try await client.list(request)
        }
    }

    package func workflowAgentCreation(hostID: UUID, creationID: UUID? = nil, firstWindowName: String? = nil, sessionOptions: [String: String] = [:]) async throws -> AgentWorkflowAgentCreation {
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

    package func workflowLaunchCatalog(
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
            .init(
                id: option.id,
                name: option.name,
                providers: option.providers.map { .init(id: $0.id, name: $0.name) },
                defaultProviderID: option.defaultProviderID,
                supportsLaunchModelSelection: supportsModelsByID[option.id] == true,
                unavailableReason: resolvedIssues[option.id] ?? nil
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

    package static func workflowLaunchSessions(from panes: [PaneInfo]) -> [AgentWorkflowLaunchCatalog.Session] {
        var seen: Set<AgentWorkflowSessionReference> = []
        return panes.compactMap { pane -> AgentWorkflowLaunchCatalog.Session? in
            guard let identity = pane.workspaceIdentity else { return nil }
            let ref = AgentWorkflowSessionReference(identity)
            guard seen.insert(ref).inserted else { return nil }
            return .init(name: pane.sessionName, identity: identity, directory: pane.currentPath)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    package static func workflowLivePaneSnapshot(from panes: [PaneInfo]) -> AgentWorkflowLivePaneSnapshot {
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

    package func workflowLivePaneSnapshot() async throws -> AgentWorkflowLivePaneSnapshot {
        let livePanes: [PaneInfo]
        do {
            livePanes = try await tmuxService.readWorkspacePanes()
        } catch {
            throw AgentWorkflowStartRejection(
                "Could not verify live Room working directories from tmux (\(error.localizedDescription)). Retry once tmux responds."
            )
        }
        return Self.workflowLivePaneSnapshot(from: livePanes)
    }

    package func validateWorkflowAutoCreateRoles(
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
            // local plugins, rooms, and filesystem.
            if let targetHostID = spec.hostID, targetHostID != definition.hostID {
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
            let explicitOrTargetDir = spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? workflowTargetDir
            let resolvedTargetDir: String?
            switch spec.destination {
            case .followBoundRole:
                if let explicit = explicitOrTargetDir {
                    do {
                        resolvedTargetDir = try await directories.resolve(explicit)
                    } catch {
                        throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                    }
                } else {
                    guard let source = definition.followDestinationSource(for: role.id, in: instances) else {
                        throw AgentWorkflowStartRejection("\(role.name): Follow-bound-role destination requires another active role with a bound Agent or an explicit room/directory.")
                    }
                    switch source {
                    case let .boundInstance(bound):
                        resolvedTargetDir = bound.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                    case let .existingRoom(sessionRef, otherDir):
                        guard
                            let pane = livePanes.first(where: {
                                $0.workspaceIdentity?.serverID == sessionRef.serverID && $0.workspaceIdentity?.sessionID == sessionRef.sessionID
                            }) else {
                            throw AgentWorkflowStartRejection("\(role.name): The room referenced by the followed role is no longer available.")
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
                    throw AgentWorkflowStartRejection("\(role.name): Choose an existing room before starting.")
                }
                guard
                    let pane = livePanes.first(where: {
                        $0.workspaceIdentity?.serverID == sessionRef.serverID && $0.workspaceIdentity?.sessionID == sessionRef.sessionID
                    }) else {
                    throw AgentWorkflowStartRejection("\(role.name): The configured room is no longer available. Choose another room or switch to New room.")
                }
                do {
                    resolvedTargetDir = try await directories.resolve(explicitOrTargetDir ?? pane.currentPath)
                } catch {
                    throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                }
            case .newRoom:
                guard let dir = explicitOrTargetDir else {
                    throw AgentWorkflowStartRejection("\(role.name): Specify a working directory for the new room.")
                }
                do {
                    resolvedTargetDir = try await directories.resolve(dir)
                } catch {
                    throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                }
            }
            var selectionsToValidate: [AgentModelSelection] = []
            if let selection = spec.modelSelection {
                selectionsToValidate.append(selection)
            }
            for node in definition.nodes where node.kind == .agent && node.agentInstanceID == role.id {
                if let selection = node.modelSelection, !selectionsToValidate.contains(selection) {
                    selectionsToValidate.append(selection)
                }
            }
            for selection in selectionsToValidate {
                do {
                    _ = try await validateOrbieLaunchModel(
                        pluginID: spec.pluginID,
                        providerID: spec.providerID,
                        workingDirectory: resolvedTargetDir,
                        selection: selection
                    )
                } catch {
                    throw AgentWorkflowStartRejection("\(role.name): \(error.localizedDescription)")
                }
            }
            capabilitiesByRole[role.id] = workflowCore.workflowCapabilities
        }
        return capabilitiesByRole
    }

    /// Builds the synthetic run and adjusted local launch spec for delegated remote Auto-create,
    /// carrying Coordinator-resolved working directory and followed-session context (#6a).
    package func makeDelegatedProvisioningContext(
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
        var syntheticDef = AgentWorkflowDefinition(
            name: provision.roleName,
            hostID: localHostID,
            nodes: [syntheticNode],
            edges: [],
            entryNodeID: syntheticNode.id,
            participants: [AgentWorkflowParticipant(agentInstanceID: provision.roleID, name: provision.roleName)],
            roomID: provision.roomID
        )
        syntheticDef.usesRoles = true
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
            instances: [],
            createdAt: Date(),
            authorizationExpiresAt: expiresAt
        )
        syntheticRun.pinnedAutoCreateDirectories = pinnedDirs
        return (syntheticRun, localSpec)
    }

    /// Provisions an auto-created workflow role on this Participant Host for a delegated
    /// cross-Host Room workflow, reusing `provisionWorkflowRole` with a tracked revocable
    /// write permit and Coordinator-resolved directory context.
    package func provisionDelegatedWorkflowRole(
        _ provision: RemoteWorkflowProvisionRequest,
        localHostID: UUID,
        folderTrustAuthorization: AgentWorkflowWriteAuthorization? = nil,
        verifyBeforeLaunch: @escaping @Sendable () async throws -> Void = { }
    ) async throws -> AgentWorkflowProvisionedResult {
        let context = makeDelegatedProvisioningContext(provision, localHostID: localHostID)
        let expiresAt = provision.authorizationExpiresAt ?? Date().addingTimeInterval(3_600)
        let trustAuth = folderTrustAuthorization ?? AgentWorkflowWriteAuthorization(expiresAt: expiresAt)
        return try await provisionWorkflowRole(
            run: context.run,
            roleID: provision.roleID,
            spec: context.spec,
            record: provision.record,
            folderTrustAuthorization: trustAuth,
            verifyBeforeLaunch: verifyBeforeLaunch,
            onPaneCreated: { _, _, _ in }
        )
    }

    package func bindAutoCreatedAgentToRoom(roomID: UUID, instance: AgentWorkflowInstance) async throws {
        let roomName = workspaceRoomStore.room(id: roomID)?.name ?? "Room"
        do {
            try await workspaceRoomStore.assignMember(
                hostID: instance.hostID,
                paneID: instance.workspacePane.paneID,
                to: roomID,
                enforceCurrentSource: false
            )
        } catch {
            workspaceRoomStore.recordPendingBind(
                roomID: roomID,
                roomName: roomName,
                hostID: instance.hostID,
                paneID: instance.workspacePane.paneID,
                agentDisplayName: instance.displayName,
                error: error
            )
            // Keep the live Agent in its Host Directory with a pending-bind retry notice, but throw
            // so the Workflow pauses instead of executing an unbound Agent outside the Room.
            throw AgentWorkflowError(
                "Created '\(instance.displayName)', but adding it to Room '\(roomName)' failed (\(error.localizedDescription)). Bind it into the Room before continuing."
            )
        }
    }

    package func provisionWorkflowRole(
        run: AgentWorkflowRun,
        roleID: UUID,
        spec: AgentWorkflowAgentLaunchSpec,
        record: AgentWorkflowProvisionedRole,
        readyComposerSettleDelay: Duration = AgentStartupComposerSettleTracker.defaultDelay,
        readinessPollInterval: Duration = .seconds(1),
        folderTrustAuthorization: AgentWorkflowWriteAuthorization? = nil,
        verifyBeforeLaunch: @escaping @Sendable () async throws -> Void = { },
        onPaneCreated: @escaping @Sendable (String, String, String?) async throws -> Void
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
            savedPaneID: record.paneID,
            savedServerID: record.serverID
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

        if targetPaneID == nil {
            try await verifyBeforeLaunch()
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
                verify: verifyBeforeLaunch,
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
            try await verifyBeforeLaunch()
            if let session = resolved.session {
                @Dependency(RoomDirectoryClient.self) var directories
                let verifiedDir: String
                do {
                    verifiedDir = try await directories.resolve(resolved.workingDirectory)
                } catch {
                    throw AgentWorkflowError("\(roleName): The pinned start directory is unavailable (\(error.localizedDescription)).")
                }
                try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
                    verifiedDir,
                    orbieDirectory: orbieDirectory,
                    roleName: roleName
                )
                let request = CreateTmuxWindow(
                    sessionName: session.sessionName,
                    workingDirectory: verifiedDir,
                    pluginID: spec.pluginID,
                    providerID: spec.providerID,
                    windowName: roleName,
                    modelSelection: validatedModel
                )
                let created = try await TmuxWindowCreation.createWithResolvedProvider(
                    request,
                    core: core,
                    tmux: tmuxService,
                    expectedWorkspacePane: session.identity,
                    windowName: roleName,
                    creationID: record.creationID,
                    extraLaunchEnvironment: workflowLaunchEnv,
                    trustLease: launchTrustLease,
                    beforeCreate: verifyBeforeLaunch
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
                try await verifyBeforeLaunch()
                let launch = try tmuxService.agentLaunch(prepared)
                let promptLaunch: TmuxService.AgentPromptLaunchContext? = if launch != nil, let directory = prepared.workingDirectory {
                    .init(pluginID: spec.pluginID, mode: .fresh, directory: directory, trustLease: launchTrustLease)
                } else {
                    nil
                }
                let created = try await tmuxService.createOrReuseDirectoryPane(
                    workingDirectory: prepared.workingDirectory,
                    preferredBaseName: resolved.roomName,
                    width: 120,
                    height: 40,
                    runCommand: launch?.command,
                    launchPayload: launch?.payload,
                    firstWindowName: roleName,
                    firstWindowTitleOrigin: .explicitManual,
                    creationID: record.creationID,
                    promptLaunch: promptLaunch,
                    beforeCreate: verifyBeforeLaunch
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

        guard let paneID = targetPaneID, let serverID = targetServerID else {
            throw AgentWorkflowError("\(roleName): Could not confirm the newly created Agent tab.")
        }
        guard let service = agentWorkflowService else {
            throw AgentWorkflowError("Workflow service is unavailable while waiting for \(roleName).")
        }
        let expected = AgentWorkflowCreatedAgent(paneID: paneID, scope: .init(hostID: hostID, serverID: serverID), pluginID: spec.pluginID)
        let deadline = Date().addingTimeInterval(45)
        var startupReadiness = AgentStartupComposerSettleTracker(delay: readyComposerSettleDelay)
        var lastIssue: String?
        while Date() < deadline {
            try Task.checkCancellation()
            try await verifyBeforeLaunch()
            let entries: [AgentRuntimeCatalog.SnapshotEntry]
            do {
                entries = try await service.refreshInstancesCatalogEntries()
            } catch let changed as AgentWorkflowCatalogChanged {
                if
                    let observed = changed.observedByPane[paneID],
                    startupReadiness.recordObservedProcess(
                        processID: observed.processID,
                        processRuntimeID: observed.processRuntimeID
                    ) == .processChanged {
                    throw AgentWorkflowError("\(roleName): The newly created Agent process changed before becoming ready. Check its tab, then click Continue.")
                }
                startupReadiness.reset()
                lastIssue = "Re-verifying the Agent's startup state."
                let sleepDuration: Duration = min(readinessPollInterval, .milliseconds(250))
                try await Task.sleep(for: sleepDuration)
                continue
            }
            if let entry = entries.first(where: { expected.matches($0.instance) }) {
                let match = entry.instance
                let hasConversation = !match.conversationID.isEmpty || AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: match.pluginID)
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

    package func resolveWorkflowLaunchDestination(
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
        let explicitDir = pinnedDir
            ?? spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? run.definition.normalizedWorkingDirectoryInput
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
                throw AgentWorkflowError("\(roleName): The room referenced by the followed role is no longer available.")
            case let .explicitDirectory(otherDir):
                return (nil, explicitDir ?? otherDir, defaultRoomName)
            case nil:
                if let dir = explicitDir {
                    return (nil, dir, defaultRoomName)
                }
                throw AgentWorkflowError("\(roleName): Could not determine a Room or working directory from active workflow roles.")
            }
        case .existingRoom:
            guard
                let sessionRef = spec.session,
                let pane = livePanes.first(where: {
                    $0.workspaceIdentity?.serverID == sessionRef.serverID && $0.workspaceIdentity?.sessionID == sessionRef.sessionID
                }),
                let identity = pane.workspaceIdentity else {
                throw AgentWorkflowError("\(roleName): The configured Room is no longer available.")
            }
            let effectiveDir = explicitDir ?? pane.currentPath
            let resolvedSession = sessionIfSameDirectory(pane: pane, identity: identity, targetDirectory: effectiveDir)
            return (resolvedSession, effectiveDir, resolvedSession == nil ? defaultRoomName : pane.sessionName)
        case .newRoom:
            guard let dir = explicitDir else {
                throw AgentWorkflowError("\(roleName): A working directory is required for a new Room.")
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
