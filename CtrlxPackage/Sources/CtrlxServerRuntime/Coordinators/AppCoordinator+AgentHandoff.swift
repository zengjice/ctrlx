import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

private let handoffLogger = Logger(label: "com.jicezeng.ctrlx.agent-handoff")

extension AppCoordinator {
    package func setupAgentHandoff(paths: CtrlxPaths) async {
        await stopAgentHandoff()
        let store = AgentHandoffStore(directory: paths.stateRoot.appendingPathComponent("AgentHandoff"))
        let service = AgentHandoffService(
            store: store,
            inspectSource: { [weak self] source, expectedWorkspacePane, expectedRuntimeID in
                guard let self else { throw AgentForkError("Host is shutting down.") }
                return try await self.inspectHandoffSource(
                    source,
                    expectedWorkspacePane: expectedWorkspacePane,
                    expectedRuntimeID: expectedRuntimeID
                )
            },
            targetPlugins: { [weak self] in
                guard let self else { return [] }
                return await self.handoffTargetPlugins()
            },
            launchTarget: { [weak self] source, windowName, prepared, targetPluginID, targetProviderID in
                guard let self else { throw AgentForkError("Host is shutting down.") }
                return try await self.launchHandoffTarget(
                    source: source,
                    windowName: windowName,
                    titleOrigin: .automaticFollowing,
                    prepared: prepared,
                    targetPluginID: targetPluginID,
                    targetProviderID: targetProviderID,
                    trustLease: nil
                )
            },
            launchTargetWithLease: { [weak self] source, windowName, prepared, targetPluginID, targetProviderID, trustLease in
                guard let self else { throw AgentForkError("Host is shutting down.") }
                return try await self.launchHandoffTarget(
                    source: source,
                    windowName: windowName,
                    titleOrigin: .automaticFollowing,
                    prepared: prepared,
                    targetPluginID: targetPluginID,
                    targetProviderID: targetProviderID,
                    trustLease: trustLease
                )
            },
            launchTargetWithTitleOrigin: { [weak self] source, windowName, titleOrigin, prepared, targetPluginID, targetProviderID, trustLease in
                guard let self else { throw AgentForkError("Host is shutting down.") }
                return try await self.launchHandoffTarget(
                    source: source,
                    windowName: windowName,
                    titleOrigin: titleOrigin,
                    prepared: prepared,
                    targetPluginID: targetPluginID,
                    targetProviderID: targetProviderID,
                    trustLease: trustLease
                )
            },
            paneExists: { [weak self] paneID, expectedWorkspacePane in
                guard let self, let expectedWorkspacePane else { return false }
                let panes = await self.tmuxService.refreshPanes()
                self.windowManager.updatePaneStates(from: panes)
                guard
                    let pane = panes.first(where: { $0.paneId == paneID }),
                    let current = pane.workspaceIdentity else {
                    return false
                }
                return expectedWorkspacePane.isSamePane(as: current)
            },
            discoverTarget: { [weak self] paneID, expectedWorkspacePane, targetPluginID in
                guard let self else { throw AgentForkError("Host is shutting down.") }
                return try await self.discoverHandoffTarget(
                    paneID: paneID,
                    expectedWorkspacePane: expectedWorkspacePane,
                    targetPluginID: targetPluginID
                )
            },
            sendMessage: { [weak self] message, validate in
                guard let messages = await self?.agentMessages else {
                    throw AgentForkError("Agent messaging is unavailable on this Host.")
                }
                try await messages.send(message, validate: validate)
                return try await messages.store.message(message.id)
            },
            lookupMessage: { [weak self] id in
                guard let messages = await self?.agentMessages else { return nil }
                return try await messages.store.message(id)
            },
            authorizeReader: { [weak self] record, peer in
                guard let self else { return false }
                return await self.authorizeHandoffContextReader(record: record, peer: peer)
            },
            isMessagingReady: { [weak self] in
                self?.agentMessages != nil && self?.agentRuntimeCatalog != nil
            },
            readContext: { [weak self] instance, allowsUnrecordedConversation in
                guard let self else { throw CancellationError() }
                return try await self.handoffContextUsage(instance, allowsUnrecordedConversation: allowsUnrecordedConversation)
            }
        )
        agentHandoffService = service

        do {
            try await service.start()
            await publishHandoffPresentation(store: store)
        } catch {
            handoffLogger.error("Could not initialize Agent handoff storage: \(error)")
        }

        agentHandoffPresentationTask = Task { @MainActor [weak self] in
            for await _ in await store.changes() {
                guard !Task.isCancelled, let self else { return }
                await self.publishHandoffPresentation(store: store)
            }
        }

        if let messages = agentMessages {
            agentHandoffMessageObserverTask = Task { @MainActor [weak self] in
                for await _ in await messages.store.changes() {
                    guard !Task.isCancelled, let self else { return }
                    await self.agentHandoffService?.reconcileMessageStates()
                }
            }
        }
    }

    package func stopAgentHandoff() async {
        agentHandoffPresentationTask?.cancel()
        agentHandoffPresentationTask = nil
        agentHandoffMessageObserverTask?.cancel()
        agentHandoffMessageObserverTask = nil
        _ = windowManager.applyHandoffPresentation([:])
        await agentHandoffService?.shutdown()
        agentHandoffService = nil
    }

    package func retryAgentHandoffDelivery(
        _ request: RetryAgentHandoffDelivery,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil
    ) async throws -> String {
        guard let agentHandoffService else {
            throw AgentForkError("Agent handoff is unavailable on this Host.")
        }
        return try await agentHandoffService.retryDelivery(request, expectedWorkspacePane: expectedWorkspacePane)
    }

    package func handoffRenderedPrompt(handoffID: UUID) async -> String? {
        guard let service = agentHandoffService else { return nil }
        return try? await service.store.record(id: handoffID)?.renderedPrompt
    }

    package func handleHandoffContextRead(_ request: JSONRPCRequest, peer: PluginIngressPeer?) async -> JSONRPCResponse {
        guard let agentHandoffService else {
            return .internalError(id: request.id, "Agent handoff storage is not ready on this Host.")
        }
        return await agentHandoffService.handleContextRead(request, peer: peer)
    }

    // MARK: - Host Integration Helpers

    private func publishHandoffPresentation(store: AgentHandoffStore) async {
        do {
            let statuses = try await store.panePresentations()
            if windowManager.applyHandoffPresentation(statuses) {
                await connectedViewerManager?.pushSessionStateToAll()
            }
        } catch {
            handoffLogger.error("Could not update handoff pane status: \(error)")
        }
    }

    private func inspectHandoffSource(
        _ source: AgentForkSource,
        expectedWorkspacePane: WorkspacePaneIdentity?,
        expectedRuntimeID: String?
    ) async throws -> AgentHandoffService.SourceInspection {
        try? await synchronizeAgentIngress()
        let identity = try await captureAgentForkIdentity(source, runtimeID: expectedRuntimeID)
        if let expectedWorkspacePane, let current = identity.source.workspaceIdentity, !expectedWorkspacePane.isSamePane(as: current) {
            throw AgentForkError("The source pane changed. Reopen Fork for the current Agent.")
        }
        guard let registry = pluginRegistry, let exporter = registry.core(identity.source.pluginID) as? any AgentContextExporting else {
            throw AgentForkError("Context handoff is not available for '\(identity.source.pluginID)'.")
        }
        let displayName = registry.manifest(identity.source.pluginID)?.displayName ?? identity.source.pluginID
        let unavailableReason = await handoffSourceUnavailableReason(for: identity)
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        let invocation = try await processes.invocation(identity.processID, identity.runtimeID)
        return AgentHandoffService.SourceInspection(
            identity: identity,
            exporter: exporter,
            invocation: invocation,
            displayName: displayName,
            unavailableReason: unavailableReason
        )
    }

    private func handoffSourceUnavailableReason(for identity: AgentSessionIdentity) async -> String? {
        guard let pane = windowManager.paneStates[identity.source.paneID] else {
            return "The source Agent pane is no longer available."
        }
        if pane.agentSession?.state.isActiveWorking == true {
            return "Wait for the source Agent to finish its current turn before handing off context."
        }
        if pane.agentSession?.hasPendingQuestions == true || pane.agentSession?.state.openForm != nil {
            return "Answer or dismiss the source Agent's pending question before handing off context."
        }
        if pane.editorSession != nil {
            return "Close the active prompt editor in the source Agent before handing off context."
        }
        if let workspace = identity.source.workspaceIdentity {
            if let store = agentWorkflowStore, let archive = try? await store.snapshot() {
                let inActiveWorkflow = archive.runs.contains { run in
                    !run.status.isTerminal && run.instances.contains { $0.workspacePane.isSamePane(as: workspace) }
                }
                if inActiveWorkflow {
                    return "This Agent is participating in an active Workflow. Pause or finish the Workflow before handing off."
                }
            }
            if let hostID = agentRuntimeCatalog?.hostID, let messages = agentMessages {
                let agentID = AgentID(hostID: hostID, paneID: workspace.paneID)
                if let issue = try? await messages.availability(agentID) {
                    return issue
                }
            }
        }
        return nil
    }

    private func handoffContextUsage(_ instance: AgentWorkflowInstance, allowsUnrecordedConversation: Bool) async throws -> AgentContextUsage? {
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        let context = try await processes.modelContext(String(instance.processID), instance.processRuntimeID, instance.workingDirectory, nil)
        let snapshot = try? await handleAgentModels(
            .init(workspacePane: instance.workspacePane), paneID: instance.paneID,
            expectedConversationID: instance.conversationID.isEmpty ? nil : instance.conversationID
        )
        try Task.checkCancellation()
        var native: AgentContextUsage?
        var estimatedUsed = 0
        if !instance.conversationID.isEmpty {
            guard
                let pane = windowManager.paneStates[instance.paneID], let source = AgentForkSource(pane: pane),
                source.sessionID == instance.conversationID, source.pluginID == instance.pluginID else {
                throw AgentForkError("The target conversation changed while reading its context budget.")
            }
            let identity = try await captureAgentForkIdentity(source, runtimeID: instance.processRuntimeID)
            guard
                identity.processID == String(instance.processID),
                let exporter = pluginRegistry?.core(instance.pluginID) as? any AgentContextExporting else {
                throw AgentForkError("The target context cannot be verified.")
            }
            let exported = try await AgentHandoffService.targetHistory(pluginID: instance.pluginID, allowsUnrecordedConversation: allowsUnrecordedConversation) {
                try await exporter.exportHandoffHistory(sessionID: source.sessionID, projectPath: source.workingDirectory, invocation: context.invocation)
            }
            let after = try await captureAgentForkIdentity(source, runtimeID: instance.processRuntimeID)
            guard after.processID == identity.processID else { throw AgentForkError("The target Agent changed.") }
            native = exported?.contextUsage
            estimatedUsed = (exported?.items ?? []).reduce(0) { total, item in
                let bytes = item.text.utf8.count
                return total > Int.max - bytes ? Int.max : total + bytes
            }
        }
        let selection = snapshot?.runtimeID == instance.processRuntimeID ? snapshot?.selection?.model : nil
        let sameModel = selection == nil || native?.model == nil || selection == native?.model
        let model = selection ?? native?.model
        let catalogWindow = snapshot?.models.first(where: { $0.id == model })?.contextWindowTokens
        let configuredWindow = instance.pluginID == "claude-code" ? context.environment["CLAUDE_CODE_MAX_CONTEXT_TOKENS"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } : nil
        let window = [catalogWindow, configuredWindow, sameModel ? native?.windowTokens : nil].compactMap { $0 }.min()
        let used = sameModel ? native?.usedTokens : nil
        return AgentContextUsage(model: model, windowTokens: window, usedTokens: used ?? estimatedUsed, usedTokensEstimated: used == nil || native?.usedTokensEstimated == true)
    }

    private func handoffTargetPlugins() async -> [AgentHandoffService.TargetPluginInfo] {
        guard let registry = pluginRegistry else { return [] }
        var infos: [AgentHandoffService.TargetPluginInfo] = []
        for pluginID in AgentHandoffService.supportedPluginOrder {
            let core = registry.core(pluginID)
            let displayName = registry.manifest(pluginID)?.displayName ?? Self.fallbackDisplayName(for: pluginID)
            let presentation = agentProviderPresentation(id: pluginID)
            let providers: [AgentProviderOption]
            if !presentation.options.isEmpty {
                providers = presentation.options
            } else if let selecting = core as? any AgentProviderSelecting {
                providers = await selecting.providerOptions()
            } else {
                providers = []
            }
            let defaultProviderID = presentation.defaultProviderID
            infos.append(AgentHandoffService.TargetPluginInfo(
                pluginID: pluginID,
                displayName: displayName,
                core: core,
                providers: providers,
                defaultProviderID: defaultProviderID
            ))
        }
        return infos
    }

    package func launchHandoffTarget(
        source: AgentForkSource,
        windowName: String,
        titleOrigin: TmuxWindowTitleOrigin,
        prepared: RoomLaunchPreparation,
        targetPluginID: String,
        targetProviderID: String?,
        trustLease: AgentPromptFolderTrustLease?
    ) async throws -> AgentHandoffService.LaunchedTarget {
        let shortcutDefaults = newAgentModelShortcuts(
            pluginID: targetPluginID,
            providerID: targetProviderID,
            workingDirectory: prepared.workingDirectory,
            prepared: prepared
        )
        #if os(macOS)
            let vaultLaunch = try await tmuxService.prepareVaultLaunch(prepared)
            let agentLaunch = vaultLaunch.agentLaunch
        #else
            let agentLaunch = try tmuxService.agentLaunch(prepared)
        #endif
        let promptLaunch: TmuxService.AgentPromptLaunchContext? = if agentLaunch != nil, let directory = prepared.workingDirectory {
            .init(pluginID: targetPluginID, mode: .fresh, directory: directory, trustLease: trustLease)
        } else {
            nil
        }
        let paneID: String
        let createdSessionName: String
        let createdServerID: String?
        let routedToDirectorySession: Bool
        do {
            if
                let resolvedDir = prepared.workingDirectory,
                TmuxWindowCreation.routesToDistinctDirectory(
                    sessionName: source.sessionName,
                    workingDirectory: resolvedDir,
                    resourceSessionID: nil,
                    tmux: tmuxService
                ) {
                let created = try await tmuxService.createOrReuseDirectoryPane(
                    workingDirectory: resolvedDir,
                    preferredBaseName: nil,
                    width: 120,
                    height: 40,
                    runCommand: agentLaunch?.command,
                    launchPayload: agentLaunch?.payload,
                    firstWindowName: windowName,
                    firstWindowTitleOrigin: titleOrigin,
                    expectedSourcePaneID: source.paneID,
                    expectedSourceIdentity: source.workspaceIdentity,
                    promptLaunch: promptLaunch
                )
                paneID = created.paneId
                createdSessionName = created.sessionName
                createdServerID = created.serverID.isEmpty ? source.workspaceIdentity?.serverID : created.serverID
                routedToDirectorySession = true
            } else {
                paneID = try await tmuxService.newWindow(
                    sessionName: source.sessionName,
                    workingDirectory: prepared.workingDirectory,
                    windowName: windowName,
                    titleOrigin: titleOrigin,
                    runCommand: agentLaunch?.command,
                    launchPayload: agentLaunch?.payload,
                    forceLoginShell: true,
                    expectedWorkspacePane: source.workspaceIdentity,
                    expectedSourcePaneID: source.paneID,
                    promptLaunch: promptLaunch
                )
                createdSessionName = source.sessionName
                createdServerID = source.workspaceIdentity?.serverID
                routedToDirectorySession = false
            }
            #if os(macOS)
                try await vaultLaunch.awaitReady()
            #endif
        } catch {
            #if os(macOS)
                vaultLaunch.cleanup()
            #endif
            throw error
        }
        recordForkCreationReceipt(ForkCreationReceipt(
            paneID: paneID,
            sessionName: createdSessionName,
            serverID: createdServerID,
            routedToDirectorySession: routedToDirectorySession
        ))
        var validCaptured: (info: PaneInfo, identity: WorkspacePaneIdentity)?
        for attempt in 0..<PaneSurfaceRetry.attempts {
            let panes = await tmuxService.refreshPanes()
            windowManager.updatePaneStates(from: panes)
            if let livePane = panes.first(where: { $0.paneId == paneID }) {
                if
                    let createdServerID,
                    let liveServerID = livePane.workspaceIdentity?.serverID,
                    liveServerID != createdServerID {
                    break
                }
                if
                    let captured = try? await tmuxService.captureWorkspacePane(target: paneID, expectedServerID: createdServerID),
                    createdServerID == nil || captured.identity.serverID == createdServerID,
                    captured.info.sessionName == createdSessionName,
                    captured.identity.paneID != source.workspaceIdentity?.paneID {
                    validCaptured = captured
                    break
                }
            }
            if attempt < PaneSurfaceRetry.attempts - 1 {
                try await Task.sleep(for: PaneSurfaceRetry.delay)
            }
        }
        guard let validCaptured else {
            await connectedViewerManager?.pushSessionStateToAll()
            throw AgentForkError("The target terminal changed before handoff context could be verified. Check its tab before retrying.")
        }
        agentModelPreferences.initialize(.init(pane: validCaptured.identity, defaults: shortcutDefaults), hostID: "local")
        await connectedViewerManager?.pushSessionStateToAll()
        return AgentHandoffService.LaunchedTarget(paneID: paneID, workspacePane: validCaptured.identity)
    }

    package func discoverHandoffTarget(
        paneID: String,
        expectedWorkspacePane: WorkspacePaneIdentity?,
        targetPluginID: String
    ) async throws -> AgentHandoffService.TargetDiscovery {
        guard let expectedWorkspacePane else {
            return AgentHandoffService.TargetDiscovery(
                instance: nil,
                issue: "Cannot verify the target Agent's persistent terminal identity."
            )
        }
        guard let catalog = agentRuntimeCatalog else {
            throw AgentForkError("The Agent runtime catalog is unavailable.")
        }
        let entries = try await catalog.snapshotEntries(refresh: true)
        guard
            let entry = entries.first(where: { candidate in
                candidate.instance.paneID == paneID
                    && candidate.instance.pluginID == targetPluginID
                    && expectedWorkspacePane.isSamePane(as: candidate.instance.workspacePane)
            }) else {
            return AgentHandoffService.TargetDiscovery(
                instance: nil,
                issue: "Waiting for the target Agent to start and open its input prompt."
            )
        }
        return AgentHandoffService.TargetDiscovery(
            instance: entry.instance,
            issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
            isStartupSplashSkeleton: entry.isStartupSplashSkeleton
        )
    }

    private func authorizeHandoffContextReader(record: AgentHandoffRecord, peer: PluginIngressPeer) async -> Bool {
        guard let registry = pluginRegistry else { return false }
        @Dependency(AgentSessionIdentityClient.self) var identities

        // Fast path: caller descends directly from the bound target Agent process.
        if
            let paneID = record.targetPaneID,
            let boundPID = record.targetProcessID,
            let boundRuntimeID = record.targetProcessRuntimeID,
            peer.contains(processID: boundPID, runtimeID: boundRuntimeID) {
            guard
                identities.runtimeID(String(boundPID)) == boundRuntimeID,
                let detected = await tmuxService.detectAgentPanesIfAvailable(
                    processNamesByPlugin: registry.processNamesByPlugin,
                    refreshSnapshot: true
                ),
                let process = detected[paneID],
                process.pluginID == record.targetPluginID,
                process.processIDs.contains(String(boundPID)) else {
                return false
            }
            if let boundConversation = record.targetConversationID, !boundConversation.isEmpty {
                if CodexProcessSessionReader.supports(pluginID: record.targetPluginID) {
                    guard await identities.codexOwnsSession(String(boundPID), boundRuntimeID, boundConversation) else {
                        return false
                    }
                } else {
                    guard
                        let state = windowManager.paneStates[paneID],
                        let native = await identities.currentIdentity(in: state, detected: process),
                        native.processID == String(boundPID),
                        native.runtimeID == boundRuntimeID,
                        native.source.sessionID.lowercased() == boundConversation.lowercased() else {
                        return false
                    }
                }
                guard identities.runtimeID(String(boundPID)) == boundRuntimeID else {
                    return false
                }
            }
            return true
        }

        // Resumed-conversation path: target Agent restarted into the exact same accepted conversation.
        guard
            let boundConversation = record.targetConversationID, !boundConversation.isEmpty,
            let catalog = agentRuntimeCatalog,
            let instances = try? await catalog.snapshot(refresh: true),
            let matching = instances.first(where: {
                $0.pluginID == record.targetPluginID
                    && $0.conversationID.lowercased() == boundConversation.lowercased()
                    && peer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID)
            }),
            let live = try? await inspectWorkflowInstance(matching, verifyNativeWriter: true) else {
            return false
        }
        return live.matchesBinding(matching) && live.conversationID.lowercased() == boundConversation.lowercased()
    }

    private static func fallbackDisplayName(for pluginID: String) -> String {
        switch pluginID {
        case "codex": "Codex"
        case "claude-code": "Claude Code"
        case "antigravity": "Antigravity"
        default: pluginID
        }
    }
}
