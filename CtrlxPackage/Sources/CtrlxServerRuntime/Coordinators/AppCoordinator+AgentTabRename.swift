import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import os

extension AppCoordinator {
    /// CLI `window.set_name` entry point: tab-only rename that shares Stage A
    /// revision tracking and persisted role-recovery cancellation without any
    /// Stage B native session write.
    package func renameCLIWindow(_ windowID: String, name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw APIError.invalidParams("name cannot be empty")
        }
        let target = try await tmuxService.captureWorkspacePane(target: windowID)
        _ = try await renameTerminalWindow(
            windowID,
            name: trimmed,
            expectedWorkspacePane: target.identity,
            expectedAgentTarget: nil
        )
    }

    /// Two-stage decoupled tab rename:
    /// - Stage A: renames the tmux window (checked strictly by window identity)
    ///   and increments `windowRenameRevisions[windowID]` synchronously.
    /// - Stage B: when `expectedAgentTarget != nil`, synchronizes the original
    ///   captured Agent conversation title via native control first (or bounded
    ///   TUI fallback on `.unsupported` / `.notSent(fallbackEligible: true)`).
    ///   When `expectedAgentTarget == nil`, Stage B performs zero RPC and zero keys.
    package func renameTerminalWindow(
        _ windowID: String,
        name: String,
        expectedWorkspacePane: WorkspacePaneIdentity?,
        expectedAgentTarget: AgentSessionControlTarget? = nil
    ) async throws -> AgentSessionRenameFeedback? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AgentWorkflowError("Tab name must not be empty.") }

        let active = try? await tmuxService.captureWorkspacePane(target: windowID, expectedServerID: expectedWorkspacePane?.serverID)
        let windowIdentity = expectedWorkspacePane ?? active?.identity
        let preRenameCachedTitle = active.flatMap { windowManager.paneStates[$0.info.paneId]?.windowName }

        // Stage A: tmux tab rename — always succeeds independently of Agent sync.
        try await tmuxService.renameWindow(target: windowID, name: name, expectedWorkspacePane: windowIdentity)
        let committedRevision: (windowUUID: UUID, revision: UInt64)?
        if let winUUID = windowIdentity?.windowID {
            let next = (windowRenameRevisions[winUUID] ?? 0) &+ 1
            windowRenameRevisions[winUUID] = next
            windowRenameTitles[winUUID] = name
            agentTabAutoTitleCoordinator?.cancel(windowID: winUUID)
            committedRevision = (winUUID, next)
        } else {
            committedRevision = nil
        }

        if let roleRecovery = agentRoleRecovery {
            var affectedPaneIDs = Set<UUID>()
            if let winUUID = windowIdentity?.windowID {
                let liveTarget = active?.identity.windowID == winUUID
                    ? (active?.info.stableWindowId ?? windowID)
                    : windowID
                if
                    let livePaneIDs = try? await tmuxService.liveWindowPaneIDs(
                        target: liveTarget,
                        expectedWindowID: winUUID,
                        expectedServerID: windowIdentity?.serverID
                    ) {
                    affectedPaneIDs = livePaneIDs
                } else if let activeIdentity = active?.identity, activeIdentity.windowID == winUUID {
                    affectedPaneIDs.insert(activeIdentity.paneID)
                }
            } else if let paneID = active?.identity.paneID {
                affectedPaneIDs.insert(paneID)
            }
            if !affectedPaneIDs.isEmpty || windowIdentity?.windowID != nil {
                await roleRecovery.cancelPendingTitleSyncForManualRename(
                    paneIDs: affectedPaneIDs,
                    windowID: windowIdentity?.windowID
                )
            }
        }

        let refreshedPanes = await tmuxService.refreshPanes()
        if !refreshedPanes.isEmpty || tmuxService.hasAuthoritativePaneSnapshot {
            windowManager.updatePaneStates(from: refreshedPanes)
        }
        if expectedAgentTarget != nil {
            await refreshAgentCommandIdentity()
        } else {
            _ = windowManager.refreshAgentControlTargets()
        }
        await connectedViewerManager?.pushSessionStateToAll()

        // Stage B: zero-write Tab-only finish when no original Agent target was captured.
        guard let target = expectedAgentTarget else {
            return nil
        }
        return await syncAgentSessionTitleInternal(
            windowID: windowID,
            expectedTitle: name,
            target: target,
            committedRevision: committedRevision,
            preRenameCachedTitle: preRenameCachedTitle,
            totalBudget: .seconds(8),
            nativeHelperBudget: .seconds(7)
        )
    }

    /// Pure-sync manual retry: NEVER calls `tmux rename-window`.
    package func syncAgentSessionTitle(
        _ request: SyncAgentSessionTitle,
        expectedWorkspacePane: WorkspacePaneIdentity?
    ) async -> AgentSessionRenameFeedback {
        let title = request.expectedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            return .init(outcome: .rejected, message: "Tab name must not be empty.", canRetry: false)
        }
        if let expectedWorkspacePane, !expectedWorkspacePane.isSameWindow(as: request.target.workspacePane) {
            return .init(outcome: .notSent, message: "The tab changed. Rename it again if needed.", canRetry: false)
        }
        return await syncAgentSessionTitleInternal(
            windowID: request.windowId,
            expectedTitle: title,
            target: request.target,
            committedRevision: nil,
            preRenameCachedTitle: nil,
            totalBudget: .seconds(10),
            nativeHelperBudget: .seconds(8)
        )
    }

    private func syncAgentSessionTitleInternal(
        windowID: String,
        expectedTitle: String,
        target: AgentSessionControlTarget,
        committedRevision: (windowUUID: UUID, revision: UInt64)?,
        preRenameCachedTitle: String?,
        totalBudget: Duration,
        nativeHelperBudget: Duration
    ) async -> AgentSessionRenameFeedback {
        guard AgentTabRenameInput.validTitle(expectedTitle) else {
            return .init(outcome: .rejected, message: "Use a single-line conversation title of up to 200 characters.", canRetry: false)
        }

        let deadline = ContinuousClock.now + totalBudget
        let active: (info: PaneInfo, identity: WorkspacePaneIdentity)?
        do {
            active = try await tmuxService.captureWorkspacePane(target: windowID, expectedServerID: target.workspacePane.serverID)
        } catch {
            return .init(outcome: .notSent, message: "The tab is no longer available.", canRetry: false)
        }
        guard
            let active,
            active.info.isActive,
            active.identity.isSameWindow(as: target.workspacePane),
            active.identity.isSamePane(as: target.workspacePane) else {
            return .init(outcome: .notSent, message: "The active tab or pane changed. Agent title was not updated.", canRetry: false)
        }
        let paneID = active.info.paneId
        let windowUUID = target.workspacePane.windowID
        let observedCommittedTitle = OSAllocatedUnfairLock(initialState: windowManager.paneStates[paneID]?.windowName == expectedTitle)

        let isTitleFresh: @MainActor @Sendable () -> Bool = { [self] in
            if let committedRevision {
                guard
                    windowRenameRevisions[committedRevision.windowUUID] == committedRevision.revision,
                    windowRenameTitles[committedRevision.windowUUID] == expectedTitle else {
                    return false
                }
            } else if let latestTitle = windowRenameTitles[windowUUID], latestTitle != expectedTitle {
                return false
            }
            guard
                let pane = windowManager.paneStates[paneID],
                pane.isActive,
                pane.workspaceIdentity?.isSameWindow(as: target.workspacePane) == true,
                pane.workspaceIdentity?.isSamePane(as: target.workspacePane) == true else {
                return false
            }
            let liveTitle = pane.windowName
            if liveTitle == expectedTitle {
                observedCommittedTitle.withLock { $0 = true }
            } else if !liveTitle.isEmpty {
                let alreadyObserved = observedCommittedTitle.withLock { $0 }
                if alreadyObserved || committedRevision == nil || liveTitle != preRenameCachedTitle {
                    return false
                }
            }
            return true
        }

        let verifyLiveWindowAndActivePane: @MainActor @Sendable () async -> Bool = { [self] in
            guard
                let live = try? await tmuxService.captureWorkspacePane(target: windowID, expectedServerID: target.workspacePane.serverID),
                live.info.isActive,
                live.identity.isSameWindow(as: target.workspacePane),
                live.identity.isSamePane(as: target.workspacePane),
                live.info.windowName == expectedTitle else {
                return false
            }
            return true
        }

        guard isTitleFresh(), active.info.windowName == expectedTitle else {
            return .init(outcome: .notSent, message: "A newer tab rename superseded this sync.", canRetry: false)
        }

        guard
            let registry = pluginRegistry,
            let renaming = registry.core(target.pluginID) as? any AgentSessionRenaming else {
            return .init(outcome: .unsupported, message: "This Agent does not support automatic conversation renaming.", canRetry: false)
        }

        guard
            let detected = await tmuxService.detectAgentPanesIfAvailable(
                processNamesByPlugin: registry.processNamesByPlugin,
                refreshSnapshot: true,
                onlyPaneID: paneID
            ),
            let candidate = detected[paneID],
            candidate.pluginID == target.pluginID else {
            return .init(outcome: .notSent, message: "The active Agent changed. Conversation title was not updated.", canRetry: false)
        }

        var resolved: ResolvedAgentControlIdentity
        do {
            resolved = try await resolveAgentControlIdentity(paneID: paneID, detected: candidate)
        } catch {
            return .init(outcome: .notSent, message: error.localizedDescription, canRetry: false)
        }

        guard
            resolved.binding.workspacePane.isSamePane(as: target.workspacePane),
            resolved.binding.pluginID == target.pluginID,
            resolved.binding.runtimeID == target.runtimeID else {
            return .init(outcome: .notSent, message: "The Agent process changed. Conversation title was not updated.", canRetry: false)
        }

        // Phase 1 bounded startup wait: strictly limited to monotonic `.initialUnbound`
        // (never `.switching` or `.unknown`) and carved out of the same outer budget.
        if resolved.identityState == .initialUnbound {
            let waitUntil = min(deadline - .seconds(2), ContinuousClock.now + .seconds(3))
            while ContinuousClock.now < waitUntil {
                guard isTitleFresh() else {
                    return .init(outcome: .notSent, message: "A newer tab rename superseded this sync.", canRetry: false)
                }
                try? await Task.sleep(for: .milliseconds(150))
                if let refreshed = try? await resolveAgentControlIdentity(paneID: paneID, detected: candidate) {
                    resolved = refreshed
                    if resolved.identityState != .initialUnbound {
                        break
                    }
                } else {
                    break
                }
            }
        }

        guard
            case let .verified(verifiedID) = resolved.identityState,
            verifiedID == target.conversationID else {
            return .init(outcome: .notSent, message: "The active Agent conversation changed or is unverified.", canRetry: false)
        }

        let responseContext: PluginResponseContext?
        if resolved.isNativeBindingAuthoritative {
            responseContext = nil
        } else if let currentPane = windowManager.paneStates[paneID] {
            responseContext = try? PluginResponseContext(
                pluginID: target.pluginID,
                pane: currentPane,
                requestID: nil,
                expectedWorkspacePane: target.workspacePane
            )
        } else {
            return .init(outcome: .notSent, message: "The Agent terminal is unavailable.", canRetry: false)
        }

        // Channel A: Native out-of-band control under per-pane ConfigWriteLock.
        let nativeOutcome: AgentControlWriteOutcome<String>
        do {
            nativeOutcome = try await agentConfigWriteLock.withLock(paneID: paneID, deadline: deadline) { @MainActor [self] in
                let remaining = deadline - ContinuousClock.now
                guard remaining >= .milliseconds(500) else {
                    return .deferred(reason: "Timed out before syncing the conversation title. Retry when ready.", canRetry: true)
                }
                guard isTitleFresh(), await verifyLiveWindowAndActivePane() else {
                    return .notSent(reason: "The active tab, pane, or title changed. Agent title was not updated.", fallbackEligible: false)
                }
                do {
                    try validateControlConversation(
                        paneID: paneID,
                        pluginID: target.pluginID,
                        expectedWorkspacePane: target.workspacePane,
                        processID: resolved.binding.processID,
                        runtimeID: target.runtimeID,
                        expectedConversationID: target.conversationID,
                        responseContext: responseContext
                    )
                } catch {
                    return .notSent(reason: error.localizedDescription, fallbackEligible: false)
                }
                if windowManager.paneStates[paneID]?.agentSession?.needsHumanResponse == true {
                    return .deferred(reason: "Answer the Agent's question or permission request before syncing the title.", canRetry: true)
                }
                let postCheckRemaining = deadline - ContinuousClock.now
                guard postCheckRemaining >= .milliseconds(500) else {
                    return .deferred(reason: "Timed out before syncing the conversation title. Retry when ready.", canRetry: true)
                }
                let context = AgentSessionControlContext(
                    paneID: paneID,
                    workspacePane: target.workspacePane,
                    pluginID: target.pluginID,
                    processID: resolved.binding.processID,
                    runtimeID: target.runtimeID,
                    identityState: .verified(target.conversationID),
                    workingDirectory: resolved.info.currentPath,
                    timeout: min(nativeHelperBudget, postCheckRemaining)
                )
                let beforeWrite: AgentControlBeforeWrite = { [self] launch in
                    guard ContinuousClock.now < deadline else {
                        throw AgentControlDeferredError("Timed out before syncing the conversation title.")
                    }
                    guard isTitleFresh() else {
                        throw AgentWorkflowError("A newer tab rename superseded this sync.")
                    }
                    try validateControlConversation(
                        paneID: paneID,
                        pluginID: target.pluginID,
                        expectedWorkspacePane: target.workspacePane,
                        processID: resolved.binding.processID,
                        runtimeID: target.runtimeID,
                        expectedConversationID: target.conversationID,
                        responseContext: responseContext
                    )
                    guard windowManager.paneStates[paneID]?.agentSession?.needsHumanResponse != true else {
                        throw AgentWorkflowError("Answer the Agent's question or permission request before syncing the title.")
                    }
                    if let gate = tmuxService.workflowInputGate {
                        try gate.performNativeControl(agentID: agentID(forPane: paneID), paneID: paneID, write: launch)
                    } else {
                        try launch()
                    }
                }
                return await AgentControlLiveCheck.$deadline.withValue(deadline) {
                    await AgentControlLiveCheck.$verifyBeforeWrite.withValue({
                        guard ContinuousClock.now < deadline else {
                            throw AgentControlDeferredError("Timed out before syncing the conversation title.")
                        }
                        let fresh = await MainActor.run { isTitleFresh() }
                        let liveActive = await verifyLiveWindowAndActivePane()
                        guard fresh, liveActive else {
                            throw AgentWorkflowError("The active tab, pane, or title changed. Agent title was not updated.")
                        }
                    }) {
                        await renaming.renameSessionNative(expectedTitle, context: context, beforeWrite: beforeWrite)
                    }
                }
            }
        } catch is AgentPaneConfigWriteLockTimeoutError {
            return .init(outcome: .deferred, message: "Timed out waiting to sync the conversation title. Retry when ready.", canRetry: true)
        } catch {
            return .init(outcome: .notSent, message: error.localizedDescription, canRetry: false)
        }

        // `agentConfigWriteLock` is now released before any TUI fallback enters `gate.human`
        // (enforces strict global lock order: AgentWorkflowInputGate -> ConfigWriteLock -> leaf lock).
        switch nativeOutcome {
        case .applied:
            return .init(outcome: .applied, message: nil, canRetry: false)
        case .sent:
            return .init(outcome: .sent, message: nil, canRetry: false)
        case let .rejected(reason):
            return .init(outcome: .rejected, message: reason, canRetry: false)
        case let .uncertain(reason):
            // NEVER downgrade `.uncertain` to TUI replay.
            return .init(outcome: .uncertain, message: reason, canRetry: false)
        case let .deferred(reason, canRetry):
            return .init(outcome: .deferred, message: reason, canRetry: canRetry)
        case let .notSent(reason, fallbackEligible):
            if !fallbackEligible {
                return .init(outcome: .notSent, message: reason, canRetry: false)
            }
        case .unsupported:
            break
        }

        // Channel B: TUI fallback.
        // Outer `gate.human(editsInput: false)` preserves any prepared Workflow claim
        // on zero-write skips; inner `agentConfigWriteLock` serializes with native writes.
        guard ContinuousClock.now < deadline else {
            return .init(outcome: .deferred, message: "Timed out before syncing the conversation title. Retry when ready.", canRetry: true)
        }
        guard let gate = tmuxService.workflowInputGate else {
            return .init(outcome: .notSent, message: "The terminal input queue is not ready.", canRetry: true)
        }
        do {
            return try await gate.human(paneID: paneID, editsInput: false, deadline: deadline) { @MainActor [self] in
                try await agentConfigWriteLock.withLock(paneID: paneID, deadline: deadline) { @MainActor [self] in
                    guard ContinuousClock.now < deadline else {
                        return AgentSessionRenameFeedback(outcome: .deferred, message: "Timed out before syncing the conversation title. Retry when ready.", canRetry: true)
                    }
                    guard isTitleFresh(), await verifyLiveWindowAndActivePane() else {
                        return AgentSessionRenameFeedback(outcome: .notSent, message: "The active tab, pane, or title changed. Agent title was not updated.", canRetry: false)
                    }
                    let outcome = await renameAgentConversationTUI(
                        expectedTitle,
                        paneID: paneID,
                        target: target,
                        processID: resolved.binding.processID,
                        isNativeAuthoritative: resolved.isNativeBindingAuthoritative,
                        activeWindow: active.info.stableWindowId,
                        renaming: renaming,
                        gate: gate,
                        responseContext: responseContext,
                        deadline: deadline,
                        isTitleFresh: isTitleFresh,
                        verifyLiveWindowAndActivePane: verifyLiveWindowAndActivePane
                    )
                    return Self.renameFeedback(from: outcome)
                }
            }
        } catch is AgentPaneConfigWriteLockTimeoutError {
            return .init(outcome: .deferred, message: "Timed out waiting to sync the conversation title. Retry when ready.", canRetry: true)
        } catch {
            return .init(outcome: .notSent, message: error.localizedDescription, canRetry: false)
        }
    }

    private static func renameFeedback(from outcome: AgentControlWriteOutcome<String>) -> AgentSessionRenameFeedback {
        switch outcome {
        case .applied:
            .init(outcome: .applied, message: nil, canRetry: false)
        case .sent:
            .init(outcome: .sent, message: nil, canRetry: false)
        case let .unsupported(reason):
            .init(outcome: .unsupported, message: reason, canRetry: false)
        case let .notSent(reason, _):
            .init(outcome: .notSent, message: reason, canRetry: false)
        case let .deferred(reason, canRetry):
            .init(outcome: .deferred, message: reason, canRetry: canRetry)
        case let .rejected(reason):
            .init(outcome: .rejected, message: reason, canRetry: false)
        case let .uncertain(reason):
            .init(outcome: .uncertain, message: reason, canRetry: false)
        }
    }

    private func renameAgentConversationTUI(
        _ name: String,
        paneID: String,
        target: AgentSessionControlTarget,
        processID: String,
        isNativeAuthoritative: Bool,
        activeWindow: String,
        renaming: any AgentSessionRenaming,
        gate: AgentWorkflowInputGate,
        responseContext: PluginResponseContext?,
        deadline: ContinuousClock.Instant,
        isTitleFresh: @escaping @MainActor @Sendable () -> Bool,
        verifyLiveWindowAndActivePane: @escaping @MainActor @Sendable () async -> Bool
    ) async -> AgentControlWriteOutcome<String> {
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        let claim = gate.claim(paneID: paneID)
        let workspace = target.workspacePane

        guard ContinuousClock.now < deadline else {
            return .deferred(reason: "Timed out before syncing the conversation title. Retry when ready.", canRetry: true)
        }
        guard isTitleFresh() else {
            return .notSent(reason: "A newer tab rename superseded this sync.", fallbackEligible: false)
        }

        // Verify workflow reservation before doing any TUI work.
        if gate.isWorkflowReserved(agentID(forPane: paneID)) {
            return .deferred(reason: "A Workflow is using this Agent. Retry syncing after it finishes.", canRetry: true)
        }

        // Verify process + conversation identity before invoking CLI inspection.
        do {
            try await verifyNonNativeConversationWriter(
                paneID: paneID,
                pluginID: target.pluginID,
                processID: processID,
                runtimeID: target.runtimeID,
                expectedConversationID: target.conversationID,
                isNativeAuthoritative: isNativeAuthoritative
            )
            try validateControlConversation(
                paneID: paneID,
                pluginID: target.pluginID,
                expectedWorkspacePane: workspace,
                processID: processID,
                runtimeID: target.runtimeID,
                expectedConversationID: target.conversationID,
                responseContext: responseContext
            )
        } catch {
            return .notSent(reason: error.localizedDescription, fallbackEligible: false)
        }

        // Verify CLI version and slash command availability.
        do {
            let invocation = try await processes.invocation(processID, target.runtimeID)
            guard
                let version = invocation.version,
                renaming.supportsWorkflowCLI(version),
                !invocation.arguments.contains("--disable-slash-commands") else {
                return .unsupported(reason: "Automatic conversation renaming is unavailable for this CLI configuration.")
            }
        } catch {
            return .notSent(reason: error.localizedDescription, fallbackEligible: false)
        }

        let validateDestination: @MainActor @Sendable (Bool) throws -> Void = { [self] requireFreshTitle in
            if requireFreshTitle {
                guard isTitleFresh() else {
                    throw AgentWorkflowError("A newer tab rename superseded this sync.")
                }
            }
            try validateControlConversation(
                paneID: paneID,
                pluginID: target.pluginID,
                expectedWorkspacePane: workspace,
                processID: processID,
                runtimeID: target.runtimeID,
                expectedConversationID: target.conversationID,
                responseContext: responseContext
            )
            if requireFreshTitle, gate.isWorkflowReserved(agentID(forPane: paneID)) {
                throw AgentWorkflowError("A Workflow is using this Agent. Retry syncing after it finishes.")
            }
            guard let current = windowManager.paneStates[paneID] else {
                throw AgentWorkflowError("The Agent conversation changed.")
            }
            if requireFreshTitle {
                guard
                    current.agentSession?.state.isActiveWorking != true,
                    current.agentSession?.needsHumanResponse != true,
                    current.editorSession == nil,
                    recoveredWorkspaceDrafts.localDrafts(paneID: paneID).isEmpty else {
                    throw AgentTabRenameDeferredError("Save or retry syncing when the Agent is idle and its input is empty.")
                }
            } else {
                guard
                    current.workspaceIdentity?.isSameWindow(as: workspace) == true,
                    current.agentSession?.needsHumanResponse != true,
                    current.editorSession == nil else {
                    throw AgentWorkflowError("The terminal changed before cleanup.")
                }
            }
        }

        func read() async throws -> AgentWorkflowTerminalCapture {
            guard ContinuousClock.now < deadline else {
                throw AgentTabRenameDeferredError("Timed out before syncing the conversation title. Retry when ready.")
            }
            let capture = try await tmuxService.captureAgentTerminal(paneID: paneID, identity: workspace)
            try validateDestination(true)
            try gate.validate(claim)
            return capture
        }

        func readSettled() async throws -> AgentWorkflowTerminalCapture {
            try await AgentWorkflowComposerInspection.settledCapture(composer: renaming.workflowComposer) {
                try await read()
            }
        }

        func sendRaw(_ commands: [[String]], dismissingDialog: Bool = false) async throws -> Bool {
            if !dismissingDialog {
                guard ContinuousClock.now < deadline else {
                    throw AgentTabRenameDeferredError("Timed out before syncing the conversation title. Retry when ready.")
                }
                try await verifyNonNativeConversationWriter(
                    paneID: paneID,
                    pluginID: target.pluginID,
                    processID: processID,
                    runtimeID: target.runtimeID,
                    expectedConversationID: target.conversationID,
                    isNativeAuthoritative: isNativeAuthoritative
                )
                guard ContinuousClock.now < deadline else {
                    throw AgentTabRenameDeferredError("Timed out before syncing the conversation title. Retry when ready.")
                }
                guard isTitleFresh(), await verifyLiveWindowAndActivePane() else {
                    throw AgentWorkflowError("The active tab, pane, or title changed. Agent title was not updated.")
                }
                guard ContinuousClock.now < deadline else {
                    throw AgentTabRenameDeferredError("Timed out before syncing the conversation title. Retry when ready.")
                }
            }
            let result = try await tmuxService.runWorkspaceCommand(commands, target: paneID, identity: workspace) { launch in
                try validateDestination(!dismissingDialog)
                if dismissingDialog {
                    // Cleanup still verifies human input ownership (`gate.validate(claim)`)
                    // without requiring the superseded title or deadline to remain current.
                    try gate.validate(claim)
                    try launch()
                } else {
                    guard ContinuousClock.now < deadline else {
                        throw AgentTabRenameDeferredError("Timed out before syncing the conversation title. Retry when ready.")
                    }
                    try gate.perform(claim, checkingWorkflowAgent: self.agentID(forPane: paneID)) {
                        try self.verifyNonNativeConversationWriterAtLaunch(
                            paneID: paneID,
                            pluginID: target.pluginID,
                            processID: processID,
                            runtimeID: target.runtimeID,
                            expectedConversationID: target.conversationID,
                            isNativeAuthoritative: isNativeAuthoritative
                        )
                        try launch()
                    }
                }
            }
            return !result.stdoutString.contains(AgentModelTmuxSubmission.rejection)
        }

        func sendFirstStepWithRetry(
            build: (AgentWorkflowTerminalCapture) throws -> [[String]]
        ) async throws {
            var attempt = 0
            while true {
                guard ContinuousClock.now < deadline else {
                    throw AgentTabRenameDeferredError("Timed out before syncing the conversation title. Retry when ready.")
                }
                let capture = try await readSettled()
                guard
                    !AgentTabRenameInput.hasBusyFooter(capture, composer: renaming.workflowComposer),
                    AgentWorkflowComposerInspection.readiness(capture, composer: renaming.workflowComposer) == .ready else {
                    throw AgentTabRenameDeferredError("Retry syncing when the Agent is idle and its input is empty.")
                }
                let commands = try build(capture)
                guard ContinuousClock.now < deadline else {
                    throw AgentTabRenameDeferredError("Timed out before syncing the conversation title. Retry when ready.")
                }
                if try await sendRaw(commands) {
                    return
                }
                attempt += 1
                guard attempt <= 2 else {
                    throw AgentTabRenameDeferredError("The active Agent or terminal input changed. Retry syncing when it is ready.")
                }
                try validateDestination(true)
                try gate.validate(claim)
                guard ContinuousClock.now < deadline else {
                    throw AgentTabRenameDeferredError("Timed out before syncing the conversation title. Retry when ready.")
                }
                try await Task.sleep(for: .milliseconds(120))
            }
        }

        func submit(_ text: String, at capture: AgentWorkflowTerminalCapture) async throws {
            let bytes = Data("\u{1b}[200~\(text)\u{1b}[201~\r".utf8)
            let commands = try AgentModelTmuxSubmission.pasteCommands(
                text,
                bytes: bytes,
                paneID: paneID,
                capture: capture,
                activeWindow: activeWindow,
                expectedWindowName: name
            )
            guard try await sendRaw(commands) else {
                throw AgentWorkflowError("The active Agent or terminal input changed. Check the terminal before retrying.")
            }
        }

        func keys(_ keys: [String], at capture: AgentWorkflowTerminalCapture, cleanup: Bool = false) async throws {
            let input = [["send-keys", "-t", paneID] + keys]
            let commands = try AgentModelTmuxSubmission.guardedCommands(
                input,
                paneID: paneID,
                capture: capture,
                activeWindow: activeWindow,
                requireActivePane: !cleanup,
                expectedWindowName: cleanup ? nil : name
            )
            guard try await sendRaw(commands, dismissingDialog: cleanup) else {
                throw AgentWorkflowError("The active Agent or terminal input changed. Check the terminal before retrying.")
            }
        }

        do {
            switch renaming.sessionRenameCommand {
            case let .inline(command):
                try await sendFirstStepWithRetry { capture in
                    let text = "\(command) \(name)"
                    let bytes = Data("\u{1b}[200~\(text)\u{1b}[201~\r".utf8)
                    return try AgentModelTmuxSubmission.pasteCommands(
                        text,
                        bytes: bytes,
                        paneID: paneID,
                        capture: capture,
                        activeWindow: activeWindow,
                        expectedWindowName: name
                    )
                }
                // TUI inline `/rename` confirms PTY delivery only, never authoritative title readback.
                return .sent(name)

            case let .dialog(command, title):
                // Only step 1 (before any byte enters the PTY) may retry on zero-write rejection.
                try await sendFirstStepWithRetry { capture in
                    let input = [["send-keys", "-t", paneID, "-l", "--", command]]
                    return try AgentModelTmuxSubmission.guardedCommands(
                        input,
                        paneID: paneID,
                        capture: capture,
                        activeWindow: activeWindow,
                        requireActivePane: true,
                        expectedWindowName: name
                    )
                }
                do {
                    // Multi-step dialog: step 1 has already written bytes to the PTY.
                    // Any subsequent failure cleans up only and NEVER replays the sequence.
                    let menu = try await AgentTabRenameInput.waitForScreen(read: read) {
                        AgentTabRenameInput.isFirstSlashOption($0, command: command, title: title)
                    }
                    try await keys(["Enter"], at: menu)
                    let dialog = try await AgentTabRenameInput.waitForScreen(read: read) {
                        AgentTabRenameInput.isDialog($0, title: title)
                    }
                    try await keys(["End", "S-Home", "BSpace"], at: dialog)
                    let empty = try await AgentTabRenameInput.waitForScreen(read: read) {
                        AgentTabRenameInput.isDialog($0, title: title) && AgentTabRenameInput.cursorLine($0) == "Enter text"
                    }
                    try await submit(name, at: empty)
                    _ = try await AgentTabRenameInput.waitForScreen(read: read) {
                        AgentWorkflowComposerInspection.readiness($0, composer: renaming.workflowComposer) == .ready
                    }
                    return .sent(name)
                } catch {
                    if let current = try? await tmuxService.captureAgentTerminal(paneID: paneID, identity: workspace) {
                        if AgentTabRenameInput.isDialog(current, title: title) {
                            try? await keys(["Escape"], at: current, cleanup: true)
                        } else if AgentTabRenameInput.isSlashDraft(current, command: command) {
                            try? await keys(Array(repeating: "BSpace", count: command.count), at: current, cleanup: true)
                        }
                    }
                    return .uncertain(reason: error.localizedDescription)
                }
            }
        } catch let deferred as AgentTabRenameDeferredError {
            return .deferred(reason: deferred.message, canRetry: true)
        } catch {
            return .notSent(reason: error.localizedDescription, fallbackEligible: false)
        }
    }
}

private struct AgentTabRenameDeferredError: Error {
    package let message: String
    package init(_ message: String) {
        self.message = message
    }
}
