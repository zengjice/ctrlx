import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

private let modelLogger = Logger(label: "com.jicezeng.ctrlx.agent-models")

struct AgentModelRuntimeCache {
    let runtimeID: String
    let models: [AgentModelOption]
    var pluginID: String?
    var conversationID: String?
    var selection: AgentModelSelection?
    var inputGeneration: UInt64?
    var unavailableReason: String?
    var catalogWarning: String?
    var controlTransport: AgentControlTransport?
    var allowsSwitchWhileWorking: Bool?
}

extension AppCoordinator {
    func handleAgentModels(
        _ request: AgentModelControls,
        paneID: String,
        workflowInput: AgentWorkflowModelInput? = nil,
        expectedConversationID: String? = nil,
        requireActivePane: Bool = false
    ) async throws -> AgentModelSnapshot {
        let start = ContinuousClock.now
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
                value = try await agentModelReads.read(paneID: paneID, identity: request.workspacePane, refresh: request.refresh, expectedConversationID: resolvedExpectedConversationID) { [self] in
                    try await performAgentModels(
                        request,
                        paneID: paneID,
                        workflowInput: workflowInput,
                        expectedConversationID: resolvedExpectedConversationID,
                        requireActivePane: requireActivePane
                    )
                }
            } else {
                try await agentModelReads.waitForRead(paneID: paneID, identity: request.workspacePane)
                value = try await performAgentModels(
                    request,
                    paneID: paneID,
                    workflowInput: workflowInput,
                    expectedConversationID: resolvedExpectedConversationID,
                    requireActivePane: requireActivePane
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
                    if let claudeID = pane.claudeSessionID, !claudeID.isEmpty, claudeID != resolvedExpectedConversationID {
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

    func recordAgentModelDiagnostic(paneID: String, phase: String, since start: ContinuousClock.Instant, failure: String? = nil) {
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
        requireActivePane: Bool
    ) async throws -> AgentModelSnapshot {
        @Dependency(AgentSessionIdentityClient.self) var identities
        let identityClient = identities
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        if request.selection == nil {
            guard !agentModelRequests.contains(paneID) else { throw AgentModelError("Model controls are refreshing. Try again shortly.") }
            agentModelRequests.insert(paneID)
        }
        defer {
            if request.selection == nil {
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
            let controlContext = AgentSessionControlContext(
                paneID: paneID,
                workspacePane: resolved.binding.workspacePane,
                pluginID: candidate.pluginID,
                processID: pid,
                runtimeID: runtime,
                identityState: .verified(conversationID),
                workingDirectory: resolved.info.currentPath,
                timeout: .seconds(10)
            )
            if let nativeState = try? await provider.readNativeModels(controlContext, forceRefresh: request.refresh) {
                try validateConversation()
                let nativeUnavailableReason = nativeModelUnavailableReason(
                    paneID: paneID,
                    allowsSwitchWhileWorking: nativeState.allowsSwitchWhileWorking,
                    workflowInput: workflowInput
                )

                if let targetSelection = request.selection {
                    guard nativeUnavailableReason == nil else {
                        throw AgentModelError(nativeUnavailableReason ?? "Model switching is currently unavailable.")
                    }
                    guard nativeState.conversationID == expectedConversationID else {
                        throw AgentModelError("The active conversation changed. Reopen its model controls.")
                    }
                    let outcome: AgentControlWriteOutcome<AgentModelSelection> = try await agentConfigWriteLock.withLock(paneID: paneID) { @MainActor [self] in
                        try validateConversation()
                        if
                            let liveReason = nativeModelUnavailableReason(
                                paneID: paneID,
                                allowsSwitchWhileWorking: nativeState.allowsSwitchWhileWorking,
                                workflowInput: workflowInput
                            ) {
                            return .notSent(reason: liveReason, fallbackEligible: false)
                        }
                        if
                            let expected = request.expectedSelection,
                            let live = nativeState.selection,
                            live.model != expected.model || (live.effort != nil && expected.effort != nil && live.effort != expected.effort) {
                            return .notSent(reason: "The model selection changed. Refresh before switching again.", fallbackEligible: false)
                        }
                        let beforeWrite: AgentControlBeforeWrite = { [self] launch in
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
                                try gate.performNativeControl(agentID: agentID(forPane: paneID), paneID: paneID, write: launch)
                            }
                        }
                        return await provider.selectModelNative(
                            targetSelection,
                            expectedSelection: request.expectedSelection,
                            context: controlContext,
                            beforeWrite: beforeWrite
                        )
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
        var cache = agentModelCatalogs[paneID]
        if cache?.pluginID != currentPane.agentSession?.pluginID || cache?.conversationID != verifiedConversationID {
            cache = nil
        }
        if cache?.runtimeID != runtime || request.refresh {
            let catalogStart = ContinuousClock.now
            do {
                let context = try await processes.modelContext(pid, runtime, resolved.info.currentPath, provider.modelDiscoveryCommand)
                if let issue = provider.modelRuntimeIssue(context) {
                    guard context.discoveryVersion?.isEmpty == false else {
                        throw AgentModelError(issue)
                    }
                    if cache?.runtimeID == runtime, cache?.models.isEmpty == false {
                        throw AgentModelError(issue)
                    }
                    cache = AgentModelRuntimeCache(runtimeID: runtime, models: [], pluginID: currentPane.agentSession?.pluginID, conversationID: verifiedConversationID, unavailableReason: issue)
                } else {
                    let models = try await provider.modelOptions(context)
                    cache = AgentModelRuntimeCache(runtimeID: runtime, models: models, pluginID: currentPane.agentSession?.pluginID, conversationID: verifiedConversationID)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard cache?.runtimeID == runtime, cache?.models.isEmpty == false, identityClient.runtimeID(pid) == runtime else { throw error }
                cache?.catalogWarning = "Could not refresh models; using this session's previous list. \(error.localizedDescription)"
                recordAgentModelDiagnostic(paneID: paneID, phase: "catalog-refresh-failed", since: catalogStart, failure: error.localizedDescription)
            }
            try validateConversation()
            // Keep a successful catalog even if the following terminal read fails.
            agentModelCatalogs = agentModelCatalogs.filter { windowManager.paneStates[$0.key] != nil }
            agentModelCatalogs[paneID] = cache
            recordAgentModelDiagnostic(paneID: paneID, phase: "catalog", since: catalogStart)
        }
        guard var cache else { throw AgentModelError("Model discovery did not finish.") }
        if let reason = cache.unavailableReason {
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
        recordAgentModelDiagnostic(paneID: paneID, phase: "terminal", since: captureStart)
        let generation = tmuxService.workflowInputGate?.claim(paneID: paneID).generation
        if cache.inputGeneration != generation {
            cache.selection = nil
        }
        if let current = provider.modelSelection(lines: screen.plainLines, models: models) {
            // A missing effort is unknown; never borrow it from last-turn telemetry.
            cache.selection = current
        }
        let reason = agentModelInputIssue(paneID: paneID, screen: screen, provider: provider, models: models, workflowInput: workflowInput)
        if let selection = request.selection {
            guard reason == nil else { throw AgentModelError(reason ?? "The terminal is not ready.") }
            guard let gate = tmuxService.workflowInputGate else { throw AgentModelError("The terminal input queue is not ready.") }
            let activeWindow: String? = (requireActivePane && workflowInput == nil && resolved.info.stableWindowId.hasPrefix("@"))
                ? resolved.info.stableWindowId
                : nil
            let change: @MainActor @Sendable (AgentWorkflowInputGate.Claim) async throws -> AgentModelSelection = { [self] claim in
                let current = try await AgentWorkflowComposerInspection.settledCapture(composer: provider.modelComposer) {
                    try await tmuxService.captureAgentTerminal(paneID: paneID, identity: request.workspacePane)
                }
                try validateConversation()
                if let issue = agentModelInputIssue(paneID: paneID, screen: current, provider: provider, models: models, workflowInput: workflowInput) {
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
                            try gate.validate(claim)
                            try validateConversation()
                        }
                        return try await tmuxService.captureAgentTerminal(paneID: paneID, identity: request.workspacePane).plainLines
                    },
                    submit: { [self] command in
                        try await submitAgentModelCommand(
                            command,
                            paneID: paneID,
                            identity: request.workspacePane,
                            processID: pid,
                            runtimeID: runtime,
                            provider: provider,
                            models: models,
                            gate: gate,
                            claim: claim,
                            workflowInput: workflowInput,
                            activeWindow: activeWindow,
                            allowZeroWriteRetry: !tracker.sentAnyByte,
                            validateConversation: validateConversation
                        )
                        tracker.sentAnyByte = true
                    },
                    send: { [self] keys in
                        try await sendAgentModelKeys(
                            keys,
                            paneID: paneID,
                            identity: request.workspacePane,
                            processID: pid,
                            runtimeID: runtime,
                            gate: gate,
                            claim: claim,
                            workflowInput: workflowInput,
                            activeWindow: activeWindow,
                            validateConversation: validateConversation
                        )
                        tracker.sentAnyByte = true
                    },
                    readScreen: { [self] in
                        try await MainActor.run {
                            try gate.validate(claim)
                            try validateConversation()
                        }
                        let capture = try await tmuxService.captureAgentTerminal(paneID: paneID, identity: request.workspacePane)
                        return .init(ansi: capture.ansi, width: capture.width, height: capture.height)
                    }
                )
                // Recheck the composer immediately before entering the sequence.
                try gate.validate(claim)
                try validateConversation()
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
            if let workflowInput {
                // Workflow caller already holds outer `gate.workflow(claim)`.
                // NEVER re-enter `gate.workflow` or `gate.human` (avoids self-deadlock).
                try gate.validate(workflowInput.claim)
                cache.selection = try await agentConfigWriteLock.withLock(paneID: paneID) { @MainActor in
                    try await change(workflowInput.claim)
                }
            } else {
                // External caller: strict lock order `gate.human` (outer) -> `agentConfigWriteLock` (inner).
                cache.selection = try await gate.human(paneID: paneID) { @MainActor [self] in
                    try await agentConfigWriteLock.withLock(paneID: paneID) { @MainActor in
                        try await change(gate.claim(paneID: paneID))
                    }
                }
            }
        }
        try validateConversation()
        cache.inputGeneration = tmuxService.workflowInputGate?.claim(paneID: paneID).generation
        cache.controlTransport = .terminalCommand
        cache.allowsSwitchWhileWorking = false
        agentModelCatalogs = agentModelCatalogs.filter { windowManager.paneStates[$0.key] != nil }
        agentModelCatalogs[paneID] = cache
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
        workflowInput: AgentWorkflowModelInput?
    ) -> String? {
        guard let pane = windowManager.paneStates[paneID], let session = pane.agentSession else {
            return "The Agent is not ready."
        }
        // Always block pending human responses (covers both openForm and working-state pendingQuestionIDs).
        if session.needsHumanResponse {
            return "Answer the Agent's question or permission request first."
        }
        if workflowInput == nil, let gate = tmuxService.workflowInputGate, gate.isWorkflowReserved(agentID(forPane: paneID)) {
            return "A Workflow is using this Agent. Wait for it to finish before switching models."
        }
        if !allowsSwitchWhileWorking, session.state.isActiveWorking {
            return "Wait for the Agent to finish before switching models."
        }
        return nil
    }

    private func submitAgentModelCommand(
        _ command: String,
        paneID: String,
        identity: WorkspacePaneIdentity,
        processID: String,
        runtimeID: String,
        provider: any AgentModelProviding,
        models: [AgentModelOption],
        gate: AgentWorkflowInputGate,
        claim: AgentWorkflowInputGate.Claim,
        workflowInput: AgentWorkflowModelInput?,
        activeWindow: String?,
        allowZeroWriteRetry: Bool,
        validateConversation: @escaping @MainActor @Sendable () throws -> Void
    ) async throws {
        @Dependency(AgentSessionIdentityClient.self) var identities
        let identityClient = identities
        var attempt = 0
        while true {
            let screen = try await AgentWorkflowComposerInspection.settledCapture(composer: provider.modelComposer) {
                try await tmuxService.captureAgentTerminal(paneID: paneID, identity: identity)
            }
            if let issue = agentModelInputIssue(paneID: paneID, screen: screen, provider: provider, models: models, workflowInput: workflowInput) {
                throw AgentModelError(issue)
            }
            let commands = try AgentModelTmuxSubmission.commands(command, paneID: paneID, capture: screen, activeWindow: activeWindow)
            let result = try await tmuxService.runWorkspaceCommand(commands, target: paneID, identity: identity) { launch in
                try gate.validate(claim)
                try validateConversation()
                guard identityClient.runtimeID(processID) == runtimeID else { throw AgentModelError("The Agent process changed before input was sent.") }
                if let workflowInput {
                    try gate.perform(claim) {
                        try workflowInput.authorization.performConfiguration(launch)
                    }
                } else {
                    try gate.perform(claim, checkingWorkflowAgent: self.agentID(forPane: paneID), write: launch)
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
            try await Task.sleep(for: .milliseconds(120))
        }
    }

    func agentModelInputIssue(
        paneID: String,
        screen: AgentWorkflowTerminalCapture,
        provider: any AgentModelProviding,
        models: [AgentModelOption],
        workflowInput: AgentWorkflowModelInput? = nil
    ) -> String? {
        guard let pane = windowManager.paneStates[paneID], let session = pane.agentSession else { return "The Agent is not ready." }
        if session.needsHumanResponse {
            return "Answer the Agent's question or permission request first."
        }
        if workflowInput == nil, let gate = tmuxService.workflowInputGate, gate.isWorkflowReserved(agentID(forPane: paneID)) {
            return "A Workflow is using this Agent. Wait for it to finish before switching models."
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
        identity: WorkspacePaneIdentity,
        processID: String,
        runtimeID: String,
        gate: AgentWorkflowInputGate,
        claim: AgentWorkflowInputGate.Claim,
        workflowInput: AgentWorkflowModelInput?,
        activeWindow: String?,
        validateConversation: @escaping @MainActor @Sendable () throws -> Void
    ) async throws {
        @Dependency(AgentSessionIdentityClient.self) var identities
        let identityClient = identities
        for key in keys {
            try Task.checkCancellation()
            try gate.validate(claim)
            try validateConversation()
            guard identityClient.runtimeID(processID) == runtimeID else { throw AgentModelError("The Agent process changed.") }
            if case let .delay(milliseconds) = key {
                try await Task.sleep(for: .milliseconds(milliseconds))
                continue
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
            let result = try await tmuxService.runWorkspaceCommand(commands, target: paneID, identity: identity) { launch in
                try gate.validate(claim)
                try validateConversation()
                guard identityClient.runtimeID(processID) == runtimeID else { throw AgentModelError("The Agent process changed before input was sent.") }
                if let workflowInput {
                    try gate.perform(claim) {
                        try workflowInput.authorization.performConfiguration(launch)
                    }
                } else {
                    try gate.perform(claim, checkingWorkflowAgent: self.agentID(forPane: paneID), write: launch)
                }
            }
            if activeWindow != nil, key != .escape, result.stdoutString.contains(AgentModelTmuxSubmission.rejection) {
                throw AgentModelError("The active terminal pane changed before confirming the model change.")
            }
        }
    }
}
