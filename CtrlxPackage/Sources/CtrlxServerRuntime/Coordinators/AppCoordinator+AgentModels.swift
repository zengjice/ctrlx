import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

private let modelLogger = Logger(label: "com.jicezeng.ctrlx.agent-models")

package struct AgentModelRuntimeCache {
    package let runtimeID: String
    package var models: [AgentModelOption]
    package var pluginID: String?
    package var conversationID: String?
    package var selection: AgentModelSelection?
    package var inputGeneration: UInt64?
    package var unavailableReason: String?
    package var catalogWarning: String?
    package var controlTransport: AgentControlTransport?
    package var allowsSwitchWhileWorking: Bool?
    package var catalogScopeDigest: String?
    package var catalogVersion: UInt64?
    package var catalogIsStale: Bool = false
    package var catalogGeneration: AgentModelCatalogCache.GenerationToken?
}

extension AppCoordinator {
    package var agentModelCatalogDiskURL: URL? {
        ctrlxPaths?.stateRoot.appendingPathComponent("agent-model-catalogs-v1.json")
    }

    /// Isolates per-process in-flight reads for Antigravity live panes so a slow
    /// cold CLI fallback on an unready pane never blocks a sibling pane whose
    /// loopback Language Server is already ready, while preserving shared cached
    /// entries across all panes and same-pane deduplication (R01).
    private static func modelCatalogFlightLane(pluginID: String, context: AgentModelContext) -> String? {
        pluginID == "antigravity" ? context.liveSession?.runtimeID : nil
    }

    package func resolveModelCatalog(
        pluginID: String,
        provider: any AgentModelProviding,
        context: AgentModelContext,
        forceRefresh: Bool
    ) async throws -> AgentModelCatalogCache.Resolution {
        try await provider.validateModelDiscoveryPrerequisites(context)
        let key = AgentModelCatalogScopeKey.make(
            pluginID: pluginID,
            context: context,
            pluginSettingsData: pluginSettingsData(id: pluginID)
        )
        return try await agentModelCatalogCache.resolve(
            key: key,
            forceRefresh: forceRefresh,
            diskURL: agentModelCatalogDiskURL,
            flightLane: Self.modelCatalogFlightLane(pluginID: pluginID, context: context)
        ) {
            try await provider.modelOptions(context)
        }
    }

    package func loadModelCatalog(
        pluginID: String,
        provider: any AgentModelProviding,
        context: AgentModelContext,
        forceRefresh: Bool
    ) async throws -> [AgentModelOption] {
        try await resolveModelCatalog(
            pluginID: pluginID,
            provider: provider,
            context: context,
            forceRefresh: forceRefresh
        ).models
    }

    package func handleAgentModels(
        _ request: AgentModelControls,
        paneID: String,
        workflowInput: AgentWorkflowModelInput? = nil,
        expectedConversationID: String? = nil,
        requireActivePane: Bool = false,
        nonBlockingColdCatalog: Bool = false
    ) async throws -> AgentModelSnapshot {
        let start = ContinuousClock.now
        let deadline = start + (request.selection != nil ? .seconds(12) : .seconds(10))
        let resolvedExpectedConversationID: String? = {
            if let expectedConversationID, !expectedConversationID.isEmpty {
                return expectedConversationID
            }
            if let requestExpected = request.expectedConversationID, !requestExpected.isEmpty {
                return requestExpected
            }
            return nil
        }()

        // Strict target binding on BOTH Native and TUI write paths:
        // reject model switches lacking a verified original conversation ID.
        if request.selection != nil, resolvedExpectedConversationID == nil {
            throw AgentModelError("Update your client or refresh model controls to verify the active conversation before switching models.")
        }

        do {
            let value: AgentModelSnapshot
            if request.selection == nil {
                if nonBlockingColdCatalog && !request.refresh {
                    value = try await performAgentModels(
                        request,
                        paneID: paneID,
                        workflowInput: workflowInput,
                        expectedConversationID: resolvedExpectedConversationID,
                        requireActivePane: requireActivePane,
                        nonBlockingColdCatalog: true,
                        deadline: deadline
                    )
                } else {
                    value = try await agentModelReads.read(paneID: paneID, identity: request.workspacePane, refresh: request.refresh, expectedConversationID: resolvedExpectedConversationID) { [self] in
                        try await performAgentModels(
                            request,
                            paneID: paneID,
                            workflowInput: workflowInput,
                            expectedConversationID: resolvedExpectedConversationID,
                            requireActivePane: requireActivePane,
                            nonBlockingColdCatalog: false,
                            deadline: deadline
                        )
                    }
                }
            } else {
                try await agentModelReads.waitForRead(paneID: paneID, identity: request.workspacePane, deadline: deadline)
                guard ContinuousClock.now < deadline else {
                    throw AgentModelError("Model controls timed out waiting for a refresh to finish.")
                }
                value = try await performAgentModels(
                    request,
                    paneID: paneID,
                    workflowInput: workflowInput,
                    expectedConversationID: resolvedExpectedConversationID,
                    requireActivePane: requireActivePane,
                    nonBlockingColdCatalog: false,
                    deadline: deadline
                )
            }
            if let resolvedExpectedConversationID {
                guard
                    let pane = windowManager.paneStates[paneID],
                    pane.workspaceIdentity?.isSamePane(as: request.workspacePane) == true else {
                    throw AgentModelError("The active conversation changed. Reopen its model controls.")
                }
                if let snapshotConversationID = value.conversationID {
                    guard snapshotConversationID == resolvedExpectedConversationID else {
                        throw AgentModelError("The active conversation changed. Reopen its model controls.")
                    }
                    let panePluginID = pane.agentSession?.pluginID ?? ""
                    if
                        let claudeID = pane.claudeSessionID,
                        AgentControlConversationValidation.isVerifiedConversationID(claudeID, pluginID: panePluginID, paneID: paneID),
                        claudeID != resolvedExpectedConversationID {
                        throw AgentModelError("The active conversation changed. Reopen its model controls.")
                    }
                } else {
                    guard request.selection == nil, pane.claudeSessionID == resolvedExpectedConversationID else {
                        throw AgentModelError("The active conversation changed. Reopen its model controls.")
                    }
                }
            }
            recordAgentModelDiagnostic(paneID: paneID, phase: request.selection == nil ? "read" : "switch", since: start)
            return value
        } catch {
            recordAgentModelDiagnostic(paneID: paneID, phase: "request-failed", since: start, failure: error.localizedDescription)
            throw error
        }
    }

    package func recordAgentModelDiagnostic(paneID: String, phase: String, since start: ContinuousClock.Instant, failure: String? = nil) {
        guard settings.debugModeEnabled else { return }
        modelLogger.info("Model controls", metadata: [
            "pane": "\(paneID)", "phase": "\(phase)",
            "elapsed": "\(ContinuousClock.now - start)", "error": "\(failure ?? "none")",
        ])
    }

    private func performAgentModels(
        _ request: AgentModelControls,
        paneID: String,
        workflowInput: AgentWorkflowModelInput?,
        expectedConversationID: String?,
        requireActivePane: Bool,
        nonBlockingColdCatalog: Bool = false,
        deadline: ContinuousClock.Instant
    ) async throws -> AgentModelSnapshot {
        @Dependency(AgentSessionIdentityClient.self) var identities
        let identityClient = identities
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        let trackRequest = request.selection == nil && !nonBlockingColdCatalog
        if trackRequest {
            guard !agentModelRequests.contains(paneID) else { throw AgentModelError("Model controls are refreshing. Try again shortly.") }
            agentModelRequests.insert(paneID)
        }
        defer {
            if trackRequest {
                agentModelRequests.remove(paneID)
            }
        }
        let identifyStart = ContinuousClock.now
        guard
            let registry = pluginRegistry,
            let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: registry.processNamesByPlugin, refreshSnapshot: request.selection != nil || request.refresh),
            let candidate = detected[paneID],
            let provider = registry.core(candidate.pluginID) as? any AgentModelProviding else {
            throw AgentModelError("No supported Agent is running in the selected pane.")
        }
        let resolved = try await resolveAgentControlIdentity(paneID: paneID, detected: candidate)
        let pid = resolved.binding.processID
        let runtime = resolved.binding.runtimeID
        let verifiedConversationID = resolved.identityState.verifiedConversationID
        guard let currentPane = windowManager.paneStates[paneID] else { throw AgentModelError("The Agent is not available.") }
        if let expectedConversationID {
            guard verifiedConversationID == expectedConversationID else {
                throw AgentModelError("The active conversation changed. Reopen its model controls.")
            }
        }
        let responseContext: PluginResponseContext?
        if resolved.isNativeBindingAuthoritative {
            responseContext = nil
        } else {
            responseContext = try PluginResponseContext(pluginID: candidate.pluginID, pane: currentPane, requestID: nil, expectedWorkspacePane: request.workspacePane)
        }
        let validateConversation: @MainActor @Sendable () throws -> Void = { [self] in
            try validateControlConversation(
                paneID: paneID,
                pluginID: candidate.pluginID,
                expectedWorkspacePane: request.workspacePane,
                processID: pid,
                runtimeID: runtime,
                expectedConversationID: expectedConversationID ?? verifiedConversationID,
                responseContext: responseContext
            )
        }
        recordAgentModelDiagnostic(paneID: paneID, phase: "identify", since: identifyStart)
        guard resolved.binding.workspacePane.isSamePane(as: request.workspacePane) else { throw AgentModelError("The terminal changed. Reopen this tab's model controls.") }
        if request.selection != nil, request.runtimeID != runtime {
            throw AgentModelError("The Agent restarted. Refresh its model controls.")
        }

        // Channel A: Native Out-of-Band Model Read / Switch.
        if case let .verified(conversationID) = resolved.identityState {
            let preflightRemaining = deadline - ContinuousClock.now
            guard preflightRemaining >= .milliseconds(500) else {
                throw AgentModelError("Model controls timed out before reading native state.")
            }
            let preflightBudget = request.selection != nil ? min(.seconds(5), preflightRemaining) : preflightRemaining
            let readContext = AgentSessionControlContext(
                paneID: paneID,
                workspacePane: resolved.binding.workspacePane,
                pluginID: candidate.pluginID,
                processID: pid,
                runtimeID: runtime,
                identityState: .verified(conversationID),
                workingDirectory: resolved.info.currentPath,
                timeout: preflightBudget
            )
            // Do NOT swallow errors from `readNativeModels`: `nil` means capability absence
            // (fallback allowed), whereas thrown errors indicate target invalidation (e.g.
            // `thread/loaded/list` no longer contains target) and MUST abort with zero TUI keys.
            if let nativeState = try await provider.readNativeModels(readContext, forceRefresh: request.refresh) {
                try validateConversation()
                let nativeUnavailableReason = nativeModelUnavailableReason(
                    paneID: paneID,
                    allowsSwitchWhileWorking: nativeState.allowsSwitchWhileWorking,
                    isWorkflowConfiguration: workflowInput != nil
                )

                if let targetSelection = request.selection {
                    guard nativeUnavailableReason == nil else {
                        throw AgentModelError(nativeUnavailableReason ?? "Model switching is currently unavailable.")
                    }
                    guard nativeState.conversationID == expectedConversationID else {
                        throw AgentModelError("The active conversation changed. Reopen its model controls.")
                    }
                    let outcome: AgentControlWriteOutcome<AgentModelSelection>
                    do {
                        outcome = try await agentConfigWriteLock.withLock(paneID: paneID, deadline: deadline) { @MainActor [self] in
                            let writeRemaining = deadline - ContinuousClock.now
                            guard writeRemaining >= .milliseconds(500) else {
                                return .notSent(reason: "Model switch timed out before sending.", fallbackEligible: false)
                            }
                            try validateConversation()
                            if
                                let liveReason = nativeModelUnavailableReason(
                                    paneID: paneID,
                                    allowsSwitchWhileWorking: nativeState.allowsSwitchWhileWorking,
                                    isWorkflowConfiguration: workflowInput != nil
                                ) {
                                return .notSent(reason: liveReason, fallbackEligible: false)
                            }
                            if
                                let expected = request.expectedSelection,
                                let live = nativeState.selection,
                                live.model != expected.model || (live.effort != nil && expected.effort != nil && live.effort != expected.effort) {
                                return .notSent(reason: "The model selection changed. Refresh before switching again.", fallbackEligible: false)
                            }
                            let writeContext = AgentSessionControlContext(
                                paneID: paneID,
                                workspacePane: resolved.binding.workspacePane,
                                pluginID: candidate.pluginID,
                                processID: pid,
                                runtimeID: runtime,
                                identityState: .verified(conversationID),
                                workingDirectory: resolved.info.currentPath,
                                timeout: writeRemaining
                            )
                            let beforeWrite: AgentControlBeforeWrite = { [self] launch in
                                guard ContinuousClock.now < deadline else {
                                    throw AgentModelError("Model switch timed out before sending.")
                                }
                                try validateConversation()
                                guard windowManager.paneStates[paneID]?.agentSession?.needsHumanResponse != true else {
                                    throw AgentModelError("Answer the Agent's question or permission request first.")
                                }
                                guard let gate = tmuxService.workflowInputGate else {
                                    try launch()
                                    return
                                }
                                if let workflowInput {
                                    try gate.perform(workflowInput.claim) {
                                        try workflowInput.authorization.performConfiguration(launch)
                                    }
                                } else {
                                    try gate.performNativeControl(
                                        agentID: nil,
                                        paneID: paneID,
                                        rejectDuringStepModelDelivery: true,
                                        write: launch
                                    )
                                }
                            }
                            return await AgentControlLiveCheck.$deadline.withValue(deadline) {
                                await provider.selectModelNative(
                                    targetSelection,
                                    expectedSelection: request.expectedSelection,
                                    context: writeContext,
                                    beforeWrite: beforeWrite
                                )
                            }
                        }
                    } catch is AgentPaneConfigWriteLockTimeoutError {
                        throw AgentModelError("Model switch timed out waiting for another configuration operation.")
                    }
                    // `agentConfigWriteLock` is now released before any TUI fallback.
                    switch outcome {
                    case let .applied(confirmed):
                        var updatedCache = AgentModelRuntimeCache(
                            runtimeID: runtime,
                            models: nativeState.models,
                            pluginID: candidate.pluginID,
                            conversationID: nativeState.conversationID,
                            selection: confirmed,
                            inputGeneration: tmuxService.workflowInputGate?.claim(paneID: paneID).generation,
                            controlTransport: .nativeControl,
                            allowsSwitchWhileWorking: nativeState.allowsSwitchWhileWorking
                        )
                        updatedCache.catalogWarning = nil
                        agentModelCatalogs = agentModelCatalogs.filter { windowManager.paneStates[$0.key] != nil }
                        agentModelCatalogs[paneID] = updatedCache
                        return AgentModelSnapshot(
                            runtimeID: runtime,
                            models: nativeState.models,
                            selection: confirmed,
                            unavailableReason: nil,
                            catalogWarning: nil,
                            conversationID: nativeState.conversationID,
                            controlTransport: .nativeControl,
                            allowsSwitchWhileWorking: nativeState.allowsSwitchWhileWorking
                        )
                    case let .sent(confirmed):
                        return AgentModelSnapshot(
                            runtimeID: runtime,
                            models: nativeState.models,
                            selection: confirmed,
                            unavailableReason: nil,
                            catalogWarning: nil,
                            conversationID: nativeState.conversationID,
                            controlTransport: .nativeControl,
                            allowsSwitchWhileWorking: nativeState.allowsSwitchWhileWorking
                        )
                    case let .rejected(reason),
                         let .deferred(reason, _),
                         let .uncertain(reason):
                        // NEVER downgrade `.uncertain` / `.rejected` / `.deferred` to TUI replay.
                        throw AgentModelError(reason)
                    case let .notSent(reason, fallbackEligible):
                        if !fallbackEligible {
                            throw AgentModelError(reason)
                        }
                    // Allowed to fall back to Channel B (TUI) below with lock released.
                    case .unsupported:
                        // Allowed to fall back to Channel B (TUI) below with lock released.
                        break
                    }
                } else {
                    let cached = AgentModelRuntimeCache(
                        runtimeID: runtime,
                        models: nativeState.models,
                        pluginID: candidate.pluginID,
                        conversationID: nativeState.conversationID,
                        selection: nativeState.selection,
                        inputGeneration: tmuxService.workflowInputGate?.claim(paneID: paneID).generation,
                        controlTransport: .nativeControl,
                        allowsSwitchWhileWorking: nativeState.allowsSwitchWhileWorking
                    )
                    agentModelCatalogs = agentModelCatalogs.filter { windowManager.paneStates[$0.key] != nil }
                    agentModelCatalogs[paneID] = cached
                    return AgentModelSnapshot(
                        runtimeID: runtime,
                        models: nativeState.models,
                        selection: nativeState.selection,
                        unavailableReason: nativeUnavailableReason,
                        catalogWarning: nil,
                        conversationID: nativeState.conversationID,
                        controlTransport: .nativeControl,
                        allowsSwitchWhileWorking: nativeState.allowsSwitchWhileWorking
                    )
                }
            }
        }

        // Channel B: TUI Read / Fallback Switch.
        let startCatalogGeneration = agentModelCatalogCache.generationToken(forPluginID: candidate.pluginID)
        let validateCatalogGeneration: @MainActor @Sendable () throws -> Void = { [self] in
            guard agentModelCatalogCache.generationToken(forPluginID: candidate.pluginID) == startCatalogGeneration else {
                throw AgentModelError("Agent settings changed while loading models. Retry the request.")
            }
        }
        var cache = agentModelCatalogs[paneID]
        if cache?.pluginID != currentPane.agentSession?.pluginID || cache?.conversationID != verifiedConversationID {
            cache = nil
        }
        // R05: This plugin's settings (or global invalidation) changed since caching -> re-resolve.
        if let cachedGeneration = cache?.catalogGeneration, cachedGeneration != startCatalogGeneration {
            cache = nil
        }
        // R03: Promote a freshly completed background SWR catalog on ordinary
        // polls in O(1), or trigger non-blocking SWR refresh once the shared
        // entry becomes stale (after TTL or retry cooldown) or is evicted.
        var needsStaleCatalogRefresh = false
        let pollFlightLane = candidate.pluginID == "antigravity" ? runtime : nil
        if !request.refresh, var existing = cache, existing.runtimeID == runtime, let digest = existing.catalogScopeDigest {
            if let latest = agentModelCatalogCache.currentEntry(forDigest: digest, flightLane: pollFlightLane) {
                if latest.version > (existing.catalogVersion ?? 0) {
                    existing.models = latest.models
                    existing.catalogVersion = latest.version
                    existing.catalogIsStale = latest.isStale
                    existing.catalogWarning = nil
                    cache = existing
                }
                if latest.needsBackgroundRetry {
                    needsStaleCatalogRefresh = true
                }
            } else {
                needsStaleCatalogRefresh = true
            }
        }
        if cache?.runtimeID != runtime || request.refresh || needsStaleCatalogRefresh {
            let catalogStart = ContinuousClock.now
            do {
                let context = try await processes
                    .modelContext(pid, runtime, resolved.info.currentPath, provider.modelDiscoveryCommand)
                    .withLiveSession(.init(
                        paneID: paneID,
                        processID: pid,
                        runtimeID: runtime,
                        conversationID: verifiedConversationID
                    ))
                if let issue = await provider.resolveModelRuntimeIssue(context) {
                    guard context.discoveryVersion?.isEmpty == false else {
                        throw AgentModelError(issue)
                    }
                    if cache?.runtimeID == runtime, cache?.models.isEmpty == false {
                        throw AgentModelError(issue)
                    }
                    cache = AgentModelRuntimeCache(runtimeID: runtime, models: [], pluginID: currentPane.agentSession?.pluginID, conversationID: verifiedConversationID, unavailableReason: issue, catalogGeneration: startCatalogGeneration)
                } else if nonBlockingColdCatalog && !request.refresh && request.selection == nil {
                    // R03: Enforce prerequisite gates (`--profile`, managed isolation, API key)
                    // BEFORE consulting or warming shared cache so forbidden sessions never
                    // inherit an ordinary session's warm catalog.
                    try await provider.validateModelDiscoveryPrerequisites(context)
                    let key = AgentModelCatalogScopeKey.make(
                        pluginID: candidate.pluginID,
                        context: context,
                        pluginSettingsData: pluginSettingsData(id: candidate.pluginID)
                    )
                    switch agentModelCatalogCache.resolveCachedOrWarm(
                        key: key,
                        diskURL: agentModelCatalogDiskURL,
                        flightLane: Self.modelCatalogFlightLane(pluginID: candidate.pluginID, context: context),
                        fetch: {
                            try await provider.modelOptions(context)
                        }
                    ) {
                    case let .hit(resolution):
                        try validateCatalogGeneration()
                        cache = AgentModelRuntimeCache(
                            runtimeID: runtime,
                            models: resolution.models,
                            pluginID: currentPane.agentSession?.pluginID,
                            conversationID: verifiedConversationID,
                            catalogScopeDigest: resolution.version > 0 ? resolution.scopeDigest : nil,
                            catalogVersion: resolution.version > 0 ? resolution.version : nil,
                            catalogIsStale: resolution.fromStaleCache,
                            catalogGeneration: startCatalogGeneration
                        )
                    case .warming:
                        try validateConversation()
                        try validateCatalogGeneration()
                        recordAgentModelDiagnostic(paneID: paneID, phase: "catalog-warming", since: catalogStart)
                        return AgentModelSnapshot(
                            runtimeID: runtime,
                            models: [],
                            selection: nil,
                            unavailableReason: nil,
                            conversationID: verifiedConversationID,
                            controlTransport: .terminalCommand,
                            allowsSwitchWhileWorking: false
                        )
                    }
                } else {
                    let resolution = try await resolveModelCatalog(
                        pluginID: candidate.pluginID,
                        provider: provider,
                        context: context,
                        forceRefresh: request.refresh
                    )
                    // R04/R05: Never return, cache, or select models discovered under
                    // invalidated settings for this plugin (or global invalidation).
                    try validateCatalogGeneration()
                    cache = AgentModelRuntimeCache(
                        runtimeID: runtime,
                        models: resolution.models,
                        pluginID: currentPane.agentSession?.pluginID,
                        conversationID: verifiedConversationID,
                        catalogScopeDigest: resolution.version > 0 ? resolution.scopeDigest : nil,
                        catalogVersion: resolution.version > 0 ? resolution.version : nil,
                        catalogIsStale: resolution.fromStaleCache,
                        catalogGeneration: startCatalogGeneration
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard agentModelCatalogCache.generationToken(forPluginID: candidate.pluginID) == startCatalogGeneration,
                      cache?.runtimeID == runtime,
                      cache?.models.isEmpty == false,
                      identityClient.runtimeID(pid) == runtime else { throw error }
                cache?.catalogWarning = "Could not refresh models; using this session's previous list. \(error.localizedDescription)"
                recordAgentModelDiagnostic(paneID: paneID, phase: "catalog-refresh-failed", since: catalogStart, failure: error.localizedDescription)
            }
            try validateConversation()
            try validateCatalogGeneration()
            // Keep a successful catalog even if the following terminal read fails.
            agentModelCatalogs = agentModelCatalogs.filter { windowManager.paneStates[$0.key] != nil }
            agentModelCatalogs[paneID] = cache
            recordAgentModelDiagnostic(paneID: paneID, phase: "catalog", since: catalogStart)
        }
        guard var cache else { throw AgentModelError("Model discovery did not finish.") }
        if let reason = cache.unavailableReason {
            try validateCatalogGeneration()
            if request.selection != nil {
                throw AgentModelError(reason)
            }
            return AgentModelSnapshot(
                runtimeID: runtime,
                models: [],
                selection: nil,
                unavailableReason: reason,
                conversationID: verifiedConversationID,
                controlTransport: .terminalCommand,
                allowsSwitchWhileWorking: false
            )
        }
        let models = cache.models
        let captureStart = ContinuousClock.now
        let screen = try await tmuxService.captureAgentTerminal(paneID: paneID, identity: request.workspacePane)
        try validateConversation()
        try validateCatalogGeneration()
        recordAgentModelDiagnostic(paneID: paneID, phase: "terminal", since: captureStart)
        let generation = tmuxService.workflowInputGate?.claim(paneID: paneID).generation
        if cache.inputGeneration != generation {
            cache.selection = nil
        }
        if let current = provider.modelSelection(lines: screen.plainLines, models: models) {
            // A missing effort is unknown; never borrow it from last-turn telemetry.
            cache.selection = current
        }
        let reason = agentModelInputIssue(paneID: paneID, screen: screen, provider: provider, models: models, isWorkflowConfiguration: workflowInput != nil)
        if let selection = request.selection {
            guard ContinuousClock.now < deadline else {
                throw AgentModelError("Model switch timed out before terminal submission.")
            }
            guard reason == nil else { throw AgentModelError(reason ?? "The terminal is not ready.") }
            guard let gate = tmuxService.workflowInputGate else { throw AgentModelError("The terminal input queue is not ready.") }
            let activeWindow: String? = (requireActivePane && workflowInput == nil && resolved.info.stableWindowId.hasPrefix("@"))
                ? resolved.info.stableWindowId
                : nil
            let change: @MainActor @Sendable (AgentWorkflowInputGate.Claim) async throws -> AgentModelSelection = { [self] claim in
                guard ContinuousClock.now < deadline else {
                    throw AgentModelError("Model switch timed out before terminal submission.")
                }
                let current = try await AgentWorkflowComposerInspection.settledCapture(composer: provider.modelComposer) {
                    try await tmuxService.captureAgentTerminal(paneID: paneID, identity: request.workspacePane)
                }
                try validateConversation()
                try validateCatalogGeneration()
                try await verifyNonNativeConversationWriter(
                    paneID: paneID,
                    pluginID: candidate.pluginID,
                    processID: pid,
                    runtimeID: runtime,
                    expectedConversationID: expectedConversationID ?? verifiedConversationID,
                    isNativeAuthoritative: resolved.isNativeBindingAuthoritative
                )
                try validateCatalogGeneration()
                if let issue = agentModelInputIssue(paneID: paneID, screen: current, provider: provider, models: models, isWorkflowConfiguration: workflowInput != nil) {
                    throw AgentModelError(issue)
                }
                if
                    let expected = request.expectedSelection,
                    let live = provider.modelSelection(lines: current.plainLines, models: models),
                    live.model != expected.model || (live.effort != nil && expected.effort != nil && live.effort != expected.effort) {
                    throw AgentModelError("The model selection changed. Refresh before switching again.")
                }
                final class StepTracker: @unchecked Sendable {
                    var sentAnyByte = false
                }
                let tracker = StepTracker()
                let terminal = AgentModelTerminal(
                    read: { [self] in
                        try await MainActor.run {
                            guard ContinuousClock.now < deadline else {
                                throw AgentModelError("Model switch timed out.")
                            }
                            try gate.validate(claim)
                            try validateConversation()
                        }
                        return try await tmuxService.captureAgentTerminal(paneID: paneID, identity: request.workspacePane).plainLines
                    },
                    submit: { [self] command in
                        if !tracker.sentAnyByte {
                            try await validateCatalogGeneration()
                        }
                        try await submitAgentModelCommand(
                            command,
                            paneID: paneID,
                            pluginID: candidate.pluginID,
                            identity: request.workspacePane,
                            processID: pid,
                            runtimeID: runtime,
                            expectedConversationID: expectedConversationID ?? verifiedConversationID,
                            isNativeAuthoritative: resolved.isNativeBindingAuthoritative,
                            provider: provider,
                            models: models,
                            gate: gate,
                            claim: claim,
                            workflowInput: workflowInput,
                            activeWindow: activeWindow,
                            allowZeroWriteRetry: !tracker.sentAnyByte,
                            expectedSelection: tracker.sentAnyByte ? nil : request.expectedSelection,
                            deadline: deadline,
                            validateConversation: validateConversation,
                            validateCatalogBeforeFirstByte: tracker.sentAnyByte ? nil : validateCatalogGeneration
                        )
                        tracker.sentAnyByte = true
                    },
                    send: { [self] keys in
                        if !tracker.sentAnyByte {
                            try await validateCatalogGeneration()
                        }
                        try await sendAgentModelKeys(
                            keys,
                            paneID: paneID,
                            pluginID: candidate.pluginID,
                            identity: request.workspacePane,
                            processID: pid,
                            runtimeID: runtime,
                            expectedConversationID: expectedConversationID ?? verifiedConversationID,
                            isNativeAuthoritative: resolved.isNativeBindingAuthoritative,
                            provider: provider,
                            models: models,
                            gate: gate,
                            claim: claim,
                            workflowInput: workflowInput,
                            activeWindow: activeWindow,
                            deadline: deadline,
                            validateConversation: validateConversation,
                            validateCatalogBeforeFirstByte: tracker.sentAnyByte ? nil : validateCatalogGeneration
                        )
                        tracker.sentAnyByte = true
                    },
                    readScreen: { [self] in
                        try await MainActor.run {
                            guard ContinuousClock.now < deadline else {
                                throw AgentModelError("Model switch timed out.")
                            }
                            try gate.validate(claim)
                            try validateConversation()
                        }
                        let capture = try await tmuxService.captureAgentTerminal(paneID: paneID, identity: request.workspacePane)
                        return .init(ansi: capture.ansi, width: capture.width, height: capture.height)
                    },
                    expectedSelection: request.expectedSelection
                )
                // Recheck the composer immediately before entering the sequence.
                try gate.validate(claim)
                try validateConversation()
                try validateCatalogGeneration()
                do {
                    let confirmed = try await provider.selectModel(selection, models: models, terminal: terminal)
                    try gate.validate(claim)
                    try validateConversation()
                    return confirmed
                } catch {
                    // Human input is still waiting in the shared queue. Close
                    // only our recognized picker before releasing it, so a
                    // queued Return cannot save a global model default.
                    // Cleanup Escape is exempt from requireActivePane.
                    if
                        (try? validateConversation()) != nil,
                        let screen = try? await tmuxService.captureAgentTerminal(paneID: paneID, identity: request.workspacePane),
                        provider.isModelPicker(lines: screen.plainLines, models: models) {
                        _ = try await tmuxService.runWorkspaceCommand([["send-keys", "-t", paneID, "Escape"]], target: paneID, identity: request.workspacePane) { launch in
                            try validateConversation()
                            try launch()
                        }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    throw error
                }
            }
            do {
                if let workflowInput {
                    // Workflow caller already holds outer `gate.workflow(claim)`.
                    // NEVER re-enter `gate.workflow` or `gate.human` (avoids self-deadlock).
                    try gate.validate(workflowInput.claim)
                    cache.selection = try await agentConfigWriteLock.withLock(paneID: paneID, deadline: deadline) { @MainActor in
                        try await change(workflowInput.claim)
                    }
                } else {
                    // External caller: strict lock order `gate.human` (outer) -> `agentConfigWriteLock` (inner).
                    cache.selection = try await gate.human(paneID: paneID, deadline: deadline) { @MainActor [self] in
                        try await agentConfigWriteLock.withLock(paneID: paneID, deadline: deadline) { @MainActor in
                            try await change(gate.claim(paneID: paneID))
                        }
                    }
                }
            } catch is AgentPaneConfigWriteLockTimeoutError {
                throw AgentModelError("Model switch timed out waiting for another configuration operation.")
            }
        }
        try validateConversation()
        if request.selection == nil {
            try validateCatalogGeneration()
        }
        cache.inputGeneration = tmuxService.workflowInputGate?.claim(paneID: paneID).generation
        cache.controlTransport = .terminalCommand
        cache.allowsSwitchWhileWorking = false
        agentModelCatalogs = agentModelCatalogs.filter { windowManager.paneStates[$0.key] != nil }
        if agentModelCatalogCache.generationToken(forPluginID: candidate.pluginID) == startCatalogGeneration {
            agentModelCatalogs[paneID] = cache
        }
        return AgentModelSnapshot(
            runtimeID: runtime,
            models: models,
            selection: cache.selection,
            unavailableReason: reason,
            catalogWarning: cache.catalogWarning,
            conversationID: verifiedConversationID,
            controlTransport: .terminalCommand,
            allowsSwitchWhileWorking: false
        )
    }

    private func nativeModelUnavailableReason(
        paneID: String,
        allowsSwitchWhileWorking: Bool,
        isWorkflowConfiguration: Bool
    ) -> String? {
        guard let pane = windowManager.paneStates[paneID], let session = pane.agentSession else {
            return "The Agent is not ready."
        }
        // Always block pending human responses (covers both openForm and working-state pendingQuestionIDs).
        if session.needsHumanResponse {
            return "Answer the Agent's question or permission request first."
        }
        if !isWorkflowConfiguration, let gate = tmuxService.workflowInputGate, gate.isStepModelDeliveryActive(paneID: paneID) {
            return AgentWorkflowInputGate.stepModelDeliveryActiveMessage
        }
        if !allowsSwitchWhileWorking, session.state.isActiveWorking {
            return "Wait for the Agent to finish before switching models."
        }
        return nil
    }

    private func submitAgentModelCommand(
        _ command: String,
        paneID: String,
        pluginID: String,
        identity: WorkspacePaneIdentity,
        processID: String,
        runtimeID: String,
        expectedConversationID: String?,
        isNativeAuthoritative: Bool,
        provider: any AgentModelProviding,
        models: [AgentModelOption],
        gate: AgentWorkflowInputGate,
        claim: AgentWorkflowInputGate.Claim,
        workflowInput: AgentWorkflowModelInput?,
        activeWindow: String?,
        allowZeroWriteRetry: Bool,
        expectedSelection: AgentModelSelection?,
        deadline: ContinuousClock.Instant?,
        validateConversation: @escaping @MainActor @Sendable () throws -> Void,
        validateCatalogBeforeFirstByte: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws {
        @Dependency(AgentSessionIdentityClient.self) var identities
        let identityClient = identities
        var attempt = 0
        while true {
            if let deadline, ContinuousClock.now >= deadline {
                throw AgentModelError("Model switch timed out before terminal submission.")
            }
            let screen = try await AgentWorkflowComposerInspection.settledCapture(composer: provider.modelComposer) {
                try await tmuxService.captureAgentTerminal(paneID: paneID, identity: identity)
            }
            try await verifyNonNativeConversationWriter(
                paneID: paneID,
                pluginID: pluginID,
                processID: processID,
                runtimeID: runtimeID,
                expectedConversationID: expectedConversationID,
                isNativeAuthoritative: isNativeAuthoritative
            )
            try validateCatalogBeforeFirstByte?()
            if let issue = agentModelInputIssue(paneID: paneID, screen: screen, provider: provider, models: models, isWorkflowConfiguration: workflowInput != nil) {
                throw AgentModelError(issue)
            }
            if
                let expectedSelection,
                let live = provider.modelSelection(lines: screen.plainLines, models: models),
                live.model != expectedSelection.model || (live.effort != nil && expectedSelection.effort != nil && live.effort != expectedSelection.effort) {
                throw AgentModelError("The model selection changed. Refresh before switching again.")
            }
            let commands = try AgentModelTmuxSubmission.commands(command, paneID: paneID, capture: screen, activeWindow: activeWindow)
            let result = try await tmuxService.runWorkspaceCommand(commands, target: paneID, identity: identity) { launch in
                if let deadline, ContinuousClock.now >= deadline {
                    throw AgentModelError("Model switch timed out before terminal submission.")
                }
                try gate.validate(claim)
                try validateConversation()
                try validateCatalogBeforeFirstByte?()
                guard let livePane = self.windowManager.paneStates[paneID], let liveSession = livePane.agentSession else {
                    throw AgentModelError("The Agent is not ready.")
                }
                guard !liveSession.needsHumanResponse else {
                    throw AgentModelError("Answer the Agent's question or permission request first.")
                }
                guard !liveSession.state.isActiveWorking else {
                    throw AgentModelError("Wait for the Agent to finish before switching models.")
                }
                guard livePane.editorSession == nil, self.recoveredWorkspaceDrafts.localDrafts(paneID: paneID).isEmpty else {
                    throw AgentModelError("Finish or clear the input draft before switching models.")
                }
                guard identityClient.runtimeID(processID) == runtimeID else { throw AgentModelError("The Agent process changed before input was sent.") }
                if let workflowInput {
                    try gate.perform(claim) {
                        try workflowInput.authorization.performConfiguration {
                            try self.verifyNonNativeConversationWriterAtLaunch(
                                paneID: paneID,
                                pluginID: pluginID,
                                processID: processID,
                                runtimeID: runtimeID,
                                expectedConversationID: expectedConversationID,
                                isNativeAuthoritative: isNativeAuthoritative
                            )
                            try launch()
                        }
                    }
                } else {
                    try gate.perform(claim, checkingRestart: true) {
                        try self.verifyNonNativeConversationWriterAtLaunch(
                            paneID: paneID,
                            pluginID: pluginID,
                            processID: processID,
                            runtimeID: runtimeID,
                            expectedConversationID: expectedConversationID,
                            isNativeAuthoritative: isNativeAuthoritative
                        )
                        try launch()
                    }
                }
            }
            if !result.stdoutString.contains(AgentModelTmuxSubmission.rejection) {
                return
            }
            attempt += 1
            guard allowZeroWriteRetry, attempt <= 2 else {
                throw AgentModelError("The terminal input changed. Nothing was sent.")
            }
            try gate.validate(claim)
            try validateConversation()
            try validateCatalogBeforeFirstByte?()
            if let deadline, ContinuousClock.now >= deadline {
                throw AgentModelError("Model switch timed out before terminal submission.")
            }
            try await Task.sleep(for: .milliseconds(120))
        }
    }

    package func agentModelInputIssue(
        paneID: String,
        screen: AgentWorkflowTerminalCapture,
        provider: any AgentModelProviding,
        models: [AgentModelOption],
        isWorkflowConfiguration: Bool = false
    ) -> String? {
        guard let pane = windowManager.paneStates[paneID], let session = pane.agentSession else { return "The Agent is not ready." }
        if session.needsHumanResponse {
            return "Answer the Agent's question or permission request first."
        }
        if !isWorkflowConfiguration, let gate = tmuxService.workflowInputGate, gate.isStepModelDeliveryActive(paneID: paneID) {
            return AgentWorkflowInputGate.stepModelDeliveryActiveMessage
        }
        if session.state.isActiveWorking {
            return "Wait for the Agent to finish before switching models."
        }
        let lines = screen.plainLines
        let first = max(0, screen.cursorY - 8)
        let last = min(lines.count, screen.cursorY + 4)
        if first < last, lines[first..<last].contains(where: { $0.localizedCaseInsensitiveContains("esc to interrupt") || $0.localizedCaseInsensitiveContains("esc to stop") }) {
            return "Wait for the Agent to finish before switching models."
        }
        if pane.editorSession != nil || !recoveredWorkspaceDrafts.localDrafts(paneID: paneID).isEmpty {
            return "Finish or clear the input draft before switching models."
        }
        // Single-line model commands can use tmux's native paste on older servers.
        // Automatic workflows retain their explicit input-mode requirement.
        guard AgentWorkflowComposerInspection.readiness(screen, composer: provider.modelComposer, allowUnknownBracketedPaste: true) == .ready else {
            return "Switch models when the Agent is idle and its input is empty."
        }
        return provider.modelSwitchIssue(lines: lines, models: models)
    }

    private func sendAgentModelKeys(
        _ keys: [TmuxKey],
        paneID: String,
        pluginID: String,
        identity: WorkspacePaneIdentity,
        processID: String,
        runtimeID: String,
        expectedConversationID: String?,
        isNativeAuthoritative: Bool,
        provider: any AgentModelProviding,
        models: [AgentModelOption],
        gate: AgentWorkflowInputGate,
        claim: AgentWorkflowInputGate.Claim,
        workflowInput: AgentWorkflowModelInput?,
        activeWindow: String?,
        deadline: ContinuousClock.Instant?,
        validateConversation: @escaping @MainActor @Sendable () throws -> Void,
        validateCatalogBeforeFirstByte: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws {
        @Dependency(AgentSessionIdentityClient.self) var identities
        let identityClient = identities
        var sentAnyKey = false
        for key in keys {
            try Task.checkCancellation()
            try gate.validate(claim)
            try validateConversation()
            if !sentAnyKey, key != .escape {
                try validateCatalogBeforeFirstByte?()
            }
            guard identityClient.runtimeID(processID) == runtimeID else { throw AgentModelError("The Agent process changed.") }
            if case let .delay(milliseconds) = key {
                if let deadline, ContinuousClock.now >= deadline {
                    throw AgentModelError("Model switch timed out before confirming.")
                }
                try await Task.sleep(for: .milliseconds(milliseconds))
                continue
            }
            if key != .escape {
                if let deadline, ContinuousClock.now >= deadline {
                    throw AgentModelError("Model switch timed out before confirming.")
                }
                guard windowManager.paneStates[paneID]?.agentSession?.needsHumanResponse != true else {
                    throw AgentModelError("Answer the Agent's question or permission request first.")
                }
                try await verifyNonNativeConversationWriter(
                    paneID: paneID,
                    pluginID: pluginID,
                    processID: processID,
                    runtimeID: runtimeID,
                    expectedConversationID: expectedConversationID,
                    isNativeAuthoritative: isNativeAuthoritative
                )
                if !sentAnyKey {
                    try validateCatalogBeforeFirstByte?()
                }
                if let deadline, ContinuousClock.now >= deadline {
                    throw AgentModelError("Model switch timed out before confirming.")
                }
            } else if windowManager.paneStates[paneID]?.agentSession?.needsHumanResponse == true {
                // Only send Escape while a question/permission is pending if the screen
                // still confirms our own model picker menu is open.
                let screen = try await tmuxService.captureAgentTerminal(paneID: paneID, identity: identity)
                guard provider.isModelPicker(lines: screen.plainLines, models: models) else {
                    throw AgentModelError("Answer the Agent's question or permission request first.")
                }
            }
            let arguments: [String]
            if case let .text(text) = key {
                arguments = ["send-keys", "-t", paneID, "-l", "--", text]
            } else {
                arguments = ["send-keys", "-t", paneID, key.tmuxKeyName]
            }
            // Window-active-pane callers guard non-Escape menu keys with `#{window_id}` + `#{pane_active}`.
            // Cleanup Escape and fixed-pane callers (Workflow / Chat / Orbie) are exempt.
            let commands: [[String]]
            if let activeWindow, key != .escape {
                commands = try AgentModelTmuxSubmission.activePaneGuardedCommands(
                    [arguments],
                    paneID: paneID,
                    activeWindow: activeWindow,
                    requireActivePane: true
                )
            } else {
                commands = [arguments]
            }
            let enforceCatalogAtLaunch = !sentAnyKey && key != .escape
            let result = try await tmuxService.runWorkspaceCommand(commands, target: paneID, identity: identity) { launch in
                try gate.validate(claim)
                try validateConversation()
                if enforceCatalogAtLaunch {
                    try validateCatalogBeforeFirstByte?()
                }
                if key != .escape {
                    if let deadline, ContinuousClock.now >= deadline {
                        throw AgentModelError("Model switch timed out before confirming.")
                    }
                    guard self.windowManager.paneStates[paneID]?.agentSession?.needsHumanResponse != true else {
                        throw AgentModelError("Answer the Agent's question or permission request first.")
                    }
                }
                guard identityClient.runtimeID(processID) == runtimeID else { throw AgentModelError("The Agent process changed before input was sent.") }
                if let workflowInput {
                    try gate.perform(claim) {
                        try workflowInput.authorization.performConfiguration {
                            if key != .escape {
                                try self.verifyNonNativeConversationWriterAtLaunch(
                                    paneID: paneID,
                                    pluginID: pluginID,
                                    processID: processID,
                                    runtimeID: runtimeID,
                                    expectedConversationID: expectedConversationID,
                                    isNativeAuthoritative: isNativeAuthoritative
                                )
                            }
                            try launch()
                        }
                    }
                } else {
                    try gate.perform(claim, checkingRestart: true) {
                        if key != .escape {
                            try self.verifyNonNativeConversationWriterAtLaunch(
                                paneID: paneID,
                                pluginID: pluginID,
                                processID: processID,
                                runtimeID: runtimeID,
                                expectedConversationID: expectedConversationID,
                                isNativeAuthoritative: isNativeAuthoritative
                            )
                        }
                        try launch()
                    }
                }
            }
            if activeWindow != nil, key != .escape, result.stdoutString.contains(AgentModelTmuxSubmission.rejection) {
                throw AgentModelError("The active terminal pane changed before confirming the model change.")
            }
            sentAnyKey = true
        }
    }
}
