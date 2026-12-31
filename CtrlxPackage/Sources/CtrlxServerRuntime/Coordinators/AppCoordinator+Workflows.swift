import CtrlxServerCore
import CtrlxServerWorkflows
import CodexPluginCore
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

private let workflowLogger = Logger(label: "com.jicezeng.ctrlx.workflows")

/// Sentinel thrown by `inspectWorkflowCapabilities` when a detected Codex PID
/// belongs to a non-interactive helper subprocess (e.g. `native_chat.py`'s
/// `app-server --listen` or `--help` probe) rather than the interactive TUI.
package struct AgentWorkflowNonInteractiveHelperProcess: Error { }

extension AppCoordinator {
    package func localWorkflowEndpoint() -> AgentWorkflowEndpoint {
        AgentWorkflowEndpoint(
            id: "local", name: "This Mac", connected: { true },
            supported: { true },
            supportsDirectoryGuard: { true },
            supportsRoomWorkflows: { true },
            hostHomeDirectory: { FileManager.default.homeDirectoryForCurrentUser.path }
        ) { [weak self] request in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await handleAgentWorkflowRequest(request)
        }
    }

    package func handleAgentWorkflowRequest(
        _ request: ManageAgentWorkflows,
        operatorName: String = "Host",
        delegatedCaller: DelegatedWorkflowCaller? = nil
    ) async throws -> AgentWorkflowResponse {
        guard let agentWorkflowService else {
            throw AgentWorkflowError(agentWorkflowStartupError ?? "Workflows are still starting on this Mac. Try again shortly.")
        }
        let response = try await agentWorkflowService.handle(
            request,
            operatorName: operatorName,
            delegatedCaller: delegatedCaller
        )
        if case .acknowledgeCompletedNotifications = request.operation {
            await refreshWorkflowPresentation()
        }
        return response
    }

    package func completedAttentionClearPlan() -> CompletedAttentionClearPlan {
        var targets: [CompletedAttentionClearPlan.HostTarget] = []
        if
            let local = CompletedAttentionClearPlan.hostTarget(
                pairID: "local",
                hostName: "This Mac",
                hostID: workspaceRecovery?.hostID,
                panes: Array(windowManager.presentedPaneStates.values),
                completedWorkflows: windowManager.unreadCompletedWorkflows,
                totalCompletedWorkflowCount: windowManager.unreadCompletedWorkflows.count,
                completedWorkflowWatermark: windowManager.unreadCompletedWorkflowWatermark
            ) {
            targets.append(local)
        }
        if let remoteRoomStore {
            let remote = CompletedAttentionClearPlan.remote(
                hosts: settings.pairedHosts,
                paneStates: remoteRoomStore.paneStates,
                catalogs: remoteRoomStore.workspaceCatalogsByHost,
                completedWorkflows: remoteRoomStore.unreadCompletedWorkflowsByHost,
                completedWorkflowCounts: remoteRoomStore.unreadCompletedWorkflowCountByHost,
                completedWorkflowWatermarks: remoteRoomStore.unreadCompletedWorkflowWatermarkByHost
            )
            targets.append(contentsOf: remote.hosts)
        }
        return CompletedAttentionClearPlan(hosts: targets)
    }

    package func clearCompletedAttention() {
        let plan = completedAttentionClearPlan()
        completedAttentionClear.clear(plan: plan) { [weak self] target in
            guard let self else { return [] }
            if target.pairID == "local" {
                return await clearLocalCompletedAttention(target)
            }
            guard let host = settings.pairedHosts.first(where: { $0.id == target.pairID }) else {
                return []
            }
            let client = CompletedAttentionRemoteHostClient.live(
                host: host,
                manager: viewerConnectionManager,
                roomStore: remoteRoomStore
            )
            return await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
        }
    }

    package func clearLocalCompletedAttention(_ target: CompletedAttentionClearPlan.HostTarget) async -> [String] {
        var errors: [String] = []
        if target.hasUnreadCompletedWorkflows {
            if let service = agentWorkflowService {
                if let watermark = target.workflowWatermark {
                    do {
                        _ = try await service.acknowledgeCompletedNotifications(upToSequence: watermark)
                        await refreshWorkflowPresentation()
                    } catch {
                        errors.append("This Mac: \(error.localizedDescription)")
                    }
                } else {
                    for workflowTarget in target.visibleWorkflowTargets {
                        do {
                            try await service.acknowledgeNotification(
                                runID: workflowTarget.runID,
                                eventID: workflowTarget.eventID
                            )
                        } catch {
                            errors.append("This Mac: \(error.localizedDescription)")
                            break
                        }
                    }
                    await refreshWorkflowPresentation()
                }
            } else {
                errors.append(agentWorkflowStartupError ?? "Workflows are still starting on this Mac. Try again shortly.")
            }
        }
        if !target.completedAgentPanes.isEmpty {
            var changedAny = false
            var unverifiedPane = false
            windowManager.batchingDerivedSync {
                for paneTarget in target.completedAgentPanes {
                    guard let currentPane = windowManager.presentedPaneState(for: paneTarget.paneId) else {
                        continue
                    }
                    if
                        let expectedIdentity = paneTarget.workspaceIdentity,
                        currentPane.workspaceIdentity?.isSamePane(as: expectedIdentity) != true {
                        continue
                    }
                    guard paneTarget.isSameCompletionEvent(as: currentPane), currentPane.isCompletedAgentAttention else {
                        continue
                    }
                    let effectiveTarget = CompletedAttentionClearPlan.AgentPaneTarget.make(
                        pane: currentPane,
                        hostID: target.hostID ?? workspaceRecovery?.hostID
                    )
                    guard
                        let command = effectiveTarget.markHandledCommand(
                            supportsConditionalMarkHandled: true,
                            supportsCompletionID: true
                        ) else {
                        unverifiedPane = true
                        continue
                    }
                    if
                        windowManager.markRoomHandled(
                            paneId: paneTarget.paneId,
                            expectedWorkspacePane: paneTarget.workspaceIdentity,
                            completion: command
                        ) {
                        changedAny = true
                    }
                }
            }
            if unverifiedPane {
                errors.append("This Mac: Some completed tabs could not be verified yet. Try again shortly.")
            }
            if changedAny {
                await connectedViewerManager?.pushSessionStateToAll()
                await broadcastBadgeDecreaseIfNeeded()
            }
        }
        return errors
    }

    package func setupAgentWorkflows() async {
        agentWorkflowStartupError = nil
        guard let paths = ctrlxPaths else { return }
        do {
            @Dependency(HostIdentityClient.self) var identity
            @Dependency(DeviceNameClient.self) var deviceName
            let hostID = try await identity.load()
            let gate = AgentWorkflowInputGate()
            try await setupAgentInteraction(hostID: hostID, paths: paths, gate: gate)
            // Legacy Orbie records must retain their original revision until imported.
            let store = AgentWorkflowStore(
                fileURL: paths.stateRoot.appendingPathComponent("Workflows/ledger.json"), hostID: hostID, notificationHostName: deviceName.current(),
                migrateRolesOnLoad: false, inputGate: gate,
                onNotificationPending: { [weak self] in
                    Task { @MainActor [weak self] in await self?.flushWorkflowNotifications() }
                }
            )
            let original = try await store.snapshot()
            try await agentRuntimeCatalog?.seedBridges(original.bridgeEvidence ?? [])
            if let messages = agentMessages {
                try await OrbieInteractionMigration.migrate(orbie: OrbieStore(paths: paths, hostID: hostID), orbiters: OrbiterStore(paths: paths, hostID: hostID), workflows: store, messages: messages.store)
            }
            try await store.migrateRoles(using: original.instancesForNames)
            try await store.recoverAttachmentStorage()
            agentWorkflowStore = store
            let delegatedStore = AgentWorkflowDelegatedStore(
                fileURL: paths.stateRoot.appendingPathComponent("Workflows/delegated.json"),
                hostID: hostID,
                inputGate: gate
            )
            _ = try? await delegatedStore.snapshot()
            agentWorkflowDelegatedStore = delegatedStore
            let remotePeerClient = makeRemoteWorkflowPeerClient()
            let notifications = AgentWorkflowNotificationDelivery(store: store, destinations: { [weak self] in
                await self?.workflowNotificationDestinations() ?? []
            }, send: { [weak self] event, destination in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                try await submitWorkflowNotification(event, destination: destination)
            })
            agentWorkflowNotifications = notifications
            agentWorkflowAgentService = AgentWorkflowAgentService(store: store, delegatedStore: delegatedStore, inspect: { [weak self] instance in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await inspectWorkflowInstance(instance, verifyNativeWriter: true, requireActiveSession: true)
            }, synchronizeEvents: { [weak self] invocationID in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                try await synchronizeWorkflowEvents(invocationID)
            }, refreshInstances: { [weak self] in
                guard let service = await self?.agentWorkflowService else { throw AgentWorkflowError("The Host's workflow service is unavailable.") }
                _ = try await service.refreshInstancesCatalog()
            }, provider: { [weak self] pluginID in
                await self?.pluginRegistry?.core(pluginID) as? any AgentWorkflowProviding
            })
            let delivery = AgentWorkflowTerminalTransport(
                store: store, gate: gate,
                temporaryDirectory: paths.stateRoot.appendingPathComponent("Workflows/input"),
                inspect: { [weak self] instance in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    return try await inspectWorkflowInput(instance)
                },
                inspectForFollowUp: { [weak self] instance in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let live = try await inspectWorkflowInstance(instance)
                    return try await inspectWorkflowReadiness(live, chatFollowUp: true)
                },
                provider: { [weak self] pluginID in
                    await self?.pluginRegistry?.core(pluginID) as? any AgentWorkflowProviding
                },
                agentActivityAt: { [weak self] instance in
                    AgentWorkflowActivitySample.agentActivityAt(
                        for: instance,
                        paneState: self?.windowManager.paneStates[instance.paneID]
                    )
                },
                checkInputOwner: { [weak self] id in try await self?.checkAgentMessageOccupancy(id) },
                loadModels: { [weak self] instance in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    _ = try await inspectWorkflowInstance(instance)
                    return try await handleAgentModels(.init(workspacePane: instance.workspacePane), paneID: instance.paneID)
                },
                configureModel: { [weak self] instance, selection, input in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    _ = try await inspectWorkflowInstance(instance)
                    guard let target = input.target else {
                        throw AgentWorkflowError("The prepared Agent conversation target is missing. Nothing was sent.")
                    }
                    _ = try await handleAgentModels(
                        .init(
                            workspacePane: instance.workspacePane,
                            runtimeID: target.runtimeID,
                            selection: selection,
                            expectedSelection: target.expectedSelection,
                            expectedConversationID: target.conversationID
                        ),
                        paneID: instance.paneID,
                        workflowInput: input,
                        expectedConversationID: target.conversationID
                    )
                },
                submit: { [weak self] instance, file, images, beforeWrite, imagesReady in
                    guard
                        let self,
                        let provider = pluginRegistry?.core(instance.pluginID) as? any AgentWorkflowProviding else {
                        throw AgentWorkflowError("The workflow Agent plugin is unavailable.")
                    }
                    try await tmuxService.submitWorkflowInput(instance, file: file, images: images, composer: provider.workflowComposer, imagesReady: imagesReady) { launch in
                        @Dependency(AgentSessionIdentityClient.self) var identities
                        guard identities.runtimeID(String(instance.processID)) == instance.processRuntimeID else {
                            throw AgentWorkflowError("The Agent process exited before submission. Nothing was sent.")
                        }
                        try beforeWrite(launch)
                    }
                },
                onFailure: { workflowLogger.error("\($0)") }
            )
            let composedTransport = RemoteAgentWorkflowTransport.compose(
                localHostID: hostID,
                store: store,
                local: delivery.transport,
                remote: remotePeerClient
            )
            let runner = AgentWorkflowRunner(
                store: store,
                transport: composedTransport,
                provisionRole: { [weak self] run, roleID, spec, record, verifyBeforeLaunch, onPaneCreated in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    if let targetHostID = spec.hostID, targetHostID != hostID, let roomID = run.definition.roomID {
                        try await verifyBeforeLaunch()
                        let roleName = run.definition.agents.first(where: { $0.id == roleID })?.name ?? "Agent"
                        let resolvedDir = run.pinnedAutoCreateDirectories?[roleID]
                            ?? run.definition.normalizedWorkingDirectoryInput
                        let followedSession: AgentWorkflowSessionReference? = if spec.destination == .followBoundRole {
                            switch run.definition.followDestinationSource(for: roleID, in: run.instances) {
                            case let .boundInstance(bound) where bound.hostID == targetHostID:
                                AgentWorkflowSessionReference(bound.workspacePane)
                            case let .existingRoom(sessionRef, _):
                                sessionRef
                            default:
                                nil
                            }
                        } else {
                            nil
                        }
                        let result = try await remotePeerClient.provisionRole(
                            targetHostID,
                            RemoteWorkflowProvisionRequest(
                                roomID: roomID,
                                runID: run.id,
                                roleID: roleID,
                                roleName: roleName,
                                spec: spec,
                                record: record,
                                authorizationExpiresAt: run.authorizationExpiresAt,
                                resolvedWorkingDirectory: resolvedDir,
                                followedSession: followedSession
                            )
                        )
                        try await onPaneCreated(
                            result.instance.paneID,
                            result.instance.workspacePane.serverID,
                            result.instance.workingDirectory
                        )
                        return result
                    }
                    let localResult = try await provisionWorkflowRole(
                        run: run,
                        roleID: roleID,
                        spec: spec,
                        record: record,
                        verifyBeforeLaunch: verifyBeforeLaunch,
                        onPaneCreated: onPaneCreated
                    )
                    if let roomID = run.definition.roomID {
                        try await bindAutoCreatedAgentToRoom(
                            roomID: roomID,
                            instance: localResult.instance
                        )
                    }
                    return localResult
                },
                verifyRemoteCandidate: { targetHostID, roomID, directory, manifestText in
                    try await remotePeerClient.verifyCandidate(targetHostID, roomID, directory, manifestText)
                },
                onFailure: { workflowLogger.error("\($0)") }
            )
            agentWorkflowRunner = runner
            let delegatedRuntime = AgentWorkflowDelegatedRuntime(
                delegatedStore: delegatedStore,
                gate: gate,
                temporaryDirectory: paths.stateRoot.appendingPathComponent("Workflows/delegated-input"),
                isAuthorized: { [weak self] caller, roomID in
                    await MainActor.run {
                        self?.settings.isViewerRoomWorkflowAuthorized(
                            pairID: caller.pairID,
                            roomID: roomID,
                            livePublicKey: caller.publicKey,
                            liveKeyID: caller.keyID
                        ) ?? false
                    }
                },
                roomMembers: { [weak self] roomID in
                    guard let self else {
                        throw AgentWorkflowError("The Host is shutting down.")
                    }
                    let room = try await MainActor.run {
                        self.workspaceRoomStore
                    }.verifyFreshMembership(roomID: roomID, requiredAgents: [])
                    return Set(room.members.map(\.agentID))
                },
                bindProvisionedMember: { [weak self] roomID, instance in
                    guard let self else {
                        throw AgentWorkflowError("The Host is shutting down.")
                    }
                    try await self.bindAutoCreatedAgentToRoom(roomID: roomID, instance: instance)
                },
                localOccupiedAgents: {
                    let archive = try await store.snapshot()
                    var occupied: Set<AgentID> = []
                    for run in archive.runs where !run.status.isTerminal {
                        occupied.formUnion(run.instances.map(\.agentID))
                    }
                    return occupied
                },
                checkInputOwner: { [weak self] id in try await self?.checkAgentMessageOccupancy(id) },
                refreshCatalog: { [weak self] in
                    guard let service = await self?.agentWorkflowService else {
                        throw AgentWorkflowError("The Host's workflow service is unavailable.")
                    }
                    return try await service.refreshInstancesCatalog()
                },
                launchCatalog: { [weak self] pluginID, providerID, workingDirectory, refresh in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    return try await workflowLaunchCatalog(
                        pluginID: pluginID,
                        providerID: providerID,
                        workingDirectory: workingDirectory,
                        refresh: refresh
                    )
                },
                inspectInput: { [weak self] instance in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    return try await inspectWorkflowInput(instance)
                },
                inspectForFollowUp: { [weak self] instance in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let live = try await inspectWorkflowInstance(instance)
                    return try await inspectWorkflowReadiness(live, chatFollowUp: true)
                },
                loadModels: { [weak self] instance, refresh in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    _ = try await inspectWorkflowInstance(instance)
                    return try await handleAgentModels(.init(workspacePane: instance.workspacePane, refresh: refresh), paneID: instance.paneID)
                },
                configureModel: { [weak self] instance, selection, input in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    _ = try await inspectWorkflowInstance(instance)
                    guard let target = input.target else {
                        throw AgentWorkflowError("The prepared Agent conversation target is missing. Nothing was sent.")
                    }
                    _ = try await handleAgentModels(
                        .init(
                            workspacePane: instance.workspacePane,
                            runtimeID: target.runtimeID,
                            selection: selection,
                            expectedSelection: target.expectedSelection,
                            expectedConversationID: target.conversationID
                        ),
                        paneID: instance.paneID,
                        workflowInput: input,
                        expectedConversationID: target.conversationID
                    )
                },
                submit: { [weak self] instance, file, images, beforeWrite, imagesReady in
                    guard
                        let self,
                        let provider = pluginRegistry?.core(instance.pluginID) as? any AgentWorkflowProviding else {
                        throw AgentWorkflowError("The workflow Agent plugin is unavailable.")
                    }
                    try await tmuxService.submitWorkflowInput(instance, file: file, images: images, composer: provider.workflowComposer, imagesReady: imagesReady) { launch in
                        @Dependency(AgentSessionIdentityClient.self) var identities
                        guard identities.runtimeID(String(instance.processID)) == instance.processRuntimeID else {
                            throw AgentWorkflowError("The Agent process exited before submission. Nothing was sent.")
                        }
                        try beforeWrite(launch)
                    }
                },
                provisionRole: { [weak self] provision, trustAuth, verifyBeforeLaunch in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    return try await provisionDelegatedWorkflowRole(
                        provision,
                        localHostID: hostID,
                        folderTrustAuthorization: trustAuth,
                        verifyBeforeLaunch: verifyBeforeLaunch
                    )
                },
                provider: { [weak self] pluginID in
                    await self?.pluginRegistry?.core(pluginID) as? any AgentWorkflowProviding
                }
            )
            agentWorkflowDelegatedRuntime = delegatedRuntime
            let recoveryTranscripts = CodexProcessSessionReader()
            let recovery = AgentWorkflowResultRecovery(store: store, inspect: { [weak self] instance in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await inspectWorkflowInstance(instance, verifyNativeWriter: true)
            }, inspectReadiness: { [weak self] instance in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                let verified = try await inspectWorkflowInstance(instance, verifyNativeWriter: true)
                return try await inspectWorkflowReadiness(verified)
            }, inspectActiveSession: { [weak self] instance in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await inspectWorkflowInstance(instance, verifyNativeWriter: true, requireActiveSession: true)
            }, activeSessionCommitGuard: { [weak self] instance in
                guard let self else { return { false } }
                return await MainActor.run {
                    self.activeSessionCommitGuard(for: instance)
                }
            }, provider: { [weak self] pluginID in
                await self?.pluginRegistry?.core(pluginID) as? any AgentWorkflowProviding
            }, synchronizeIngress: { [weak self] in
                guard let self else { throw AgentWorkflowInspectionUnavailable() }
                try await synchronizeAgentIngress()
            }, transcriptPath: { instance in
                await recoveryTranscripts.transcriptPath(processID: String(instance.processID), runtimeID: instance.processRuntimeID, conversationID: instance.conversationID)
            })
            let automaticResume = AgentWorkflowAutoResume(store: store, gate: gate, restart: { [weak self] call, instance, claim, authorizeTrust, validate in
                guard let self else { throw CancellationError() }
                return try await automaticallyResumeWorkflowAgent(
                    call, instance: instance, gate: gate, claim: claim,
                    authorizeTrust: authorizeTrust,
                    authorizeFeedback: { try await store.authorizeResumeFeedbackSkip(call) },
                    validate: validate
                )
            }, refresh: { [weak self] in
                guard let service = await self?.agentWorkflowService else { throw CancellationError() }
                return try await service.refreshInstancesCatalog()
            }, schedule: { run in
                await runner.schedule(runID: run.id)
            })
            agentWorkflowService = AgentWorkflowService(store: store, scan: { [weak self] confirmed in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                guard let catalog = await self.agentRuntimeCatalog else { throw AgentWorkflowError("The Agent directory is unavailable.") }
                await catalog.seedConfirmedConversations(confirmed)
                return try await catalog.snapshotEntries(refresh: true).map { entry in
                    var observation = AgentWorkflowObservation(entry.instance)
                    observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                    return observation
                }
            }, schedule: { await runner.schedule(runID: $0) }, onRunEnded: { await runner.clearBusyWaits(for: $0) }, onBusyPending: { await runner.clearDeferredRetries(for: $0) }, checkInputOwner: { [weak self] id in try await self?.checkAgentMessageOccupancy(id) }, synchronizeEvents: { [weak self] id in
                guard let self else { throw AgentWorkflowInspectionUnavailable() }
                try await synchronizeWorkflowEvents(id, allowingStoppedReplay: true)
            }, resumeStep: { invocation, instance in
                try await delivery.resumeStep(invocation, instance: instance)
            }, performCheckIn: { invocation, instance, request in
                try await delivery.checkInStep(invocation, instance: instance, request: request)
            }, sampleActivity: { [weak self] invocation, instance, fingerprint in
                let pane = await MainActor.run { self?.windowManager.paneStates[instance.paneID] }
                return AgentWorkflowActivitySample.capture(
                    for: invocation,
                    instance: instance,
                    fingerprint: fingerprint,
                    paneState: pane,
                    inputGate: gate
                )
            }, resumeMonitoring: { [weak self] run in
                guard let self, let monitor = await self.agentWorkflowCompletion else {
                    throw AgentWorkflowError("Workflow monitoring is unavailable.")
                }
                try await monitor.resume(run) { [weak self] pluginID in
                    await self?.pluginRegistry?.core(pluginID) as? any AgentWorkflowProviding
                }
            }, recoverResults: { [weak self] original in
                let recovered = try await recovery.recover(original)
                await self?.agentWorkflowEvents?.discardRecoveredSubmissions(in: recovered)
                return recovered
            }, backgroundRecovery: recovery, models: { [weak self] instance, refresh in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                _ = try await inspectWorkflowInstance(instance)
                let snapshot = try await handleAgentModels(.init(workspacePane: instance.workspacePane, refresh: refresh), paneID: instance.paneID)
                guard snapshot.runtimeID == instance.processRuntimeID else { throw AgentWorkflowError("The Agent restarted. Refresh the Agent list.") }
                return snapshot
            }, launchCatalog: { [weak self] pluginID, providerID, refresh, workingDirectory in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await workflowLaunchCatalog(
                    pluginID: pluginID,
                    providerID: providerID,
                    workingDirectory: workingDirectory,
                    refresh: refresh
                )
            }, validateAutoCreateRoles: { [weak self] definition, instances in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await validateWorkflowAutoCreateRoles(definition, instances: instances)
            }, livePaneSnapshot: { [weak self] in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await workflowLivePaneSnapshot()
            }, delegatedStore: delegatedStore, delegatedRuntime: delegatedRuntime, remotePeerClient: remotePeerClient, verifyRoomMembership: { [weak self] roomID, members in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                try await verifyRoomWorkflowMembership(roomID: roomID, members: members)
            }, roomCatalogProvider: { [weak self] roomID in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await buildRoomWorkflowCatalog(roomID: roomID, localHostID: hostID, peerClient: remotePeerClient)
            }, hostDisplayNames: { [weak self] in
                await MainActor.run { self?.roomWorkflowHostDisplayNames() ?? [:] }
            }, automaticResume: automaticResume, retryConfiguration: { [settings = self.settings] in
                await MainActor.run { settings.workflowRetryConfiguration }
            }, stallConfiguration: { [settings = self.settings] in
                await MainActor.run { settings.workflowStallConfiguration }
            }, skipRetryFeedback: { [weak self] instance, claim, authorize in
                guard let self else { throw CancellationError() }
                return try await skipWorkflowRetryFeedback(instance, gate: gate, claim: claim, authorize: authorize)
            }, flushNotifications: { try await notifications.flush() }, onFailure: { workflowLogger.error("\($0)") })
            await agentWorkflowService?.startMonitoring()
            agentWorkflowEvents = AgentWorkflowEventRouter(store: store, runner: runner, catalog: agentRuntimeCatalog, inspect: { [weak self] instance in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await inspectWorkflowInstance(instance, verifyNativeWriter: true)
            }, recheckConversation: { [weak self] event, peer, admit in
                guard let self else { return .superseded }
                if admit, await withCurrentPluginEvent(event, peer: peer, operation: { }) {
                    return .ready
                }
                return await windowManager.rejectsConversationReplay(event, peer: peer) ? .superseded : .deferred
            }, hasPendingQuestions: { [weak self] event in
                await MainActor.run {
                    guard let paneID = event.tmuxPane, let session = self?.windowManager.paneStates[paneID]?.agentSession else {
                        return false
                    }
                    return session.hasPendingQuestions || session.state.openForm != nil
                }
            }, provider: { [weak self] pluginID in
                await self?.pluginRegistry?.core(pluginID) as? any AgentWorkflowProviding
            }, onVerified: { [weak self] context in
                await self?.verifyAgentWorkflowContext(context)
            }, onFailure: { workflowLogger.error("\($0)") })
            agentWorkflowCompletion = AgentWorkflowCompletionMonitor(store: store, runner: runner, inspect: { [weak self] instance in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await inspectWorkflowInstance(instance, verifyNativeWriter: true)
            }, synchronizeIngress: { [weak self] in
                guard let self else { throw AgentWorkflowInspectionUnavailable() }
                try await synchronizeAgentIngress()
            }, onFailure: { workflowLogger.error("\($0)") })
            tmuxService.workflowInputGate = gate
            controlClientManager.workflowInputGate = gate
            windowManager.onQuestionsResolved = { [weak self] paneID in
                await self?.clearWorkflowResolvedQuestionIfNeeded(forPane: paneID)
            }
            agentWorkflowPresentationTask?.cancel()
            agentWorkflowPresentationTask = Task { @MainActor [weak self] in
                for await _ in await store.changes() {
                    guard !Task.isCancelled, let self else { return }
                    do {
                        let archive = try await store.snapshot()
                        try await agentMessages?.store.reconcileWorkflowResults(archive)
                        await publishWorkflowPresentation(archive)
                    } catch { workflowLogger.error("Could not update workflow presentation: \(error)") }
                }
            }

        } catch {
            agentWorkflowStartupError = "Could not load workflows on this Mac: \(error.localizedDescription)"
            workflowLogger.error("Could not load workflow storage: \(error)")
        }
        if let messages = agentMessages, let hostID = await agentRuntimeCatalog?.hostID {
            do { try await activateAgentInteraction(hostID: hostID, paths: paths, messages: messages) }
            catch {
                agentWorkflowStartupError = "Could not load saved conversations: \(error.localizedDescription)"
                workflowLogger.error("Could not load Agent conversations: \(error)")
            }
        }
        await setupAgentHandoff(paths: paths)
    }

    package func stopAgentWorkflows() async {
        await feishu?.shutdown()
        feishu = nil
        tmuxService.preparePromptFolderTrust = nil
        tmuxService.onAgentPromptLaunch = nil
        await agentPromptMonitor?.shutdown()
        agentPromptMonitor = nil
        await agentMessageAutoRetry?.shutdown()
        agentMessageAutoRetry = nil
        agentMessageAutoResume = nil
        await agentChatIndex?.stop()
        agentChatIndex = nil
        await stopAgentHandoff()
        agentWorkflowPresentationTask?.cancel()
        agentWorkflowPresentationTask = nil
        _ = windowManager.applyWorkflowPresentation([:], completedAlerts: [], completedWatermark: .some(nil))
        orbiterScheduleTask?.cancel()
        await orbiterScheduleTask?.value
        orbiterScheduleTask = nil
        orbieDelegationTask?.cancel()
        await orbieDelegationTask?.value
        orbieDelegationTask = nil
        await agentMessages?.shutdown()
        agentMessages = nil
        agentRuntimeCatalog = nil
        cancelRoleResumeTitleSyncTasks()
        agentRoleRecovery = nil
        await orbiters?.shutdown()
        orbiters = nil
        orbieQueries = nil
        await orbie?.saveDraft()
        orbie = nil
        await agentWorkflowService?.shutdown()
        await agentWorkflowEvents?.shutdown()
        await agentWorkflowRunner?.shutdown()
        await agentWorkflowCompletion?.shutdown()
        agentWorkflowEvents = nil
        agentWorkflowCompletion = nil
        agentWorkflowRunner = nil
        agentWorkflowService = nil
        agentWorkflowAgentService = nil
        agentWorkflowStore = nil
        agentWorkflowDelegatedStore = nil
        agentWorkflowDelegatedRuntime = nil
        agentWorkflowNotifications = nil
        tmuxService.workflowInputGate = nil
        controlClientManager.workflowInputGate = nil
        windowManager.onQuestionsResolved = nil
    }

    package func handleAgentWorkflowEvent(_ event: PluginEvent, peer: PluginIngressPeer, unconfirmedSubmission: Bool = false) async {
        if let agentChatIndex, agentChatIndex.isWatching {
            Task { await agentChatIndex.wake(plugin: event.pluginID, conversation: event.sessionID) }
        }
        do {
            if !unconfirmedSubmission {
                try await recordWorkflowBridge(event, peer: peer)
            }
            try await agentMessages?.receive(event, peer: peer)
            if unconfirmedSubmission {
                try await agentWorkflowEvents?.receiveUnconfirmedSubmission(event, peer: peer)
                return
            }
            if await agentWorkflowDelegatedRuntime?.receivePluginEvent(event, peer: peer) == true {
                return
            }
            if event.workflow?.kind != .submitted, try await agentWorkflowEvents?.bufferPendingCompletion(event, peer: peer) == true {
                return
            }
            if
                event.workflow != nil, let store = agentWorkflowStore,
                try await !store.snapshot().instances.contains(where: {
                    $0.pluginID == event.pluginID && $0.paneID == event.tmuxPane
                        && peer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID)
                }) {
                do { _ = try await agentWorkflowService?.refreshInstancesCatalog() }
                catch is AgentWorkflowInspectionUnavailable where event.workflow?.kind != .submitted {
                    // Results may still match a receipt already saved in the ledger.
                }
            }
            guard
                let context = try await agentWorkflowEvents?.receive(event, peer: peer) else { return }
            await verifyAgentWorkflowContext(context)
        } catch {
            workflowLogger.error("Could not process workflow evidence: \(error)")
            if let paneID = event.tmuxPane {
                await pauseAgentWorkflows(paneID: paneID, reason: "The Agent's workflow event could not be verified.")
            }
        }
    }

    package func suppressesWorkflowAgentCompletion(_ event: PluginEvent, peer: PluginIngressPeer) async -> Bool {
        do { return try await agentWorkflowEvents?.suppressesAgentCompletion(event, peer: peer) ?? false }
        catch {
            workflowLogger.error("Could not check workflow notification preferences: \(error)")
            return false
        }
    }

    private func verifyAgentWorkflowContext(_ context: AgentWorkflowTurnContext) async {
        guard let provider = pluginRegistry?.core(context.instance.pluginID) as? any AgentWorkflowProviding else { return }
        await agentWorkflowCompletion?.verify(context, provider: provider)
    }

    package func pauseAgentWorkflows(paneID: String, reason: String) async {
        do { try await pauseAgentWorkflowInput(paneID: paneID, reason: reason) }
        catch { workflowLogger.error("Could not pause a workflow: \(error)") }
    }

    private func pauseAgentWorkflowInput(paneID: String, reason: String) async throws {
        guard let store = agentWorkflowStore else { return }
        for run in try await store.snapshot().runs where (run.status == .running || run.status == .finishing) && run.instances.contains(where: { $0.paneID == paneID }) {
            try await store.update(runID: run.id) { $0.pause(reason: reason) }
        }
    }

    private func skipWorkflowRetryFeedback(
        _ instance: AgentWorkflowInstance, gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        authorize: @escaping AgentWorkflowRetryFeedback.Authorize
    ) async throws -> Bool {
        guard let provider = pluginRegistry?.core(instance.pluginID) as? any AgentWorkflowProviding else { return false }
        return try await AgentWorkflowRetryFeedback.skipIfPresent(instance: instance, provider: provider, gate: gate, claim: claim, capture: {
            try await self.tmuxService.captureAgentTerminal(paneID: instance.paneID, identity: instance.workspacePane)
        }, inspect: {
            try await self.checkAgentMessageOccupancy(instance.agentID)
            let live = try await self.inspectWorkflowInput(instance)
            guard self.windowManager.paneStates[live.paneID]?.agentSession?.hasPendingQuestions != true else {
                throw AgentWorkflowError("Answer the Agent's questions before retrying.")
            }
            return live
        }, authorize: authorize, send: { snapshot, authorization in
            try await AgentPromptAction.skipFeedback.send(
                snapshot, tmuxService: self.tmuxService, gate: gate, claim: claim,
                authorization: authorization
            )
        })
    }

    package func clearWorkflowResolvedQuestionIfNeeded(forPane paneID: String) async {
        guard
            let store = agentWorkflowStore,
            let pane = windowManager.paneStates[paneID],
            pane.agentSession?.hasPendingQuestions != true,
            pane.agentSession?.state.openForm == nil,
            let binding = windowManager.currentAgentBinding(forPane: paneID),
            let conversationID = pane.claudeSessionID, !conversationID.isEmpty else { return }
        do {
            let archive = try await store.snapshot()
            for instance in archive.instances where
                binding.matches(instance) && instance.conversationID == conversationID {
                try await store.clearResolvedQuestion(for: instance)
            }
        } catch {
            workflowLogger.error("Could not clear resolved workflow question: \(error)")
        }
    }

    package func inspectWorkflowInput(_ instance: AgentWorkflowInstance) async throws -> AgentWorkflowInstance {
        try await inspectWorkflowInputDetailed(instance).instance
    }

    package func inspectWorkflowInputDetailed(_ instance: AgentWorkflowInstance) async throws -> (instance: AgentWorkflowInstance, isStartupSplashSkeleton: Bool) {
        let live = try await inspectWorkflowInstance(instance)
        let result = try await inspectWorkflowReadinessDetailed(live)
        if result.instance.readiness == .ready {
            guard try await verifyCurrentWorkflowAgentOwnership(result.instance) else {
                throw AgentWorkflowInspectionUnavailable()
            }
        }
        return result
    }

    package func verifyCurrentWorkflowAgentOwnership(_ instance: AgentWorkflowInstance) async throws -> Bool {
        @Dependency(AgentSessionIdentityClient.self) var identities
        guard
            identities.runtimeID(String(instance.processID)) == instance.processRuntimeID,
            let registry = pluginRegistry,
            let detected = await tmuxService.detectAgentPanesIfAvailable(
                processNamesByPlugin: registry.processNamesByPlugin,
                refreshSnapshot: true,
                onlyPaneID: instance.paneID
            ),
            let current = detected[instance.paneID] else {
            return false
        }
        let captured: (binding: AgentProcessBinding, info: PaneInfo)
        do {
            captured = try await captureWorkflowAgentBinding(paneID: instance.paneID, detected: current)
        } catch is AgentWorkflowInspectionUnavailable {
            return false
        } catch let error as TmuxError where error.indicatesMissingOrChangedPane {
            return false
        }
        return captured.binding.matches(instance)
            && identities.runtimeID(String(instance.processID)) == instance.processRuntimeID
    }

    package func inspectWorkflowReadiness(_ instance: AgentWorkflowInstance, chatFollowUp: Bool = false) async throws -> AgentWorkflowInstance {
        try await inspectWorkflowReadinessDetailed(instance, chatFollowUp: chatFollowUp).instance
    }

    package enum WorkflowReadinessPreparation {
        case resolved(AgentWorkflowInstance, isStartupSplashSkeleton: Bool)
        case needsTerminalCapture(AgentWorkflowInstance, composer: AgentWorkflowComposer)
    }

    package func prepareWorkflowReadinessInspection(
        _ instance: AgentWorkflowInstance,
        chatFollowUp: Bool = false
    ) async throws -> WorkflowReadinessPreparation {
        var live = instance
        live.inputIssue = nil
        guard live.capabilityIssue == nil else { return .resolved(live, isStartupSplashSkeleton: false) }
        if
            !chatFollowUp, CodexProcessSessionReader.supports(pluginID: live.pluginID),
            windowManager.paneStates[live.paneID]?.agentSession?.state == .working,
            let turn = try await agentWorkflowStore?.turnAwaitingStop(for: live),
            windowManager.currentAgentBinding(forPane: live.paneID)?.matches(live) == true,
            windowManager.paneStates[live.paneID]?.claudeSessionID == live.conversationID,
            await windowManager.reconcileFinishedTurn(forPane: live.paneID, workflowTurn: turn) {
            await windowManager.onAgentProcessReconciliationChanged?()
        }
        if
            CodexProcessSessionReader.supports(pluginID: live.pluginID),
            windowManager.paneStates[live.paneID]?.agentSession?.hasPendingQuestions == true {
            _ = await windowManager.reconcileResolvedQuestions(forPane: live.paneID)
        }
        guard let pane = windowManager.paneStates[instance.paneID] else {
            throw AgentWorkflowInspectionUnavailable()
        }
        guard let provider = pluginRegistry?.core(instance.pluginID) as? any AgentWorkflowProviding else {
            throw AgentWorkflowError("The Agent is no longer available.")
        }
        if pane.agentSession?.state.openForm != nil || (chatFollowUp && pane.agentSession?.hasPendingQuestions == true) {
            live.readiness = .awaitingHuman
            return .resolved(live, isStartupSplashSkeleton: false)
        } else if pane.agentSession?.hasPendingQuestions == true {
            live.readiness = .busy
            return .resolved(live, isStartupSplashSkeleton: false)
        } else if try await agentWorkflowStore?.hasAskedQuestion(for: live) == true {
            live.readiness = .busy
            return .resolved(live, isStartupSplashSkeleton: false)
        } else if try await agentWorkflowStore?.isStagingInput(for: live) == true {
            live.readiness = .busy
            return .resolved(live, isStartupSplashSkeleton: false)
        } else if !chatFollowUp && pane.agentSession?.state.isActiveWorking == true {
            live.readiness = .busy
            return .resolved(live, isStartupSplashSkeleton: false)
        } else if pane.editorSession != nil || !recoveredWorkspaceDrafts.localDrafts(paneID: instance.paneID).isEmpty {
            live.readiness = .draft
            return .resolved(live, isStartupSplashSkeleton: false)
        } else {
            @Dependency(AgentSessionIdentityClient.self) var identities
            let workflowAllowsBinding = try await agentWorkflowStore?.allowsInitialConversationBinding(for: live) == true
            let allowsInitialBinding = AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: live.pluginID) && live.conversationID.isEmpty || workflowAllowsBinding
            let issue = await identities.workflowInputIssue(for: live, allowsInitialBinding: allowsInitialBinding)
            try Task.checkCancellation()
            if let issue {
                live.readiness = .unavailable
                live.capabilityIssue = issue
                return .resolved(live, isStartupSplashSkeleton: false)
            }
            return .needsTerminalCapture(live, composer: provider.workflowComposer)
        }
    }

    package func inspectWorkflowReadinessDetailed(_ instance: AgentWorkflowInstance, chatFollowUp: Bool = false) async throws -> (instance: AgentWorkflowInstance, isStartupSplashSkeleton: Bool) {
        switch try await prepareWorkflowReadinessInspection(instance, chatFollowUp: chatFollowUp) {
        case let .resolved(live, isSplash):
            return (live, isSplash)
        case let .needsTerminalCapture(live, composer):
            var updated = live
            let capture = try await tmuxService.captureWorkflowTerminal(instance, composer: composer)
            let inspection = await Self.inspectWorkflowComposerOffMainActor(
                capture,
                composer: composer,
                requireIdleFooter: !chatFollowUp
            )
            updated.readiness = inspection.readiness
            updated.inputIssue = inspection.issue
            return (updated, inspection.isStartupSplashSkeleton)
        }
    }

    @concurrent
    package nonisolated static func inspectWorkflowComposerOffMainActor(
        _ capture: AgentWorkflowTerminalCapture,
        composer: AgentWorkflowComposer,
        requireIdleFooter: Bool
    ) async -> AgentWorkflowComposerInspection.Result {
        AgentWorkflowComposerInspection.inspect(
            capture,
            composer: composer,
            requireIdleFooter: requireIdleFooter
        )
    }

    @concurrent
    package nonisolated static func settleAndInspectWorkflowCaptureOffMainActor(
        instance: AgentWorkflowInstance,
        initialOutcome: Result<AgentWorkflowTerminalCapture, any Error>?,
        composer: AgentWorkflowComposer,
        tmux: TmuxService
    ) async -> Result<(instance: AgentWorkflowInstance, isStartupSplashSkeleton: Bool), any Error> {
        do {
            let initial: AgentWorkflowTerminalCapture = switch initialOutcome {
            case let .success(capture):
                capture
            case let .failure(error):
                throw error
            case nil:
                try await tmux.captureAgentTerminal(
                    paneID: instance.paneID,
                    identity: instance.workspacePane
                )
            }
            let settled = try await AgentWorkflowComposerInspection.settleCapture(
                initial: initial,
                composer: composer
            ) {
                try await tmux.captureAgentTerminal(
                    paneID: instance.paneID,
                    identity: instance.workspacePane
                )
            }
            let inspection = AgentWorkflowComposerInspection.inspect(
                settled,
                composer: composer,
                requireIdleFooter: true
            )
            var live = instance
            live.readiness = inspection.readiness
            live.inputIssue = inspection.issue
            return .success((live, inspection.isStartupSplashSkeleton))
        } catch {
            return .failure(error)
        }
    }

    package func handleWorkflowAgentCommand(_ request: JSONRPCRequest, peer: PluginIngressPeer?) async -> JSONRPCResponse {
        guard let agentWorkflowAgentService else {
            return .internalError(id: request.id, "Workflow storage is not ready on this Host.")
        }
        return await agentWorkflowAgentService.handle(request, peer: peer)
    }

    /// Revalidate process, stable pane and native conversation at the operation
    /// boundary. A label, saved native ID or reused tmux pane alone is insufficient.
    package func inspectWorkflowInstance(
        _ instance: AgentWorkflowInstance,
        verifyNativeWriter: Bool = false,
        requireActiveSession: Bool = false
    ) async throws -> AgentWorkflowInstance {
        @Dependency(AgentSessionIdentityClient.self) var identities
        guard let registry = pluginRegistry, let provider = registry.core(instance.pluginID) as? any AgentWorkflowProviding else {
            throw AgentWorkflowError("The Agent's workflow plugin is no longer available.")
        }
        guard identities.runtimeID(String(instance.processID)) == instance.processRuntimeID else {
            throw AgentWorkflowInspectionUnavailable()
        }
        guard let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: registry.processNamesByPlugin, refreshSnapshot: true, onlyPaneID: instance.paneID) else {
            try Task.checkCancellation()
            throw AgentWorkflowInspectionUnavailable()
        }
        guard
            let current = detected[instance.paneID] else {
            throw AgentWorkflowInspectionUnavailable()
        }
        let pane = try await captureWorkflowAgentBinding(paneID: instance.paneID, detected: current)
        guard pane.binding.matches(instance) else {
            throw AgentWorkflowInspectionUnavailable()
        }
        if requireActiveSession {
            if
                let nativeControl = nativeControlIdentity(
                    pluginID: instance.pluginID,
                    paneID: instance.paneID,
                    processID: String(instance.processID),
                    runtimeID: instance.processRuntimeID
                ) {
                guard
                    case let .verified(liveNativeID) = nativeControl.state,
                    liveNativeID == instance.conversationID else {
                    throw AgentWorkflowInspectionUnavailable()
                }
            }
        }
        if requireActiveSession, CodexProcessSessionReader.supports(pluginID: instance.pluginID) {
            // Agent CLI commands carry only process identity, not a native
            // conversation receipt; require the process's unique active writer.
            guard
                !instance.conversationID.isEmpty,
                await identities.codexSessionID(String(instance.processID), instance.processRuntimeID) == instance.conversationID else {
                throw AgentWorkflowInspectionUnavailable()
            }
        } else if verifyNativeWriter, CodexProcessSessionReader.supports(pluginID: instance.pluginID) {
            // The first submission can precede SessionStart. Its actual CLI
            // writer verifies the thread independently of the old UI/cache ID.
            guard await identities.codexOwnsSession(String(instance.processID), instance.processRuntimeID, instance.conversationID) else {
                throw AgentWorkflowInspectionUnavailable()
            }
        } else if requireActiveSession || !instance.conversationID.isEmpty || !AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: instance.pluginID) {
            guard let state = windowManager.paneStates[instance.paneID] else { throw AgentWorkflowInspectionUnavailable() }
            guard
                let native = await identities.currentIdentity(in: state, detected: current),
                pane.binding.matches(native), native.source.sessionID == instance.conversationID,
                windowManager.paneStates[instance.paneID].flatMap(AgentForkSource.init(pane:)) == native.source else {
                throw AgentWorkflowError("Cannot verify the Agent's current process and conversation.")
            }
            if requireActiveSession {
                do {
                    try await verifyNonNativeConversationWriter(
                        paneID: instance.paneID,
                        pluginID: instance.pluginID,
                        processID: String(instance.processID),
                        runtimeID: instance.processRuntimeID,
                        expectedConversationID: instance.conversationID,
                        isNativeAuthoritative: false
                    )
                } catch is AgentModelError {
                    throw AgentWorkflowInspectionUnavailable()
                }
            }
        }
        guard identities.runtimeID(String(instance.processID)) == instance.processRuntimeID else { throw AgentWorkflowInspectionUnavailable() }
        var live = instance
        live.workspacePane = pane.binding.workspacePane
        live.workingDirectory = pane.info.currentPath
        do {
            return try await inspectWorkflowCapabilities(live, provider: provider, allowsFirstSubmission: !verifyNativeWriter && !requireActiveSession)
        } catch is AgentWorkflowNonInteractiveHelperProcess {
            throw AgentWorkflowInspectionUnavailable()
        }
    }

    /// Synchronous commit-boundary guard capturing the verified Antigravity
    /// presence configuration root so parallel or delayed resume commits reject
    /// if the process switches conversations before `store.resume` acquires its lock.
    package func activeSessionCommitGuard(for instance: AgentWorkflowInstance) -> @Sendable () -> Bool {
        let cached = antigravityPresenceRootByPane[instance.paneID]
        let root = cached?.runtimeID == instance.processRuntimeID ? cached?.root : nil
        return {
            @Dependency(AgentSessionIdentityClient.self) var identities
            guard identities.runtimeID(String(instance.processID)) == instance.processRuntimeID else {
                return false
            }
            if instance.pluginID == "antigravity" {
                @Dependency(AntigravityProcessSessionClient.self) var antigravity
                switch antigravity.livePresenceAtLaunch(String(instance.processID), instance.processRuntimeID, root) {
                case let .verified(liveID, _):
                    return liveID.caseInsensitiveCompare(instance.conversationID) == .orderedSame
                case .absent,
                     .unknown:
                    return false
                case .unavailable:
                    return root == nil
                }
            }
            return true
        }
    }

    package func captureWorkflowAgentBinding(paneID: String, detected: TmuxService.DetectedAgentPane) async throws -> (binding: AgentProcessBinding, info: PaneInfo) {
        do {
            return try await captureAgentBinding(paneID: paneID, detected: detected)
        } catch is AgentForkError {
            // The process can exit between ps and kernel identity reads. Let
            // workflow verification retry within its existing time limit.
            throw AgentWorkflowInspectionUnavailable()
        } catch is TmuxError {
            // Transient tmux glitches (e.g. empty display-message stdout under
            // load) or a pane vanishing mid-query must enter workflow's bounded
            // retry instead of immediately pausing the run.
            throw AgentWorkflowInspectionUnavailable()
        }
    }

    package func inspectWorkflowCapabilities(
        _ instance: AgentWorkflowInstance, provider: any AgentWorkflowProviding, allowsFirstSubmission: Bool = true
    ) async throws -> AgentWorkflowInstance {
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        var live = instance
        do {
            let invocation = try await processes.invocation(String(instance.processID), instance.processRuntimeID)
            if live.pluginID == CodexPluginCore.pluginID, CodexPluginCore.isNonInteractiveHelperArguments(invocation.arguments) {
                throw AgentWorkflowNonInteractiveHelperProcess()
            }
            live.capabilityIssue = provider.workflowRuntimeIssue(cliVersion: invocation.version)
        } catch is CancellationError {
            throw CancellationError()
        } catch is AgentWorkflowNonInteractiveHelperProcess {
            throw AgentWorkflowNonInteractiveHelperProcess()
        } catch {
            live.capabilityIssue = "Cannot inspect this Agent's CLI: \(error.localizedDescription)"
        }
        if live.capabilityIssue == nil {
            guard let catalog = agentRuntimeCatalog else { throw AgentWorkflowError("The Agent directory is not ready.") }
            live.capabilityIssue = await catalog.bridgeIssue(for: live, allowsFirstSubmission: allowsFirstSubmission)
        }
        live.capabilities = live.capabilityIssue == nil ? provider.workflowCapabilities : nil
        if live.capabilityIssue != nil {
            live.readiness = .unavailable
        }
        return live
    }
}

extension AppCoordinator {
    package func flushWorkflowNotifications() async {
        do { try await agentWorkflowNotifications?.flush() }
        catch { workflowLogger.error("Workflow notification bookkeeping failed: \(error)") }
    }

    package func activeWorkflowApprovalRequestID(for state: AgentState?) -> String? {
        switch state {
        case let .awaitingPermission(_, requestID),
             let .awaitingPlanApproval(_, requestID):
            requestID
        default:
            nil
        }
    }

    package func clearWorkflowApprovalNotificationsIfNeeded(forPane paneID: String, agentID: AgentID? = nil) async {
        guard let store = agentWorkflowStore else { return }
        let resolvedAgentID = agentID ?? self.agentID(forPane: paneID)
        let activeApprovalID = activeWorkflowApprovalRequestID(for: windowManager.paneStates[paneID]?.agentSession?.state)
        do {
            try await store.clearApprovalNotifications(forPane: paneID, agentID: resolvedAgentID, keepingRequestID: activeApprovalID)
        } catch {
            workflowLogger.error("Could not clear workflow approval notification: \(error)")
        }
    }

    package func reconcileWorkflowApprovalNotifications() async {
        guard let store = agentWorkflowStore, !windowManager.paneStates.isEmpty else { return }
        var activeByPane: [String: String] = [:]
        var activeByAgent: [AgentID: String] = [:]
        for (paneID, pane) in windowManager.paneStates {
            guard let requestID = activeWorkflowApprovalRequestID(for: pane.agentSession?.state) else { continue }
            activeByPane[paneID] = requestID
            if let agentID = agentID(forPane: paneID) {
                activeByAgent[agentID] = requestID
            }
        }
        do {
            try await store.reconcileApprovalNotifications(activeApprovalsByPane: activeByPane, activeApprovalsByAgent: activeByAgent)
        } catch {
            workflowLogger.error("Could not reconcile workflow approval notifications: \(error)")
        }
    }

    package func workflowNotificationDestinations() -> [String] {
        ["local"] + settings.pairedViewers.flatMap { ["push:\($0.id)", "live:\($0.id)"] }
    }

    package func refreshWorkflowPresentation() async {
        guard let store = agentWorkflowStore else { return }
        do {
            let archive = try await store.snapshot()
            await publishWorkflowPresentation(archive)
        } catch {
            workflowLogger.error("Could not refresh workflow presentation: \(error)")
        }
    }

    private func publishWorkflowPresentation(_ archive: AgentWorkflowArchive) async {
        let livePaneIDs: Set<UUID>? = windowManager.paneStates.isEmpty
            ? nil
            : Set(windowManager.paneStates.values.compactMap { $0.workspaceIdentity?.paneID })
        let statuses = AgentWorkflowPaneStatus.presentations(
            runs: archive.runs, hostID: archive.hostID,
            attentionRunIDs: archive.runLevelAttentionRunIDs(livePaneIDs: livePaneIDs),
            backgroundWaitingInvocationIDs: archive.allBackgroundWaitingInvocationIDs()
        )
        if
            windowManager.applyWorkflowPresentation(
                statuses,
                completedAlerts: archive.unreadCompletedAlerts,
                completedWatermark: .some(archive.unreadCompletedWatermark)
            ) {
            await connectedViewerManager?.pushSessionStateToAll()
        }
        await broadcastBadgeDecreaseIfNeeded()
    }

    package func submitWorkflowNotification(_ event: AgentWorkflowNotification, destination: String) async throws {
        if let store = agentWorkflowStore {
            let archive = try await store.snapshot()
            await publishWorkflowPresentation(archive)
        }
        if destination == "local" {
            try await terminalNotificationService.submitWorkflowNotification(.init(
                title: event.title, subtitle: event.subtitle, body: event.body, paneState: nil,
                agentID: event.agentID, eventType: event.eventType, workflow: event.target
            ))
        } else {
            guard let manager = connectedViewerManager else { throw AgentWorkflowError("The Relay connection is not ready.") }
            try await manager.sendWorkflowNotification(event, destination: destination)
        }
    }
}
