import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxServerCore
import CtrlxServerWorkflows
import Darwin
import Dependencies
import Foundation
import Logging

/// Exponential retry backoff (`2 → 4 → 8 → 16 → 30s`) for non-blocking
/// recovery descriptor lookup failures after identity verification succeeds.
package struct RecoveryDescriptorRetryBackoff: Sendable {
    package struct Entry: Equatable, Sendable {
        package let source: AgentForkSource
        package let runtimeID: String
        package let failureCount: Int
        package let retryAfter: ContinuousClock.Instant
        package let lastError: String
    }

    private var entries: [UUID: Entry] = [:]

    package init() { }

    package static func delay(forFailureCount count: Int) -> Duration {
        switch count {
        case ...1: .seconds(2)
        case 2: .seconds(4)
        case 3: .seconds(8)
        case 4: .seconds(16)
        default: .seconds(30)
        }
    }

    package func activeFailure(
        paneID: UUID,
        source: AgentForkSource,
        runtimeID: String,
        now: ContinuousClock.Instant
    ) -> Entry? {
        guard
            let entry = entries[paneID],
            entry.source == source,
            entry.runtimeID == runtimeID,
            now < entry.retryAfter else {
            return nil
        }
        return entry
    }

    @discardableResult
    package mutating func recordFailure(
        paneID: UUID,
        source: AgentForkSource,
        runtimeID: String,
        error: String,
        now: ContinuousClock.Instant
    ) -> Entry {
        let nextCount: Int
        if let existing = entries[paneID], existing.source == source, existing.runtimeID == runtimeID {
            nextCount = existing.failureCount + 1
        } else {
            nextCount = 1
        }
        let entry = Entry(
            source: source,
            runtimeID: runtimeID,
            failureCount: nextCount,
            retryAfter: now.advanced(by: Self.delay(forFailureCount: nextCount)),
            lastError: error
        )
        entries[paneID] = entry
        return entry
    }

    package mutating func clear(paneID: UUID) {
        entries.removeValue(forKey: paneID)
    }

    package mutating func retainOnly(paneIDs: Set<UUID>) {
        entries = entries.filter { paneIDs.contains($0.key) }
    }

    package func entry(for paneID: UUID) -> Entry? {
        entries[paneID]
    }
}

/// Stat-validated role-list cache scoped to workspace recovery capture paths.
/// Preserves `OrbieStore` and `OrbiterStore` validation, migration, and error semantics.
package struct RecoveryRoleListCache: Sendable {
    package enum FileStamp: Equatable, Sendable {
        case missing
        case present(device: dev_t, inode: ino_t, size: off_t, mtimeSec: Int, mtimeNsec: Int, ctimeSec: Int, ctimeNsec: Int)
        case unreadable

        static func read(path: String) -> Self {
            var info = stat()
            guard stat(path, &info) == 0 else {
                return errno == ENOENT ? .missing : .unreadable
            }
            return .present(
                device: info.st_dev,
                inode: info.st_ino,
                size: info.st_size,
                mtimeSec: info.st_mtimespec.tv_sec,
                mtimeNsec: info.st_mtimespec.tv_nsec,
                ctimeSec: info.st_ctimespec.tv_sec,
                ctimeNsec: info.st_ctimespec.tv_nsec
            )
        }
    }

    package struct StampSnapshot: Equatable, Sendable {
        let hostID: UUID
        let orbiePath: String
        let orbiterPath: String
        let orbieStamp: FileStamp
        let orbiterStamp: FileStamp
    }

    package enum LookupResult: Equatable, Sendable {
        case hit(Set<AgentID>)
        case miss(StampSnapshot?)
    }

    private struct Entry: Equatable {
        let snapshot: StampSnapshot
        let roles: Set<AgentID>
    }

    private var cached: Entry?
    package private(set) var diskLoadCount = 0

    package init() { }

    package func lookup(paths: CtrlxPaths, hostID: UUID) -> LookupResult {
        let orbiePath = paths.orbieBinding.path
        let orbiterPath = paths.orbiterIndex.path
        let orbieStamp = FileStamp.read(path: orbiePath)
        let orbiterStamp = FileStamp.read(path: orbiterPath)
        guard orbieStamp != .unreadable, orbiterStamp != .unreadable else {
            return .miss(nil)
        }
        let snapshot = StampSnapshot(
            hostID: hostID,
            orbiePath: orbiePath,
            orbiterPath: orbiterPath,
            orbieStamp: orbieStamp,
            orbiterStamp: orbiterStamp
        )
        if let cached, cached.snapshot == snapshot {
            return .hit(cached.roles)
        }
        return .miss(snapshot)
    }

    package mutating func recordDiskLoad() {
        diskLoadCount += 1
    }

    package mutating func commit(roles: Set<AgentID>, before: StampSnapshot?) {
        guard let before else {
            cached = nil
            return
        }
        let afterOrbie = FileStamp.read(path: before.orbiePath)
        let afterOrbiter = FileStamp.read(path: before.orbiterPath)
        if afterOrbie == before.orbieStamp, afterOrbiter == before.orbiterStamp {
            cached = Entry(snapshot: before, roles: roles)
        } else {
            cached = nil
        }
    }

    package mutating func clear() {
        cached = nil
    }
}

extension AppCoordinator {
    package func setupWorkspaceRecovery() async {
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
            workbenchHooks.restoreViewerScenes(settings.workspaceRecoveryMode == .disabled ? nil : recovery.snapshot?.viewerScenes)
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
        let live = workspaceRecovery?.liveState ?? WorkspaceTmuxState(serverID: source.serverID, sessions: source.sessions)
        recoveredWorkspaceDrafts.updateLocalRoutes(live.sessions)
        snapshot.drafts = recoveredWorkspaceDrafts.capture(editors: editorSessionManager, sessions: live.sessions)
        snapshot.resourceRooms = resourceRooms.sessions
        snapshot.independentFileTabs = hostFileTabs.tabs.filter { $0.resourceSessionID != nil }
        let captured = workbenchHooks.captureLocalRecovery(
            source, live, resourceRooms.sessions, hostFileTabs.tabs, windowManager.sharedTerminalLayouts, agentModelPreferences
        )
        snapshot.scenes = captured.scenes
        snapshot.fileTabs = captured.fileTabs
        if source.recovery != nil {
            let livePanes = Set(live.sessions.flatMap(\.windows).flatMap(\.panes).map(\.id))
            let savedPanes = Set(source.sessions.flatMap(\.windows).flatMap(\.panes).map(\.id))
            snapshot.fileTabs += source.fileTabs.filter { savedPanes.contains($0.paneID) && !livePanes.contains($0.paneID) }
        }
        return try await captureAgentRecovery(
            snapshot,
            bypassBackoff: workspaceRecovery?.isStopping == true,
            pruneMissingPanes: true
        )
    }

    package func recoveryRoleAgentIDs(paths: CtrlxPaths, hostID: UUID) async throws -> Set<AgentID> {
        switch recoveryRoleListCache.lookup(paths: paths, hostID: hostID) {
        case let .hit(roles):
            return roles
        case let .miss(beforeSnapshot):
            recoveryRoleListCache.recordDiskLoad()
            do {
                let main = try await OrbieStore(paths: paths, hostID: hostID).load()
                let orbiters = try await OrbiterStore(paths: paths, hostID: hostID).load()
                let roles = Set(orbiters.agents.compactMap(\.agentID) + [main.target?.agentID].compactMap { $0 })
                recoveryRoleListCache.commit(roles: roles, before: beforeSnapshot)
                return roles
            } catch {
                recoveryRoleListCache.clear()
                throw error
            }
        }
    }

    package func captureAgentRecovery(
        _ source: WorkspaceRecoverySnapshot,
        bypassBackoff: Bool = false,
        pruneMissingPanes: Bool = true
    ) async throws -> WorkspaceRecoverySnapshot {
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
                        recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                        if pane.agent != nil || state.agentSession != nil {
                            WorkspaceAgentCapture.recordFailure("The persistent terminal identity could not be verified at the last capture.", in: &pane)
                        }
                        continue
                    }
                    let scannedPlugin = pane.agent.map { processNames[$0.pluginID] != nil } ?? true
                    if WorkspaceAgentCapture.invalidateChangedAgent(&pane, state: state, detected: detected?[pane.runtimeID], scanAvailable: detected != nil && scannedPlugin, runtimeID: identities.runtimeID) {
                        recoveryAgentDescriptors.removeValue(forKey: pane.id)
                        recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                        await windowManager.invalidateSavedConversation(forPane: pane.runtimeID, unlessCurrent: true)?.value
                    }
                    if let identity = AgentForkSource(pane: state), let core = pluginRegistry?.core(identity.pluginID) as? any AgentSessionResuming {
                        guard
                            let candidate = detected?[pane.runtimeID],
                            let proof = await identities.currentIdentity(in: state, detected: candidate) else {
                            recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                            WorkspaceAgentCapture.recordFailure("The Agent process identity could not be verified at the last capture.", in: &pane)
                            continue
                        }
                        guard
                            windowManager.paneStates[pane.runtimeID].flatMap(AgentForkSource.init(pane:)) == identity,
                            proof.matches(pane: state, detected: candidate, runtimeID: identities.runtimeID(proof.processID)) else {
                            recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                            WorkspaceAgentCapture.recordFailure("The Agent process ownership could not be verified at the last capture.", in: &pane)
                            continue
                        }
                        WorkspaceAgentCapture.recordIdentity(proof, in: &pane)
                        if let cached = recoveryAgentDescriptors[pane.id], cached.source == identity, cached.runtimeID == proof.runtimeID {
                            recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                            WorkspaceAgentCapture.record(cached.descriptor, identity: proof, in: &pane)
                            archivedAgentTracker.observeLivePane(state, descriptor: cached.descriptor, autoFollowTitle: autoFollowTitleState(for: state))
                            continue
                        }
                        if
                            !bypassBackoff,
                            let activeFailure = recoveryDescriptorRetryBackoff.activeFailure(
                                paneID: pane.id,
                                source: identity,
                                runtimeID: proof.runtimeID,
                                now: recoveryClockNow()
                            ) {
                            WorkspaceAgentCapture.recordFailure(activeFailure.lastError, in: &pane)
                            continue
                        }
                        do {
                            @Dependency(WorkspaceAgentProcessClient.self) var processes
                            let invocation = try await processes.invocation(proof.processID, proof.runtimeID)
                            let descriptor = try await core.recoveryDescriptor(sessionID: identity.sessionID, projectPath: identity.workingDirectory, invocation: invocation)
                            guard
                                windowManager.paneStates[pane.runtimeID].flatMap(AgentForkSource.init(pane:)) == identity,
                                identities.runtimeID(proof.processID) == proof.runtimeID else {
                                recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                                continue
                            }
                            recoveryAgentDescriptors[pane.id] = (identity, proof.runtimeID, descriptor)
                            recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                            archivedAgentTracker.observeLivePane(state, descriptor: descriptor, autoFollowTitle: autoFollowTitleState(for: state))
                            WorkspaceAgentCapture.record(descriptor, identity: proof, in: &pane)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch let error as AgentResumeConfigurationError where error.blocksManualResume {
                            recoveryAgentDescriptors.removeValue(forKey: pane.id)
                            recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                            WorkspaceAgentCapture.recordManualResumeBlocked(error.localizedDescription, in: &pane)
                        } catch {
                            // Native history can appear after SessionStart. Retry with
                            // bounded backoff while periodic checkpoints run.
                            if
                                windowManager.paneStates[pane.runtimeID].flatMap(AgentForkSource.init(pane:)) == identity,
                                identities.runtimeID(proof.processID) == proof.runtimeID {
                                recoveryDescriptorRetryBackoff.recordFailure(
                                    paneID: pane.id,
                                    source: identity,
                                    runtimeID: proof.runtimeID,
                                    error: error.localizedDescription,
                                    now: recoveryClockNow()
                                )
                            } else {
                                recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                            }
                            WorkspaceAgentCapture.recordFailure(error.localizedDescription, in: &pane)
                        }
                    } else if state.agentSession != nil {
                        recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                        WorkspaceAgentCapture.recordFailure("The Agent conversation or recovery capability could not be verified at the last capture.", in: &pane)
                    } else if pane.agent != nil || detected?[pane.runtimeID] != nil {
                        recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                        WorkspaceAgentCapture.recordFailure("Agent discovery was incomplete at the last capture.", in: &pane)
                    } else {
                        recoveryDescriptorRetryBackoff.clear(paneID: pane.id)
                    }
                }
            }
        }
        if pruneMissingPanes {
            recoveryDescriptorRetryBackoff.retainOnly(paneIDs: Set(capturedPanes.keys))
        }
        do {
            if let roleRecovery = agentRoleRecovery, let paths = ctrlxPaths, let hostID = agentRuntimeCatalog?.hostID {
                let roles = try await recoveryRoleAgentIDs(paths: paths, hostID: hostID)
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
            let roles = try await recoveryRoleAgentIDs(paths: paths, hostID: hostID)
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
            _ = try await captureAgentRecovery(source, bypassBackoff: true, pruneMissingPanes: false)
        } catch { Logger(label: "com.jicezeng.ctrlx.orbie").error("Could not capture role evidence before closing: \(error.localizedDescription)") }
    }

    private func captureViewerWorkspace(_ source: WorkspaceRecoverySnapshot) -> WorkspaceRecoverySnapshot {
        retainWorkspaceRecoveryHosts()
        recoveredWorkspaceDrafts.captureRemote(editors: remoteEditorContentStore)
        var snapshot = source
        snapshot.viewerScenes = workbenchHooks.captureViewerScenes()
        snapshot.drafts = source.drafts.filter { $0.hostID == nil } + recoveredWorkspaceDrafts.drafts.filter { $0.hostID != nil }
        return snapshot
    }

    package func retainWorkspaceRecoveryHosts() {
        let hostIDs = Set(settings.pairedHosts.map(\.id))
        workbenchHooks.retainViewerHosts(hostIDs)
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
        workbenchHooks.presentLocalRecovery(
            &snapshot,
            live,
            resourceRooms.sessions,
            hostFileTabs.tabs,
            agentModelPreferences,
            { [windowManager] in windowManager.sharedTerminalLayouts },
            { [windowManager] request in
                windowManager.setSharedTerminalLayout(
                    sessionName: request.sessionName,
                    leftWindowId: request.leftWindowId,
                    rightWindowIds: request.rightWindowIds,
                    selectedRightWindowId: request.selectedRightWindowId,
                    splitRatio: request.splitRatio
                )
            }
        )
    }
}
