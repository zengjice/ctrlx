import Foundation

/// A tmux session none of whose panes owns an agent session — the system
/// menu's terminal-only rows (issue #702 follow-on). Agent-owning sessions are
/// represented in the menu by their agent panes instead, so a session appears
/// exactly once whichever bucket it falls in.
public struct TerminalOnlyRoom: Equatable, Sendable, Identifiable {
    /// The tmux session name: the stable row identity and leading menu label
    /// regardless of description or working directory (see
    /// `displayTitle(homeDirectory:)` in CtrlxCommon).
    public let sessionName: String

    /// The manual "Set State" override, if the session is pinned. With no
    /// agent anywhere in the session this IS the displayed state
    /// (`CLIRoomState.displayed(override:agentState:)` with a nil agent);
    /// `nil` renders the plain terminal glyph.
    public let displayedState: CLIRoomState?

    /// The pane a menu-row click should select: the active window's active
    /// pane, else the first pane by `(windowIndex, paneIndex)`.
    public let representativePaneId: String

    /// The user's session description (session-scoped tmux option, scanned
    /// across panes in the same deterministic order as the override). When
    /// set, the menu row appends it after the session name.
    public let customDescription: String?

    /// The representative pane's working directory, appended to the session
    /// name when no description is set. `nil` when tmux hasn't reported one.
    public let currentPath: String?

    public var id: String {
        sessionName
    }

    public init(
        sessionName: String,
        displayedState: CLIRoomState?,
        representativePaneId: String,
        customDescription: String? = nil,
        currentPath: String? = nil
    ) {
        self.sessionName = sessionName
        self.displayedState = displayedState
        self.representativePaneId = representativePaneId
        self.customDescription = customDescription
        self.currentPath = currentPath
    }
}

public extension PaneState {
    /// Whether this pane belongs to the bell's `Completed` section (a finished
    /// Agent turn without any active `Waiting for You` condition or manual
    /// `cliSessionState == .waiting` pin).
    var isCompletedAgentAttention: Bool {
        guard
            !showsWorkflowAttention,
            agentSession?.hasPendingQuestions != true,
            agentSession?.state.openForm == nil,
            !isAwaitingWorkflowStepReply,
            !isWorkflowStepStalled,
            cliSessionState != .waiting,
            displayedState == .waiting,
            case .doneWorking = agentSession?.state else {
            return false
        }
        return true
    }
}

public extension Collection where Element == PaneState {
    /// The agent pane representing a session: attention, then working, then
    /// idle. Equal-priority agents retain the caller's window/pane order.
    var representativeAgentPane: PaneState? {
        var result: PaneState?
        for pane in self {
            guard let agent = pane.agentSession else { continue }
            if agent.needsAttention {
                return pane
            }
            if result == nil || (agent.isWorking && result?.agentSession?.isWorking != true) {
                result = pane
            }
        }
        return result
    }

    /// Progress displayed for a session's row. A real terminal progress value
    /// from any pane always wins. Only when the whole session has no terminal
    /// progress do we synthesize an indeterminate bar for a working agent.
    ///
    /// Keeping this derived avoids copying agent lifecycle state into
    /// `PaneState.progress`, where hook updates could overwrite explicit
    /// `OSC 9;4` or `ctrlx set-progress` values.
    var effectiveProgress: TerminalProgressState? {
        if let terminalProgress = lazy.compactMap(\.progress).first {
            return terminalProgress
        }
        return contains(where: { $0.agentSession?.isWorking == true })
            ? .indeterminate
            : nil
    }

    /// Live workflow context for one session; finished runs remain in history
    /// and pane metadata without adding rows to the session list.
    var activeWorkflowStatuses: [AgentWorkflowPaneStatus] {
        Dictionary(grouping: compactMap(\.workflow).filter { !$0.status.isTerminal }, by: \.runID)
            .values.compactMap(\.first).sorted { $0.name < $1.name }
    }

    /// Groups these panes into terminal-only sessions: one entry per session
    /// whose panes ALL lack an agent session, sorted by session name — a
    /// deterministic output order; callers that need a display order sort the
    /// result themselves (the menu uses the sidebar's `SidebarSortMode`). The
    /// override is scanned across every pane in `(windowIndex, paneIndex)`
    /// order — a deterministic winner when siblings disagree, matching the
    /// sidebar's `RemoteRoom.cliSessionState` scan — and a partial stamp
    /// still surfaces. Panes with an empty session name (agent-only upserts
    /// that haven't been reconciled with a tmux scan yet) never form a row.
    func terminalOnlyRooms() -> [TerminalOnlyRoom] {
        Dictionary(grouping: self, by: \.sessionName)
            .compactMap { sessionName, panes -> TerminalOnlyRoom? in
                guard
                    !sessionName.isEmpty,
                    panes.allSatisfy({ $0.agentSession == nil })
                else { return nil }
                let ordered = panes.sorted {
                    ($0.windowIndex, $0.paneIndex) < ($1.windowIndex, $1.paneIndex)
                }
                guard
                    let representative = ordered.first(where: { $0.isWindowActive && $0.isActive })
                    ?? ordered.first
                else { return nil }
                return TerminalOnlyRoom(
                    sessionName: sessionName,
                    displayedState: ordered.compactMap(\.cliSessionState).first,
                    representativePaneId: representative.paneId,
                    customDescription: ordered.compactMap(\.customDescription).first,
                    currentPath: representative.currentPath
                )
            }
            .sorted {
                $0.sessionName.localizedCaseInsensitiveCompare($1.sessionName) == .orderedAscending
            }
    }

    /// Agent panes displayed as waiting and one representative pane for each
    /// terminal-only session pinned to waiting. An Agent event may arrive
    /// before the tmux scan, so its pane can count while its tab is unresolved.
    /// Callers with panes from several hosts must apply this per host so
    /// same-named sessions don't merge.
    var pendingAttentionPanes: [PaneState] {
        let terminalPaneIDs = Set(terminalOnlyRooms().filter { $0.displayedState == .waiting }.map(\.representativePaneId))
        var pending = filter { pane in
            if pane.showsWorkflowAttention {
                return false
            }
            if pane.isAwaitingWorkflowStepReply || pane.isWorkflowStepStalled {
                return true
            }
            if pane.agentSession != nil {
                return pane.displayedState == .waiting
            }
            return terminalPaneIDs.contains(pane.paneId)
        }
        var representedRuns = Set(pending.filter(\.needsDirectAgentAttention).compactMap { $0.workflow?.runID })
        for pane in sorted(by: { $0.paneId < $1.paneId }) {
            guard
                let workflow = pane.workflow, pane.showsWorkflowAttention,
                representedRuns.insert(workflow.runID).inserted else { continue }
            pending.append(pane)
        }
        return pending
    }

    var pendingSessionCount: Int {
        pendingAttentionPanes.count
    }

    var pendingAttentionSummary: PendingAttentionSummary {
        pendingAttentionSummary(completedWorkflows: [])
    }

    func pendingAttentionSummary(
        completedWorkflows: [AgentWorkflowCompletedAlert],
        totalCompletedWorkflowCount: Int? = nil
    ) -> PendingAttentionSummary {
        let pending = pendingAttentionPanes
        let hasQuestions = pending.contains { pane in
            guard !pane.showsWorkflowAttention else { return false }
            if pane.agentSession?.hasPendingQuestions == true {
                return true
            }
            if case .awaitingReplies = pane.agentSession?.state {
                return true
            }
            return pane.isAwaitingWorkflowStepReply && pane.agentSession?.needsHumanResponse != true
        }
        let representedRunIDs = Set(pending.filter(\.showsWorkflowAttention).compactMap { $0.workflow?.runID })
        let (eligible, excludedCount) = completedWorkflows.partitionedCompletedWorkflowAlerts(excludingRunIDs: representedRunIDs)
        let effectiveTotal = Swift.max(eligible.count, Swift.max(0, (totalCompletedWorkflowCount ?? 0) - excludedCount))
        return PendingAttentionSummary(count: pending.count + effectiveTotal, hasQuestions: hasQuestions)
    }
}

public extension Collection where Element == AgentWorkflowCompletedAlert {
    /// Deduplicates unread completed workflow alerts by run ID (newest first)
    /// and excludes any run already represented by a live run-level workflow attention pane.
    func normalizedCompletedWorkflowAlerts(excludingRunIDs representedRunIDs: Set<UUID> = []) -> [AgentWorkflowCompletedAlert] {
        var seenRunIDs = representedRunIDs
        return sorted {
            if $0.completedAt != $1.completedAt {
                return $0.completedAt > $1.completedAt
            }
            return $0.target.runID.uuidString < $1.target.runID.uuidString
        }.filter { seenRunIDs.insert($0.target.runID).inserted }
    }

    /// Normalizes once, separating alerts excluded by live run-level workflow attention
    /// from the remaining eligible alerts so callers never sort twice.
    func partitionedCompletedWorkflowAlerts(
        excludingRunIDs representedRunIDs: Set<UUID>
    ) -> (eligible: [AgentWorkflowCompletedAlert], excludedCount: Int) {
        let normalized = normalizedCompletedWorkflowAlerts()
        guard !representedRunIDs.isEmpty else { return (normalized, 0) }
        var eligible: [AgentWorkflowCompletedAlert] = []
        eligible.reserveCapacity(normalized.count)
        var excludedCount = 0
        for alert in normalized {
            if representedRunIDs.contains(alert.target.runID) {
                excludedCount += 1
            } else {
                eligible.append(alert)
            }
        }
        return (eligible, excludedCount)
    }
}

/// Scalar summary of panes that need user attention, letting status bars and
/// toolbar badges observe only count/question transitions instead of full pane maps.
public struct PendingAttentionSummary: Equatable, Sendable {
    public var count: Int
    public var hasQuestions: Bool

    public var isEmpty: Bool {
        count == 0
    }

    public init(count: Int = 0, hasQuestions: Bool = false) {
        self.count = count
        self.hasQuestions = hasQuestions
    }

    public static func + (lhs: Self, rhs: Self) -> Self {
        Self(count: lhs.count + rhs.count, hasQuestions: lhs.hasQuestions || rhs.hasQuestions)
    }
}

/// Projection of `PaneState` fields that affect sidebar grouping, sorting, or rows.
/// Changes to non-sidebar fields (e.g. dimensions, recap, telemetry when hidden) compare equal.
public struct SidebarPaneProjection: Equatable, Sendable {
    public let paneId: String
    public let sessionName: String
    public let windowIndex: Int
    public let tmuxWindowId: String?
    public let paneIndex: Int
    public let isWindowActive: Bool
    public let isActive: Bool
    public let workspaceIdentity: WorkspacePaneIdentity?
    public let orbieHostID: UUID?
    public let windowName: String
    public let terminalTitle: String?
    public let command: String?
    public let currentPath: String?
    public let gitBranch: String?
    public let gitWorktreePath: String?
    public let customDescription: String?
    public let customColor: RoomColor?
    public let customEmoji: String?
    public let isPinned: Bool?
    public let agentSession: AgentSession?
    public let cliSessionState: CLIRoomState?
    public let workflow: AgentWorkflowPaneStatus?
    public let progress: TerminalProgressState?
    public let lastAgentActivityAt: Date?
    public let lastUserInteractionAt: Date?

    public init(pane: PaneState) {
        self.paneId = pane.paneId
        self.sessionName = pane.sessionName
        self.windowIndex = pane.windowIndex
        self.tmuxWindowId = pane.tmuxWindowId
        self.paneIndex = pane.paneIndex
        self.isWindowActive = pane.isWindowActive
        self.isActive = pane.isActive
        self.workspaceIdentity = pane.workspaceIdentity
        self.orbieHostID = pane.orbieHostID
        self.windowName = pane.windowName
        self.terminalTitle = pane.terminalTitle
        self.command = pane.command
        self.currentPath = pane.currentPath
        self.gitBranch = pane.gitBranch
        self.gitWorktreePath = pane.gitWorktreePath
        self.customDescription = pane.customDescription
        self.customColor = pane.customColor
        self.customEmoji = pane.customEmoji
        self.isPinned = pane.isPinned
        self.agentSession = pane.agentSession
        self.cliSessionState = pane.cliSessionState
        self.workflow = pane.workflow
        self.progress = pane.progress
        self.lastAgentActivityAt = pane.lastAgentActivityAt
        self.lastUserInteractionAt = pane.lastUserInteractionAt
    }
}

/// Optional sidebar telemetry projection tracked only when the Token Usage field is enabled.
public struct SidebarTelemetryProjection: Equatable, Sendable {
    public let telemetry: SessionTelemetry?
    public let permissionMode: String?

    public init(pane: PaneState) {
        self.telemetry = pane.telemetry
        self.permissionMode = pane.permissionMode
    }
}
