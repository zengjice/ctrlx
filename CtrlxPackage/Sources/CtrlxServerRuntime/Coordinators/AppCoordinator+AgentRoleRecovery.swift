import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Logging

extension AppCoordinator {
    package func setupAgentRoleRecovery(hostID: UUID, paths: CtrlxPaths) {
        cancelRoleResumeTitleSyncTasks()
        if orbieSessionPlacement?.hostID != hostID {
            orbieSessionPlacement = OrbieSessionPlacement(hostID: hostID, tmux: tmuxService)
        }
        agentRoleRecovery = AgentRoleRecovery(file: paths.orbieStateRoot.appendingPathComponent("resume.json"), paneExists: { [weak self] id in
            guard let self else { throw AgentWorkflowError("The Host is unavailable.") }
            return try await self.rolePaneExists(id)
        }, launch: { [weak self] creationID, _, descriptor, title in
            guard let self else { throw AgentWorkflowError("The Host is unavailable.") }
            return try await self.createRoleResume(creationID, descriptor: descriptor, hostID: hostID, title: title)
        }, locate: { [weak self] id in
            guard let self else { throw AgentWorkflowError("The Host is unavailable.") }
            let format = OrbieCreationEvidence.format.replacingOccurrences(of: "#{@ctrlx-creation-id}", with: "#{?\(AgentRoleRecovery.launchTokenOption),#{\(AgentRoleRecovery.launchTokenOption)},#{@ctrlx-creation-id}}")
            let result = try await self.tmuxService.runTmuxCommand(["list-panes", "-a", "-F", format])
            if await self.tmuxService.confirmedNoServer(result) {
                return nil
            }
            guard result.isSuccess else { throw AgentWorkflowError(result.stderrString) }
            return try OrbieCreationEvidence.locate(id, output: result.stdoutString, hostID: hostID)
        }, inspect: { [weak self] pane, _ in
            guard let self, let catalog = await self.agentRuntimeCatalog else { throw AgentWorkflowError("The Agent directory is unavailable.") }
            if let live = try await catalog.snapshot(refresh: true).first(where: { $0.workspacePane.isSamePane(as: pane) }) {
                return live
            }
            let result = try await self.tmuxService.runTmuxCommand(["list-panes", "-a", "-F", "#{\(WorkspaceTmuxRecovery.paneKey)} #{pane_dead}"])
            if await self.tmuxService.confirmedNoServer(result) {
                throw AgentWorkflowError("The recovery terminal was closed. Create a new Agent explicitly; the saved conversation and materials are kept.")
            }
            guard result.isSuccess else { throw AgentWorkflowError("Cannot inspect the recovery terminal. Reconnect and refresh.") }
            let row = result.stdoutString.split(separator: "\n").map { $0.split(separator: " ") }.first { $0.first.flatMap { UUID(uuidString: String($0)) } == pane.paneID }
            guard let row else { throw AgentWorkflowError("The recovery terminal was closed. Create a new Agent explicitly; the saved conversation and materials are kept.") }
            if row.last == "1" {
                throw AgentWorkflowError("The Agent exited before its original conversation could be verified. Open the recovery terminal to inspect the CLI error, or explicitly create a new Agent.")
            }
            return nil
        }, recoverDescriptor: { [weak self] id, identity in
            guard let self else { throw AgentWorkflowError("The Host is unavailable.") }
            return try await self.recoverRoleDescriptor(id, identity: identity, paths: paths)
        }, resumeExisting: { [weak self] intentID, id, descriptor, title, baseline in
            guard let self else { throw AgentRoleRecovery.NotLaunched(reason: "The Host is unavailable.") }
            return try await self.resumeExistingRole(intentID, id: id, descriptor: descriptor, title: title, baseline: baseline, paths: paths)
        }, resolveTitle: { [weak self] id, retainedWindowName in
            guard let self else { return nil }
            return try await self.resolveSavedRoleTitle(id, retainedWindowName: retainedWindowName, paths: paths)
        }, currentWindowBaseline: { [weak self] id in
            guard let self else { return nil }
            return await self.currentRoleWindowBaseline(id)
        }, livePaneIdentity: { [weak self] id, paneID in
            guard let self else { return nil }
            guard let captured = try? await self.tmuxService.captureWorkspacePane(target: paneID) else {
                return nil
            }
            guard captured.identity.paneID == id.paneID else { return nil }
            return captured.identity
        }, onResumedTitleSync: { [weak self] sync in
            Task { @MainActor [weak self] in
                self?.scheduleResumedRoleTitleSync(sync)
            }
        })
    }

    package func cancelRoleResumeTitleSyncTasks() {
        for task in roleResumeTitleSyncTasks.values {
            task.cancel()
        }
        roleResumeTitleSyncTasks.removeAll()
    }

    package func resolveSavedRoleTitle(_ id: AgentID, retainedWindowName: String?, paths: CtrlxPaths) async throws -> String? {
        guard agentRuntimeCatalog?.hostID == id.hostID else { return nil }
        let main = try await OrbieStore(paths: paths, hostID: id.hostID).load()
        let orbiters = try await OrbiterStore(paths: paths, hostID: id.hostID).load()
        return AgentRoleRecovery.titleForSavedRole(id, retainedWindowName: retainedWindowName, main: main, orbiters: orbiters)
    }

    private func currentRoleWindowBaseline(_ id: AgentID) async -> AgentRoleRecovery.WindowBaseline? {
        guard agentRuntimeCatalog?.hostID == id.hostID else { return nil }
        if
            let pane = try? await tmuxService.readWorkspacePanes().first(where: { $0.workspaceIdentity?.paneID == id.paneID }),
            let windowID = pane.workspaceIdentity?.windowID {
            let revision = windowRenameRevisions[windowID]
            if let tracked = windowRenameTitles[windowID], tracked != pane.windowName {
                if let fresh = try? await tmuxService.captureWorkspacePane(target: pane.paneId, expectedServerID: pane.workspaceIdentity?.serverID) {
                    return .init(
                        windowID: fresh.identity.windowID,
                        windowName: fresh.info.windowName,
                        renameRevision: windowRenameRevisions[fresh.identity.windowID]
                    )
                }
            }
            return .init(windowID: windowID, windowName: pane.windowName, renameRevision: revision)
        }
        if
            let pane = windowManager.paneStates.values.first(where: { $0.workspaceIdentity?.paneID == id.paneID }),
            let windowID = pane.workspaceIdentity?.windowID {
            return .init(windowID: windowID, windowName: pane.windowName, renameRevision: windowRenameRevisions[windowID])
        }
        return nil
    }

    private func resumeExistingRole(
        _ intentID: UUID,
        id: AgentID,
        descriptor: AgentResumeDescriptor,
        title: String?,
        baseline: AgentRoleRecovery.WindowBaseline?,
        paths: CtrlxPaths
    ) async throws -> AgentRoleRecovery.ResumedPane {
        let command: AgentForkLaunch
        let pane: PaneInfo
        let isBot: Bool
        let effectiveBaseline: AgentRoleRecovery.WindowBaseline
        var sourceRenamedBeforeMove = false
        do {
            guard
                agentRuntimeCatalog?.hostID == id.hostID,
                let provider = pluginRegistry?.core(descriptor.pluginID) as? any AgentSessionResuming else { throw AgentWorkflowError("The Agent plugin or Host is unavailable.") }
            command = try await provider.commandForResume(descriptor)
            let orbiters = try? await OrbiterStore(paths: paths, hostID: id.hostID).load()
            isBot = orbiters?.agents.first(where: { $0.agentID == id })?.bot != nil
            let panes = try await tmuxService.readWorkspacePanes()
            guard
                let current = panes.first(where: { $0.workspaceIdentity?.paneID == id.paneID }), let source = current.workspaceIdentity,
                let placement = orbieSessionPlacement else { throw AgentWorkflowError("The original terminal is unavailable. Refresh and try again.") }
            effectiveBaseline = baseline ?? .init(
                windowID: source.windowID,
                windowName: current.windowName,
                renameRevision: windowRenameRevisions[source.windowID]
            )
            _ = try await tmuxService.stoppedRoleSnapshot(current)
            _ = try await placement.associate(source, anchor: orbieSessionAnchor) { [self] in
                _ = try await tmuxService.stoppedRoleSnapshot(current)
                sourceRenamedBeforeMove = windowRenameRevisions[effectiveBaseline.windowID] != effectiveBaseline.renameRevision
            }
            let captured = try await tmuxService.captureWorkspacePane(target: current.paneId, expectedServerID: source.serverID)
            guard source.isSamePane(as: captured.identity) else { throw AgentWorkflowError("The original terminal changed before Resume. Refresh and try again.") }
            pane = captured.info
        } catch { throw AgentRoleRecovery.NotLaunched(reason: error.localizedDescription) }
        guard let identity = pane.workspaceIdentity else { throw AgentWorkflowError("The terminal identity is unavailable.") }
        let movedToNewWindow = identity.windowID != effectiveBaseline.windowID
        let targetRevisionBeforeLaunch = movedToNewWindow
            ? windowRenameRevisions[identity.windowID]
            : effectiveBaseline.renameRevision
        let postMoveBaseline = AgentRoleRecovery.WindowBaseline(
            windowID: identity.windowID,
            windowName: effectiveBaseline.windowName,
            renameRevision: targetRevisionBeforeLaunch
        )
        if movedToNewWindow, !sourceRenamedBeforeMove, pane.windowName == effectiveBaseline.windowName {
            await agentRoleRecovery?.updateInPlaceBaseline(id, intentID: intentID, baseline: postMoveBaseline)
        }
        let promptLaunch = TmuxService.AgentPromptLaunchContext(
            pluginID: descriptor.pluginID,
            mode: .resume(conversationID: descriptor.sessionID),
            directory: descriptor.projectPath
        )
        try await tmuxService.resumeStoppedRole(pane, directory: descriptor.projectPath, command: command, intentID: intentID, promptLaunch: promptLaunch)
        let titleResult = await applyResumedRoleWindowTitle(
            pane: pane,
            identity: identity,
            resolvedTitle: title,
            isBot: isBot,
            baseline: effectiveBaseline,
            sourceRenamedBeforeMove: sourceRenamedBeforeMove,
            targetRevisionBeforeLaunch: targetRevisionBeforeLaunch
        )
        await refreshOrbieSessionPlacement(additional: [id])
        return .init(
            pane: identity,
            title: titleResult.title,
            windowTitleApplied: titleResult.applied,
            previousWindowName: effectiveBaseline.windowName,
            windowBaseline: postMoveBaseline
        )
    }

    private func applyResumedRoleWindowTitle(
        pane: PaneInfo,
        identity: WorkspacePaneIdentity,
        resolvedTitle: String?,
        isBot: Bool,
        baseline: AgentRoleRecovery.WindowBaseline,
        sourceRenamedBeforeMove: Bool,
        targetRevisionBeforeLaunch: UInt64?
    ) async -> (title: String?, applied: Bool) {
        let isManualRenameDetected: @MainActor @Sendable () -> Bool = { [self] in
            if identity.windowID == baseline.windowID {
                return windowRenameRevisions[baseline.windowID] != baseline.renameRevision
            }
            return sourceRenamedBeforeMove || windowRenameRevisions[identity.windowID] != targetRevisionBeforeLaunch
        }
        guard !isManualRenameDetected(), pane.windowName == baseline.windowName else {
            return (nil, true)
        }
        let desiredTitle: String? = if isBot {
            AgentRoleRecovery.normalizedRoleTitle(resolvedTitle)
                ?? AgentRoleRecovery.nonPlaceholderTitle(baseline.windowName)
        } else {
            AgentRoleRecovery.nonPlaceholderTitle(baseline.windowName)
                ?? AgentRoleRecovery.normalizedRoleTitle(resolvedTitle)
        }
        guard let desiredTitle else {
            return (nil, true)
        }
        if baseline.windowName != desiredTitle {
            do {
                let renamed = try await tmuxService.renameWindowIfUnchanged(
                    target: pane.stableWindowId,
                    from: baseline.windowName,
                    to: desiredTitle,
                    expectedWorkspacePane: identity
                ) { start in
                    guard !isManualRenameDetected() else {
                        throw AgentRoleWindowRenameSuperseded()
                    }
                    try start()
                }
                guard renamed, !isManualRenameDetected() else {
                    return (nil, true)
                }
                windowRenameRevisions[identity.windowID] = (targetRevisionBeforeLaunch ?? 0) &+ 1
                windowRenameTitles[identity.windowID] = desiredTitle
            } catch is AgentRoleWindowRenameSuperseded {
                return (nil, true)
            } catch {
                Logger(label: "com.jicezeng.ctrlx.orbie").warning(
                    "Could not restore window title '\(desiredTitle)' for resumed role pane \(pane.paneId): \(error.localizedDescription)"
                )
                guard !isManualRenameDetected() else {
                    return (nil, true)
                }
                // Outcome is unknown (tmux write may have succeeded with lost ack,
                // or failed before reaching tmux). Preserve desiredTitle with
                // applied = false so confirmation checks the live window and either
                // syncs directly or runs guarded compensation without writing stale titles.
                return (desiredTitle, false)
            }
        } else if let trackedTitle = windowRenameTitles[identity.windowID], trackedTitle != desiredTitle {
            windowRenameRevisions[identity.windowID] = (targetRevisionBeforeLaunch ?? 0) &+ 1
            windowRenameTitles[identity.windowID] = desiredTitle
        }
        return (desiredTitle, true)
    }

    package func scheduleResumedRoleTitleSync(_ sync: AgentRoleRecovery.ResumedTitleSync) {
        guard agentRoleRecovery != nil else { return }
        guard roleResumeTitleSyncTasks[sync.intentID] == nil else { return }
        roleResumeTitleSyncTasks[sync.intentID] = Task { @MainActor [weak self] in
            defer { self?.roleResumeTitleSyncTasks[sync.intentID] = nil }
            await self?.performResumedRoleTitleSync(sync)
        }
    }

    private func performResumedRoleTitleSync(_ sync: AgentRoleRecovery.ResumedTitleSync) async {
        let logger = Logger(label: "com.jicezeng.ctrlx.orbie")
        guard AgentTabRenameInput.validTitle(sync.title) else { return }
        var needsWindowRestore = sync.restoreWindowFrom != nil
        let totalAttempts = roleResumeTitleSyncRetryDelays.count + 1
        for attempt in 0..<totalAttempts {
            guard !Task.isCancelled, agentRoleRecovery != nil else { return }
            if attempt > 0 {
                do {
                    try await Task.sleep(for: roleResumeTitleSyncRetryDelays[attempt - 1])
                } catch {
                    return
                }
                guard !Task.isCancelled, agentRoleRecovery != nil else { return }
            }
            guard
                var active = try? await tmuxService.captureWorkspacePane(
                    target: sync.paneID,
                    expectedServerID: sync.workspacePane.serverID
                ) else {
                logger.debug("Skipped post-resume session rename for \(sync.paneID): terminal unavailable.")
                return
            }
            guard
                active.info.isActive,
                active.identity.isSameWindow(as: sync.workspacePane),
                active.identity.isSamePane(as: sync.workspacePane) else {
                logger.debug("Skipped post-resume session rename for \(sync.paneID): tab identity changed.")
                return
            }
            if
                needsWindowRestore,
                let expectedPrevious = sync.restoreWindowFrom {
                needsWindowRestore = false
                let windowID = active.identity.windowID
                let isBaselineStillCurrent: @MainActor @Sendable () -> Bool = { [self] in
                    if let baseline = sync.restoreWindowBaseline {
                        if windowID == baseline.windowID {
                            return windowRenameRevisions[baseline.windowID] == baseline.renameRevision
                        }
                        // Pane moved to a new window before the baseline updated; only
                        // renames on the new window supersede compensation.
                        return windowRenameRevisions[windowID] == nil && windowRenameTitles[windowID] == nil
                    }
                    // After a Host restart, memory-only revisions start empty; any
                    // rename recorded in this process supersedes delayed compensation.
                    return windowRenameRevisions[windowID] == nil && windowRenameTitles[windowID] == nil
                }
                guard isBaselineStillCurrent() else {
                    logger.debug("Skipped post-resume window title compensation for \(sync.paneID): superseded by manual rename.")
                    return
                }
                let revisionBefore = windowRenameRevisions[windowID]
                if active.info.windowName == sync.title {
                    // Window rename already took effect (e.g. ack was lost). Reconcile
                    // tracked title only if no newer manual rename targeted another name.
                    if let trackedTitle = windowRenameTitles[windowID], trackedTitle != sync.title {
                        guard trackedTitle == expectedPrevious else {
                            logger.debug("Skipped post-resume session rename for \(sync.paneID): superseded by newer manual rename.")
                            return
                        }
                        windowRenameRevisions[windowID] = (revisionBefore ?? 0) &+ 1
                        windowRenameTitles[windowID] = sync.title
                    }
                } else {
                    guard
                        active.info.windowName == expectedPrevious,
                        windowRenameTitles[windowID] == nil || windowRenameTitles[windowID] == expectedPrevious else {
                        logger.debug("Skipped post-resume window title compensation for \(sync.paneID): title already changed.")
                        return
                    }
                    do {
                        let renamed = try await tmuxService.renameWindowIfUnchanged(
                            target: active.info.stableWindowId,
                            from: expectedPrevious,
                            to: sync.title,
                            expectedWorkspacePane: active.identity
                        ) { start in
                            guard isBaselineStillCurrent() else {
                                throw AgentRoleWindowRenameSuperseded()
                            }
                            try start()
                        }
                        guard renamed, isBaselineStillCurrent() else {
                            logger.debug("Skipped post-resume window title compensation for \(sync.paneID): superseded by concurrent rename.")
                            return
                        }
                        let compensationRevision = (revisionBefore ?? 0) &+ 1
                        windowRenameRevisions[windowID] = compensationRevision
                        windowRenameTitles[windowID] = sync.title
                        let panes = await tmuxService.refreshAfterTabMove()
                        guard !Task.isCancelled, agentRoleRecovery != nil else { return }
                        if !panes.isEmpty || tmuxService.hasAuthoritativePaneSnapshot {
                            windowManager.updatePaneStates(from: panes)
                        }
                        await connectedViewerManager?.pushSessionStateToAll()
                        guard windowRenameRevisions[windowID] == compensationRevision else {
                            logger.debug("Skipped post-resume session rename for \(sync.paneID): superseded during post-compensation refresh.")
                            return
                        }
                        guard
                            let updated = try? await tmuxService.captureWorkspacePane(
                                target: sync.paneID,
                                expectedServerID: sync.workspacePane.serverID
                            ) else {
                            return
                        }
                        active = updated
                    } catch is AgentRoleWindowRenameSuperseded {
                        return
                    } catch {
                        logger.warning(
                            "Could not restore window title '\(sync.title)' after delayed resume confirmation for \(sync.paneID): \(error.localizedDescription)"
                        )
                        return
                    }
                }
            }
            needsWindowRestore = false
            guard
                active.info.isActive,
                active.identity.isSameWindow(as: sync.workspacePane),
                active.identity.isSamePane(as: sync.workspacePane),
                active.info.windowName == sync.title else {
                logger.debug("Skipped post-resume session rename for \(sync.paneID): tab title or identity changed.")
                return
            }
            let cachedPaneMatches: () -> Bool = { [self] in
                windowManager.paneStates[sync.paneID]?.windowName == sync.title
                    && windowManager.paneStates[sync.paneID]?.isActive == true
                    && windowManager.paneStates[sync.paneID]?.workspaceIdentity?.isSameWindow(as: sync.workspacePane) == true
                    && windowManager.paneStates[sync.paneID]?.workspaceIdentity?.isSamePane(as: sync.workspacePane) == true
            }
            if !cachedPaneMatches() {
                let revisionBeforeRefresh = windowRenameRevisions[active.identity.windowID]
                let panes = await tmuxService.refreshAfterTabMove()
                guard !Task.isCancelled, agentRoleRecovery != nil else { return }
                if !panes.isEmpty || tmuxService.hasAuthoritativePaneSnapshot {
                    windowManager.updatePaneStates(from: panes)
                }
                guard
                    let refreshedActive = try? await tmuxService.captureWorkspacePane(
                        target: sync.paneID,
                        expectedServerID: sync.workspacePane.serverID
                    ) else {
                    logger.debug("Skipped post-resume session rename for \(sync.paneID): terminal unavailable after refresh.")
                    return
                }
                active = refreshedActive
                let latestTrackedTitle = windowRenameTitles[active.identity.windowID]
                guard
                    active.info.isActive,
                    active.identity.isSameWindow(as: sync.workspacePane),
                    active.identity.isSamePane(as: sync.workspacePane),
                    active.info.windowName == sync.title,
                    windowRenameRevisions[active.identity.windowID] == revisionBeforeRefresh,
                    latestTrackedTitle == nil || latestTrackedTitle == sync.title else {
                    logger.debug("Skipped post-resume session rename for \(sync.paneID): tab title or identity changed during refresh.")
                    return
                }
                if !cachedPaneMatches() {
                    if attempt + 1 < totalAttempts {
                        logger.debug("Deferring post-resume session rename for \(sync.paneID): pane cache has not reflected '\(sync.title)' yet.")
                        continue
                    }
                    logger.debug("Skipped post-resume session rename for \(sync.paneID): pane cache remained stale.")
                    return
                }
            }
            let target = AgentSessionControlTarget(
                workspacePane: active.identity,
                pluginID: sync.pluginID,
                runtimeID: sync.runtimeID,
                conversationID: sync.conversationID
            )
            let request = SyncAgentSessionTitle(
                windowId: active.info.stableWindowId,
                expectedTitle: sync.title,
                target: target
            )
            let feedback = await syncAgentSessionTitle(request, expectedWorkspacePane: active.identity)
            switch feedback.outcome {
            case .applied,
                 .sent:
                return
            case .deferred where feedback.canRetry && attempt + 1 < totalAttempts:
                logger.debug("Deferring post-resume session rename for \(sync.paneID) (attempt \(attempt + 1)/\(totalAttempts)): \(feedback.message ?? "")")
                continue
            case .deferred,
                 .unsupported,
                 .notSent,
                 .rejected,
                 .uncertain:
                logger.debug("Stopped post-resume session rename for \(sync.paneID) with outcome \(feedback.outcome.rawValue): \(feedback.message ?? "")")
                return
            }
        }
    }

    /// Only explicit recovery reaches this path. Rebuild a descriptor for the
    /// exact saved conversation; never search by folder, title or recency.
    package func recoverRoleDescriptor(_ id: AgentID, identity: AgentSessionIdentity?, paths: CtrlxPaths) async throws -> AgentResumeDescriptor? {
        guard agentRuntimeCatalog?.hostID == id.hostID else { throw AgentWorkflowError("This Agent belongs to another Host.") }
        let main = try await OrbieStore(paths: paths, hostID: id.hostID).load()
        let orbiters = try await OrbiterStore(paths: paths, hostID: id.hostID).load()
        return try await AgentRoleRecovery.descriptorForSavedRole(id, identity: identity, main: main, orbiters: orbiters) { [weak self] pluginID in
            await self?.pluginRegistry?.core(pluginID) as? any AgentSessionResuming
        }
    }

    private func rolePaneExists(_ id: AgentID) async throws -> Bool {
        guard agentRuntimeCatalog?.hostID == id.hostID else { throw AgentWorkflowError("This Agent belongs to another Host.") }
        let result = try await tmuxService.runTmuxCommand(["list-panes", "-a", "-F", "#{\(WorkspaceTmuxRecovery.paneKey)}"])
        if tmuxService.confirmedNoServer(result) {
            return false
        }
        guard result.isSuccess else { throw AgentWorkflowError("Cannot inspect terminals. Recovery availability is unknown; reconnect and refresh.") }
        return result.stdoutString.split(separator: "\n").contains { UUID(uuidString: String($0)) == id.paneID }
    }

    package func createRoleResume(
        _ creationID: UUID,
        descriptor: AgentResumeDescriptor,
        hostID: UUID,
        title: String?
    ) async throws -> WorkspacePaneIdentity {
        let preparation: RoomLaunchPreparation
        let launch: RoomLaunchPreparation.AgentLaunch
        #if os(macOS)
            let vaultLaunch: TmuxService.PreparedVaultLaunch
        #endif
        do {
            guard let provider = pluginRegistry?.core(descriptor.pluginID) as? any AgentSessionResuming else { throw AgentWorkflowError("The Agent plugin is unavailable.") }
            let command = try await provider.commandForResume(descriptor)
            preparation = RoomLaunchPreparation(workingDirectory: descriptor.projectPath, fork: command)
            #if os(macOS)
                let preparedVault = try await tmuxService.prepareVaultLaunch(preparation)
                guard let prepared = preparedVault.agentLaunch else {
                    preparedVault.cleanup()
                    throw AgentWorkflowError("The Agent did not provide a resume command.")
                }
                vaultLaunch = preparedVault
                launch = prepared
            #else
                guard let prepared = try tmuxService.agentLaunch(preparation) else { throw AgentWorkflowError("The Agent did not provide a resume command.") }
                launch = prepared
            #endif
        } catch { throw AgentRoleRecovery.NotLaunched(reason: error.localizedDescription) }
        guard let placement = orbieSessionPlacement else {
            #if os(macOS)
                vaultLaunch.cleanup()
            #endif
            throw AgentRoleRecovery.NotLaunched(reason: "The Orbie room is unavailable.")
        }
        let windowTitle = AgentRoleRecovery.normalizedRoleTitle(title) ?? "Resume"
        let promptLaunch = TmuxService.AgentPromptLaunchContext(
            pluginID: descriptor.pluginID,
            mode: .resume(conversationID: descriptor.sessionID),
            directory: descriptor.projectPath
        )
        let identity: WorkspacePaneIdentity
        do {
            identity = try await placement.launch(anchor: orbieSessionAnchor) { [self] session in
                if let session {
                    let paneID = try await tmuxService.newWindow(
                        sessionName: session.name, workingDirectory: descriptor.projectPath,
                        windowName: windowTitle, titleOrigin: .explicitManual,
                        runCommand: launch.command, launchPayload: launch.payload,
                        expectedWorkspacePane: session.identity, creationID: creationID,
                        promptLaunch: promptLaunch
                    )
                    return .init(paneID: paneID, scope: .init(hostID: hostID, serverID: session.identity.serverID), pluginID: descriptor.pluginID)
                }
                let created = try await tmuxService.createSession(
                    baseName: "Orbie", width: 120, height: 40, workingDirectory: descriptor.projectPath,
                    runCommand: launch.command, launchPayload: launch.payload, firstWindowName: windowTitle,
                    firstWindowTitleOrigin: .explicitManual,
                    creationID: creationID, sessionOptions: placement.sessionOptions,
                    promptLaunch: promptLaunch
                )
                return .init(paneID: created.paneId, scope: .init(hostID: hostID, serverID: created.serverID), pluginID: descriptor.pluginID)
            }
            #if os(macOS)
                try await vaultLaunch.awaitReady()
            #endif
        } catch let error as OrbieSessionPlacement.NotStarted {
            #if os(macOS)
                vaultLaunch.cleanup()
            #endif
            throw AgentRoleRecovery.NotLaunched(reason: error.reason)
        } catch {
            #if os(macOS)
                vaultLaunch.cleanup()
            #endif
            throw error
        }
        await refreshOrbieSessionPlacement(additional: [.init(hostID: hostID, paneID: identity.paneID)])
        let panes = await tmuxService.refreshAfterTabMove()
        if !panes.isEmpty || tmuxService.hasAuthoritativePaneSnapshot {
            windowManager.updatePaneStates(from: panes)
        }
        let shortcutDefaults = resumedAgentModelShortcuts(
            descriptor: descriptor,
            prepared: preparation
        )
        agentModelPreferences.initialize(.init(pane: identity, defaults: shortcutDefaults), hostID: "local")
        return identity
    }
}

private struct AgentRoleWindowRenameSuperseded: Error { }
