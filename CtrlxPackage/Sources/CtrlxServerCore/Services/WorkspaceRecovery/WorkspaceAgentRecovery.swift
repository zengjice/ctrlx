import CodexPluginCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

package enum WorkspaceAgentRecoveryIntent: Equatable {
    case automatic
    case resume(UUID)
    case useShell(UUID)
    case keepTerminals(Set<UUID>)
    case reconcile
}

package typealias WorkspaceRecoveryProgress = @MainActor (WorkspaceRecoverySnapshot) async throws -> WorkspaceRecoverySnapshot
package typealias WorkspaceAgentRecoveryHandler = @MainActor (WorkspaceRecoverySnapshot, WorkspaceTmuxRestoreResult, WorkspaceAgentRecoveryIntent, WorkspaceRecoveryProgress) async throws -> (WorkspaceRecoverySnapshot, [WorkspaceRecoveryFailure])

package struct WorkspaceRecoveryAgentPane {
    package var identity: UUID
    package var isDead: Bool
    package var isPlaceholder: Bool
    package var launchID: UUID?
    package var source: AgentForkSource?
}

package struct WorkspaceRecoveryAgentLaunchContext: Equatable, Sendable {
    package let workspace: WorkspacePaneIdentity
    package let descriptor: AgentResumeDescriptor
    package let sessionOrbieHostID: UUID?
}

/// Serial, journaled native resume. A dead, owned placeholder is the only launch
/// destination; uncertain results are observed before any later explicit retry.
@MainActor
final package class WorkspaceAgentRecovery {
    package let core: (String) -> (any AgentSessionResuming)?
    package let mode: () -> WorkspaceRecoveryMode
    package let refresh: () async -> Void
    package let version: (String) async -> String?
    package let directoryExists: (String) -> Bool
    package let inspect: (String) async throws -> WorkspaceRecoveryAgentPane
    package let recoverySource: (Set<UUID>, UUID, UUID) async throws -> AgentForkSource?
    package let identityInvalidated: (UUID) async -> Bool
    package let launch: (String, WorkspaceRecoveryPane, WorkspaceRecoveryAgentLaunch, AgentForkLaunch?, WorkspaceRecoveryAgentLaunchContext?) async throws -> Void
    // Keep the last attempt's cause during reconciliation without repeating native checks.
    private var pendingErrors: [UUID: String] = [:]
    private var blockedManualResumePaneIDs: Set<UUID> = []
    private var recoveryAttemptID: UUID?

    package init(
        core: @escaping (String) -> (any AgentSessionResuming)?, mode: @escaping () -> WorkspaceRecoveryMode,
        refresh: @escaping () async -> Void, version: @escaping (String) async -> String?,
        directoryExists: @escaping (String) -> Bool,
        inspect: @escaping (String) async throws -> WorkspaceRecoveryAgentPane,
        recoverySource: @escaping (Set<UUID>, UUID, UUID) async throws -> AgentForkSource? = { _, _, _ in nil },
        identityInvalidated: @escaping (UUID) async -> Bool = { _ in false },
        launchWithContext: @escaping (String, WorkspaceRecoveryPane, WorkspaceRecoveryAgentLaunch, AgentForkLaunch?, WorkspaceRecoveryAgentLaunchContext?) async throws -> Void
    ) {
        self.core = core
        self.mode = mode
        self.refresh = refresh
        self.version = version
        self.directoryExists = directoryExists
        self.inspect = inspect
        self.recoverySource = recoverySource
        self.launch = launchWithContext
        self.identityInvalidated = identityInvalidated
    }

    package convenience init(
        core: @escaping (String) -> (any AgentSessionResuming)?, mode: @escaping () -> WorkspaceRecoveryMode,
        refresh: @escaping () async -> Void, version: @escaping (String) async -> String?,
        directoryExists: @escaping (String) -> Bool,
        inspect: @escaping (String) async throws -> WorkspaceRecoveryAgentPane,
        recoverySource: @escaping (Set<UUID>, UUID, UUID) async throws -> AgentForkSource? = { _, _, _ in nil },
        identityInvalidated: @escaping (UUID) async -> Bool = { _ in false },
        launch: @escaping (String, WorkspaceRecoveryPane, WorkspaceRecoveryAgentLaunch, AgentForkLaunch?) async throws -> Void
    ) {
        self.init(
            core: core, mode: mode, refresh: refresh, version: version, directoryExists: directoryExists,
            inspect: inspect, recoverySource: recoverySource, identityInvalidated: identityInvalidated,
            launchWithContext: { runtime, pane, record, command, _ in
                try await launch(runtime, pane, record, command)
            }
        )
    }

    package func recover(
        _ source: WorkspaceRecoverySnapshot,
        result: WorkspaceTmuxRestoreResult,
        intent: WorkspaceAgentRecoveryIntent,
        save: WorkspaceRecoveryProgress
    ) async throws -> (WorkspaceRecoverySnapshot, [WorkspaceRecoveryFailure]) {
        var snapshot = source
        var failures: [WorkspaceRecoveryFailure] = []
        guard let attempt = snapshot.recovery, let serverID = result.state.serverID else { return (snapshot, []) }
        if recoveryAttemptID != attempt.id {
            pendingErrors.removeAll()
            blockedManualResumePaneIDs.removeAll()
            recoveryAttemptID = attempt.id
        }
        pendingErrors = pendingErrors.filter { attempt.pendingAgentPaneIDs.contains($0.key) }
        blockedManualResumePaneIDs = blockedManualResumePaneIDs.intersection(attempt.pendingAgentPaneIDs)
        await refresh()
        let current = Dictionary(result.state.sessions.flatMap(\.windows).flatMap(\.panes).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (session, window, pane) in Self.orderedTargets(in: source) where attempt.pendingAgentPaneIDs.contains(pane.id) {
            let name = "\(session.name) / \(window.name)"
            guard let live = current[pane.id] else { continue } // The tmux result already reports the unavailable structure.
            var canResume = false
            var canUseShell = false
            var keepCurrentTerminal = false
            var blocksInput = false
            var canRetry = false
            let requested = intent == .automatic || intent == .resume(pane.id) || intent == .useShell(pane.id)
            if requested {
                pendingErrors[pane.id] = nil
                blockedManualResumePaneIDs.remove(pane.id)
            }
            let isShell = pane.agent == nil && pane.unavailableAgentReason == nil && pane.manualResumeBlockedReason == nil
            do {
                let state = try await inspect(live.runtimeID)
                guard state.identity == pane.id else { throw WorkspaceRecoveryError("The recovery pane identity changed.") }
                let record = snapshot.recovery?.agentLaunches[pane.id]
                let matchingLaunch = record?.serverID == serverID && record?.runtimePaneID == live.runtimeID && record?.id == state.launchID
                if !state.isDead {
                    canUseShell = true
                    keepCurrentTerminal = true
                    let keepRequested: Bool
                    if case let .keepTerminals(ids) = intent {
                        keepRequested = ids.contains(pane.id)
                    } else {
                        keepRequested = intent == .useShell(pane.id)
                    }
                    if keepRequested {
                        // Explicitly keep whatever is now running. Never replace it.
                        clearAgent(pane.id, in: &snapshot)
                        snapshot = try await save(snapshot)
                        continue
                    }
                    if !matchingLaunch, !state.isPlaceholder || state.launchID != nil {
                        // A surviving user process is authoritative. Keep the
                        // descriptor until normal capture verifies its conversation.
                        // Placeholder options can outlive a completed recovery launch.
                        snapshot.recovery?.pendingAgentPaneIDs.remove(pane.id)
                        snapshot = try await save(snapshot)
                        continue
                    }
                    if
                        let agent = pane.agent, let running = state.source,
                        running.pluginID == agent.pluginID && running.sessionID == agent.sessionID {
                        snapshot.recovery?.pendingAgentPaneIDs.remove(pane.id)
                        snapshot = try await save(snapshot)
                        continue
                    }
                    if matchingLaunch, record?.kind == .shell {
                        clearAgent(pane.id, in: &snapshot)
                        snapshot = try await save(snapshot)
                        continue
                    }
                    throw WorkspaceRecoveryError(matchingLaunch ? "Agent is starting; waiting to verify the original conversation." : "This pane already has a live process. It has been kept.")
                }
                guard state.isPlaceholder else { throw WorkspaceRecoveryError("This terminal is not an owned recovery placeholder.") }
                blocksInput = true
                if pane.manualResumeBlockedReason == nil, let existing = pane.agent, let agent = core(existing.pluginID) {
                    canResume = await agent.canManuallyResume(existing, unavailableCaptureReason: pane.unavailableAgentReason)
                }
                canUseShell = !isShell
                canRetry = isShell
                guard directoryExists(pane.directory) else {
                    throw WorkspaceRecoveryError("The original working directory is unavailable: \(pane.directory)")
                }
                if intent == .useShell(pane.id) || (isShell && intent == .automatic) {
                    let next = WorkspaceRecoveryAgentLaunch(serverID: serverID, runtimePaneID: live.runtimeID, kind: .shell)
                    snapshot.recovery?.agentLaunches[pane.id] = next
                    snapshot = try await save(snapshot)
                    try await launch(live.runtimeID, pane, next, nil, nil)
                    clearAgent(pane.id, in: &snapshot)
                    snapshot = try await save(snapshot)
                    continue
                }
                if isShell {
                    throw WorkspaceRecoveryError("The original terminal is saved. Choose Retry to reopen it.")
                }
                if await identityInvalidated(pane.id) {
                    canResume = false
                    throw WorkspaceRecoveryError("The previous Agent conversation is no longer associated with this terminal. Use Shell and choose the intended conversation.")
                }
                if let blocked = pane.manualResumeBlockedReason {
                    canResume = false
                    canRetry = false
                    throw WorkspaceRecoveryError(Self.manualResumeUnavailableMessage(reason: blocked, sessionID: pane.agent?.sessionID ?? pane.agentIdentity?.source.sessionID))
                }
                var descriptor = pane.agent
                if descriptor == nil, pane.savedAgentIdentityInvalidated == true {
                    throw WorkspaceRecoveryError("The previous Agent conversation is no longer associated with this terminal. Use Shell, then select the intended conversation from the Agent's history.")
                }
                if
                    descriptor == nil, let savedIdentity = pane.agentIdentity?.source,
                    let agent = core(savedIdentity.pluginID),
                    !(await agent.allowsHistoryRecovery(unavailableCaptureReason: pane.unavailableAgentReason)) {
                    canResume = false
                    canRetry = false
                    throw WorkspaceRecoveryError(Self.manualResumeUnavailableMessage(
                        reason: pane.unavailableAgentReason ?? "This Agent configuration must be resumed in its own terminal.",
                        sessionID: savedIdentity.sessionID
                    ))
                }
                canRetry = descriptor == nil && !blockedManualResumePaneIDs.contains(pane.id)
                // Only startup/retry checks native history. The two-second
                // reconciliation must not repeatedly scan missing histories.
                if descriptor == nil, intent == .automatic || intent == .resume(pane.id) {
                    let sessionIDs = Set(source.sessions.filter { $0.windows.contains { $0.id == window.id } }.map(\.id))
                    if let saved = try await recoverySource(sessionIDs, window.id, pane.id) {
                        guard let agent = core(saved.pluginID) else { throw WorkspaceRecoveryError("The Agent plugin is disabled or unavailable. Enable it before resuming.") }
                        guard await agent.allowsHistoryRecovery(unavailableCaptureReason: pane.unavailableAgentReason) else {
                            blockedManualResumePaneIDs.insert(pane.id)
                            canResume = false
                            canRetry = false
                            throw WorkspaceRecoveryError(Self.manualResumeUnavailableMessage(
                                reason: pane.unavailableAgentReason ?? "This Agent configuration must be resumed in its own terminal.",
                                sessionID: saved.sessionID
                            ))
                        }
                        let recovered = try await agent.recoveryDescriptor(sessionID: saved.sessionID, projectPath: pane.directory, invocation: nil)
                        try Task.checkCancellation()
                        let latest = try await inspect(live.runtimeID)
                        guard latest.identity == pane.id, latest.isDead, latest.isPlaceholder else {
                            blocksInput = false
                            throw WorkspaceRecoveryError("The recovery terminal changed while checking Agent history. Retry to inspect its current state.")
                        }
                        var proposed = snapshot
                        for sessionIndex in proposed.sessions.indices {
                            for windowIndex in proposed.sessions[sessionIndex].windows.indices {
                                for paneIndex in proposed.sessions[sessionIndex].windows[windowIndex].panes.indices where proposed.sessions[sessionIndex].windows[windowIndex].panes[paneIndex].id == pane.id {
                                    proposed.sessions[sessionIndex].windows[windowIndex].panes[paneIndex].agent = recovered
                                }
                            }
                        }
                        snapshot = try await save(proposed)
                        descriptor = recovered
                        canResume = await agent.canManuallyResume(recovered, unavailableCaptureReason: pane.unavailableAgentReason)
                        canRetry = false
                    }
                }
                guard let descriptor else {
                    if let reason = pendingErrors[pane.id] {
                        throw WorkspaceRecoveryError(reason)
                    }
                    throw WorkspaceRecoveryError("No verified conversation was saved before this terminal stopped. Use Shell, then select the original conversation from the Agent's history.\n\nLast capture: \(pane.unavailableAgentReason ?? "The conversation could not be identified.")")
                }
                guard let agent = core(descriptor.pluginID) else {
                    canResume = false
                    throw WorkspaceRecoveryError("The Agent plugin is disabled or unavailable. Enable it before resuming.")
                }
                let manualBlockReason = await agent.manualResumeUnavailableReason(descriptor, unavailableCaptureReason: pane.unavailableAgentReason)
                canResume = manualBlockReason == nil
                canRetry = false
                if let manualBlockReason {
                    throw WorkspaceRecoveryError(Self.manualResumeUnavailableMessage(reason: manualBlockReason, sessionID: descriptor.sessionID))
                }
                let manual = intent == .resume(pane.id)
                if !manual, descriptor.executable == nil {
                    throw WorkspaceRecoveryError("The original conversation was found in Agent history. Its startup options and Provider selection were not saved. Choose Resume to reopen it using the current CLI defaults for that history configuration.")
                }
                guard manual || (intent == .automatic && mode() == .layoutAndAgents) else {
                    throw WorkspaceRecoveryError(pendingErrors[pane.id] ?? "Conversation is saved. Choose Resume to reopen it.")
                }
                if !manual {
                    if let reason = pane.unavailableAgentReason {
                        throw WorkspaceRecoveryError("The last verified conversation is saved, but its latest state could not be confirmed. Choose Resume to reopen it explicitly.\n\nLast capture: \(reason)")
                    }
                    guard !matchingLaunch else { throw WorkspaceRecoveryError("The previous resume ended. Choose Resume to retry it explicitly.") }
                }
                let command = manual
                    ? try await agent.commandForManualResume(descriptor)
                    : try await agent.commandForResume(descriptor)
                let cliExecutable = CodexNativeChatLaunch.unwrapped(command.command).command
                if !manual, let reason = await agent.automaticResumeUnavailableReason(descriptor, currentVersion: version(cliExecutable)) {
                    throw WorkspaceRecoveryError(reason)
                }
                let next = WorkspaceRecoveryAgentLaunch(serverID: serverID, runtimePaneID: live.runtimeID, kind: .resume)
                snapshot.recovery?.agentLaunches[pane.id] = next
                snapshot = try await save(snapshot)
                try Task.checkCancellation()
                let workspace = WorkspacePaneIdentity(serverID: serverID, sessionID: session.id, windowID: window.id, paneID: pane.id)
                let context = WorkspaceRecoveryAgentLaunchContext(workspace: workspace, descriptor: descriptor, sessionOrbieHostID: session.orbieHostID)
                try await launch(live.runtimeID, pane, next, command, context)
                // Do not claim success from command acceptance. Reconciliation
                // observes the native conversation before clearing this item.
                failures.append(.init(id: pane.id, name: name, reason: "Agent is starting; waiting to verify the original conversation."))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let configError = error as? AgentResumeConfigurationError, configError.blocksManualResume {
                    canResume = false
                }
                if requested, blocksInput {
                    pendingErrors[pane.id] = error.localizedDescription
                }
                failures.append(.init(id: pane.id, name: name, reason: error.localizedDescription, canResume: canResume, canUseShell: canUseShell, keepCurrentTerminal: keepCurrentTerminal, blocksInput: blocksInput, canRetry: canRetry))
            }
        }
        return (snapshot, failures)
    }

    package static func orderedTargets(in source: WorkspaceRecoverySnapshot) -> [(WorkspaceRecoverySession, WorkspaceRecoveryWindow, WorkspaceRecoveryPane)] {
        var visibleWindows: [UUID: Int] = [:]
        var selectedSessions: Set<UUID> = []
        for scene in source.scenes where scene.selectedHostID == nil {
            guard let presentation = scene.sessions.first(where: { $0.hostID == nil && $0.sessionID == scene.selectedSessionID }) else { continue }
            selectedSessions.insert(presentation.sessionID)
            let layout = presentation.layout
            let left = layout.selectedLeft.flatMap { layout.rightSide.contains($0) ? nil : $0 }
            let right = layout.selectedRight.flatMap { layout.rightSide.contains($0) ? $0 : nil }
            let visible = presentation.focusedRight
                ? [right, left]
                : [left, right]
            for ref in visible {
                guard
                    case let .window(index) = ref, let id = presentation.windowIDs[index],
                    presentation.ownedWindowIDs.contains(id), visibleWindows[id] == nil else { continue }
                visibleWindows[id] = visibleWindows.count
            }
        }
        let targets = source.sessions.flatMap { session in
            session.windows.flatMap { window in window.panes.map { (session, window, $0) } }
        }
        func rank(_ target: (WorkspaceRecoverySession, WorkspaceRecoveryWindow, WorkspaceRecoveryPane), index: Int) -> (Int, Int, Int, Int) {
            let (session, window, pane) = target
            if let order = visibleWindows[window.id] {
                return (0, order, pane.id == window.selectedPaneID ? 0 : 1, index)
            }
            return (selectedSessions.contains(session.id) ? 1 : 2, 0, 0, index)
        }
        var seen: Set<UUID> = []
        return targets.enumerated().sorted { rank($0.element, index: $0.offset) < rank($1.element, index: $1.offset) }
            .map(\.element).filter { seen.insert($0.2.id).inserted }
    }

    private static func manualResumeUnavailableMessage(reason: String, sessionID: String?) -> String {
        if let sessionID, !sessionID.isEmpty {
            return "\(reason) Use Shell to open a terminal and resume conversation \(sessionID) manually."
        }
        return "\(reason) Use Shell to open a terminal and resume this conversation manually."
    }

    private func clearAgent(_ id: UUID, in snapshot: inout WorkspaceRecoverySnapshot) {
        snapshot.recovery?.pendingAgentPaneIDs.remove(id)
        for session in snapshot.sessions.indices {
            for window in snapshot.sessions[session].windows.indices {
                for pane in snapshot.sessions[session].windows[window].panes.indices where snapshot.sessions[session].windows[window].panes[pane].id == id {
                    snapshot.sessions[session].windows[window].panes[pane].agent = nil
                    snapshot.sessions[session].windows[window].panes[pane].agentIdentity = nil
                    snapshot.sessions[session].windows[window].panes[pane].savedAgentIdentityInvalidated = true
                    snapshot.sessions[session].windows[window].panes[pane].unavailableAgentReason = nil
                    snapshot.sessions[session].windows[window].panes[pane].manualResumeBlockedReason = nil
                }
            }
        }
    }
}
