import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    func recordWorkflowBridge(_ event: PluginEvent, peer: PluginIngressPeer) async throws {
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

    func scanWorkflowInstances(previous: [AgentWorkflowInstance], hostID: UUID) async throws -> [AgentWorkflowObservation] {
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
        var instances: [AgentWorkflowInstance] = []
        var observedByPane: [String: AgentStartupComposerSettleTracker.ProcessIdentity] = [:]
        for paneID in detected.keys.sorted() {
            try Task.checkCancellation()
            guard let candidate = detected[paneID] else { continue }
            guard
                let provider = registry.core(candidate.pluginID) as? any AgentWorkflowProviding,
                candidate.processIDs.count == 1,
                let pane = windowManager.paneStates[paneID] else { continue }
            let captured: (binding: AgentProcessBinding, info: PaneInfo)
            do {
                captured = try await captureWorkflowAgentBinding(paneID: paneID, detected: candidate)
            } catch let error as TmuxError where error.indicatesMissingOrChangedPane {
                // Never omit an active Agent from a successful scan on blank/malformed
                // display-message output or mid-scan pane closure; preserve the prior catalog.
                throw AgentWorkflowCatalogChanged(observedByPane: observedByPane)
            } catch is AgentWorkflowInspectionUnavailable {
                throw AgentWorkflowCatalogChanged(observedByPane: observedByPane)
            } catch {
                if !observedByPane.isEmpty, !(error is CancellationError) {
                    throw AgentWorkflowCatalogInspectionError(underlying: error, observedByPane: observedByPane)
                }
                throw error
            }
            let binding = captured.binding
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
                workingDirectory: captured.info.currentPath,
                capabilities: provider.workflowCapabilities, readiness: .unavailable
            )
            // This binding and conversation were already verified above.
            do {
                let inspected = try await inspectWorkflowCapabilities(instance, provider: provider)
                instances.append(inspected)
                if inspected.capabilityIssue == nil {
                    observedByPane[inspected.paneID] = .init(
                        processID: inspected.processID,
                        processRuntimeID: inspected.processRuntimeID
                    )
                }
            } catch is AgentWorkflowNonInteractiveHelperProcess {
                continue
            } catch {
                if !observedByPane.isEmpty, !(error is CancellationError) {
                    throw AgentWorkflowCatalogInspectionError(underlying: error, observedByPane: observedByPane)
                }
                throw error
            }
        }
        var catalogChanged = false
        var unexpectedError: (any Error)?
        for offset in stride(from: 0, to: instances.count, by: 4) {
            try Task.checkCancellation()
            let outcomes = await withTaskGroup(
                of: Result<(instance: AgentWorkflowInstance, isStartupSplashSkeleton: Bool), any Error>.self
            ) { group in
                for instance in instances.dropFirst(offset).prefix(4) {
                    group.addTask {
                        do {
                            return try await .success(self.inspectWorkflowReadinessDetailed(instance))
                        } catch {
                            return .failure(error)
                        }
                    }
                }
                var batch: [Result<(instance: AgentWorkflowInstance, isStartupSplashSkeleton: Bool), any Error>] = []
                for await outcome in group {
                    batch.append(outcome)
                }
                return batch
            }
            for outcome in outcomes {
                switch outcome {
                case let .success(result):
                    let live = result.instance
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
                    observation.isStartupSplashSkeleton = result.isStartupSplashSkeleton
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
            for ready in readyObservations {
                let verified: Bool
                if
                    let current = latestDetected[ready.paneID],
                    identities.runtimeID(String(ready.processID)) == ready.processRuntimeID {
                    do {
                        let captured = try await captureWorkflowAgentBinding(paneID: ready.paneID, detected: current)
                        verified = captured.binding.pluginID == ready.pluginID
                            && captured.binding.processID == String(ready.processID)
                            && captured.binding.runtimeID == ready.processRuntimeID
                            && captured.binding.workspacePane.isSamePane(as: ready.workspacePane)
                            && identities.runtimeID(String(ready.processID)) == ready.processRuntimeID
                    } catch is AgentWorkflowInspectionUnavailable {
                        verified = false
                    } catch let error as TmuxError where error.indicatesMissingOrChangedPane {
                        verified = false
                    } catch {
                        if !observedByPane.isEmpty, !(error is CancellationError) {
                            throw AgentWorkflowCatalogInspectionError(underlying: error, observedByPane: observedByPane)
                        }
                        throw error
                    }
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
