import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Physical tmux window key (`serverID` + persistent `@ctrlx-window-id` UUID)
/// used to serialize and deduplicate automatic tab title synchronization (D3).
package struct WorkspaceWindowKey: Hashable, Sendable {
    package let serverID: String
    package let windowID: UUID
}

/// Host-side coordinator for automatic Agent session tab title syncing.
///
/// Owns per-window debouncing, bounded delayed follow-up rechecks (for async
/// title generation right after a turn finishes), periodic sweep checks (D4),
/// pre/post async identity & split-pane verification (D3), external-rename lock
/// promotion (D1), and atomic tmux updates that never invoke Stage B.
@MainActor
final package class AgentTabAutoTitleCoordinator {
    package enum SyncResult: Equatable, Sendable {
        case disabled
        case ineligible
        case lockedExternalRename
        case noTitle
        case alreadyUpToDate
        case abortedAfterRead
        case applied(String)
    }

    private let debounceDelay: Duration
    private let followUpIntervals: [Duration]
    private let isEnabled: @MainActor () -> Bool
    private let extraPluginPlaceholderNames: @MainActor () -> Set<String>
    private let livePanes: @MainActor () -> [PaneInfo]
    private let readFreshPanes: @MainActor () async -> [PaneInfo]?
    private let detectFreshAgentPaneIDs: @MainActor () async -> Set<String>?
    private let agentPaneCountInWindow: @MainActor ([PaneInfo]) -> Int
    private let isExcludedRolePane: @MainActor (PaneInfo) -> Bool
    private let currentAgentBinding: @MainActor (String) -> AgentProcessBinding?
    private let verifiedConversationID: @MainActor (String, AgentProcessBinding) async -> String?
    private let currentSyncConversationMatches: @MainActor (String, AgentProcessBinding, String) -> Bool
    private let liveProcessRuntimeID: @MainActor (String) -> String?
    private let manualRenameRevision: @MainActor (UUID) -> UInt64
    private let titleProvider: @MainActor (String) -> (any AgentSessionTitleProviding)?
    private let captureInvocation: @Sendable (String, String) async -> AgentResumeInvocation?
    private let applyAutoRename: @MainActor (
        _ sourcePaneTarget: String,
        _ newTitle: String,
        _ expectedWindowName: String,
        _ expectedAutoTitle: String?,
        _ expectedPaneCount: Int,
        _ identity: WorkspacePaneIdentity
    ) async throws -> Bool
    private let lockExternallyRenamed: @MainActor (
        _ target: String,
        _ expectedAutoTitle: String,
        _ identity: WorkspacePaneIdentity
    ) async throws -> Bool
    private let onDidMutateTmux: @MainActor () async -> Void

    private var tasks: [WorkspaceWindowKey: (token: UUID, task: Task<Void, Never>)] = [:]

    package init(
        debounceDelay: Duration = .milliseconds(400),
        followUpIntervals: [Duration] = [.seconds(2), .seconds(3)],
        isEnabled: @escaping @MainActor () -> Bool,
        extraPluginPlaceholderNames: @escaping @MainActor () -> Set<String> = { [] },
        livePanes: @escaping @MainActor () -> [PaneInfo],
        readFreshPanes: @escaping @MainActor () async -> [PaneInfo]? = { nil },
        detectFreshAgentPaneIDs: @escaping @MainActor () async -> Set<String>? = { nil },
        agentPaneCountInWindow: @escaping @MainActor ([PaneInfo]) -> Int,
        isExcludedRolePane: @escaping @MainActor (PaneInfo) -> Bool = { $0.orbieHostID != nil },
        currentAgentBinding: @escaping @MainActor (String) -> AgentProcessBinding?,
        verifiedConversationID: @escaping @MainActor (String, AgentProcessBinding) async -> String?,
        currentSyncConversationMatches: @escaping @MainActor (String, AgentProcessBinding, String) -> Bool = { _, _, _ in true },
        liveProcessRuntimeID: @escaping @MainActor (String) -> String?,
        manualRenameRevision: @escaping @MainActor (UUID) -> UInt64,
        titleProvider: @escaping @MainActor (String) -> (any AgentSessionTitleProviding)?,
        captureInvocation: @escaping @Sendable (String, String) async -> AgentResumeInvocation?,
        applyAutoRename: @escaping @MainActor (String, String, String, String?, Int, WorkspacePaneIdentity) async throws -> Bool,
        lockExternallyRenamed: @escaping @MainActor (String, String, WorkspacePaneIdentity) async throws -> Bool,
        onDidMutateTmux: @escaping @MainActor () async -> Void = { }
    ) {
        self.debounceDelay = debounceDelay
        self.followUpIntervals = followUpIntervals
        self.isEnabled = isEnabled
        self.extraPluginPlaceholderNames = extraPluginPlaceholderNames
        self.livePanes = livePanes
        self.readFreshPanes = readFreshPanes
        self.detectFreshAgentPaneIDs = detectFreshAgentPaneIDs
        self.agentPaneCountInWindow = agentPaneCountInWindow
        self.isExcludedRolePane = isExcludedRolePane
        self.currentAgentBinding = currentAgentBinding
        self.verifiedConversationID = verifiedConversationID
        self.currentSyncConversationMatches = currentSyncConversationMatches
        self.liveProcessRuntimeID = liveProcessRuntimeID
        self.manualRenameRevision = manualRenameRevision
        self.titleProvider = titleProvider
        self.captureInvocation = captureInvocation
        self.applyAutoRename = applyAutoRename
        self.lockExternallyRenamed = lockExternallyRenamed
        self.onDidMutateTmux = onDidMutateTmux
    }

    package var activeTaskCount: Int {
        tasks.count
    }

    package func scheduleForPane(_ paneID: String, withFollowUpRechecks: Bool = false) {
        guard isEnabled() else { return }
        guard
            let pane = livePanes().first(where: { $0.paneId == paneID }),
            let identity = pane.workspaceIdentity else {
            return
        }
        schedule(
            windowKey: WorkspaceWindowKey(serverID: identity.serverID, windowID: identity.windowID),
            withFollowUpRechecks: withFollowUpRechecks
        )
    }

    package func schedule(windowKey: WorkspaceWindowKey, withFollowUpRechecks: Bool = false) {
        guard isEnabled() else { return }
        tasks[windowKey]?.task.cancel()
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.tasks[windowKey]?.token == token {
                    self.tasks.removeValue(forKey: windowKey)
                }
            }
            if self.debounceDelay > .zero {
                try? await Task.sleep(for: self.debounceDelay)
            }
            guard !Task.isCancelled else { return }
            let first = await self.syncWindowNow(windowKey)
            guard withFollowUpRechecks, Self.shouldContinueFollowUps(after: first) else { return }
            for interval in self.followUpIntervals {
                guard !Task.isCancelled, self.isEnabled() else { return }
                if interval > .zero {
                    try? await Task.sleep(for: interval)
                }
                guard !Task.isCancelled else { return }
                let next = await self.syncWindowNow(windowKey)
                if !Self.shouldContinueFollowUps(after: next) {
                    return
                }
            }
        }
        tasks[windowKey] = (token, task)
    }

    /// Low-cost periodic sweep (D4) and Settings re-enable pass.
    /// Skips windows that already have an active sync task running.
    package func sweepEligibleWindows() {
        guard isEnabled() else { return }
        var seen: Set<WorkspaceWindowKey> = []
        let allPanes = livePanes()
        let extraNames = extraPluginPlaceholderNames()
        for pane in allPanes {
            guard let identity = pane.workspaceIdentity else { continue }
            let key = WorkspaceWindowKey(serverID: identity.serverID, windowID: identity.windowID)
            guard seen.insert(key).inserted else { continue }
            guard tasks[key] == nil else { continue }
            let windowPanes = Self.dedupedWindowPanes(for: key, from: allPanes)
            guard let first = windowPanes.first else { continue }
            guard windowPanes.allSatisfy({ $0.orbieHostID == nil && !isExcludedRolePane($0) }) else { continue }
            let ownership = AgentTabAutoTitle.evaluateOwnership(
                windowName: first.windowName,
                hasManualTitle: first.hasManualTitle,
                autoTitle: first.autoTitle,
                extraPluginNames: extraNames
            )
            switch ownership {
            case .externallyRenamed, .autoEligible:
                let token = UUID()
                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        if self.tasks[key]?.token == token {
                            self.tasks.removeValue(forKey: key)
                        }
                    }
                    _ = await self.syncWindowNow(key)
                }
                tasks[key] = (token, task)
            case .manualLocked, .legacyCustomProtected:
                continue
            }
        }
    }

    package func cancel(windowID: UUID) {
        let matching = tasks.keys.filter { $0.windowID == windowID }
        for key in matching {
            tasks.removeValue(forKey: key)?.task.cancel()
        }
    }

    package func cancelAll() {
        let all = tasks.values.map(\.task)
        tasks.removeAll()
        for task in all {
            task.cancel()
        }
    }

    /// Executes one full pre-check -> async read -> post-check -> atomic write cycle.
    @discardableResult
    package func syncWindowNow(_ key: WorkspaceWindowKey) async -> SyncResult {
        guard isEnabled(), !Task.isCancelled else { return .disabled }
        let extraNames = extraPluginPlaceholderNames()
        let beforePanes = Self.dedupedWindowPanes(for: key, from: livePanes())
        guard let first = beforePanes.first, let firstIdentity = first.workspaceIdentity else {
            return .ineligible
        }
        guard beforePanes.allSatisfy({ $0.orbieHostID == nil && !isExcludedRolePane($0) }) else {
            return .ineligible
        }

        let ownership = AgentTabAutoTitle.evaluateOwnership(
            windowName: first.windowName,
            hasManualTitle: first.hasManualTitle,
            autoTitle: first.autoTitle,
            extraPluginNames: extraNames
        )
        switch ownership {
        case .manualLocked, .legacyCustomProtected:
            return .ineligible
        case .externallyRenamed:
            if let recordedAuto = first.autoTitle, !recordedAuto.isEmpty {
                let locked = (try? await lockExternallyRenamed(first.stableWindowId, recordedAuto, firstIdentity)) ?? false
                if locked {
                    await onDidMutateTmux()
                }
            }
            return .lockedExternalRename
        case .autoEligible:
            break
        }

        // Split-pane rule (Decision 3, D3): exactly 1 detected Agent pane in the window.
        guard agentPaneCountInWindow(beforePanes) == 1 else {
            return .ineligible
        }
        let boundPanes: [(pane: PaneInfo, binding: AgentProcessBinding)] = beforePanes.compactMap { pane in
            guard let binding = currentAgentBinding(pane.paneId) else { return nil }
            return (pane, binding)
        }
        guard boundPanes.count == 1, let (agentPane, binding) = boundPanes.first else {
            return .ineligible
        }
        guard
            liveProcessRuntimeID(binding.processID) == binding.runtimeID,
            let conversationID = await verifiedConversationID(agentPane.paneId, binding),
            let provider = titleProvider(binding.pluginID) else {
            return .ineligible
        }
        guard
            !Task.isCancelled,
            isEnabled(),
            liveProcessRuntimeID(binding.processID) == binding.runtimeID,
            let preReadBinding = currentAgentBinding(agentPane.paneId),
            Self.bindingsMatch(preReadBinding, binding) else {
            return .ineligible
        }

        let beforeRevision = manualRenameRevision(key.windowID)
        let beforePaneIDs = Set(beforePanes.map(\.paneId))
        let expectedWindowName = first.windowName
        let expectedAutoTitle = first.autoTitle

        // Async read phase (strictly read-only, off-MainActor safe).
        let invocation = await captureInvocation(binding.processID, binding.runtimeID)
        guard !Task.isCancelled else { return .abortedAfterRead }

        let query = AgentSessionTitleQuery(
            sessionID: conversationID,
            projectPath: agentPane.currentPath,
            paneID: agentPane.paneId,
            processID: binding.processID,
            runtimeID: binding.runtimeID,
            invocation: invocation
        )
        let rawTitle = await provider.nativeSessionTitle(for: query)
        guard !Task.isCancelled else { return .abortedAfterRead }
        guard let normalizedTitle = AgentTabAutoTitle.normalize(rawTitle) else {
            return .noTitle
        }
        if normalizedTitle == expectedWindowName, expectedAutoTitle == normalizedTitle {
            return .alreadyUpToDate
        }

        // Post-read verification before touching tmux (D3, R2, R3).
        guard
            isEnabled(),
            manualRenameRevision(key.windowID) == beforeRevision,
            liveProcessRuntimeID(binding.processID) == binding.runtimeID,
            let afterBinding = currentAgentBinding(agentPane.paneId),
            Self.bindingsMatch(afterBinding, binding) else {
            return .abortedAfterRead
        }

        // Fail closed when a fresh live tmux pane snapshot cannot be read (R3).
        guard let freshAllPanes = await readFreshPanes() else {
            return .abortedAfterRead
        }
        guard !Task.isCancelled else { return .abortedAfterRead }

        let afterPanes = Self.dedupedWindowPanes(for: key, from: freshAllPanes)
        guard
            let afterFirst = afterPanes.first,
            let afterFirstIdentity = afterFirst.workspaceIdentity,
            let afterAgentPane = afterPanes.first(where: { $0.paneId == agentPane.paneId }),
            afterAgentPane.workspaceIdentity?.isSamePane(as: binding.workspacePane) == true,
            Set(afterPanes.map(\.paneId)) == beforePaneIDs,
            afterPanes.allSatisfy({ $0.orbieHostID == nil && !isExcludedRolePane($0) }),
            agentPaneCountInWindow(afterPanes) == 1 else {
            return .abortedAfterRead
        }

        // Re-verify live authoritative conversation identity after fresh pane snapshot (R2).
        guard
            !Task.isCancelled,
            isEnabled(),
            manualRenameRevision(key.windowID) == beforeRevision,
            liveProcessRuntimeID(binding.processID) == binding.runtimeID,
            let finalBinding = currentAgentBinding(agentPane.paneId),
            Self.bindingsMatch(finalBinding, binding),
            await verifiedConversationID(agentPane.paneId, finalBinding) == conversationID else {
            return .abortedAfterRead
        }

        // For multi-pane split windows, run the fresh live process scan AFTER
        // the final async conversation check so a second Agent started inside an
        // existing shell split while awaiting `verifiedConversationID` aborts
        // with zero writes (R3).
        if afterPanes.count > 1 {
            guard let freshAgentPaneIDs = await detectFreshAgentPaneIDs() else {
                return .abortedAfterRead
            }
            guard !Task.isCancelled else { return .abortedAfterRead }
            let freshInWindow = freshAgentPaneIDs.intersection(Set(afterPanes.map(\.paneId)))
            guard freshInWindow == [agentPane.paneId] else {
                return .abortedAfterRead
            }
        }

        let afterOwnership = AgentTabAutoTitle.evaluateOwnership(
            windowName: afterFirst.windowName,
            hasManualTitle: afterFirst.hasManualTitle,
            autoTitle: afterFirst.autoTitle,
            extraPluginNames: extraNames
        )
        switch afterOwnership {
        case .externallyRenamed:
            if let recordedAuto = afterFirst.autoTitle, !recordedAuto.isEmpty {
                let locked = (try? await lockExternallyRenamed(afterFirst.stableWindowId, recordedAuto, afterFirstIdentity)) ?? false
                if locked {
                    await onDidMutateTmux()
                }
            }
            return .lockedExternalRename
        case .manualLocked, .legacyCustomProtected:
            return .abortedAfterRead
        case .autoEligible:
            break
        }

        // Final synchronous guard right before tmux write (R2, R3): re-verifies
        // cached detected/session Agent count and live Host conversation state
        // after all async suspension points (including multi-pane process scans).
        guard
            !Task.isCancelled,
            isEnabled(),
            manualRenameRevision(key.windowID) == beforeRevision,
            liveProcessRuntimeID(binding.processID) == binding.runtimeID,
            let writeBinding = currentAgentBinding(agentPane.paneId),
            Self.bindingsMatch(writeBinding, binding),
            agentPaneCountInWindow(afterPanes) == 1,
            currentSyncConversationMatches(agentPane.paneId, writeBinding, conversationID),
            afterFirst.windowName == expectedWindowName,
            afterFirst.autoTitle == expectedAutoTitle else {
            return .abortedAfterRead
        }

        let renamed = (try? await applyAutoRename(
            agentPane.paneId,
            normalizedTitle,
            expectedWindowName,
            expectedAutoTitle,
            afterPanes.count,
            binding.workspacePane
        )) ?? false
        guard renamed else {
            return .abortedAfterRead
        }
        await onDidMutateTmux()
        return .applied(normalizedTitle)
    }

    private static func bindingsMatch(_ lhs: AgentProcessBinding, _ rhs: AgentProcessBinding) -> Bool {
        lhs.paneID == rhs.paneID
            && lhs.pluginID == rhs.pluginID
            && lhs.processID == rhs.processID
            && lhs.runtimeID == rhs.runtimeID
            && lhs.workspacePane.isSamePane(as: rhs.workspacePane)
    }

    private static func shouldContinueFollowUps(after result: SyncResult) -> Bool {
        switch result {
        case .noTitle, .alreadyUpToDate, .applied:
            return true
        case .disabled, .ineligible, .lockedExternalRename, .abortedAfterRead:
            return false
        }
    }

    private static func dedupedWindowPanes(for key: WorkspaceWindowKey, from panes: [PaneInfo]) -> [PaneInfo] {
        var seenPaneIDs: Set<String> = []
        var result: [PaneInfo] = []
        for pane in panes {
            guard
                let identity = pane.workspaceIdentity,
                identity.serverID == key.serverID,
                identity.windowID == key.windowID else {
                continue
            }
            if seenPaneIDs.insert(pane.paneId).inserted {
                result.append(pane)
            }
        }
        return result
    }
}
