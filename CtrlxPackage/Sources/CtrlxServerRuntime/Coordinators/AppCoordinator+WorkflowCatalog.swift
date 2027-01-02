import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    package func recordWorkflowBridge(_ event: PluginEvent, peer: PluginIngressPeer) async throws {
        @Dependency(AgentSessionIdentityClient.self) var identities
        guard
            event.workflowBridgeVersion != nil, let paneID = event.tmuxPane,
            let catalog = agentRuntimeCatalog, let registry = pluginRegistry,
            registry.core(event.pluginID) is any AgentWorkflowProviding else { return }
        guard await !catalog.hasBridgeObservation(event, peer: peer) else { return }
        guard
            let detected = await tmuxService.detectAgentPanesIfAvailable(
                processNamesByPlugin: registry.processNamesByPlugin, refreshSnapshot: true
            ),
            let candidate = detected[paneID], candidate.pluginID == event.pluginID,
            candidate.processIDs.count == 1,
            let process = candidate.processIDs.first, let pid = Int32(process),
            let runtime = identities.runtimeID(process) else { return }
        try await catalog.recordBridge(event, processID: pid, runtimeID: runtime, peer: peer)
    }

    package func scanWorkflowInstances(previous: [AgentWorkflowInstance], hostID: UUID) async throws -> [AgentWorkflowObservation] {
        @Dependency(AgentSessionIdentityClient.self) var identities
        guard let registry = pluginRegistry else { throw AgentWorkflowError("Agent plugins are not ready.") }
        guard
            let detected = await windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: registry.processNamesByPlugin, refreshSnapshot: true
            ) else {
            try Task.checkCancellation()
            throw AgentWorkflowInspectionUnavailable()
        }

        var observations: [AgentWorkflowObservation] = []
        var candidates: [(instance: AgentWorkflowInstance, provider: any AgentWorkflowProviding)] = []
        var observedByPane: [String: AgentStartupComposerSettleTracker.ProcessIdentity] = [:]
        var catalogChanged = false

        let eligiblePaneIDs = detected.keys.sorted().filter { paneID in
            guard
                let candidate = detected[paneID],
                registry.core(candidate.pluginID) is any AgentWorkflowProviding,
                candidate.processIDs.count == 1,
                windowManager.paneStates[paneID] != nil else { return false }
            return true
        }

        let preferredSessions: [String: String] = Dictionary(uniqueKeysWithValues: eligiblePaneIDs.compactMap { paneID in
            windowManager.paneStates[paneID].map { (paneID, $0.sessionName) }
        })
        let batchedPanes: [String: (info: PaneInfo, identity: WorkspacePaneIdentity)]
        do {
            batchedPanes = try await tmuxService.captureWorkspacePanes(
                targets: Set(eligiblePaneIDs),
                preferredSessionNames: preferredSessions
            )
        } catch let error as TmuxError where error.indicatesMissingOrChangedPane {
            throw AgentWorkflowCatalogChanged(observedByPane: observedByPane)
        } catch is AgentWorkflowInspectionUnavailable {
            throw AgentWorkflowCatalogChanged(observedByPane: observedByPane)
        }

        for paneID in eligiblePaneIDs {
            try Task.checkCancellation()
            guard
                let candidate = detected[paneID],
                let provider = registry.core(candidate.pluginID) as? any AgentWorkflowProviding,
                candidate.processIDs.count == 1,
                let pane = windowManager.paneStates[paneID] else { continue }
            guard
                let capturedPane = batchedPanes[paneID],
                let pidString = candidate.processIDs.first,
                let runtime = identities.runtimeID(pidString),
                let binding = AgentProcessBinding(
                    paneID: paneID,
                    workspacePane: capturedPane.identity,
                    detected: candidate,
                    runtimeID: identities.runtimeID
                ),
                binding.runtimeID == runtime else {
                // Never omit an active Agent from a successful scan on blank/malformed
                // output or mid-scan pane closure; preserve the prior catalog.
                catalogChanged = true
                continue
            }
            guard let pid = Int32(binding.processID) else { continue }
            let known = previous.first { binding.matches($0) }
            let native = await identities.currentIdentity(in: pane, detected: candidate)
            let conversation: String
            if
                let native, binding.matches(native),
                windowManager.paneStates[paneID].flatMap(AgentForkSource.init(pane:)) == native.source {
                conversation = native.source.sessionID
            } else if AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: candidate.pluginID), known?.conversationID.isEmpty ?? true {
                // A fresh process may create its first native record only
                // after input. Its first authenticated task receipt binds it.
                conversation = ""
            } else {
                if let known {
                    var observation = AgentWorkflowObservation(known)
                    observation.readiness = .unavailable
                    observation.inputIssue = nil
                    observations.append(observation)
                }
                continue
            }
            let instance = AgentWorkflowInstance(
                id: known?.id ?? UUID(), hostID: hostID, pluginID: candidate.pluginID,
                processID: pid, processRuntimeID: binding.runtimeID, workspacePane: binding.workspacePane,
                paneID: paneID, conversationID: conversation,
                displayName: "\(pane.sessionName) · \(pane.windowName)",
                workingDirectory: capturedPane.info.currentPath,
                capabilities: provider.workflowCapabilities, readiness: .unavailable
            )
            candidates.append((instance, provider))
        }

        // Inspect process capabilities concurrently off the MainActor hot loop while
        // preserving deterministic order and partial `observedByPane` on failure.
        var instances: [AgentWorkflowInstance] = []
        instances.reserveCapacity(candidates.count)
        let capabilityBatchSize = 8
        for offset in stride(from: 0, to: candidates.count, by: capabilityBatchSize) {
            try Task.checkCancellation()
            let slice = Array(candidates[offset..<min(offset + capabilityBatchSize, candidates.count)])
            let batchResults = await withTaskGroup(of: (Int, Result<AgentWorkflowInstance, any Error>).self) { group in
                for (localIndex, entry) in slice.enumerated() {
                    group.addTask {
                        do {
                            let inspected = try await self.inspectWorkflowCapabilities(entry.instance, provider: entry.provider)
                            return (localIndex, .success(inspected))
                        } catch {
                            return (localIndex, .failure(error))
                        }
                    }
                }
                var ordered: [(Int, Result<AgentWorkflowInstance, any Error>)] = []
                ordered.reserveCapacity(slice.count)
                for await item in group {
                    ordered.append(item)
                }
                return ordered.sorted { $0.0 < $1.0 }
            }
            var capabilityError: (any Error)?
            for (_, outcome) in batchResults {
                switch outcome {
                case let .success(inspected):
                    instances.append(inspected)
                    if inspected.capabilityIssue == nil {
                        observedByPane[inspected.paneID] = .init(
                            processID: inspected.processID,
                            processRuntimeID: inspected.processRuntimeID
                        )
                    }
                case let .failure(error):
                    if error is CancellationError {
                        throw error
                    }
                    if error is AgentWorkflowNonInteractiveHelperProcess {
                        continue
                    }
                    if capabilityError == nil {
                        capabilityError = error
                    }
                }
            }
            if let capabilityError {
                try Task.checkCancellation()
                if !observedByPane.isEmpty {
                    throw AgentWorkflowCatalogInspectionError(underlying: capabilityError, observedByPane: observedByPane)
                }
                throw capabilityError
            }
        }

        if catalogChanged {
            throw AgentWorkflowCatalogChanged(observedByPane: observedByPane)
        }

        // Stage C: pre-check MainActor/Store readiness, then capture all idle panes in
        // guarded tmux batches and parse SwiftTerm screens off `@MainActor`.
        var unexpectedError: (any Error)?
        var pendingCapture: [(instance: AgentWorkflowInstance, composer: AgentWorkflowComposer)] = []
        pendingCapture.reserveCapacity(instances.count)

        for instance in instances {
            try Task.checkCancellation()
            do {
                switch try await prepareWorkflowReadinessInspection(instance) {
                case let .resolved(live, isSplash):
                    if live.capabilityIssue == nil {
                        observedByPane[live.paneID] = .init(processID: live.processID, processRuntimeID: live.processRuntimeID)
                    }
                    guard
                        let pane = windowManager.paneStates[live.paneID],
                        pane.workspaceIdentity?.isSamePane(as: live.workspacePane) != false,
                        live.conversationID.isEmpty || pane.claudeSessionID == live.conversationID,
                        identities.runtimeID(String(live.processID)) == live.processRuntimeID else {
                        catalogChanged = true
                        continue
                    }
                    var observation = AgentWorkflowObservation(live)
                    observation.isStartupSplashSkeleton = isSplash
                    observations.append(observation)
                case let .needsTerminalCapture(live, composer):
                    pendingCapture.append((live, composer))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch is AgentWorkflowInspectionUnavailable {
                catalogChanged = true
            } catch let tmuxError as TmuxError where tmuxError.indicatesMissingOrChangedPane {
                catalogChanged = true
            } catch {
                if unexpectedError == nil {
                    unexpectedError = error
                }
            }
        }
        if let unexpectedError {
            try Task.checkCancellation()
            if !observedByPane.isEmpty {
                throw AgentWorkflowCatalogInspectionError(underlying: unexpectedError, observedByPane: observedByPane)
            }
            throw unexpectedError
        }

        if !pendingCapture.isEmpty {
            try Task.checkCancellation()
            let initialCaptures = await tmuxService.captureAgentTerminals(
                pendingCapture.map { ($0.instance.paneID, $0.instance.workspacePane) }
            )
            let tmux = tmuxService
            let settleBatchSize = 8
            for offset in stride(from: 0, to: pendingCapture.count, by: settleBatchSize) {
                try Task.checkCancellation()
                let slice = Array(pendingCapture[offset..<min(offset + settleBatchSize, pendingCapture.count)])
                let outcomes = await withTaskGroup(
                    of: Result<(instance: AgentWorkflowInstance, isStartupSplashSkeleton: Bool), any Error>.self
                ) { group in
                    for entry in slice {
                        let initialOutcome = initialCaptures[entry.instance.paneID]
                        group.addTask {
                            await Self.settleAndInspectWorkflowCaptureOffMainActor(
                                instance: entry.instance,
                                initialOutcome: initialOutcome,
                                composer: entry.composer,
                                tmux: tmux
                            )
                        }
                    }
                    var batch: [Result<(instance: AgentWorkflowInstance, isStartupSplashSkeleton: Bool), any Error>] = []
                    batch.reserveCapacity(slice.count)
                    for await outcome in group {
                        batch.append(outcome)
                    }
                    return batch
                }
                for outcome in outcomes {
                    switch outcome {
                    case let .success(result):
                        var live = result.instance
                        var isSplash = result.isStartupSplashSkeleton
                        if live.capabilityIssue == nil {
                            observedByPane[live.paneID] = .init(processID: live.processID, processRuntimeID: live.processRuntimeID)
                        }
                        guard
                            let pane = windowManager.paneStates[live.paneID],
                            pane.workspaceIdentity?.isSamePane(as: live.workspacePane) != false,
                            live.conversationID.isEmpty || pane.claudeSessionID == live.conversationID,
                            identities.runtimeID(String(live.processID)) == live.processRuntimeID else {
                            catalogChanged = true
                            continue
                        }
                        if live.readiness == .ready, isAwaitingInitialNativeControlBootstrap(live) {
                            live.readiness = .unavailable
                            live.inputIssue = "The Agent is still starting up. Wait for startup to finish and try again."
                            isSplash = false
                        }
                        var observation = AgentWorkflowObservation(live)
                        observation.isStartupSplashSkeleton = isSplash
                        observations.append(observation)
                    case let .failure(error):
                        if error is CancellationError {
                            throw error
                        }
                        if error is AgentWorkflowInspectionUnavailable {
                            catalogChanged = true
                        } else if let tmuxError = error as? TmuxError, tmuxError.indicatesMissingOrChangedPane {
                            catalogChanged = true
                        } else if unexpectedError == nil {
                            unexpectedError = error
                        }
                    }
                }
                if let unexpectedError {
                    try Task.checkCancellation()
                    if !observedByPane.isEmpty {
                        throw AgentWorkflowCatalogInspectionError(underlying: unexpectedError, observedByPane: observedByPane)
                    }
                    throw unexpectedError
                }
            }
        }

        let readyObservations = observations.filter { $0.readiness == .ready }
        if !readyObservations.isEmpty {
            let onlyPaneID = readyObservations.count == 1 ? readyObservations[0].paneID : nil
            guard
                let latestDetected = await tmuxService.detectAgentPanesIfAvailable(
                    processNamesByPlugin: registry.processNamesByPlugin,
                    refreshSnapshot: true,
                    onlyPaneID: onlyPaneID
                ) else {
                try Task.checkCancellation()
                throw AgentWorkflowCatalogChanged(observedByPane: observedByPane)
            }
            let readyTargets = Set(readyObservations.map(\.paneID))
            let readySessions: [String: String] = Dictionary(uniqueKeysWithValues: readyObservations.compactMap { obs in
                windowManager.paneStates[obs.paneID].map { (obs.paneID, $0.sessionName) }
            })
            let verifiedPanes: [String: (info: PaneInfo, identity: WorkspacePaneIdentity)]
            do {
                verifiedPanes = try await tmuxService.captureWorkspacePanes(
                    targets: readyTargets,
                    preferredSessionNames: readySessions
                )
            } catch is AgentWorkflowInspectionUnavailable {
                throw AgentWorkflowCatalogChanged(observedByPane: observedByPane)
            } catch let error as TmuxError where error.indicatesMissingOrChangedPane {
                throw AgentWorkflowCatalogChanged(observedByPane: observedByPane)
            } catch {
                if !observedByPane.isEmpty, !(error is CancellationError) {
                    throw AgentWorkflowCatalogInspectionError(underlying: error, observedByPane: observedByPane)
                }
                throw error
            }
            for ready in readyObservations {
                let verified: Bool
                if
                    let current = latestDetected[ready.paneID],
                    let capturedPane = verifiedPanes[ready.paneID],
                    identities.runtimeID(String(ready.processID)) == ready.processRuntimeID,
                    let binding = AgentProcessBinding(
                        paneID: ready.paneID,
                        workspacePane: capturedPane.identity,
                        detected: current,
                        runtimeID: identities.runtimeID
                    ) {
                    verified = binding.pluginID == ready.pluginID
                        && binding.processID == String(ready.processID)
                        && binding.runtimeID == ready.processRuntimeID
                        && binding.workspacePane.isSamePane(as: ready.workspacePane)
                        && identities.runtimeID(String(ready.processID)) == ready.processRuntimeID
                } else {
                    verified = false
                }
                if !verified {
                    catalogChanged = true
                }
            }
        }
        if catalogChanged {
            throw AgentWorkflowCatalogChanged(observedByPane: observedByPane)
        }
        return observations.sorted { $0.paneID < $1.paneID }
    }
}
