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
            supportsEnhancements: { true },
            supportsPresetMaxRounds: { true },
            supportsAcceptance: { true },
            supportsSchedules: { true },
            hostHomeDirectory: { FileManager.default.homeDirectoryForCurrentUser.path },
            perform: { [weak self] request in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await handleAgentWorkflowRequest(request)
            },
            performSchedule: { [weak self] request in
                guard let self else { throw AgentScheduleError("The Host is shutting down.", code: "shutting_down") }
                return try await handleAgentScheduleRequest(request)
            }
        )
    }

    package func handleAgentScheduleRequest(
        _ request: ManageAgentSchedules,
        ownerScope: AgentScheduleOwnerScope = .operatorManaged
    ) async throws -> AgentScheduleResponse {
        guard let agentScheduleService else {
            throw AgentScheduleError(agentWorkflowStartupError ?? "Schedules are still starting on this Mac. Try again shortly.", code: "not_ready")
        }
        return try await agentScheduleService.handle(request, ownerScope: ownerScope)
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
            agentWorkflowInputGate = gate
            gate.setOnHumanEdit { [weak self] paneID in
                Task { @MainActor [weak self] in
                    await self?.recordHumanTakeoverIfProvisioned(paneID: paneID)
                }
            }
            try await setupAgentInteraction(hostID: hostID, paths: paths, gate: gate)
            // Legacy Orbie records must retain their original revision until imported.
            let store = AgentWorkflowStore(
                fileURL: paths.stateRoot.appendingPathComponent("Workflows/ledger.json"), hostID: hostID, notificationHostName: deviceName.current(),
                migrateRolesOnLoad: false, inputGate: gate,
                onNotificationPending: { [weak self] in
                    Task { @MainActor [weak self] in await self?.flushWorkflowNotifications() }
                },
                onCompleted: { [weak self] run in
                    Task { [weak self] in
                        await self?.agentWorkflowService?.handleRunCompleted(run.id)
                        await self?.agentScheduleService?.handleWorkflowRunEnded(runID: run.id)
                    }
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
            }, synchronizeDelegatedEvents: { [weak self] in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                do {
                    try await synchronizeAgentIngress()
                } catch is AgentWorkflowInspectionUnavailable {
                    throw AgentWorkflowError("Workflow event processing is unavailable on this Host.")
                }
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
                    try await tmuxService.submitWorkflowInput(
                        instance,
                        file: file,
                        images: images,
                        composer: provider.workflowComposer,
                        deferTransientReadiness: true,
                        imagesReady: imagesReady
                    ) { launch in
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
                    if let targetHostID = spec.hostID, targetHostID != hostID {
                        guard let roomID = run.effectiveRoomID else {
                            throw AgentWorkflowError("Cross-Host auto-create requires a Room.")
                        }
                        try await verifyBeforeLaunch()
                        let roleName = run.definition.agents.first(where: { $0.id == roleID })?.name ?? "Agent"
                        let resolvedDir = run.pinnedAutoCreateDirectories?[roleID]
                            ?? run.definition.normalizedWorkingDirectoryInput
                        let forkSourceInstance: AgentWorkflowInstance?
                        let pinnedForkSource: AgentWorkflowPinnedForkSource?
                        if spec.effectiveMode == .fork {
                            switch spec.forkSource {
                            case let .role(sourceRoleID):
                                guard let bound = run.definition.instance(for: sourceRoleID, in: run.instances) else {
                                    throw AgentWorkflowError("\(roleName): The upstream Fork source role has not been provisioned yet.")
                                }
                                forkSourceInstance = bound
                                pinnedForkSource = AgentWorkflowPinnedForkSource(bound)
                            case let .agent(target):
                                guard let pinned = run.pinnedForkSources?[roleID] else {
                                    throw AgentWorkflowError("\(roleName): The Start-time Fork source identity was not pinned for this run. Start a new run.")
                                }
                                guard pinned.agentID == target.agentID, pinned.pluginID == spec.pluginID else {
                                    throw AgentWorkflowError("\(roleName): The pinned Fork source does not match the configured target.")
                                }
                                forkSourceInstance = nil
                                pinnedForkSource = pinned
                            case nil:
                                throw AgentWorkflowError("\(roleName): Missing Fork source configuration.")
                            }
                        } else {
                            forkSourceInstance = nil
                            pinnedForkSource = nil
                        }
                        let followedSession: AgentWorkflowSessionReference? = if spec.destination == .followBoundRole {
                            switch run.definition.followDestinationSource(for: roleID, in: run.instances) {
                            case let .boundInstance(bound) where bound.hostID == targetHostID:
                                AgentWorkflowSessionReference(bound.workspacePane)
                            case let .existingRoom(sessionRef, _):
                                sessionRef
                            default:
                                if let forkSourceInstance, forkSourceInstance.hostID == targetHostID {
                                    AgentWorkflowSessionReference(forkSourceInstance.workspacePane)
                                } else if let pinnedWorkspace = pinnedForkSource?.workspacePane, pinnedForkSource?.hostID == targetHostID {
                                    AgentWorkflowSessionReference(pinnedWorkspace)
                                } else {
                                    nil
                                }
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
                                followedSession: followedSession,
                                forkSource: forkSourceInstance,
                                pinnedForkSource: pinnedForkSource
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
                        requireMutableRoomBeforeCreate: true,
                        verifyBeforeLaunch: verifyBeforeLaunch,
                        onPaneCreated: onPaneCreated
                    )
                    if let roomID = run.effectiveRoomID {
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
                refreshBeforeWrite: { [weak self] run in
                    guard let service = await self?.agentWorkflowService else { throw CancellationError() }
                    return try await service.refreshParticipatingDirectoryContext(for: run)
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
                    return try await service.refreshInstancesCatalog(forceFresh: true)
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
                    try await tmuxService.submitWorkflowInput(
                        instance,
                        file: file,
                        images: images,
                        composer: provider.workflowComposer,
                        deferTransientReadiness: true,
                        imagesReady: imagesReady
                    ) { launch in
                        @Dependency(AgentSessionIdentityClient.self) var identities
                        guard identities.runtimeID(String(instance.processID)) == instance.processRuntimeID else {
                            throw AgentWorkflowError("The Agent process exited before submission. Nothing was sent.")
                        }
                        try beforeWrite(launch)
                    }
                },
                provisionRole: { [weak self] provision, trustAuth, verifyBeforeLaunch, onPaneCreated in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    return try await provisionDelegatedWorkflowRole(
                        provision,
                        localHostID: hostID,
                        folderTrustAuthorization: trustAuth,
                        verifyBeforeLaunch: verifyBeforeLaunch,
                        onPaneCreated: onPaneCreated,
                        onForkSessionCreated: { session in
                            try await delegatedStore.recordProvisionedPaneForkRecoveryByCreationID(
                                creationID: provision.record.creationID,
                                runID: provision.runID,
                                session: session
                            )
                        },
                        onProcessObserved: { runtimeID in
                            try? await delegatedStore.recordObservedProcessRuntimeID(
                                creationID: provision.record.creationID,
                                runID: provision.runID,
                                processRuntimeID: runtimeID
                            )
                        },
                        onProcessChanged: {
                            try? await delegatedStore.markProvisionedPaneProcessChanged(
                                creationID: provision.record.creationID,
                                runID: provision.runID
                            )
                        }
                    )
                },
                recyclePane: { [weak self] record, request in
                    guard let self else {
                        return .retryLater(reason: "The Participant Host is shutting down.")
                    }
                    return try await self.recycleLocalProvisionedPaneCore(
                        creationID: record.creationID,
                        runID: record.runID,
                        paneID: record.paneID,
                        serverID: record.serverID,
                        pluginID: record.pluginID,
                        boundAgentID: record.agentID ?? request.expectedAgentID,
                        boundProcessRuntimeID: record.processRuntimeID ?? request.expectedProcessRuntimeID,
                        boundConversationID: record.conversationID ?? request.expectedConversationID,
                        humanTakenOver: record.humanTakenOver == true || request.humanTakenOver == true,
                        startedAt: record.createdAt ?? record.updatedAt,
                        enqueuedAt: record.updatedAt,
                        authorizationGuard: AgentWorkflowDelegatedRuntime.activeRecycleAuthorization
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
                return try await inspectWorkflowRecoveryReadiness(instance)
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
            }, verifyRemoteCandidate: { targetHostID, roomID, directory, manifestText in
                try await remotePeerClient.verifyCandidate(targetHostID, roomID, directory, manifestText)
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
            }, prepareResumeContext: { [weak self] run in
                guard let service = await self?.agentWorkflowService else { throw CancellationError() }
                return try await service.refreshParticipatingDirectoryContext(for: run)
            }, schedule: { run in
                await runner.schedule(runID: run.id)
            })
            agentWorkflowService = AgentWorkflowService(store: store, scan: { [weak self] confirmed in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                guard let catalog = await self.agentRuntimeCatalog else { throw AgentWorkflowError("The Agent directory is unavailable.") }
                await catalog.seedConfirmedConversations(confirmed)
                return try await catalog.snapshotEntries(refresh: true, forceFresh: true).map { entry in
                    var observation = AgentWorkflowObservation(entry.instance)
                    observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                    return observation
                }
            }, schedule: { await runner.schedule(runID: $0) }, onRunEnded: { [weak self] runID in
                await runner.clearBusyWaits(for: runID)
                let scheduleService = await MainActor.run { self?.agentScheduleService }
                await scheduleService?.handleWorkflowRunEnded(runID: runID)
            }, onBusyPending: { await runner.clearDeferredRetries(for: $0) }, checkInputOwner: { [weak self] id in try await self?.checkAgentMessageOccupancy(id) }, synchronizeEvents: { [weak self] id in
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
            }, performAutoRecycle: { [weak self] item in
                guard let self else {
                    return .retryLater(reason: "The Host is shutting down.")
                }
                return await self.recycleLocalProvisionedPane(
                    creationID: item.creationID,
                    runID: item.runID,
                    paneID: item.paneID,
                    serverID: item.serverID,
                    pluginID: item.pluginID,
                    boundAgentID: item.boundAgentID,
                    boundProcessRuntimeID: item.boundProcessRuntimeID,
                    boundConversationID: item.boundConversationID,
                    humanTakenOver: item.humanTakenOver == true,
                    startedAt: item.startedAt,
                    enqueuedAt: item.enqueuedAt
                )
            }, delegatedStore: delegatedStore, delegatedRuntime: delegatedRuntime, remotePeerClient: remotePeerClient, verifyRoomMembership: { [weak self] roomID, members in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                try await verifyRoomWorkflowMembership(roomID: roomID, members: members)
            }, verifyLocalRoomMembership: { [weak self] roomID, members in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await verifyLocalRoomWorkflowMembership(roomID: roomID, members: members)
            }, roomDisplayName: { [weak self] roomID in
                await MainActor.run { self?.roomWorkflowDisplayName(roomID: roomID) }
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
            }, flushNotifications: { try await notifications.flush() }, onFailure: { workflowLogger.error("\($0)") }, deferRestartRecoveryUntilReady: true, isIngressReady: { [weak self] in
                await MainActor.run { self?.isAgentIngressReady == true }
            })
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
            let scheduleStore = AgentScheduleStore(
                fileURL: paths.stateRoot.appendingPathComponent("Schedules/schedules.json"),
                hostID: hostID
            )
            agentScheduleStore = scheduleStore
            let checkLocalChatDraftSync: @MainActor @Sendable (AgentWorkflowInstance) -> Bool = { [weak self] instance in
                guard let self else { return false }
                if let pane = self.windowManager.paneStates[instance.paneID], pane.editorSession != nil {
                    return true
                }
                if !self.recoveredWorkspaceDrafts.localDrafts(paneID: instance.paneID).isEmpty {
                    return true
                }
                // R7: Reuse production ChatDrafts composite key (`local:<host>:<server>:<pane>` + scopes)
                // covering text, attachments, and pending send attempts.
                if self.hasPendingLocalProjectAgentInput(for: instance) {
                    return true
                }
                if let orbieBinding = self.orbie?.record?.binding,
                   orbieBinding.matchesBinding(instance),
                   self.hasPendingLocalOrbieInput() {
                    return true
                }
                if let liveOrbiters = self.orbiters,
                   let role = liveOrbiters.agents.first(where: { $0.binding?.matchesBinding(instance) == true }),
                   self.hasPendingLocalOrbiterInput(for: role.id) {
                    return true
                }
                return false
            }
            let checkLocalChatDraft: @Sendable (AgentWorkflowInstance) async -> Bool = { instance in
                await checkLocalChatDraftSync(instance)
            }
            let scheduleService = AgentScheduleService(
                store: scheduleStore,
                deferUntilHostReady: !workspaceAgentDiscoveryComplete,
                refreshInstances: { [weak self] in
                    guard let catalog = await self?.agentRuntimeCatalog else {
                        throw AgentScheduleError("The Agent directory is unavailable.", code: "unavailable")
                    }
                    return try await catalog.snapshot(refresh: true)
                },
                inspectInstance: { [weak self] instance in
                    guard let self else { throw AgentScheduleError("The Host is shutting down.", code: "shutting_down") }
                    return try await inspectWorkflowInput(instance)
                },
                checkMessageAvailability: { [weak self] agentID, instance in
                    guard let messages = await self?.agentMessages else {
                        return "Agent messaging is unavailable."
                    }
                    return try await messages.availability(agentID, following: instance, supportsRoleFollowUp: false)
                },
                hasLocalChatDraft: checkLocalChatDraft,
                sendTrackedMessage: { [weak self] fireID, instance, text in
                    let (messages, schedService) = await MainActor.run { (self?.agentMessages, self?.agentScheduleService) }
                    guard let messages,
                          let schedService,
                          !schedService.isShuttingDown,
                          !messages.isShuttingDown else {
                        throw CancellationError()
                    }
                    // R7 Window 1: Re-check local chat draft before creating an AgentMessage record (covers claimFire persist gap).
                    if await checkLocalChatDraft(instance) {
                        throw AgentSchedulePreWriteBusyError("Target Agent \(instance.displayName) has an unsent local chat draft.")
                    }
                    if let deadline = AgentScheduleService.activeDeferDeadline, Date() >= deadline {
                        throw AgentSchedulePreWriteBusyError("Deferred retry window expired.")
                    }
                    let message = AgentMessage(id: fireID, instance: instance, text: text)
                    let preWriteBusyReason = LockIsolated<String?>(nil)
                    let shutdownAborted = LockIsolated(false)
                    // R2, R7, R11-a, R11-b: Enforce shutdown, local chat draft, defer deadline, and occupancy/busy state
                    // across pre-insert, authorize, validate, AND synchronously inside `gate.perform`'s atomic `beforeLaunch`.
                    do {
                        try await messages.send(
                            message,
                            useNativeChat: false,
                            validate: { [weak self] in
                                if await MainActor.run(body: { self == nil || self?.agentScheduleService == nil || self?.agentScheduleService?.isShuttingDown == true }) {
                                    shutdownAborted.setValue(true)
                                    throw CancellationError()
                                }
                                if let deadline = AgentScheduleService.activeDeferDeadline, Date() >= deadline {
                                    let reason = "Deferred retry window expired."
                                    preWriteBusyReason.setValue(reason)
                                    throw AgentSchedulePreWriteBusyError(reason)
                                }
                                if await checkLocalChatDraft(instance) {
                                    let reason = "Target Agent \(instance.displayName) has an unsent local chat draft."
                                    preWriteBusyReason.setValue(reason)
                                    throw AgentSchedulePreWriteBusyError(reason)
                                }
                            },
                            beforeLaunch: { [weak self] in
                                if self == nil || self?.agentScheduleService == nil || self?.agentScheduleService?.isShuttingDown == true {
                                    shutdownAborted.setValue(true)
                                    throw CancellationError()
                                }
                                if let deadline = AgentScheduleService.activeDeferDeadline, Date() >= deadline {
                                    let reason = "Deferred retry window expired."
                                    preWriteBusyReason.setValue(reason)
                                    throw AgentSchedulePreWriteBusyError(reason)
                                }
                                if checkLocalChatDraftSync(instance) {
                                    let reason = "Target Agent \(instance.displayName) has an unsent local chat draft."
                                    preWriteBusyReason.setValue(reason)
                                    throw AgentSchedulePreWriteBusyError(reason)
                                }
                            },
                            onPreWriteBusy: { reason in
                                preWriteBusyReason.setValue(reason)
                            }
                        )
                    } catch {
                        let schedStopped = await MainActor.run { self?.agentScheduleService == nil || self?.agentScheduleService?.isShuttingDown == true }
                        if shutdownAborted.value || messages.isShuttingDown || schedStopped {
                            throw CancellationError()
                        }
                        if let reason = preWriteBusyReason.value {
                            throw AgentSchedulePreWriteBusyError(reason)
                        }
                        throw error
                    }
                    let schedStopped = await MainActor.run { self?.agentScheduleService == nil || self?.agentScheduleService?.isShuttingDown == true }
                    if shutdownAborted.value || messages.isShuttingDown || schedStopped {
                        throw CancellationError()
                    }
                    if let reason = preWriteBusyReason.value {
                        throw AgentSchedulePreWriteBusyError(reason)
                    }
                },
                lookupMessage: { [weak self] id in
                    try await self?.agentMessages?.store.message(id)
                },
                lookupWorkflowArchive: {
                    try await store.snapshot()
                },
                resolveAvailableRooms: { [weak self] in
                    guard let self else { throw AgentScheduleError("The Host is shutting down.", code: "shutting_down") }
                    return try await self.resolveScheduleAvailableRooms()
                },
                resolveRoomCatalog: { [weak self] roomID in
                    guard let self else { throw AgentScheduleError("The Host is shutting down.", code: "shutting_down") }
                    return try await buildRoomWorkflowCatalog(roomID: roomID, localHostID: hostID, peerClient: remotePeerClient).instances
                },
                verifyRoomMembership: { [weak self] roomID, agentIDs, requiresFresh in
                    guard let self else { throw AgentScheduleError("The Host is shutting down.", code: "shutting_down") }
                    let members = agentIDs.map { WorkspaceRoomMember(hostID: $0.hostID, paneID: $0.paneID) }
                    try await self.verifyScheduleRoomMembership(
                        roomID: roomID,
                        members: members,
                        requiresFreshAuthoritative: requiresFresh
                    )
                },
                resolveRoomName: { [weak self] roomID in
                    await MainActor.run { self?.roomWorkflowDisplayName(roomID: roomID) }
                },
                startWorkflow: { [weak self] req in
                    guard let workflowService = await self?.agentWorkflowService else {
                        throw AgentScheduleError("The workflow service is unavailable.", code: "unavailable")
                    }
                    return try await workflowService.start(
                        definitionID: req.definitionID,
                        expectedRevision: req.expectedRevision,
                        requestID: req.requestID,
                        authorizationExpiresAt: req.authorizationExpiresAt,
                        initialInput: req.initialInput,
                        roleBindings: req.roleBindings.isEmpty ? nil : req.roleBindings,
                        roleLaunchSpecs: req.roleLaunchSpecs.isEmpty ? nil : req.roleLaunchSpecs,
                        expectedInstances: req.expectedInstances.isEmpty ? nil : req.expectedInstances,
                        notifyOnAgentCompletion: req.notifyOnAgentCompletion,
                        allowDirectoryMismatch: req.allowDirectoryMismatch,
                        confirmedDirectoryFingerprint: req.confirmedDirectoryFingerprint,
                        forbiddenAutoCreateDirectory: req.forbiddenAutoCreateDirectory,
                        presetOptions: req.presetOptions,
                        startRoomID: req.startRoomID
                    )
                },
                orbieDirectoryPath: {
                    paths.orbieDirectory.path
                },
                deliverNotification: { [weak self] event in
                    let presentation = AgentNotificationPresentation(
                        title: event.title,
                        subtitle: event.subtitle,
                        body: event.body,
                        paneState: nil,
                        agentID: event.agentID,
                        eventType: event.eventType,
                        schedule: event.target,
                        stableEventID: event.eventID
                    )
                    await self?.deliverNotification(presentation, paneID: event.paneID)
                },
                onFailure: { workflowLogger.error("Schedule service error: \($0)") }
            )
            agentScheduleService = scheduleService
            await scheduleService.startMonitoring()
            agentScheduleMessageObserverTask?.cancel()
            if let messageStore = agentMessages?.store {
                agentScheduleMessageObserverTask = Task { [weak scheduleService] in
                    for await _ in await messageStore.changes() {
                        guard !Task.isCancelled, let scheduleService else { return }
                        await scheduleService.evaluateDueSchedules()
                    }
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
        agentScheduleMessageObserverTask?.cancel()
        agentScheduleMessageObserverTask = nil
        agentScheduleWakeObserverTask?.cancel()
        agentScheduleWakeObserverTask = nil
        await agentScheduleService?.shutdown()
        agentScheduleService = nil
        agentScheduleStore = nil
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
        do {
            try await agentWorkflowDelegatedStore?.flushPendingUnconfirmedSubmissions()
        } catch {
            workflowLogger.error("Could not save delegated workflow unconfirmed submission protection before shutdown: \(error.localizedDescription)")
        }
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
                await agentWorkflowDelegatedRuntime?.receiveUnconfirmedSubmission(event, peer: peer)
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

    private struct AutoRecycleAbortedError: Error {
        let reason: String
    }

    func recordHumanTakeoverIfProvisioned(paneID: String, serverID explicitServerID: String? = nil) async {
        let serverID = explicitServerID
            ?? windowManager.paneStates[paneID]?.workspaceIdentity?.serverID
            ?? tmuxService.panes.first(where: { $0.paneId == paneID })?.tmuxServerID
        do {
            try await agentWorkflowStore?.markProvisionedPaneHumanTakenOver(paneID: paneID, serverID: serverID)
        } catch {
            workflowLogger.error("Could not persist workflow human takeover for pane \(paneID): \(error)")
        }
        do {
            try await agentWorkflowDelegatedStore?.markProvisionedPaneHumanTakenOver(paneID: paneID, serverID: serverID)
        } catch {
            workflowLogger.error("Could not persist delegated workflow human takeover for pane \(paneID): \(error)")
        }
    }

    private func verifyLocalRecycleSyncGuards(
        match: WorkflowProvisionedPaneLookup.Match,
        workspaceIdentity: WorkspacePaneIdentity,
        liveAgentID: AgentID?,
        interactionCutoff: Date,
        paneClaim: AgentWorkflowInputGate.Claim? = nil,
        agentReservationEpoch: UInt64? = nil
    ) -> String? {
        if let gate = agentWorkflowInputGate {
            if gate.hasHumanEdit(paneID: match.paneID, since: interactionCutoff) {
                return "Kept open because you interacted with this Agent tab."
            }
            if gate.hasPendingClaimOrActiveOperation(paneID: match.paneID, agentID: liveAgentID) {
                return "Kept open because another active workflow or submission is using this Agent."
            }
            if let liveAgentID, let agentReservationEpoch, gate.reservationEpoch(for: liveAgentID) != agentReservationEpoch {
                return "Kept open because another active workflow reserved this Agent."
            }
            if let paneClaim, (try? gate.validate(paneClaim)) == nil {
                return "Kept open because terminal input changed before closing this Agent tab."
            }
        }
        if let liveAgentID, orbiters?.agents.contains(where: { $0.agentID == liveAgentID || $0.pane?.paneID == workspaceIdentity.paneID }) == true {
            return "Kept open because this tab belongs to an Orbiter."
        }
        if let paneState = windowManager.paneStates[match.paneID] {
            if let currentIdentity = paneState.workspaceIdentity, !currentIdentity.isSamePane(as: workspaceIdentity) {
                return "Kept open because the tab's workspace identity changed."
            }
            if paneState.orbieHostID != nil {
                return "Kept open because this tab belongs to Orbie."
            }
            if let session = paneState.agentSession {
                if session.needsHumanResponse || session.hasPendingQuestions || session.state.openForm != nil {
                    return "Kept open because the Agent has an open question or approval."
                }
                if session.isWorking {
                    return "Kept open because the Agent was still busy when the workflow ended. Close it manually when done."
                }
            }
        }
        return nil
    }

    private func verifyLocalRecyclePreconditions(
        creationID: UUID,
        runID: UUID,
        match: WorkflowProvisionedPaneLookup.Match,
        workspaceIdentity: WorkspacePaneIdentity,
        liveAgentID: AgentID?,
        pluginID: String,
        boundAgentID: AgentID?,
        boundProcessRuntimeID: String?,
        boundConversationID: String?,
        interactionCutoff: Date
    ) async -> (skipReason: String?, paneClaim: AgentWorkflowInputGate.Claim?, agentReservationEpoch: UInt64?) {
        let paneClaim = agentWorkflowInputGate?.claim(paneID: match.paneID)
        let agentReservationEpoch = liveAgentID.map { agentWorkflowInputGate?.reservationEpoch(for: $0) } ?? nil
        if let reason = verifyLocalRecycleSyncGuards(
            match: match,
            workspaceIdentity: workspaceIdentity,
            liveAgentID: liveAgentID,
            interactionCutoff: interactionCutoff
        ) {
            return (reason, paneClaim, agentReservationEpoch)
        }
        if let store = agentWorkflowStore, let archive = try? await store.snapshot() {
            if let roleRecord = archive.runs.first(where: { $0.id == runID })?.provisionedRoles?.values.first(where: { $0.creationID == creationID }) {
                if roleRecord.humanTakenOver == true {
                    return ("Kept open because you interacted with this Agent tab.", paneClaim, agentReservationEpoch)
                }
                if roleRecord.recycleStatus == .skipped {
                    return (
                        roleRecord.recycleDetail ?? "Kept open because auto-recycle was already skipped for this Agent tab.",
                        paneClaim,
                        agentReservationEpoch
                    )
                }
                if roleRecord.recycleStatus == .recycled {
                    return ("Kept open because auto-recycle was already resolved for this Agent tab.", paneClaim, agentReservationEpoch)
                }
            }
            let latchedInQueue = archive.pendingAutoRecycles?.contains {
                $0.creationID == creationID && $0.humanTakenOver == true
            } == true
            if latchedInQueue {
                return ("Kept open because you interacted with this Agent tab.", paneClaim, agentReservationEpoch)
            }
            let occupiedByOtherRun = archive.runs.contains { other in
                guard other.id != runID, !other.status.isTerminal else { return false }
                if other.instances.contains(where: { $0.workspacePane.isSamePane(as: workspaceIdentity) || (liveAgentID != nil && $0.agentID == liveAgentID) }) {
                    return true
                }
                if other.provisionedRoles?.values.contains(where: { $0.paneID == match.paneID && $0.serverID == match.serverID }) == true {
                    return true
                }
                return false
            }
            if occupiedByOtherRun {
                return ("Kept open because another active workflow is using this Agent.", paneClaim, agentReservationEpoch)
            }
        }
        if let delegatedStore = agentWorkflowDelegatedStore, let delegatedArchive = try? await delegatedStore.snapshot() {
            if delegatedArchive.provisionedPanes?[creationID]?.humanTakenOver == true {
                return ("Kept open because you interacted with this Agent tab.", paneClaim, agentReservationEpoch)
            }
            if case let .skipped(reason) = delegatedArchive.provisionedPanes?[creationID]?.recycleOutcome {
                return (reason, paneClaim, agentReservationEpoch)
            }
            let nowDate = Date()
            let occupiedByDelegated = delegatedArchive.reservations.values.contains { reservation in
                reservation.runID != runID && reservation.authorizationExpiresAt > nowDate
                    && (liveAgentID.map { reservation.agentIDs.contains($0) } == true)
            } || delegatedArchive.invocations.values.contains { invocation in
                invocation.runID != runID && !invocation.status.isTerminal
                    && invocation.instance.workspacePane.isSamePane(as: workspaceIdentity)
            }
            if occupiedByDelegated {
                return ("Kept open because a cross-Host workflow is using this Agent.", paneClaim, agentReservationEpoch)
            }
        }
        if let liveAgentID {
            do {
                try await checkAgentMessageOccupancy(liveAgentID)
            } catch {
                return ("Kept open because the Agent has an active message or task.", paneClaim, agentReservationEpoch)
            }
        }
        let liveInstances: [AgentWorkflowInstance]
        do {
            liveInstances = try await agentWorkflowService?.refreshInstancesCatalog() ?? []
        } catch {
            return ("Kept open because the Agent's live state could not be verified safely.", paneClaim, agentReservationEpoch)
        }
        // R1: Always require positive live process provenance and idle readiness verification —
        // never close an unbound launching tab whose process was replaced, failed, or unverified.
        guard let live = liveInstances.first(where: { $0.workspacePane.isSamePane(as: workspaceIdentity) }) else {
            return ("Kept open because the Agent process could not be verified in this tab.", paneClaim, agentReservationEpoch)
        }
        guard live.pluginID == pluginID else {
            return ("Kept open because a different Agent engine is now running in this tab.", paneClaim, agentReservationEpoch)
        }
        guard
            let expectedProcessRuntimeID = boundProcessRuntimeID,
            !expectedProcessRuntimeID.isEmpty,
            live.processRuntimeID == expectedProcessRuntimeID else {
            return ("Kept open because the Agent process changed or could not be verified as the original launch.", paneClaim, agentReservationEpoch)
        }
        if let boundConversationID, !boundConversationID.isEmpty {
            guard !live.conversationID.isEmpty, live.conversationID == boundConversationID else {
                return ("Kept open because the Agent switched conversations.", paneClaim, agentReservationEpoch)
            }
        }
        if let boundAgentID, live.agentID != boundAgentID {
            return ("Kept open because the Agent identity changed.", paneClaim, agentReservationEpoch)
        }
        if live.capabilityIssue != nil {
            return ("Kept open because the Agent's live state could not be verified safely.", paneClaim, agentReservationEpoch)
        }
        switch live.readiness {
        case .ready:
            break
        case .busy:
            return ("Kept open because the Agent was still busy when the workflow ended. Close it manually when done.", paneClaim, agentReservationEpoch)
        case .draft:
            return ("Kept open because the Agent terminal has an unsent draft.", paneClaim, agentReservationEpoch)
        case .awaitingHuman:
            return ("Kept open because the Agent is waiting for your input.", paneClaim, agentReservationEpoch)
        case .unavailable:
            return ("Kept open because the Agent's live readiness could not be verified safely.", paneClaim, agentReservationEpoch)
        }
        // R3/#3: Re-check message occupancy and both local & delegated terminal skip/takeover
        // after `refreshInstancesCatalog()` so a concurrent chat, drain, or reservation release
        // cannot slip past the earlier check before `killPane`.
        if let store = agentWorkflowStore, let archive = try? await store.snapshot() {
            if let roleRecord = archive.runs.first(where: { $0.id == runID })?.provisionedRoles?.values.first(where: { $0.creationID == creationID }) {
                if roleRecord.humanTakenOver == true {
                    return ("Kept open because you interacted with this Agent tab.", paneClaim, agentReservationEpoch)
                }
                if roleRecord.recycleStatus == .skipped {
                    return (
                        roleRecord.recycleDetail ?? "Kept open because auto-recycle was already skipped for this Agent tab.",
                        paneClaim,
                        agentReservationEpoch
                    )
                }
                if roleRecord.recycleStatus == .recycled {
                    return ("Kept open because auto-recycle was already resolved for this Agent tab.", paneClaim, agentReservationEpoch)
                }
            }
            if archive.pendingAutoRecycles?.contains(where: { $0.creationID == creationID && $0.humanTakenOver == true }) == true {
                return ("Kept open because you interacted with this Agent tab.", paneClaim, agentReservationEpoch)
            }
        }
        if let delegatedStore = agentWorkflowDelegatedStore, let delegatedArchive = try? await delegatedStore.snapshot() {
            if delegatedArchive.provisionedPanes?[creationID]?.humanTakenOver == true {
                return ("Kept open because you interacted with this Agent tab.", paneClaim, agentReservationEpoch)
            }
            if case let .skipped(reason) = delegatedArchive.provisionedPanes?[creationID]?.recycleOutcome {
                return (reason, paneClaim, agentReservationEpoch)
            }
        }
        if let liveAgentID {
            do {
                try await checkAgentMessageOccupancy(liveAgentID)
            } catch {
                return ("Kept open because the Agent has an active message or task.", paneClaim, agentReservationEpoch)
            }
        }
        if let reason = verifyLocalRecycleSyncGuards(
            match: match,
            workspaceIdentity: workspaceIdentity,
            liveAgentID: liveAgentID,
            interactionCutoff: interactionCutoff,
            paneClaim: paneClaim,
            agentReservationEpoch: agentReservationEpoch
        ) {
            return (reason, paneClaim, agentReservationEpoch)
        }
        return (nil, paneClaim, agentReservationEpoch)
    }

    /// Executes safety-checked, atomic auto-recycle of a single auto-created workflow pane
    /// without creating an Archived Agents record (D2/D3 + User Ruling on Busy).
    func recycleLocalProvisionedPane(
        creationID: UUID,
        runID: UUID,
        paneID expectedPaneID: String?,
        serverID expectedServerID: String?,
        pluginID: String,
        boundAgentID: AgentID?,
        boundProcessRuntimeID: String?,
        boundConversationID: String?,
        humanTakenOver: Bool,
        startedAt: Date? = nil,
        enqueuedAt: Date
    ) async -> RemoteWorkflowRecycleOutcome {
        do {
            return try await recycleLocalProvisionedPaneCore(
                creationID: creationID,
                runID: runID,
                paneID: expectedPaneID,
                serverID: expectedServerID,
                pluginID: pluginID,
                boundAgentID: boundAgentID,
                boundProcessRuntimeID: boundProcessRuntimeID,
                boundConversationID: boundConversationID,
                humanTakenOver: humanTakenOver,
                startedAt: startedAt,
                enqueuedAt: enqueuedAt,
                authorizationGuard: nil
            )
        } catch {
            return .skipped(reason: "Kept open because auto-recycle failed safety verification (\(error.localizedDescription)).")
        }
    }

    package func recycleLocalProvisionedPaneCore(
        creationID: UUID,
        runID: UUID,
        paneID expectedPaneID: String?,
        serverID expectedServerID: String?,
        pluginID: String,
        boundAgentID: AgentID?,
        boundProcessRuntimeID: String?,
        boundConversationID: String?,
        humanTakenOver: Bool,
        startedAt: Date? = nil,
        enqueuedAt: Date,
        authorizationGuard: AgentWorkflowDelegatedRuntime.RecycleAuthorizationGuard?
    ) async throws -> RemoteWorkflowRecycleOutcome {
        if humanTakenOver {
            return .skipped(reason: "Kept open because you interacted with this Agent tab.")
        }
        let interactionCutoff = startedAt ?? enqueuedAt
        // Lookup strictly by `@ctrlx-creation-id` (never fallback to raw tmux pane ID reuse).
        let listing: ProcessResult
        do {
            listing = try await tmuxService.runTmuxCommand(["list-panes", "-a", "-F", WorkflowProvisionedPaneLookup.listFormat])
        } catch {
            return .retryLater(reason: "Could not inspect tmux panes for auto-recycle: \(error.localizedDescription)")
        }
        try await authorizationGuard?.verifyAsync()
        let lookup: WorkflowProvisionedPaneLookup.Result
        do {
            lookup = try WorkflowProvisionedPaneLookup.resolve(
                listing: listing,
                confirmedNoServer: tmuxService.confirmedNoServer(listing),
                creationID: creationID,
                savedPaneID: nil,
                savedServerID: nil
            )
        } catch {
            return .skipped(reason: "Kept open because the auto-created tab could not be uniquely verified (\(error.localizedDescription)).")
        }
        let match: WorkflowProvisionedPaneLookup.Match
        switch lookup {
        case let .found(found):
            match = found
        case .notFound:
            if expectedPaneID == nil, Date().timeIntervalSince(enqueuedAt) < 60 {
                return .retryLater(reason: "Waiting for launching tab before auto-recycle.")
            }
            return .recycled(detail: "Tab already closed.")
        }
        if let expectedServerID, !expectedServerID.isEmpty, match.serverID != expectedServerID {
            return .skipped(reason: "Kept open because the tmux server identity did not match.")
        }
        let refreshedPanes = await tmuxService.refreshPanes()
        windowManager.updatePaneStates(from: refreshedPanes)
        try await authorizationGuard?.verifyAsync()
        guard
            let livePane = refreshedPanes.first(where: {
                $0.paneId == match.paneID && ($0.workspaceIdentity?.serverID ?? $0.tmuxServerID) == match.serverID
            }),
            let workspaceIdentity = livePane.workspaceIdentity else {
            return .skipped(reason: "Kept open because the tab's workspace identity could not be verified.")
        }
        if livePane.orbieHostID != nil {
            return .skipped(reason: "Kept open because this tab belongs to Orbie.")
        }
        let localHostID = agentRuntimeCatalog?.hostID ?? workspaceRecovery?.hostID
        let liveAgentID = localHostID.map { AgentID(hostID: $0, paneID: workspaceIdentity.paneID) }
        let initialCheck = await verifyLocalRecyclePreconditions(
            creationID: creationID,
            runID: runID,
            match: match,
            workspaceIdentity: workspaceIdentity,
            liveAgentID: liveAgentID,
            pluginID: pluginID,
            boundAgentID: boundAgentID,
            boundProcessRuntimeID: boundProcessRuntimeID,
            boundConversationID: boundConversationID,
            interactionCutoff: interactionCutoff
        )
        try await authorizationGuard?.verifyAsync()
        if let reason = initialCheck.skipReason {
            return .skipped(reason: reason)
        }
        // R3/#1: Re-verify inside the serialized workspace close lock (async refresh + remote
        // delegation authorization + sync MainActor guard + atomic permit immediately before
        // tmux kill-pane) so concurrent human input, new occupancy, or delegation revocation
        // cannot slip in during close preparation.
        var lockedPaneClaim = initialCheck.paneClaim
        var lockedAgentEpoch = initialCheck.agentReservationEpoch
        do {
            try await tmuxService.killPane(
                match.paneID,
                expectedWorkspacePane: workspaceIdentity,
                expectedCreationID: creationID,
                skipArchive: true,
                refreshBeforePhysicalCloseCheck: { [self] in
                    let recheck = await verifyLocalRecyclePreconditions(
                        creationID: creationID,
                        runID: runID,
                        match: match,
                        workspaceIdentity: workspaceIdentity,
                        liveAgentID: liveAgentID,
                        pluginID: pluginID,
                        boundAgentID: boundAgentID,
                        boundProcessRuntimeID: boundProcessRuntimeID,
                        boundConversationID: boundConversationID,
                        interactionCutoff: interactionCutoff
                    )
                    lockedPaneClaim = recheck.paneClaim
                    lockedAgentEpoch = recheck.agentReservationEpoch
                    if let authorizationGuard {
                        try await authorizationGuard.verifyAsync()
                    }
                    if let reason = recheck.skipReason {
                        throw AutoRecycleAbortedError(reason: reason)
                    }
                },
                beforePhysicalCloseCheck: { [self] in
                    if let authorizationGuard {
                        try authorizationGuard.verifySync()
                    }
                    if let reason = verifyLocalRecycleSyncGuards(
                        match: match,
                        workspaceIdentity: workspaceIdentity,
                        liveAgentID: liveAgentID,
                        interactionCutoff: interactionCutoff,
                        paneClaim: lockedPaneClaim,
                        agentReservationEpoch: lockedAgentEpoch
                    ) {
                        throw AutoRecycleAbortedError(reason: reason)
                    }
                },
                launchPhysicalClose: { [self] start in
                    if let gate = agentWorkflowInputGate {
                        try gate.launchPhysicalClose(
                            paneID: match.paneID,
                            interactionCutoff: interactionCutoff,
                            agentID: liveAgentID,
                            paneClaim: lockedPaneClaim,
                            expectedReservationEpoch: lockedAgentEpoch
                        ) {
                            if let authorizationGuard {
                                try authorizationGuard.performClose(start)
                            } else {
                                try start()
                            }
                        }
                    } else if let authorizationGuard {
                        try authorizationGuard.performClose(start)
                    } else {
                        try start()
                    }
                }
            )
        } catch let revoked as AgentWorkflowDelegatedRuntime.RecycleAuthorizationRevokedError {
            throw AgentWorkflowError(revoked.message)
        } catch let aborted as AutoRecycleAbortedError {
            return .skipped(reason: aborted.reason)
        } catch let notWritten as AgentWorkflowInputNotWritten {
            return .skipped(reason: notWritten.reason)
        } catch {
            // Re-check if the pane already disappeared concurrently.
            let postPanes = await tmuxService.refreshPanes()
            windowManager.updatePaneStates(from: postPanes)
            if !postPanes.contains(where: { $0.workspaceIdentity?.isSamePane(as: workspaceIdentity) == true }) {
                await connectedViewerManager?.pushSessionStateToAll()
                return .recycled(detail: "Tab already closed.")
            }
            return .skipped(reason: "Kept open because closing the tab failed safety verification (\(error.localizedDescription)).")
        }
        windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
        await connectedViewerManager?.pushSessionStateToAll()
        return .recycled(detail: nil)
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

    package func isAwaitingInitialNativeControlBootstrap(_ instance: AgentWorkflowInstance) -> Bool {
        guard instance.pluginID == CodexPluginCore.pluginID, instance.conversationID.isEmpty else {
            return false
        }
        return nativeControlIdentity(
            pluginID: instance.pluginID,
            paneID: instance.paneID,
            processID: String(instance.processID),
            runtimeID: instance.processRuntimeID
        )?.state == .initialUnbound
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
            if !chatFollowUp, inspection.readiness == .ready, isAwaitingInitialNativeControlBootstrap(updated) {
                updated.readiness = .unavailable
                updated.inputIssue = "The Agent is still starting up. Wait for startup to finish and try again."
                return (updated, false)
            }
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

    package func inspectWorkflowRecoveryReadiness(_ instance: AgentWorkflowInstance) async throws -> AgentWorkflowInstance {
        let verified = try await inspectWorkflowInstance(
            instance,
            verifyNativeWriter: !instance.conversationID.isEmpty,
            allowsFirstSubmission: true
        )
        return try await inspectWorkflowReadiness(verified)
    }

    /// Revalidate process, stable pane and native conversation at the operation
    /// boundary. A label, saved native ID or reused tmux pane alone is insufficient.
    package func inspectWorkflowInstance(
        _ instance: AgentWorkflowInstance,
        verifyNativeWriter: Bool = false,
        requireActiveSession: Bool = false,
        allowsFirstSubmission: Bool? = nil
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
            return try await inspectWorkflowCapabilities(
                live,
                provider: provider,
                allowsFirstSubmission: allowsFirstSubmission ?? (!verifyNativeWriter && !requireActiveSession)
            )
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
