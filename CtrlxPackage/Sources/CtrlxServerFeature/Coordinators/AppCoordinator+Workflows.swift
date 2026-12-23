import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

private let workflowLogger = Logger(label: "com.jicezeng.ctrlx.workflows")

extension AppCoordinator {
    func localWorkflowEndpoint() -> AgentWorkflowEndpoint {
        AgentWorkflowEndpoint(
            id: "local", name: "This Mac", connected: { true },
            supported: { true }
        ) { [weak self] request in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await handleAgentWorkflowRequest(request)
        }
    }

    func handleAgentWorkflowRequest(_ request: ManageAgentWorkflows, operatorName: String = "Host") async throws -> AgentWorkflowResponse {
        guard let agentWorkflowService else {
            throw AgentWorkflowError(agentWorkflowStartupError ?? "Workflows are still starting on this Mac. Try again shortly.")
        }
        return try await agentWorkflowService.handle(request, operatorName: operatorName)
    }

    func setupAgentWorkflows() async {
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
            let notifications = AgentWorkflowNotificationDelivery(store: store, destinations: { [weak self] in
                await self?.workflowNotificationDestinations() ?? []
            }, send: { [weak self] event, destination in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                try await submitWorkflowNotification(event, destination: destination)
            })
            agentWorkflowNotifications = notifications
            agentWorkflowAgentService = AgentWorkflowAgentService(store: store, inspect: { [weak self] instance in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await inspectWorkflowInstance(instance, verifyNativeWriter: true)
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
            let runner = AgentWorkflowRunner(store: store, transport: delivery.transport, onFailure: { workflowLogger.error("\($0)") })
            agentWorkflowRunner = runner
            let recoveryTranscripts = CodexProcessSessionReader()
            let recovery = AgentWorkflowResultRecovery(store: store, inspect: { [weak self] instance in
                guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                return try await inspectWorkflowInstance(instance, verifyNativeWriter: true)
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
                return try await automaticallyResumeWorkflowAgent(call, instance: instance, gate: gate, claim: claim, authorizeTrust: authorizeTrust, validate: validate)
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
                return try await catalog.snapshot(refresh: true).map(AgentWorkflowObservation.init)
            }, schedule: { await runner.schedule(runID: $0) }, checkInputOwner: { [weak self] id in try await self?.checkAgentMessageOccupancy(id) }, synchronizeEvents: { [weak self] id in
                guard let self else { throw AgentWorkflowInspectionUnavailable() }
                try await synchronizeWorkflowEvents(id, allowingStoppedReplay: true)
            }, resumeStep: { invocation, instance in
                try await delivery.resumeStep(invocation, instance: instance)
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
            }, automaticResume: automaticResume, retryConfiguration: { [settings = self.settings] in
                await MainActor.run { settings.workflowRetryConfiguration }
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

    func stopAgentWorkflows() async {
        await feishu?.shutdown()
        feishu = nil
        tmuxService.onAgentPromptLaunch = nil
        await agentPromptMonitor?.shutdown()
        agentPromptMonitor = nil
        agentMessageAutoResume = nil
        await agentChatIndex?.stop()
        agentChatIndex = nil
        await stopAgentHandoff()
        agentWorkflowPresentationTask?.cancel()
        agentWorkflowPresentationTask = nil
        _ = windowManager.applyWorkflowPresentation([:])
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
        agentWorkflowNotifications = nil
        pendingClosedWorkflowApprovalsByPane.removeAll()
        tmuxService.workflowInputGate = nil
        controlClientManager.workflowInputGate = nil
    }

    func handleAgentWorkflowEvent(_ event: PluginEvent, peer: PluginIngressPeer, unconfirmedSubmission: Bool = false) async {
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

    func suppressesWorkflowAgentCompletion(_ event: PluginEvent, peer: PluginIngressPeer) async -> Bool {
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

    func pauseAgentWorkflows(paneID: String, reason: String) async {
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

    func inspectWorkflowInput(_ instance: AgentWorkflowInstance) async throws -> AgentWorkflowInstance {
        let live = try await inspectWorkflowInstance(instance)
        return try await inspectWorkflowReadiness(live)
    }

    func inspectWorkflowReadiness(_ instance: AgentWorkflowInstance, chatFollowUp: Bool = false) async throws -> AgentWorkflowInstance {
        var live = instance
        live.inputIssue = nil
        guard live.capabilityIssue == nil else { return live }
        if
            !chatFollowUp, CodexProcessSessionReader.supports(pluginID: live.pluginID),
            windowManager.paneStates[live.paneID]?.agentSession?.state == .working,
            let turn = try await agentWorkflowStore?.turnAwaitingStop(for: live),
            windowManager.currentAgentBinding(forPane: live.paneID)?.matches(live) == true,
            windowManager.paneStates[live.paneID]?.claudeSessionID == live.conversationID,
            await windowManager.reconcileFinishedTurn(forPane: live.paneID, workflowTurn: turn) {
            await windowManager.onAgentProcessReconciliationChanged?()
        }
        guard
            let pane = windowManager.paneStates[instance.paneID],
            let provider = pluginRegistry?.core(instance.pluginID) as? any AgentWorkflowProviding else {
            throw AgentWorkflowError("The Agent is no longer available.")
        }
        if pane.agentSession?.state.openForm != nil || (chatFollowUp && pane.agentSession?.hasPendingQuestions == true) {
            live.readiness = .awaitingHuman
        } else if try await agentWorkflowStore?.hasAskedQuestion(for: live) == true {
            live.readiness = .busy
        } else if try await agentWorkflowStore?.isStagingInput(for: live) == true {
            live.readiness = .busy
        } else if !chatFollowUp && pane.agentSession?.state.isActiveWorking == true {
            live.readiness = .busy
        } else if pane.editorSession != nil || !recoveredWorkspaceDrafts.localDrafts(paneID: instance.paneID).isEmpty {
            live.readiness = .draft
        } else {
            @Dependency(AgentSessionIdentityClient.self) var identities
            let workflowAllowsBinding = try await agentWorkflowStore?.allowsInitialConversationBinding(for: live) == true
            let allowsInitialBinding = AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: live.pluginID) && live.conversationID.isEmpty || workflowAllowsBinding
            let issue = await identities.workflowInputIssue(for: live, allowsInitialBinding: allowsInitialBinding)
            try Task.checkCancellation()
            if let issue {
                live.readiness = .unavailable
                live.capabilityIssue = issue
                return live
            }
            try AgentWorkflowComposerInspection.apply(
                await tmuxService.captureWorkflowTerminal(instance, composer: provider.workflowComposer), composer: provider.workflowComposer, to: &live
            )
        }
        return live
    }

    func handleWorkflowAgentCommand(_ request: JSONRPCRequest, peer: PluginIngressPeer?) async -> JSONRPCResponse {
        guard let agentWorkflowAgentService else {
            return .internalError(id: request.id, "Workflow storage is not ready on this Host.")
        }
        return await agentWorkflowAgentService.handle(request, peer: peer)
    }

    /// Revalidate process, stable pane and native conversation at the operation
    /// boundary. A label, saved native ID or reused tmux pane alone is insufficient.
    func inspectWorkflowInstance(_ instance: AgentWorkflowInstance, verifyNativeWriter: Bool = false) async throws -> AgentWorkflowInstance {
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
        if verifyNativeWriter, CodexProcessSessionReader.supports(pluginID: instance.pluginID) {
            // The first submission can precede SessionStart. Its actual CLI
            // writer verifies the thread independently of the old UI/cache ID.
            guard await identities.codexOwnsSession(String(instance.processID), instance.processRuntimeID, instance.conversationID) else {
                throw AgentWorkflowInspectionUnavailable()
            }
        } else if !instance.conversationID.isEmpty || !AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: instance.pluginID) {
            guard let state = windowManager.paneStates[instance.paneID] else { throw AgentWorkflowInspectionUnavailable() }
            guard
                let native = await identities.currentIdentity(in: state, detected: current),
                pane.binding.matches(native), native.source.sessionID == instance.conversationID,
                windowManager.paneStates[instance.paneID].flatMap(AgentForkSource.init(pane:)) == native.source else {
                throw AgentWorkflowError("Cannot verify the Agent's current process and conversation.")
            }
        }
        guard identities.runtimeID(String(instance.processID)) == instance.processRuntimeID else { throw AgentWorkflowInspectionUnavailable() }
        var live = instance
        live.workspacePane = pane.binding.workspacePane
        live.workingDirectory = pane.info.currentPath
        return try await inspectWorkflowCapabilities(live, provider: provider, allowsFirstSubmission: !verifyNativeWriter)
    }

    func captureWorkflowAgentBinding(paneID: String, detected: TmuxService.DetectedAgentPane) async throws -> (binding: AgentProcessBinding, info: PaneInfo) {
        do {
            return try await captureAgentBinding(paneID: paneID, detected: detected)
        } catch is AgentForkError {
            // The process can exit between ps and kernel identity reads. Let
            // workflow verification retry within its existing time limit.
            throw AgentWorkflowInspectionUnavailable()
        }
    }

    func inspectWorkflowCapabilities(
        _ instance: AgentWorkflowInstance, provider: any AgentWorkflowProviding, allowsFirstSubmission: Bool = true
    ) async throws -> AgentWorkflowInstance {
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        var live = instance
        do {
            let invocation = try await processes.invocation(String(instance.processID), instance.processRuntimeID)
            live.capabilityIssue = provider.workflowRuntimeIssue(cliVersion: invocation.version)
        } catch is CancellationError {
            throw CancellationError()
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
    func flushWorkflowNotifications() async {
        do { try await agentWorkflowNotifications?.flush() }
        catch { workflowLogger.error("Workflow notification bookkeeping failed: \(error)") }
    }

    func workflowNotificationDestinations() -> [String] {
        ["local"] + settings.pairedViewers.flatMap { ["push:\($0.id)", "live:\($0.id)"] }
    }

    struct WorkflowApprovalIdentity: Equatable, Sendable {
        let agentID: AgentID
        let runtimeID: String
        let conversationID: String
    }

    struct PendingClosedWorkflowApprovals: Equatable, Sendable {
        let identity: WorkflowApprovalIdentity
        var requestIDs: Set<String>
    }

    func workflowApprovalIdentity(forPane paneID: String?) -> WorkflowApprovalIdentity? {
        guard
            let paneID,
            let pane = windowManager.paneStates[paneID],
            let agentID = agentID(forPane: paneID),
            let runtimeID = pane.agentSession?.processRuntimeID,
            let conversationID = pane.claudeSessionID else { return nil }
        return .init(agentID: agentID, runtimeID: runtimeID, conversationID: conversationID)
    }

    /// Records closed same-pane approval request IDs for the verified Agent
    /// identity without discarding them until `store.resolveApproval` runs, so
    /// direct replacements (`A → B`) and interleaved callbacks (`A → working → B`)
    /// still clear `A` once the final approval closes.
    func recordPendingClosedWorkflowApprovals(
        paneID: String?,
        previousRequestID: String?,
        previousIdentity: WorkflowApprovalIdentity?,
        newRequestID: String?,
        currentIdentity: WorkflowApprovalIdentity?
    ) -> (requestIDs: Set<String>, identity: WorkflowApprovalIdentity)? {
        guard let paneID else { return nil }
        guard let currentIdentity else {
            pendingClosedWorkflowApprovalsByPane.removeValue(forKey: paneID)
            return nil
        }

        var entry = pendingClosedWorkflowApprovalsByPane[paneID]
        if entry?.identity != currentIdentity {
            entry = nil
        }

        if
            let previousRequestID,
            previousRequestID != newRequestID,
            previousIdentity == currentIdentity {
            if entry == nil {
                entry = .init(identity: currentIdentity, requestIDs: [])
            }
            entry?.requestIDs.insert(previousRequestID)
        }

        if let newRequestID {
            entry?.requestIDs.remove(newRequestID)
            if let entry, !entry.requestIDs.isEmpty {
                pendingClosedWorkflowApprovalsByPane[paneID] = entry
            } else {
                pendingClosedWorkflowApprovalsByPane.removeValue(forKey: paneID)
            }
            return nil
        }

        guard let entry, !entry.requestIDs.isEmpty else {
            pendingClosedWorkflowApprovalsByPane.removeValue(forKey: paneID)
            return nil
        }
        pendingClosedWorkflowApprovalsByPane[paneID] = entry
        return (entry.requestIDs, currentIdentity)
    }

    func resolveWorkflowApprovalIfNeeded(
        paneID: String?,
        closingRequestIDs: Set<String>,
        identity: WorkflowApprovalIdentity? = nil
    ) async {
        guard
            !closingRequestIDs.isEmpty,
            let paneID,
            let store = agentWorkflowStore,
            let pane = windowManager.paneStates[paneID],
            let liveIdentity = workflowApprovalIdentity(forPane: paneID) else { return }
        if let identity, identity != liveIdentity {
            if pendingClosedWorkflowApprovalsByPane[paneID]?.identity != liveIdentity {
                pendingClosedWorkflowApprovalsByPane.removeValue(forKey: paneID)
            }
            return
        }

        let liveOpenApprovalRequestID = pane.agentSession?.state.openApprovalRequestID
        if let liveOpenApprovalRequestID {
            // Preserve closed request IDs (excluding the currently open approval)
            // so closing the live approval still reconciles an earlier pause.
            let deferred = closingRequestIDs.subtracting([liveOpenApprovalRequestID])
            if !deferred.isEmpty {
                var entry = pendingClosedWorkflowApprovalsByPane[paneID]
                if entry?.identity != liveIdentity {
                    entry = .init(identity: liveIdentity, requestIDs: [])
                }
                entry?.requestIDs.formUnion(deferred)
                entry?.requestIDs.remove(liveOpenApprovalRequestID)
                if let entry, !entry.requestIDs.isEmpty {
                    pendingClosedWorkflowApprovalsByPane[paneID] = entry
                }
            }
            return
        }

        var requestIDsToResolve = closingRequestIDs
        if let pending = pendingClosedWorkflowApprovalsByPane[paneID] {
            if pending.identity == liveIdentity {
                requestIDsToResolve.formUnion(pending.requestIDs)
            } else {
                pendingClosedWorkflowApprovalsByPane.removeValue(forKey: paneID)
            }
        }
        guard !requestIDsToResolve.isEmpty else { return }

        let openApprovals: [AgentWorkflowStore.OpenApproval] = windowManager.paneStates.values.compactMap { other in
            guard
                let otherState = other.agentSession?.state,
                let requestID = otherState.openApprovalRequestID,
                let otherIdentity = workflowApprovalIdentity(forPane: other.paneId) else { return nil }
            let detail: String? = switch otherState {
            case let .awaitingPermission(request, _):
                NotificationCopy.preview("\(request.title): \(request.description)")
            case let .awaitingPlanApproval(request, _):
                NotificationCopy.preview("\(request.title): \(request.plan)")
            default:
                nil
            }
            return .init(
                agentID: otherIdentity.agentID,
                runtimeID: otherIdentity.runtimeID,
                conversationID: otherIdentity.conversationID,
                paneID: other.paneId,
                requestID: requestID,
                detail: detail
            )
        }
        do {
            let resolution = try await store.resolveApproval(
                agentID: liveIdentity.agentID,
                runtimeID: liveIdentity.runtimeID,
                conversationID: liveIdentity.conversationID,
                openApprovalRequestID: liveOpenApprovalRequestID,
                closingRequestIDs: requestIDsToResolve,
                openApprovals: openApprovals
            )
            if var pending = pendingClosedWorkflowApprovalsByPane[paneID], pending.identity == liveIdentity {
                pending.requestIDs.subtract(requestIDsToResolve)
                if pending.requestIDs.isEmpty {
                    pendingClosedWorkflowApprovalsByPane.removeValue(forKey: paneID)
                } else {
                    pendingClosedWorkflowApprovalsByPane[paneID] = pending
                }
            }
            if resolution.modified {
                let archive = try await store.snapshot()
                await publishWorkflowPresentation(archive)
            }
            for runID in resolution.resumedRunIDs {
                await agentWorkflowRunner?.schedule(runID: runID)
            }
        } catch {
            workflowLogger.error("Could not resolve workflow approval: \(error)")
        }
    }

    func publishWorkflowPresentation(_ archive: AgentWorkflowArchive) async {
        let statuses = AgentWorkflowPaneStatus.presentations(
            runs: archive.runs, hostID: archive.hostID,
            attentionRunIDs: Set(archive.notifications?.values.filter(\.needsAttention).map { $0.target.runID } ?? [])
        )
        if windowManager.applyWorkflowPresentation(statuses) {
            await connectedViewerManager?.pushSessionStateToAll()
        }
        await broadcastBadgeDecreaseIfNeeded()
    }

    func submitWorkflowNotification(_ event: AgentWorkflowNotification, destination: String) async throws {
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
