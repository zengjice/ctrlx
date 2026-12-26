import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

extension AppCoordinator {
    func setupWorkspaceRecovery() async {
        @Dependency(WorkspaceRecoveryStore.self) var store
        @Dependency(WorkspaceRecoverySystem.self) var system
        @Dependency(HostIdentityClient.self) var identity
        @Dependency(AgentSessionIdentityClient.self) var agentIdentities
        let agents = WorkspaceAgentRecovery(
            core: { [weak self] in self?.pluginRegistry?.core($0) as? any AgentSessionResuming },
            mode: { [settings] in settings.workspaceRecoveryMode },
            refresh: { [weak self] in await self?.refreshAgentCommandIdentity() },
            version: { executable in
                @Dependency(WorkspaceAgentProcessClient.self) var processes
                return await processes.version(executable)
            },
            directoryExists: system.directoryExists,
            inspect: { [weak self] runtime in
                guard let self else { throw CancellationError() }
                var state = try await tmuxService.workspaceAgentPane(runtime)
                state.source = await windowManager.registeredAgentSource(forPane: runtime)
                return state
            },
            recoverySource: agentIdentities.recoverySource,
            identityInvalidated: agentIdentities.isInvalidated,
            launchWithContext: { [tmuxService] runtime, pane, record, command, context in
                try await tmuxService.launchWorkspaceAgent(runtimeID: runtime, pane: pane, record: record, command: command, launchContext: context)
            }
        )
        let recovery = WorkspaceRecoveryController(
            store: store, tmux: tmuxService.workspaceRecoveryClient(), system: system,
            mode: { [settings] in settings.workspaceRecoveryMode },
            captureExtras: { [weak self] snapshot in
                guard let self else { throw CancellationError() }
                return try await captureWorkspace(snapshot)
            },
            present: { [weak self] snapshot, live in
                guard let self else { throw CancellationError() }
                await presentWorkspace(&snapshot, live: live)
            },
            resumeAgents: { snapshot, result, intent, save in
                try await agents.recover(snapshot, result: result, intent: intent, save: save)
            },
            captureViewer: { [weak self] snapshot in
                self?.captureViewerWorkspace(snapshot) ?? snapshot
            },
            resolveHostID: { _ in
                try await identity.load()
            }
        )
        workspaceRecovery = recovery
        recovery.onStateChange = { [weak self] in
            guard let manager = self?.connectedViewerManager else { return }
            Task { await manager.pushSessionStateToAll() }
        }
        recovery.onRecoveryCompleted = { [weak self] in
            Task { [weak self] in
                guard let self else { return }
                await refreshOrbieSessionPlacement()
            }
        }
        remoteEditorContentStore.onClear = { [weak self, weak recovery] key, submittedText in
            guard let self else { return }
            recoveredWorkspaceDrafts.captureRemote(editors: remoteEditorContentStore)
            recoveredWorkspaceDrafts.clearRemote(key, submittedText: submittedText)
            Task { await recovery?.checkpoint() }
        }
        tmuxService.workspaceCloseHandler = { [weak self, weak recovery] operation in
            await self?.captureRolesBeforeClose()
            guard let recovery else {
                _ = try await operation()
                return
            }
            try await recovery.performClose(operation)
        }
        await recovery.start()
        if recovery.phase != .failed || recovery.snapshot != nil {
            viewerWorkspaceRecovery.restore(settings.workspaceRecoveryMode == .disabled ? nil : recovery.snapshot?.viewerScenes, windows: detachedWindows)
            if settings.workspaceRecoveryMode != .disabled, let saved = recovery.snapshot {
                recoveredWorkspaceDrafts.restore(saved.drafts, sessions: recovery.liveState?.sessions ?? [])
            }
        }
        retainWorkspaceRecoveryHosts()
        windowManager.defersWorkspaceLayoutInitialization = false
        windowManager.initializeSharedTerminalLayoutsIfNeeded()
        workspaceRecoveryReady = true
        refreshResourceRooms()
    }

    private func captureWorkspace(_ source: WorkspaceRecoverySnapshot) async throws -> WorkspaceRecoverySnapshot {
        var snapshot = source
        snapshot.sessionOrder = settings.localSessionOrder.compactMap { name in source.sessions.first { $0.name == name }?.id }
        for store in [detachedWindows.mainTabs] + detachedWindows.workspaces.values.map(\.tabs) {
            store.capturePresentation?()
        }
        let live = workspaceRecovery?.liveState ?? WorkspaceTmuxState(serverID: source.serverID, sessions: source.sessions)
        recoveredWorkspaceDrafts.updateLocalRoutes(live.sessions)
        snapshot.drafts = recoveredWorkspaceDrafts.capture(editors: editorSessionManager, sessions: live.sessions)
        let presentationSessions = WorkspaceRecoveryPresentationMapper.includingResources(resourceRooms.sessions, in: live.sessions)
        snapshot.resourceRooms = resourceRooms.sessions
        snapshot.independentFileTabs = hostFileTabs.tabs.filter { $0.resourceSessionID != nil }
        let captured = WorkspaceRecoveryPresentationMapper.captureLocal(
            windows: detachedWindows, sessions: presentationSessions, mainID: detachedWindows.mainSceneID,
            sharedLayouts: windowManager.sharedTerminalLayouts, modelPreferences: agentModelPreferences, serverID: live.serverID
        )
        snapshot.scenes = WorkspaceRecoveryPresentationMapper.preservingUnavailable(captured: captured, source: source, live: live, windows: detachedWindows)
        snapshot.fileTabs = WorkspaceRecoveryPresentationMapper.captureFiles(hostFileTabs.tabs, sessions: live.sessions)
        if source.recovery != nil {
            let livePanes = Set(live.sessions.flatMap(\.windows).flatMap(\.panes).map(\.id))
            let savedPanes = Set(source.sessions.flatMap(\.windows).flatMap(\.panes).map(\.id))
            snapshot.fileTabs += source.fileTabs.filter { savedPanes.contains($0.paneID) && !livePanes.contains($0.paneID) }
        }
        return try await captureAgentRecovery(snapshot)
    }

    private func captureAgentRecovery(_ source: WorkspaceRecoverySnapshot) async throws -> WorkspaceRecoverySnapshot {
        var snapshot = source
        guard workspaceAgentDiscoveryComplete else { return snapshot }
        @Dependency(AgentSessionIdentityClient.self) var identities
        let processNames = pluginRegistry?.processNamesByPlugin ?? [:]
        let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: processNames)
        var capturedPanes: [UUID: WorkspaceRecoveryPane] = [:]
        var capturedWindowNames: [UUID: String] = [:]
        for sessionIndex in snapshot.sessions.indices {
            for windowIndex in snapshot.sessions[sessionIndex].windows.indices {
                let windowName = snapshot.sessions[sessionIndex].windows[windowIndex].name
                for paneIndex in snapshot.sessions[sessionIndex].windows[windowIndex].panes.indices {
                    var pane = snapshot.sessions[sessionIndex].windows[windowIndex].panes[paneIndex]
                    if capturedWindowNames[pane.id] == nil {
                        capturedWindowNames[pane.id] = windowName
                    }
                    if let captured = capturedPanes[pane.id] {
                        snapshot.sessions[sessionIndex].windows[windowIndex].panes[paneIndex] = captured
                        continue
                    }
                    defer {
                        capturedPanes[pane.id] = pane
                        snapshot.sessions[sessionIndex].windows[windowIndex].panes[paneIndex] = pane
                    }
                    if source.recovery?.pendingAgentPaneIDs.contains(pane.id) == true {
                        continue
                    }
                    guard let state = windowManager.paneStates[pane.runtimeID] else { continue }
                    guard state.workspaceIdentity?.paneID == pane.id else {
                        if pane.agent != nil || state.agentSession != nil {
                            WorkspaceAgentCapture.recordFailure("The persistent terminal identity could not be verified at the last capture.", in: &pane)
                        }
                        continue
                    }
                    let scannedPlugin = pane.agent.map { processNames[$0.pluginID] != nil } ?? true
                    if WorkspaceAgentCapture.invalidateChangedAgent(&pane, state: state, detected: detected?[pane.runtimeID], scanAvailable: detected != nil && scannedPlugin, runtimeID: identities.runtimeID) {
                        recoveryAgentDescriptors.removeValue(forKey: pane.id)
                        await windowManager.invalidateSavedConversation(forPane: pane.runtimeID, unlessCurrent: true)?.value
                    }
                    if let identity = AgentForkSource(pane: state), let core = pluginRegistry?.core(identity.pluginID) as? any AgentSessionResuming {
                        guard
                            let candidate = detected?[pane.runtimeID],
                            let proof = await identities.currentIdentity(in: state, detected: candidate) else {
                            WorkspaceAgentCapture.recordFailure("The Agent process identity could not be verified at the last capture.", in: &pane)
                            continue
                        }
                        do {
                            guard
                                windowManager.paneStates[pane.runtimeID].flatMap(AgentForkSource.init(pane:)) == identity,
                                proof.matches(pane: state, detected: candidate, runtimeID: identities.runtimeID(proof.processID)) else {
                                throw WorkspaceRecoveryError("The Agent process ownership could not be verified at the last capture.")
                            }
                            WorkspaceAgentCapture.recordIdentity(proof, in: &pane)
                            if let cached = recoveryAgentDescriptors[pane.id], cached.source == identity, cached.runtimeID == proof.runtimeID {
                                WorkspaceAgentCapture.record(cached.descriptor, identity: proof, in: &pane)
                                archivedAgentTracker.observeLivePane(state, descriptor: cached.descriptor, autoFollowTitle: autoFollowTitleState(for: state))
                            } else {
                                @Dependency(WorkspaceAgentProcessClient.self) var processes
                                let invocation = try await processes.invocation(proof.processID, proof.runtimeID)
                                let descriptor = try await core.recoveryDescriptor(sessionID: identity.sessionID, projectPath: identity.workingDirectory, invocation: invocation)
                                guard
                                    windowManager.paneStates[pane.runtimeID].flatMap(AgentForkSource.init(pane:)) == identity,
                                    identities.runtimeID(proof.processID) == proof.runtimeID else { continue }
                                recoveryAgentDescriptors[pane.id] = (identity, proof.runtimeID, descriptor)
                                archivedAgentTracker.observeLivePane(state, descriptor: descriptor, autoFollowTitle: autoFollowTitleState(for: state))
                                WorkspaceAgentCapture.record(descriptor, identity: proof, in: &pane)
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch let error as AgentResumeConfigurationError where error.blocksManualResume {
                            recoveryAgentDescriptors.removeValue(forKey: pane.id)
                            WorkspaceAgentCapture.recordManualResumeBlocked(error.localizedDescription, in: &pane)
                        } catch {
                            // Native history can appear after SessionStart. A failed
                            // read must be retried by the next checkpoint.
                            WorkspaceAgentCapture.recordFailure(error.localizedDescription, in: &pane)
                        }
                    } else if state.agentSession != nil {
                        WorkspaceAgentCapture.recordFailure("The Agent conversation or recovery capability could not be verified at the last capture.", in: &pane)
                    } else if pane.agent != nil || detected?[pane.runtimeID] != nil {
                        WorkspaceAgentCapture.recordFailure("Agent discovery was incomplete at the last capture.", in: &pane)
                    }
                }
            }
        }
        do {
            if let roleRecovery = agentRoleRecovery, let paths = ctrlxPaths, let hostID = agentRuntimeCatalog?.hostID {
                let main = try await OrbieStore(paths: paths, hostID: hostID).load()
                let orbiters = try await OrbiterStore(paths: paths, hostID: hostID).load()
                let roles = Set(orbiters.agents.compactMap(\.agentID) + [main.target?.agentID].compactMap { $0 })
                for pane in capturedPanes.values {
                    let id = AgentID(hostID: hostID, paneID: pane.id)
                    if roles.contains(id) {
                        try await roleRecovery.captureSnapshot(
                            id,
                            pane: pane,
                            state: windowManager.paneStates[pane.runtimeID],
                            detected: detected?[pane.runtimeID],
                            scanAvailable: detected != nil,
                            windowName: capturedWindowNames[pane.id],
                            runtimeID: identities.runtimeID
                        )
                    }
                }
            }
        } catch { Logger(label: "com.jicezeng.ctrlx.orbie").error("Could not retain Agent role recovery evidence: \(error.localizedDescription)") }
        return snapshot
    }

    /// Explicit Close may occur with workspace recovery disabled. Keep role
    /// evidence through the same capture path before the pane disappears.
    private func captureRolesBeforeClose() async {
        guard let roleRecovery = agentRoleRecovery, let paths = ctrlxPaths, let hostID = agentRuntimeCatalog?.hostID else { return }
        do {
            let main = try await OrbieStore(paths: paths, hostID: hostID).load()
            let orbiters = try await OrbiterStore(paths: paths, hostID: hostID).load()
            let roles = Set(orbiters.agents.compactMap(\.agentID) + [main.target?.agentID].compactMap { $0 })
            guard !roles.isEmpty else { return }
            let live = try await tmuxService.workspaceRecoveryClient().capture()
            var source = WorkspaceRecoverySnapshot(hostID: hostID, bootID: "role-capture", serverID: live.serverID)
            source.sessions = live.sessions
            for si in source.sessions.indices {
                for wi in source.sessions[si].windows.indices {
                    source.sessions[si].windows[wi].panes.removeAll { !roles.contains(AgentID(hostID: hostID, paneID: $0.id)) }
                    for pi in source.sessions[si].windows[wi].panes.indices {
                        let id = AgentID(hostID: hostID, paneID: source.sessions[si].windows[wi].panes[pi].id)
                        let retained = try await roleRecovery.entry(id)
                        source.sessions[si].windows[wi].panes[pi].agent = retained?.descriptor
                        source.sessions[si].windows[wi].panes[pi].agentIdentity = retained?.identity
                    }
                }
            }
            _ = try await captureAgentRecovery(source)
        } catch { Logger(label: "com.jicezeng.ctrlx.orbie").error("Could not capture role evidence before closing: \(error.localizedDescription)") }
    }

    private func captureViewerWorkspace(_ source: WorkspaceRecoverySnapshot) -> WorkspaceRecoverySnapshot {
        retainWorkspaceRecoveryHosts()
        recoveredWorkspaceDrafts.captureRemote(editors: remoteEditorContentStore)
        var snapshot = source
        snapshot.viewerScenes = viewerWorkspaceRecovery.capture(windows: detachedWindows)
        snapshot.drafts = source.drafts.filter { $0.hostID == nil } + recoveredWorkspaceDrafts.drafts.filter { $0.hostID != nil }
        return snapshot
    }

    func retainWorkspaceRecoveryHosts() {
        let hostIDs = Set(settings.pairedHosts.map(\.id))
        viewerWorkspaceRecovery.retainHosts(hostIDs, windows: detachedWindows)
        recoveredWorkspaceDrafts.retainHosts(hostIDs)
        remoteEditorContentStore.editedContents = remoteEditorContentStore.editedContents.filter { hostIDs.contains($0.key.hostID) }
    }

    private func presentWorkspace(_ snapshot: inout WorkspaceRecoverySnapshot, live: WorkspaceTmuxState) async {
        settings.pendingRecoverySessionNames = snapshot.recovery == nil ? [] : Set(snapshot.sessions.filter { saved in !live.sessions.contains { $0.id == saved.id } }.map(\.name))
        if !workspaceRecoveryReady {
            settings.setLocalSessionOrder(snapshot.sessionOrder.compactMap { id in
                live.sessions.first { $0.id == id }?.name ?? snapshot.sessions.first { $0.id == id }?.name
            })
        }
        windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
        recoveredWorkspaceDrafts.restore(snapshot.drafts, sessions: live.sessions)
        updateResourceRooms(tmuxService.panes)
        resourceRooms.restore(snapshot.resourceRooms ?? []) { [windowManager] id in
            windowManager.lastUserInteraction(forSessionID: id)
        }
        hostFileTabs.restoreIndependent(snapshot.independentFileTabs ?? [], sessions: resourceRooms.sessions)
        refreshResourceRooms()
        hostFileTabs.restore(snapshot.fileTabs, sessions: live.sessions, serverID: live.serverID)
        hostFileTabs.migrateRestoredHumanTabs(snapshot.fileTabs, sessions: resourceRooms.sessions)
        let stores = [detachedWindows.mainTabs] + detachedWindows.workspaces.values.map(\.tabs)
        var alreadyPresented: [UUID: Set<UUID>] = [:]
        for store in stores {
            alreadyPresented.merge(store.restoredRecoveryWindowIDs) { $0.union($1) }
        }
        let presentationSessions = WorkspaceRecoveryPresentationMapper.includingResources(resourceRooms.sessions, in: live.sessions)
        WorkspaceRecoveryPresentationMapper.restoreLocal(
            snapshot.scenes, live: .init(serverID: live.serverID, sessions: presentationSessions), savedSessions: snapshot.sessions,
            windows: detachedWindows, files: hostFileTabs.tabs, modelPreferences: agentModelPreferences
        )
        viewerWorkspaceRecovery.restore(snapshot.viewerScenes, windows: detachedWindows)
        let main = snapshot.scenes.firstIndex(where: \.isMain)
        let savedPresentations = main.map { snapshot.scenes[$0].sessions } ?? []
        for session in live.sessions {
            let previousWindows = alreadyPresented[session.id] ?? []
            let savedIndex = savedPresentations.firstIndex { $0.sessionID == session.id }
            let selection = detachedWindows.mainTabs.restoredSelection ?? detachedWindows.mainTabs.recoverySelection
            let preferred = selection?.sessionName == session.name ? selection?.windowID : nil
            if
                let tabs = detachedWindows.mainTabs.local[session.name],
                windowManager.sharedTerminalLayouts[session.name] == nil || session.windows.contains(where: { !previousWindows.contains($0.id) }),
                let request = WorkspaceRecoveryPresentationMapper.restoredSharedTerminalRequest(
                    from: savedIndex.map { savedPresentations[$0] }, session: session, tabs: tabs,
                    current: windowManager.sharedTerminalLayouts[session.name], previouslyPresented: previousWindows, preferredLeft: preferred
                ) {
                windowManager.setSharedTerminalLayout(
                    sessionName: request.sessionName,
                    leftWindowId: request.leftWindowId,
                    rightWindowIds: request.rightWindowIds,
                    selectedRightWindowId: request.selectedRightWindowId,
                    splitRatio: request.splitRatio
                )
            }
            if let main, let savedIndex, let shared = windowManager.sharedTerminalLayouts[session.name] {
                snapshot.scenes[main].sessions[savedIndex].sharedTerminalLayout?.clearRestoredDeferredRightWindow(in: session, shared: shared)
            }
        }
    }
}
