import CtrlxServerCore
import CtrlxServerWorkflows
import CodexPluginCore
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

extension AppCoordinator {
    package func checkAgentMessageOccupancy(_ id: AgentID) async throws {
        if try await agentMessages?.store.pending().contains(where: { $0.agentID == id }) == true {
            throw AgentWorkflowError("This Agent has an unfinished ordinary message. Check its terminal before starting a Workflow.")
        }
    }

    /// Set up input and replies before opening the optional workflow ledger.
    package func setupAgentInteraction(hostID: UUID, paths: CtrlxPaths, gate: AgentWorkflowInputGate) async throws {
        let directory = paths.stateRoot.appendingPathComponent("AgentInteraction")
        agentChatIndex = AgentChatIndex(directory: directory.appendingPathComponent("ChatHistory"))
        let catalog = AgentRuntimeCatalog(hostID: hostID, bridgeFile: directory.appendingPathComponent("bridges.json")) { [weak self] previous in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await scanWorkflowInstances(previous: previous, hostID: hostID)
        }
        agentRuntimeCatalog = catalog
        try await catalog.loadBridges()
        tmuxService.workflowInputGate = gate
        controlClientManager.workflowInputGate = gate
        let prompts = AgentPromptMonitor(hostID: hostID, gate: gate, provider: { [weak self] id in
            self?.pluginRegistry?.core(id) as? any AgentPromptProviding
        }, capture: { [weak self] paneID in
            guard let self else { throw CancellationError() }
            return try await captureAgentPrompt(paneID: paneID)
        }, validate: { [weak self] _ in
            guard let self, tmuxService.workflowInputGate === gate else { throw CancellationError() }
        }, authorizeHookReview: { [weak self] binding in
            guard let self else { return nil }
            return await authorizeCodexStartupHookReview(binding)
        }, send: { [weak self] action, snapshot, claim, authorization, checkWrite in
            guard let self else { throw CancellationError() }
            try await action.send(snapshot, tmuxService: tmuxService, gate: gate, claim: claim, authorization: authorization, checkWrite: checkWrite)
        }, onFailure: { error in
            Logger(label: "com.ctrlx.agent-prompts").notice("Automatic prompt handling stopped: \(error.localizedDescription)")
        })
        agentPromptMonitor = prompts
        tmuxService.preparePromptFolderTrust = { [weak self] context, workspace, paneID in
            guard
                let self,
                OrbieResumeFolderTrust.supportedPluginIDs.contains(context.pluginID),
                pluginRegistry?.core(context.pluginID) is any AgentStartupFolderTrustProviding else { return nil }
            let orbieStore = OrbieStore(paths: paths, hostID: hostID)
            let savedOrbie = try? await orbieStore.load()
            if let recovery = context.workspaceRecovery {
                let isOrbieTarget = OrbieResumeFolderTrust.isOrbieWorkspaceRecoveryTarget(
                    workspace: workspace,
                    directory: context.directory,
                    paths: paths,
                    liveRecord: orbie?.record,
                    savedRecord: savedOrbie
                )
                if isOrbieTarget {
                    do {
                        return try await OrbieResumeFolderTrust.prepareWorkspaceRecoveryOrbie(
                            workspace: workspace,
                            runtimeID: paneID,
                            directory: context.directory,
                            descriptor: recovery.descriptor,
                            record: recovery.record,
                            sessionOrbieHostID: recovery.sessionOrbieHostID,
                            hostID: hostID,
                            store: orbieStore,
                            currentRecord: { [weak self] in
                                guard let self, tmuxService.workflowInputGate === gate else { return nil }
                                return orbie?.record
                            },
                            checkLaunchOption: { [weak self] in
                                guard let self else { return false }
                                guard let state = try? await tmuxService.workspaceAgentPane(paneID) else { return false }
                                return state.identity == workspace.paneID && state.launchID == recovery.record.id
                            }
                        )
                    } catch {
                        Logger(label: "com.ctrlx.agent-prompts").notice("Orbie workspace recovery folder trust requires manual confirmation: \(error.localizedDescription)")
                        return nil
                    }
                }
                return await OrbieResumeFolderTrust.prepareLaunch(
                    pluginID: context.pluginID,
                    mode: context.mode,
                    directory: context.directory,
                    workspace: workspace,
                    paneID: paneID,
                    lease: context.trustLease
                )
            }
            if
                OrbieResumeFolderTrust.isOrbiePane(
                    workspace: workspace,
                    directory: context.directory,
                    paths: paths,
                    liveRecord: orbie?.record,
                    savedRecord: savedOrbie
                ) {
                guard AgentFolderTrustPath.matches(context.directory, paths.orbieDirectory.path) else { return nil }
                if case let .resume(conversationID) = context.mode {
                    guard
                        let saved = savedOrbie,
                        saved.enabled,
                        saved.hostID == hostID,
                        let creation = saved.creation,
                        creation.pluginID == context.pluginID,
                        AgentFolderTrustPath.matches(creation.directory, paths.orbieDirectory.path),
                        saved.binding == nil || saved.binding?.conversationID.isEmpty == true || saved.binding?.conversationID == conversationID else { return nil }
                }
                guard let pinnedFolders = await OrbieResumeFolderTrust.pinOrbieFolders(in: paths) else { return nil }
                @Dependency(RoomDirectoryClient.self) var directories
                let identify = directories.folderTrustIdentity
                return .init(
                    original: nil,
                    mode: context.mode,
                    lease: context.trustLease,
                    authorize: { process in
                        guard
                            process.pluginID == context.pluginID,
                            process.paneID == paneID,
                            process.workspacePane.isSamePane(as: workspace),
                            context.trustLease?.isValid != false else { return false }
                        for (path, identity) in pinnedFolders {
                            guard await identify(path) == identity else { return false }
                        }
                        if case .resume = context.mode {
                            guard
                                let latest = try? await orbieStore.load(),
                                latest.enabled,
                                latest.creation == savedOrbie?.creation else { return false }
                        }
                        return true
                    },
                    checkWrite: { _ in
                        try OrbieResumeFolderTrust.verifyPinnedFolders(pinnedFolders)
                    }
                )
            }
            return await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: context.pluginID,
                mode: context.mode,
                directory: context.directory,
                workspace: workspace,
                paneID: paneID,
                lease: context.trustLease
            )
        }
        tmuxService.onAgentPromptLaunch = { [weak prompts] workspace, directory, claim, previousRuntime, pluginID, folderTrust in
            prompts?.start(workspace: workspace, directory: directory, claim: claim, previousRuntime: previousRuntime, pluginID: pluginID, folderTrust: folderTrust)
        }
        let writer = AgentInputWriter(gate: gate, inspect: { [weak self] instance in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await inspectWorkflowInput(instance)
        }, inspectChatFollowUp: { [weak self] instance in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            let live = try await inspectWorkflowInstance(instance)
            guard canOfferChatFollowUp(live) else { throw AgentWorkflowError("The Agent can no longer take a follow-up. Refresh its chat.") }
            return try await inspectWorkflowReadiness(live, chatFollowUp: true)
        }, inspectNativeChat: { [weak self] instance in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await inspectChatInput(inspectWorkflowInstance(instance))
        }, submitNativeChat: { instance, id, file, beforeWrite in
            @Dependency(CodexNativeChatClient.self) var native
            @Dependency(AgentSessionIdentityClient.self) var identities
            let receipt = try await native.submit(instance, id, file) { launch in
                guard identities.runtimeID(String(instance.processID)) == instance.processRuntimeID else {
                    throw AgentWorkflowInputNotWritten(reason: "The Codex process changed. Nothing was sent.")
                }
                try beforeWrite(launch)
            }
            switch receipt.state {
            case .accepted: break
            case .notSent: throw AgentWorkflowInputNotWritten(reason: receipt.issue ?? "Codex rejected this message. Nothing was sent.")
            case .uncertain: throw AgentWorkflowError(receipt.issue ?? "Codex did not confirm this message. Check its conversation before sending again.")
            }
        }, submit: { [weak self] instance, file, images, beforeWrite, imagesReady in
            guard let self, let provider = pluginRegistry?.core(instance.pluginID) as? any AgentWorkflowProviding else {
                throw AgentWorkflowError("The Agent plugin is unavailable.")
            }
            try await tmuxService.submitWorkflowInput(instance, file: file, images: images, composer: provider.workflowComposer, requireIdleFooter: true, imagesReady: imagesReady) { launch in
                @Dependency(AgentSessionIdentityClient.self) var identities
                guard identities.runtimeID(String(instance.processID)) == instance.processRuntimeID else {
                    throw AgentWorkflowError("The Agent process exited before submission. Nothing was sent.")
                }
                try beforeWrite(launch)
            }
        }, submitChatFollowUp: { [weak self] instance, file, images, beforeWrite, imagesReady in
            guard let self, let provider = pluginRegistry?.core(instance.pluginID) as? any AgentWorkflowProviding else {
                throw AgentWorkflowError("The Agent plugin is unavailable.")
            }
            try await tmuxService.submitWorkflowInput(instance, file: file, images: images, composer: provider.workflowComposer, requireIdleFooter: false, imagesReady: imagesReady) { launch in
                @Dependency(AgentSessionIdentityClient.self) var identities
                guard identities.runtimeID(String(instance.processID)) == instance.processRuntimeID else {
                    throw AgentWorkflowError("The Agent process exited before submission. Nothing was sent.")
                }
                try beforeWrite(launch)
            }
        })
        let messageStore = AgentMessageStore(directory: directory.appendingPathComponent("messages"))
        let automaticResume = AgentMessageAutoResume(
            file: paths.orbieStateRoot.appendingPathComponent("automatic-resume.json"), store: messageStore,
            orbiePaths: paths,
            eligible: { [weak self] message in
                guard let self else { return false }
                return try await ownsAutomaticResumeMessage(message, paths: paths)
            },
            verifyLegacyProcess: { [weak self] original in
                guard let self else { throw CancellationError() }
                let claim = gate.claim(paneID: original.paneID)
                let live = try await inspectWorkflowInstance(original, verifyNativeWriter: true)
                try gate.validate(claim)
                return live.matchesBinding(original) && live.workingDirectory == original.workingDirectory
            },
            restart: { [weak self] message, retryID, resumed in
                guard let self else { throw CancellationError() }
                try await automaticallyResumeAgent(message, retryID: retryID, paths: paths, gate: gate, resumed: resumed)
            },
            onFailure: { Logger(label: "com.jicezeng.ctrlx.agent-auto-resume").error("\($0)") }
        )
        await automaticResume.prepareStartupFolderTrust(orbie: OrbieStore(paths: paths, hostID: hostID))
        agentMessageAutoResume = automaticResume
        let automaticRetry = AgentMessageAutoRetry(
            store: messageStore,
            gate: gate,
            retryConfiguration: { [settings = self.settings] in
                await MainActor.run { settings.workflowRetryConfiguration }
            },
            resolveOwner: { [weak self] message, pendingRetryID in
                guard let self else { return nil }
                return try await resolveAutomaticRetryOwner(
                    message,
                    allowingPendingRetryID: pendingRetryID,
                    paths: paths,
                    store: messageStore
                )
            },
            checkAvailability: { [weak self] agentID, ignoringRetryID in
                guard let self else { throw CancellationError() }
                if let issue = try await agentMessages?.availability(agentID, ignoring: ignoringRetryID) {
                    throw AgentWorkflowError(issue)
                }
            },
            skipFeedback: { [weak self] message, claim, validate in
                guard let self else { return false }
                return try await skipFeedbackBeforeAutoResumeIfPresent(
                    instance: message.instance,
                    gate: gate,
                    claim: claim,
                    checkingWorkflowAgent: message.agentID,
                    validateOwnership: validate
                )
            },
            resend: { [weak self] message, owner, retryID, claim, validate in
                guard let self else { throw CancellationError() }
                try await resendAutomaticRetryMessage(
                    message,
                    owner: owner,
                    retryID: retryID,
                    claim: claim,
                    gate: gate,
                    validate: validate
                )
            },
            onFailure: { Logger(label: "com.jicezeng.ctrlx.agent-auto-retry").error("\($0)") }
        )
        agentMessageAutoRetry = automaticRetry
        let messages = AgentMessageService(
            store: messageStore,
            catalog: catalog,
            writer: writer,
            temporaryDirectory: directory.appendingPathComponent("input"),
            inspect: { [weak self] instance in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await inspectWorkflowInstance(instance, verifyNativeWriter: true)
            },
            occupied: { [weak self, gate] agentID in
                // R11-a: Include both local Workflow runs and Participant delegated reservations held by the input gate.
                if gate.isWorkflowReserved(agentID) {
                    return "This Agent is participating in a Workflow. Open Workflows or use its terminal to take over."
                }
                guard let store = await self?.agentWorkflowStore else { return nil }
                let occupied = try await store.snapshot().runs.contains {
                    !$0.status.isTerminal && $0.instances.contains { $0.agentID == agentID }
                }
                return occupied ? "This Agent is participating in a Workflow. Open Workflows or use its terminal to take over." : nil
            },
            provider: { [weak self] pluginID in
                await self?.pluginRegistry?.core(pluginID) as? any AgentWorkflowProviding
            },
            synchronizeEvents: { [weak self] in
                guard let self else { throw CancellationError() }
                try await synchronizeAgentIngress()
            },
            onCompleted: { [weak self] message in
                let isPreRestart = await self?.agentMessages?.isPreRestartMessage(message.id) ?? false
                let failureClaim = await self?.agentMessages?.failureInputClaim(for: message.id)
                guard !isPreRestart else { return }
                await automaticResume.completed(message)
                let latest = (try? await messageStore.message(message.id)) ?? message
                if latest.recovery == nil, !latest.authenticationFailed {
                    await automaticRetry.completed(latest, inputClaim: failureClaim)
                }
            },
            onCancelRecovery: { id in
                await automaticRetry.cancel(id)
            },
            onHumanTakeover: { [weak self] paneID, serverID in
                await self?.recordHumanTakeoverIfProvisioned(paneID: paneID, serverID: serverID)
            },
            onFailure: { Logger(label: "com.jicezeng.ctrlx.agent-messages").error("\($0)") }
        )
        agentMessages = messages
    }

    package func activateAgentInteraction(hostID: UUID, paths: CtrlxPaths, messages: AgentMessageService) async throws {
        try await messages.start()
        setupAgentRoleRecovery(hostID: hostID, paths: paths)
        setupOrbie(hostID: hostID, paths: paths, interaction: messages)
        setupOrbiters(hostID: hostID, paths: paths, interaction: messages)
        guard let orbiters else { throw AgentWorkflowError("Orbiters could not start.") }
        let management = OrbieManagementService(orbiters: orbiters, interaction: messages, workflows: { [weak self] in self?.agentWorkflowService }, schedules: { [weak self] in self?.agentScheduleService }, engines: { [weak self] query in
            await self?.orbieEnginesPayload(query) ?? .array([])
        }, validateLaunchModel: { [weak self] pluginID, providerID, workingDirectory, selection in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await validateOrbieLaunchModel(
                pluginID: pluginID,
                providerID: providerID,
                workingDirectory: workingDirectory,
                selection: selection
            )
        }, open: { [weak self] id in
            guard let self else { throw CancellationError() }
            let pane = try await resolveOrbiterPane(id)
            guard let identity = pane.workspaceIdentity else { throw AgentWorkflowError("The Agent terminal is unavailable.") }
            try await tmuxService.selectPane(pane.paneId, expectedWorkspacePane: identity)
            revealLocalPane(pane.paneId)
        })
        orbieQueries = OrbieQueryService(orbie: OrbieStore(paths: paths, hostID: hostID), orbiters: OrbiterStore(paths: paths, hostID: hostID), interaction: messages, workflows: { [weak self] in
            try await self?.agentWorkflowService?.snapshot()
        }, inspect: { [weak self] instance in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await inspectWorkflowInstance(instance, verifyNativeWriter: true)
        }, tabPanes: { [weak self] in
            await self?.windowManager.paneStates ?? [:]
        }, tabModels: { [weak self] in
            await MainActor.run {
                guard let catalogs = self?.agentModelCatalogs else { return [:] }
                var result: [String: OrbieCachedTabModel] = [:]
                for (paneID, cache) in catalogs {
                    guard
                        let pluginID = cache.pluginID,
                        let conversationID = cache.conversationID, !conversationID.isEmpty,
                        let selection = cache.selection else {
                        continue
                    }
                    result[paneID] = OrbieCachedTabModel(
                        pluginID: pluginID,
                        runtimeID: cache.runtimeID,
                        conversationID: conversationID,
                        selection: selection
                    )
                }
                return result
            }
        }, tabHistory: { [weak self] instance, before in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await agentChatMessages(instance, request: .init(before: before), appendPendingReceipts: false)
        }, manage: { request, caller in
            try await management.handle(request, caller: caller)
        })
        await orbie?.refresh(inspect: false)
        await orbiters.loadAssociations()
        await configureLocalOrbieDrafts(orbiters: orbiters)
        if let archive = try await agentWorkflowService?.snapshot() {
            try await messages.store.reconcileWorkflowResults(archive, recovering: true)
        }
        orbieDelegationTask?.cancel()
        orbieDelegationTask = Task { [weak self] in
            for await _ in await messages.store.changes() {
                guard !Task.isCancelled, let self, let orbie = self.orbie else { return }
                do {
                    await self.publishBotOutcomes()
                    try await orbie.reconcileDelegations { notice, paneID in
                        await self.deliverNotification(notice, paneID: paneID)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    Logger(label: "com.jicezeng.ctrlx.agent-messages").error("Could not reconcile delegated receipts: \(error.localizedDescription)")
                }
            }
        }
        await refreshOrbieSessionPlacement()
        await setupFeishu(hostID: hostID, paths: paths)
        orbiterScheduleTask?.cancel()
        orbiterScheduleTask = Task { [weak self, weak orbiters] in
            while !Task.isCancelled, orbiters != nil {
                await self?.publishBotOutcomes()
                await orbiters?.runDueBots()
                // Launch failures have no message-store event to wake the observer.
                await self?.publishBotOutcomes()
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    private func publishBotOutcomes() async {
        do {
            for outcome in try await orbiters?.consumeBotOutcomes() ?? [] {
                if outcome.quiet, let message = outcome.message {
                    let instance = message.instance
                    let handled = MarkHandled(expectedInstance: instance, expectedCompletion: message.completionTurn)
                    if windowManager.markRoomHandled(paneId: instance.paneID, completion: handled) {
                        await connectedViewerManager?.pushSessionStateToAll()
                        await broadcastBadgeDecreaseIfNeeded()
                    }
                } else {
                    let notice = AgentNotificationPresentation(title: outcome.title, body: outcome.failure ?? "Scheduled check complete. Open the conversation to read the result.", paneState: nil, agentID: outcome.message?.agentID, eventType: "orbie.scheduled", orbiter: outcome.target)
                    await deliverNotification(notice, paneID: outcome.message?.instance.paneID)
                }
            }
        } catch is CancellationError { return }
        catch { Logger(label: "com.jicezeng.ctrlx.agent-messages").error("Failed to reconcile scheduled reply: \(error.localizedDescription)") }
    }

    package func resolveOrbiterPane(_ id: String) async throws -> PaneState {
        guard let orbiters else { throw AgentWorkflowError("Orbiters are still starting on this Mac.") }
        windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
        let task = try await orbiters.recordForNavigation(id)
        guard
            let identity = task.binding?.workspacePane ?? task.pane,
            let pane = windowManager.paneStates.values.first(where: { $0.workspaceIdentity?.isSamePane(as: identity) == true }) else {
            throw AgentWorkflowError("This Orbiter’s original terminal is unavailable. Open its saved details and use the Resume or Use Shell controls. No message was resent.")
        }
        return pane
    }
}
