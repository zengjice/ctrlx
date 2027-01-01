import CoreGraphics
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

/// Manages pane state, agent session status, and session tracking.
@Observable
@MainActor
final public class MirrorWindowManager {
    /// Unified per-pane state keyed by pane ID.
    /// Contains tmux metadata, agent session, terminal title, and yolo mode.
    public private(set) var paneStates: [String: PaneState] = [:] {
        didSet {
            paneStatesShadow = paneStates
            requestDerivedPaneSync()
            guard !paneStateChangeListeners.isEmpty else { return }
            let snapshot = paneStates
            for listener in paneStateChangeListeners.values {
                listener(snapshot)
            }
        }
    }

    @ObservationIgnored private var paneStateChangeListeners: [UUID: @MainActor ([String: PaneState]) -> Void] = [:]
    /// Fired immediately BEFORE `clearAgentSessionState` drops `agentSession` / `claudeSessionID` / `recap`.
    @ObservationIgnored package var onAgentSessionWillClear: ((PaneState) -> Void)?
    /// Fired immediately BEFORE `updatePaneStates` prunes panes that disappeared from tmux.
    @ObservationIgnored package var onPanesWillPrune: (([PaneState]) -> Void)?
    /// Fired after `applyState` stamps a verified plugin session onto a pane.
    @ObservationIgnored package var onAgentSessionObserved: ((PaneState) -> Void)?

    package func addPaneStateChangeListener(_ listener: @escaping @MainActor ([String: PaneState]) -> Void) -> UUID {
        let id = UUID()
        paneStateChangeListeners[id] = listener
        return id
    }

    package func removePaneStateChangeListener(_ id: UUID) {
        paneStateChangeListeners.removeValue(forKey: id)
    }

    /// Number of sessions that need user attention: agent panes displayed as
    /// Waiting (the manual "Set State" override wins in both directions —
    /// issue #702) plus terminal-only sessions pinned to Waiting, counted once
    /// per session (`Collection.pendingSessionCount`). Matches the number of
    /// bell rows the menu bar dropdown shows.
    public private(set) var pendingSessionCount = 0
    /// Scalar attention summary (count + question flag) for toolbar/status badges.
    public private(set) var pendingAttentionSummary = PendingAttentionSummary()
    /// Unread completed workflow runs on this Host.
    public private(set) var unreadCompletedWorkflows: [AgentWorkflowCompletedAlert] = []
    /// Exact completion sequence watermark for `unreadCompletedWorkflows`.
    public private(set) var unreadCompletedWorkflowWatermark: UInt64?
    /// Set of pane IDs that have active agent sessions.
    public private(set) var activeSessionPaneIds: Set<String> = []
    /// Revision that bumps only when sidebar-visible core pane fields change.
    package private(set) var sidebarBaseRevision: UInt64 = 0
    /// Revision that bumps only when optional sidebar telemetry fields change.
    package private(set) var sidebarTelemetryRevision: UInt64 = 0
    /// Agent image targets per session, updated only when agent panes/targets/names change.
    package private(set) var agentImageTargetsBySession: [String: [AgentImageTarget]] = [:]

    @ObservationIgnored private var paneStatesShadow: [String: PaneState] = [:]
    @ObservationIgnored private var sidebarBaseDigest: [String: SidebarPaneProjection] = [:]
    @ObservationIgnored private var sidebarTelemetryDigest: [String: SidebarTelemetryProjection] = [:]
    @ObservationIgnored private var derivedSyncBatchDepth = 0
    @ObservationIgnored private var needsDerivedSyncAfterBatch = false
    @ObservationIgnored package private(set) var derivedPaneSyncCount = 0
    private var workflowPresentation: [WorkspacePaneIdentity: AgentWorkflowPaneStatus] = [:]
    private var handoffPresentation: [WorkspacePaneIdentity: AgentHandoffPaneStatus] = [:]

    package func applyWorkflowPresentation(
        _ statuses: [WorkspacePaneIdentity: AgentWorkflowPaneStatus],
        completedAlerts: [AgentWorkflowCompletedAlert]? = nil,
        completedWatermark: UInt64?? = nil
    ) -> Bool {
        let nextCompleted = (completedAlerts ?? unreadCompletedWorkflows).normalizedCompletedWorkflowAlerts()
        let nextWatermark: UInt64? = if nextCompleted.isEmpty {
            nil
        } else if let completedWatermark {
            completedWatermark
        } else {
            unreadCompletedWorkflowWatermark
        }
        guard
            workflowPresentation != statuses
            || unreadCompletedWorkflows != nextCompleted
            || unreadCompletedWorkflowWatermark != nextWatermark else { return false }
        workflowPresentation = statuses
        unreadCompletedWorkflows = nextCompleted
        unreadCompletedWorkflowWatermark = nextWatermark
        requestDerivedPaneSync()
        return true
    }

    package func workflowStatus(for pane: PaneState) -> AgentWorkflowPaneStatus? {
        guard let identity = pane.workspaceIdentity else { return nil }
        return workflowPresentation.first { $0.key.isSamePane(as: identity) }?.value
    }

    package func applyHandoffPresentation(_ statuses: [WorkspacePaneIdentity: AgentHandoffPaneStatus]) -> Bool {
        guard handoffPresentation != statuses else { return false }
        handoffPresentation = statuses
        return true
    }

    package func handoffStatus(for pane: PaneState) -> AgentHandoffPaneStatus? {
        guard let identity = pane.workspaceIdentity else { return nil }
        return handoffPresentation.first { $0.key.isSamePane(as: identity) }?.value
    }

    package func presentedPaneState(_ pane: PaneState) -> PaneState {
        var pane = pane
        pane.workflow = workflowStatus(for: pane)
        pane.handoff = handoffStatus(for: pane)
        return pane
    }

    package func presentedPaneState(for paneId: String) -> PaneState? {
        paneStates[paneId].map(presentedPaneState)
    }

    package var presentedPaneStates: [String: PaneState] {
        paneStates.mapValues(presentedPaneState)
    }

    /// Sidebar-scoped snapshot of pane states that tracks only sidebar-relevant revisions,
    /// avoiding invalidations on dimensions, recap, control targets, or hidden telemetry.
    package func sidebarPaneStates(includeTelemetry: Bool) -> [String: PaneState] {
        _ = sidebarBaseRevision
        if includeTelemetry {
            _ = sidebarTelemetryRevision
        }
        return paneStatesShadow
    }

    private func requestDerivedPaneSync() {
        if derivedSyncBatchDepth > 0 {
            needsDerivedSyncAfterBatch = true
        } else {
            syncDerivedPaneState()
        }
    }

    package func batchingDerivedSync<T>(_ body: @MainActor () throws -> T) rethrows -> T {
        derivedSyncBatchDepth += 1
        defer {
            derivedSyncBatchDepth -= 1
            if derivedSyncBatchDepth == 0, needsDerivedSyncAfterBatch {
                needsDerivedSyncAfterBatch = false
                syncDerivedPaneState()
            }
        }
        return try body()
    }

    private func syncDerivedPaneState() {
        derivedPaneSyncCount &+= 1
        let presentedValues = paneStatesShadow.values.map { pane -> PaneState in
            var pane = pane
            pane.workflow = workflowStatus(for: pane)
            return pane
        }
        let nextSummary = presentedValues.pendingAttentionSummary(
            completedWorkflows: unreadCompletedWorkflows
        )
        if pendingAttentionSummary != nextSummary {
            pendingAttentionSummary = nextSummary
        }
        if pendingSessionCount != nextSummary.count {
            pendingSessionCount = nextSummary.count
        }
        let nextActive = Set(paneStatesShadow.compactMap { $0.value.agentSession != nil ? $0.key : nil })
        if activeSessionPaneIds != nextActive {
            activeSessionPaneIds = nextActive
        }
        let nextBase = paneStatesShadow.mapValues(SidebarPaneProjection.init(pane:))
        if sidebarBaseDigest != nextBase {
            sidebarBaseDigest = nextBase
            sidebarBaseRevision &+= 1
        }
        let nextTelemetry = paneStatesShadow.mapValues(SidebarTelemetryProjection.init(pane:))
        if sidebarTelemetryDigest != nextTelemetry {
            sidebarTelemetryDigest = nextTelemetry
            sidebarTelemetryRevision &+= 1
        }
        var targetsBySession: [String: [AgentImageTarget]] = [:]
        for pane in paneStatesShadow.values where !pane.sessionName.isEmpty {
            guard let target = AgentImageTarget(pane: pane) else { continue }
            targetsBySession[pane.sessionName, default: []].append(target)
        }
        for (session, targets) in targetsBySession {
            targetsBySession[session] = targets.sorted {
                (paneStatesShadow[$0.paneID]?.target ?? $0.paneID)
                    < (paneStatesShadow[$1.paneID]?.target ?? $1.paneID)
            }
        }
        if agentImageTargetsBySession != targetsBySession {
            agentImageTargetsBySession = targetsBySession
        }
    }

    package func agentImageTargets(forSession sessionName: String) -> [AgentImageTarget] {
        agentImageTargetsBySession[sessionName] ?? []
    }

    public private(set) var worktreeRepositories: [RepositoryWorktreeStatus] = []
    package private(set) var gitWorktreePathsByDirectory: [String: String] = [:]

    package struct LocalAttentionRegistration: Equatable, Sendable {
        package let paneId: String
        package let screenNumber: CGDirectDisplayID?
    }

    @ObservationIgnored private var visibleGitDirectories: [UUID: String] = [:]
    @ObservationIgnored private var visibleLocalAttentionPanes: [UUID: LocalAttentionRegistration] = [:]

    @ObservationIgnored
    @Dependency(LocalUserPresenceClient.self) private var userPresence

    @ObservationIgnored
    @Dependency(WorktreeStatusClient.self) private var worktreeStatus

    @ObservationIgnored private var gitRefreshID: UUID?

    /// Canonical terminal-window arrangements published to every Viewer.
    /// Layout revisions are assigned here on the Host; the Relay is stateless.
    public private(set) var sharedTerminalLayouts: [String: SharedTerminalLayout] = [:]
    package private(set) var sharedLayoutsAwaitingFolder: Set<String> = []
    package private(set) var sharedTerminalLayoutFolders: [String: String] = [:]
    @ObservationIgnored private var layoutWindowsBySession: [String: [LocalTmuxWindow]] = [:]
    @ObservationIgnored private var viewerTerminalLayoutEdits: [String: [String: ViewerTerminalLayoutEdit]] = [:]
    @ObservationIgnored private var viewerLayoutsAwaitingFolder: [String: ViewerTerminalLayoutEdit] = [:]

    package struct ViewerTerminalLayoutEdit: Equatable, Sendable {
        package let layout: SharedTerminalLayout
        package let previousLeftWindowID: String?
        package let indices: [String: [Int]]
        package let identity: WorkspacePaneIdentity?

        package func applying(to saved: SavedFolderLayout) -> SavedFolderLayout {
            SharedTerminalLayoutMapper.applyingSharedTerminalLayout(layout, previousLeftWindowID: previousLeftWindowID, indices: indices, to: saved)
        }
    }

    /// One cold-start persistence read per live session. Until that read
    /// finishes, the session is deliberately absent from
    /// `sharedTerminalLayouts`: absence means "unknown", while an explicit
    /// entry with an empty right side means "authoritatively unsplit".
    @ObservationIgnored private var sharedTerminalLayoutInitializationTasks: [String: Task<Void, Never>] = [:]

    /// Task for periodic session validation
    private var sessionValidationTask: Task<Void, Never>?

    /// Task for reconciling process-detected agent panes. Kept separate from
    /// tmux metadata validation so agent scans can run less frequently.
    @ObservationIgnored private var agentReconciliationTask: Task<Void, Never>?

    /// Pane sessions created by process detection rather than a plugin state
    /// event. Only these sessions may be removed by a later process scan.
    @ObservationIgnored private var processDetectedPaneIds: Set<String> = []

    package func isProcessDetectedAgentPane(_ paneID: String) -> Bool {
        processDetectedPaneIds.contains(paneID)
    }

    /// SessionEnd can arrive before process exit. Suppress only observed old
    /// processes, never a new agent started in the same pane between scans.
    @ObservationIgnored private var suppressedAgentProcessIDs: [String: Set<String>] = [:]

    @ObservationIgnored private var conversationEvidence: [String: AgentConversationEvidence] = [:]

    @ObservationIgnored private var questionSequences: [String: [String: UInt64]] = [:]

    @ObservationIgnored private var lastDetectedAgentProcesses: [String: TmuxService.DetectedAgentPane] = [:]

    @ObservationIgnored private var rememberedAgentIdentities: [String: AgentSessionIdentity] = [:]

    @ObservationIgnored private var identityWrites: [String: (id: UUID, source: AgentForkSource?, task: Task<Void, Never>?)] = [:]

    @ObservationIgnored
    @Dependency(AgentSessionIdentityClient.self) private var agentIdentities

    @ObservationIgnored private let agentActivity = AgentActivityStore()
    @ObservationIgnored private let roomInteractions = RoomInteractionStore()
    @ObservationIgnored private let paneInteractions = PaneInteractionStore()
    @ObservationIgnored private var fallbackInteractionsBySessionName: [String: Date] = [:]
    @ObservationIgnored private var lastRecordedInteraction: (roomKey: String, date: Date)?
    @ObservationIgnored private var lastRecordedPaneInteraction: (paneUUID: UUID, date: Date)?
    private struct VerifiedHookOwner {
        package let pluginID: String
        package let processID: String
        package let runtimeID: String
        package var firstDeadObservedAt: ContinuousClock.Instant?
        package var lastDeadObservedAt: ContinuousClock.Instant?
        package var consecutiveDeadScans = 0
    }

    @ObservationIgnored private var localRoundTimer = AgentLocalRoundTimer()
    @ObservationIgnored private var ambiguousClaudeSessionIDs: Set<String> = []
    @ObservationIgnored private var verifiedHookOwners: [String: VerifiedHookOwner] = [:]

    /// Minimum elapsed time between two distinct dead-process scans before
    /// retiring a crashed hook-owned session back to a plain shell.
    package static let hookDeadGracePeriod: Duration = .seconds(2)

    /// Called when session metadata (description, color, emoji, or pinned) changes,
    /// to push updated state to viewers.
    public var onSessionMetadataChanged: (@MainActor @Sendable () async -> Void)?

    /// Called synchronously when a user interaction timestamp is recorded for a room,
    /// before any Viewer broadcast is scheduled, so resource-only rooms stay in sync.
    public var onRoomInteractionUpdated: (@MainActor (_ sessionID: UUID?, _ sessionName: String, _ timestamp: Date) -> Void)?

    /// Called when a user interaction requires waking connected Viewers (room switch,
    /// idle resume, or low-frequency same-room refresh).
    public var onSessionActivityWakeup: (@MainActor @Sendable () -> Void)?

    @ObservationIgnored public private(set) var sessionActivityRevision: UInt64 = 0
    @ObservationIgnored private var lastActivityBroadcastAt: Date = .distantPast
    @ObservationIgnored private var pendingImmediateActivityRevision: UInt64?
    @ObservationIgnored private var pendingDeferredActivityRevision: UInt64?
    @ObservationIgnored private var pendingActivityBroadcastTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledActivityBroadcastDeadline: Date?
    @ObservationIgnored package var activityNow: @MainActor () -> Date = { Date() }
    @ObservationIgnored package var activitySleep: @MainActor @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// Same-room repeated interactions (e.g. continuous typing) coalesce locally
    /// to avoid per-keystroke `@Observable` churn while keeping cross-room switches
    /// immediate and strictly ordered.
    package static let sameRoomInteractionCooldown: TimeInterval = 10
    /// Same-pane repeated interactions (e.g. continuous typing inside one pane)
    /// coalesce locally on the same 10s cadence as `sameRoomInteractionCooldown`;
    /// switching to any other pane inside the same Folder/Room has zero cooldown.
    package static let samePaneInteractionCooldown: TimeInterval = sameRoomInteractionCooldown
    /// Coalesced broadcast throttle when switching rooms or resuming after idle.
    package static let interactionImmediateThrottle: TimeInterval = 5
    /// Low-frequency broadcast cadence while continuously interacting in the same room.
    package static let interactionDeferredInterval: TimeInterval = 60

    /// Called after a tmux refresh prunes stale pane entries or shared layout
    /// window IDs. The coordinator broadcasts the resulting snapshot.
    public var onPaneStatesPruned: (@MainActor @Sendable () async -> Void)?

    /// Called when stale panes are removed from `paneStates`. `closedPanes`
    /// carries each explicitly closed pane's prior instance/server metadata, and
    /// `prunedWindowIDs` contains window UUIDs that belonged to those closed
    /// panes and no longer have any surviving pane.
    public var onClosedPanesPruned: (@MainActor @Sendable (_ closedPanes: [ClosedPanePruneTarget], _ prunedWindowIDs: Set<UUID>) async -> Void)?

    /// Called when reconciliation changes a pane's Agent state or classification.
    /// The coordinator updates connected Viewers.
    public var onAgentProcessReconciliationChanged: (@MainActor @Sendable () async -> Void)?
    /// Fires on every periodic (~10s) reconciliation pass, even when agent
    /// identity/state did not change, so cache-validated background sync (such
    /// as native session title updates) stays fresh (D4).
    public var onPeriodicAgentReconciliationTick: (@MainActor @Sendable () async -> Void)?
    public var onQuestionsResolved: (@MainActor @Sendable (String) async -> Void)?

    /// Called when cold-start/background-session hydration establishes a new
    /// authoritative terminal layout, so connected Viewers receive it without
    /// waiting for another tmux change.
    public var onSharedTerminalLayoutInitialized: (@MainActor @Sendable () async -> Void)?

    /// Interval between session validation checks (in seconds)
    private let validationInterval: TimeInterval = 5

    /// Agent process trees change far less often than pane metadata. A longer
    /// cadence avoids needless `tmux` + `ps` subprocesses while bounding stale
    /// icon correction to ten seconds.
    package static let agentReconciliationInterval: Duration = .seconds(10)

    @ObservationIgnored
    @Dependency(ProcessRunner.self) private var processRunner

    @ObservationIgnored
    @Dependency(LayoutStore.self) private var layoutStore

    private let logger = Logger(label: "com.jicezeng.ctrlx.mirrorwindowmanager")
    private let settings: AppSettings
    private let tmuxService: TmuxService
    @ObservationIgnored private var observedResourceSessionNames: Set<String> = []

    /// Pane stream manager for sharing streams
    public var paneStreamManager: PaneStreamManager

    /// Editor session manager for prompt editing
    public let editorSessionManager: EditorSessionManager

    public init(
        settings: AppSettings,
        tmuxService: TmuxService,
        paneStreamManager: PaneStreamManager,
        editorSessionManager: EditorSessionManager
    ) {
        self.settings = settings
        self.tmuxService = tmuxService
        self.paneStreamManager = paneStreamManager
        self.editorSessionManager = editorSessionManager
    }

    // MARK: - Pane State Management

    package func recordCodexQuestion(paneID: String, questionID: String) {
        var state = paneStates[paneID] ?? PaneState(paneId: paneID)
        state.codexQuestionID = questionID
        paneStates[paneID] = state
    }

    package func applyQuestions(_ event: PluginEvent) {
        guard let paneID = event.tmuxPane else { return }
        batchingDerivedSync {
            let changedConversation = paneStates[paneID]?.claudeSessionID != event.sessionID
            var sequences = changedConversation ? [:] : questionSequences[paneID] ?? [:]
            updateSession(paneId: paneID) { session in
                session.pluginID = event.pluginID
                if changedConversation {
                    session.pendingQuestionIDs = nil
                }
                if event.allQuestionsResolved == true, let sequence = event.sourceSequence, sequence > 0 {
                    // Deferred Stops can land after the next turn's question.
                    for (id, askedAt) in sequences where askedAt < sequence {
                        session.resolveQuestion(id)
                    }
                }
                if let id = event.notification?.questionID, event.notification?.isQuestion == true {
                    session.recordQuestion(id)
                    if let sequence = event.sourceSequence, sequence > 0 {
                        sequences[id] = max(sequences[id] ?? 0, sequence)
                    }
                }
                for id in event.resolvedQuestionIDs ?? [] {
                    session.resolveQuestion(id)
                }
                sequences = sequences.filter { session.pendingQuestionIDs?.contains($0.key) == true }
            }
            questionSequences[paneID] = sequences.isEmpty ? nil : sequences
            if paneStates[paneID]?.claudeSessionID != event.sessionID {
                paneStates[paneID]?.claudeSessionID = event.sessionID
            }
            if event.notification?.isQuestion == true {
                clearCLISessionState(forSessionOfPane: paneID)
            }
            _ = refreshAgentControlTargets()
        }
    }

    /// Optional hook wired by AppCoordinator so `PaneState.agentControlTarget` can
    /// publish verified out-of-band native identities (e.g. pre-turn-1 Codex threads)
    /// without mutating `PaneState.claudeSessionID`.
    package var nativeControlIdentityLookup: (@MainActor @Sendable (_ pluginID: String, _ paneID: String, _ processID: Int32, _ runtimeID: String) -> AgentNativeControlIdentity?)?

    /// Last verified live rollout writer for non-native Codex/Traex panes.
    /// Cleared on session exit, process replacement, or mismatch. Transient
    /// missing writers are not pinned so later refreshes can recover once ready.
    private var verifiedWriterSessionsByPane: [String: (runtimeID: String, sessionID: String)] = [:]

    package func recordVerifiedWriter(paneID: String, runtimeID: String, sessionID: String) {
        verifiedWriterSessionsByPane[paneID] = (runtimeID: runtimeID, sessionID: sessionID)
    }

    package func clearVerifiedWriter(forPane paneID: String) {
        verifiedWriterSessionsByPane.removeValue(forKey: paneID)
    }

    package func verifiedWriterSessionID(forPane paneID: String, runtimeID: String) -> String? {
        guard let record = verifiedWriterSessionsByPane[paneID], record.runtimeID == runtimeID else {
            return nil
        }
        return record.sessionID
    }

    /// Updates the pane states dictionary from tmux pane metadata.
    /// Creates new entries for newly discovered panes, updates metadata for existing panes,
    /// and removes entries for panes that no longer exist (cleaning up associated state).
    ///
    /// An empty `panes` argument is a legitimate signal that the tmux server has
    /// no panes (e.g. the user just closed the last session and the server
    /// exited). When that happens we must clear `paneStates` so the UI stops
    /// showing stale sessions; refusing to clear leaves the just-closed session
    /// pinned in the session list and tab bars indefinitely. The producer-side
    /// guards in `TmuxService.refreshPanes()` only set `panes = []` on
    /// confident server-down paths, so we trust them here. Surprising wipes
    /// are still observable via the warnings below and the producer-side logs.
    @discardableResult
    public func updatePaneStates(from panes: [PaneInfo], observedAt: ContinuousClock.Instant? = nil) -> Bool {
        let currentResourceNames = Set(tmuxService.resourceRooms.map(\.name))
        settings.reconcileLocalRoomOrder(
            previousPaneStates: paneStates,
            panes: panes,
            previousResourceSessionNames: observedResourceSessionNames,
            resourceSessionNames: currentResourceNames
        )
        observedResourceSessionNames = currentResourceNames
        if panes.isEmpty && !paneStates.isEmpty {
            logger.warning("updatePaneStates clearing non-empty state from empty panes", metadata: [
                "existingPaneCount": "\(paneStates.count)",
                "existingAgentSessionCount": "\(paneStates.values.filter { $0.agentSession != nil }.count)",
            ])
        }

        let currentPaneIds = Set(panes.map(\.paneId))
        var updatedStates = paneStates
        var changed = false

        // Update or create entries for current panes
        var migratedFallbackSessions: Set<String> = []
        for pane in panes {
            let previous = updatedStates[pane.paneId]
            let previousSessionID = previous?.workspaceIdentity?.sessionID
            let previousPaneID = previous?.workspaceIdentity?.paneID
            let previousSessionName = previous?.sessionName
            var state = previous ?? pane.makePaneState()
            var paneChanged = previous == nil
            if previous != nil {
                let pathChanged = state.currentPath != pane.currentPath
                if pane.updateMetadata(of: &state) {
                    if pathChanged {
                        state.gitBranch = nil
                        state.gitWorktreePath = nil
                    }
                    paneChanged = true
                }
            }
            if let sessionID = state.workspaceIdentity?.sessionID {
                // Linked panes keep the same physical paneID while changing owning sessionID.
                // Never carry another session's interaction timestamp into the new room.
                let sessionChanged = previousSessionID != nil && previousSessionID != sessionID
                if !sessionChanged {
                    let canMigratePaneTimestamp = previousSessionID == nil
                        && (previousSessionName == nil || previousSessionName == state.sessionName)
                    let pendingInteraction = [
                        canMigratePaneTimestamp ? state.lastUserInteractionAt : nil,
                        previousSessionID == nil ? fallbackInteractionsBySessionName[state.sessionName] : nil,
                    ].compactMap { $0 }.max()
                    if let pendingInteraction {
                        roomInteractions.record(pendingInteraction, for: sessionID)
                    }
                    if previousSessionID == nil, fallbackInteractionsBySessionName[state.sessionName] != nil {
                        migratedFallbackSessions.insert(state.sessionName)
                    }
                }
                let restoredInteraction = roomInteractions.lastInteraction(for: sessionID)
                if state.lastUserInteractionAt != restoredInteraction {
                    state.lastUserInteractionAt = restoredInteraction
                    paneChanged = true
                }
            } else {
                let expectedFallback = fallbackInteractionsBySessionName[state.sessionName]
                let changedOwner = previousSessionID != nil || (previousSessionName != nil && previousSessionName != state.sessionName)
                if changedOwner {
                    if state.lastUserInteractionAt != expectedFallback {
                        state.lastUserInteractionAt = expectedFallback
                        paneChanged = true
                    }
                } else if let expectedFallback, state.lastUserInteractionAt != expectedFallback {
                    state.lastUserInteractionAt = expectedFallback
                    paneChanged = true
                }
            }
            if let paneID = state.workspaceIdentity?.paneID {
                // A hook may arrive before the first metadata snapshot supplies
                // the durable identity. Save that event now, then restore on launch.
                if let activity = state.lastAgentActivityAt {
                    agentActivity.record(activity, for: paneID)
                }
                let restored = agentActivity.lastActivity(for: paneID)
                if state.lastAgentActivityAt != restored {
                    state.lastAgentActivityAt = restored
                    paneChanged = true
                }
                let paneIdentityChanged = previousPaneID != nil && previousPaneID != paneID
                if !paneIdentityChanged, let paneInteraction = state.lastPaneInteractionAt {
                    paneInteractions.record(paneInteraction, for: paneID)
                }
                let restoredPaneInteractionMs = paneInteractions.lastInteractionMs(for: paneID)
                if state.lastPaneInteractionAtMs != restoredPaneInteractionMs {
                    state.lastPaneInteractionAtMs = restoredPaneInteractionMs
                    paneChanged = true
                }
            } else if state.lastPaneInteractionAtMs != nil {
                state.lastPaneInteractionAtMs = nil
                paneChanged = true
            }
            if paneChanged {
                updatedStates[pane.paneId] = state
                changed = true
            }
        }
        for migrated in migratedFallbackSessions {
            fallbackInteractionsBySessionName.removeValue(forKey: migrated)
        }

        // Remove stale entries — but skip status-only minimal states.
        // `applyState` creates a `PaneState(paneId:agentSession:)` with
        // default-empty `sessionName` when a state arrives for a pane the
        // windowManager hasn't yet observed; the first refresh that sees the pane
        // fills in metadata. A refresh whose
        // `list-panes` snapshot was taken BEFORE the hook arrived (the subprocess
        // ran while MainActor was suspended) won't include that pane, and removing
        // the entry here would silently drop the SessionStart and lose the project
        // decoration. Empty `sessionName` is a reliable signal that no refresh has
        // confirmed the pane yet — refresh-derived entries always carry the tmux
        // session name. The next refresh that does see the pane confirms it; if the
        // pane truly never appears in tmux a follow-up hook with the same paneId
        // updates in place rather than accumulating.
        let stalePaneIds = updatedStates.keys.filter { paneId in
            guard !currentPaneIds.contains(paneId) else { return false }
            return updatedStates[paneId]?.sessionName.isEmpty == false
        }
        let closedWindowIDs = Set(stalePaneIds.compactMap { updatedStates[$0]?.workspaceIdentity?.windowID })
        var closedTargets: [ClosedPanePruneTarget] = []
        closedTargets.reserveCapacity(stalePaneIds.count)
        if !stalePaneIds.isEmpty {
            let pruningStates = stalePaneIds.compactMap { updatedStates[$0] }
            if !pruningStates.isEmpty {
                onPanesWillPrune?(pruningStates)
            }
        }
        for paneId in stalePaneIds {
            let state = updatedStates[paneId]
            let serverProcessID = ClosedPanePruneTarget.parseServerProcessID(state?.workspaceIdentity?.serverID)
            let ownerPluginID: String?
            let ownerProcessID: String?
            let ownerRuntimeID: String?
            if let binding = recordedAgentBinding(forPane: paneId) {
                ownerPluginID = binding.pluginID
                ownerProcessID = binding.processID
                ownerRuntimeID = binding.runtimeID
            } else if let hookOwner = verifiedHookOwners[paneId] {
                ownerPluginID = hookOwner.pluginID
                ownerProcessID = hookOwner.processID
                ownerRuntimeID = hookOwner.runtimeID
            } else if let owner = recoveredApprovalOwners[paneId] {
                ownerPluginID = owner.pluginID
                ownerProcessID = owner.processID
                ownerRuntimeID = owner.runtimeID
            } else {
                ownerPluginID = state?.agentSession?.pluginID
                ownerProcessID = nil
                ownerRuntimeID = state?.agentSession?.processRuntimeID
            }
            closedTargets.append(ClosedPanePruneTarget(
                paneID: paneId,
                pluginID: ownerPluginID,
                processID: ownerProcessID,
                runtimeID: ownerRuntimeID,
                serverProcessID: serverProcessID,
                observedAt: observedAt
            ))

            removeApprovalRecovery(forPane: paneId, workspace: state?.workspaceIdentity)
            recoveredApprovalOwners.removeValue(forKey: paneId)
            identityWrites.removeValue(forKey: paneId)?.task?.cancel()
            rememberedAgentIdentities.removeValue(forKey: paneId)
            verifiedWriterSessionsByPane.removeValue(forKey: paneId)
            verifiedHookOwners.removeValue(forKey: paneId)
            processDetectedPaneIds.remove(paneId)
            suppressedAgentProcessIDs.removeValue(forKey: paneId)
            lastDetectedAgentProcesses.removeValue(forKey: paneId)
            conversationEvidence.removeValue(forKey: paneId)
            questionSequences.removeValue(forKey: paneId)
            updatedStates.removeValue(forKey: paneId)
            changed = true
        }
        let livePaneIDsAfterPrune = Set(updatedStates.keys)
        let prunedWindowIDs: Set<UUID>
        if !closedTargets.isEmpty {
            localRoundTimer.retain(panes: livePaneIDsAfterPrune)
            ambiguousClaudeSessionIDs.removeAll(keepingCapacity: true)
            let survivingWindowIDs = Set(updatedStates.values.compactMap { $0.workspaceIdentity?.windowID })
            prunedWindowIDs = closedWindowIDs.subtracting(survivingWindowIDs)
        } else {
            prunedWindowIDs = []
        }
        if !fallbackInteractionsBySessionName.isEmpty {
            let survivingSessions = Set(updatedStates.values.map(\.sessionName))
            fallbackInteractionsBySessionName = fallbackInteractionsBySessionName.filter {
                survivingSessions.contains($0.key)
            }
        }
        if changed {
            paneStates = updatedStates
        }
        if refreshAgentControlTargets() {
            changed = true
        }
        let routes = panes == tmuxService.panes ? tmuxService.layoutPanes : panes
        let previousWindows = layoutWindowsBySession
        let windowsBySession = Dictionary(grouping: LocalTmuxWindow.groupPanes(routes), by: \.sessionName)
        layoutWindowsBySession = windowsBySession
        let liveWindowIdsBySession = windowsBySession.mapValues { $0.map(\.stableId) }
        var replacedSessions = Set(windowsBySession.compactMap { name, windows -> String? in
            guard let previous = previousWindows[name] else { return nil }
            let oldPanes = previous.lazy.flatMap(\.panes)
            let newPanes = windows.lazy.flatMap(\.panes)
            if
                let oldServer = oldPanes.compactMap(\.tmuxServerID).first,
                let newServer = newPanes.compactMap(\.tmuxServerID).first,
                oldServer != newServer {
                return name
            }
            guard
                let oldIdentity = oldPanes.compactMap(\.workspaceIdentity).first,
                let newIdentity = newPanes.compactMap(\.workspaceIdentity).first else { return nil }
            return oldIdentity.isSameSession(as: newIdentity) ? nil : name
        })
        // Legacy pane metadata has no session UUID. A pending edit with no surviving
        // window cannot be attributed to a same-named session safely.
        for (name, edit) in viewerLayoutsAwaitingFolder {
            let identity = windowsBySession[name]?.lazy.flatMap(\.panes).compactMap(\.workspaceIdentity).first
            guard identity == nil || edit.identity == nil else { continue }
            if let live = liveWindowIdsBySession[name], Set(edit.indices.keys).isDisjoint(with: live) {
                replacedSessions.insert(name)
            }
        }
        for name in replacedSessions {
            sharedLayoutsAwaitingFolder.remove(name)
            sharedTerminalLayoutInitializationTasks.removeValue(forKey: name)?.cancel()
        }
        var reconciledLayouts: [String: SharedTerminalLayout] = [:]
        for (sessionName, layout) in sharedTerminalLayouts where !replacedSessions.contains(sessionName) {
            guard
                let liveWindowIds = liveWindowIdsBySession[sessionName],
                let leftWindowId = liveWindowIds.contains(layout.leftWindowId) ? layout.leftWindowId
                : liveWindowIds.first(where: { !layout.rightWindowIds.contains($0) }) ?? liveWindowIds.first
            else { continue }

            let rightWindowIds = layout.rightWindowIds.filter {
                $0 != leftWindowId && liveWindowIds.contains($0)
            }
            let selectedRightWindowId = layout.selectedRightWindowId
                .flatMap { rightWindowIds.contains($0) ? $0 : nil }
                ?? rightWindowIds.first
            if
                leftWindowId == layout.leftWindowId,
                rightWindowIds == layout.rightWindowIds,
                selectedRightWindowId == layout.selectedRightWindowId {
                reconciledLayouts[sessionName] = layout
            } else {
                let revision = layout.revision == UInt64.max ? layout.revision : layout.revision + 1
                reconciledLayouts[sessionName] = SharedTerminalLayout(
                    leftWindowId: leftWindowId,
                    rightWindowIds: rightWindowIds,
                    selectedRightWindowId: selectedRightWindowId,
                    splitRatio: layout.splitRatio,
                    revision: revision
                )
            }
        }
        let layoutChanged = reconciledLayouts != sharedTerminalLayouts
        if layoutChanged {
            sharedTerminalLayouts = reconciledLayouts
            changed = true
        }
        viewerTerminalLayoutEdits = viewerTerminalLayoutEdits.filter { reconciledLayouts[$0.key] != nil }
        viewerLayoutsAwaitingFolder = viewerLayoutsAwaitingFolder.filter { reconciledLayouts[$0.key] != nil }
        sharedTerminalLayoutFolders = sharedTerminalLayoutFolders.filter { reconciledLayouts[$0.key] != nil }
        for (sessionName, pending) in viewerLayoutsAwaitingFolder {
            guard
                let windows = windowsBySession[sessionName], let folder = layoutFolder(in: windows),
                let layout = reconciledLayouts[sessionName] else { continue }
            viewerLayoutsAwaitingFolder[sessionName] = nil
            sharedTerminalLayoutFolders[sessionName] = folder
            let edit = viewerTerminalEdit(layout, previousLeftWindowID: pending.previousLeftWindowID, windows: windows)
            viewerTerminalLayoutEdits[sessionName, default: [:]][folder] = edit
            Task { await persistViewerTerminalLayout(edit, sessionName: sessionName, folder: folder) }
        }
        // Pruning can lower the pending count — e.g. `tmux kill-session` on a
        // pinned-Waiting terminal-only session, which has no SessionEnd hook of
        // its own — and the iOS badge is push-driven, so the host must emit the
        // decrease explicitly (issue #702; agent sessions get the same
        // treatment via `sessionEnded`).
        if !closedTargets.isEmpty {
            Task { await onClosedPanesPruned?(closedTargets, prunedWindowIDs) }
        }
        if !stalePaneIds.isEmpty || layoutChanged {
            Task { await onPaneStatesPruned?() }
        }
        if !sharedLayoutsAwaitingFolder.isEmpty || !replacedSessions.isEmpty {
            initializeSharedTerminalLayoutsIfNeeded()
        }
        return changed
    }

    /// Stores a validated logical layout and assigns its next Host revision.
    /// Equal requests are ignored so Viewer reconciliation cannot echo-loop.
    @discardableResult
    public func setSharedTerminalLayout(
        sessionName: String,
        leftWindowId: String,
        rightWindowIds: [String],
        selectedRightWindowId: String?,
        splitRatio: Double
    ) -> Bool {
        guard
            !sessionName.isEmpty,
            !leftWindowId.isEmpty,
            Set(rightWindowIds).count == rightWindowIds.count,
            !rightWindowIds.contains(leftWindowId),
            selectedRightWindowId.map(rightWindowIds.contains) ?? rightWindowIds.isEmpty
        else {
            return false
        }

        sharedLayoutsAwaitingFolder.remove(sessionName)
        let ratio = min(max(splitRatio, 0.15), 0.85)
        if
            let current = sharedTerminalLayouts[sessionName],
            current.leftWindowId == leftWindowId,
            current.rightWindowIds == rightWindowIds,
            current.selectedRightWindowId == selectedRightWindowId,
            current.splitRatio == ratio {
            return false
        }

        sharedTerminalLayoutFolders[sessionName] = layoutFolder(forSession: sessionName)
        let currentRevision = sharedTerminalLayouts[sessionName]?.revision ?? 0
        let revision = currentRevision == UInt64.max ? currentRevision : currentRevision + 1
        sharedTerminalLayouts[sessionName] = SharedTerminalLayout(
            leftWindowId: leftWindowId,
            rightWindowIds: rightWindowIds,
            selectedRightWindowId: selectedRightWindowId,
            splitRatio: ratio,
            revision: revision
        )
        return true
    }

    /// Returns the changed layout captured before persistence can yield to another edit.
    /// Viewer edits can arrive before the Host has opened this session's workbench.
    package func setViewerTerminalLayout(_ request: SetSharedTerminalLayout) async -> SharedTerminalLayout? {
        let sessionName = request.sessionName
        let previous = sharedTerminalLayouts[sessionName]
        let windows = layoutWindows(forSession: sessionName)
        let visible = Set(paneStates.values.lazy.filter { $0.sessionName == sessionName }.map(\.stableWindowId))
        let live = Set(windows.map(\.stableId))
        let removed = Set(request.removedRightWindowIds ?? [])
        var right = request.rightWindowIds
        // A physical pane published through another session is absent from this Viewer's tab strip.
        for (index, id) in (previous?.rightWindowIds ?? []).enumerated()
            where live.contains(id) && !visible.contains(id) && !removed.contains(id) && id != request.leftWindowId && !right.contains(id) {
            right.insert(id, at: min(index, right.count))
        }
        let selected = request.selectedRightWindowId
            ?? previous?.selectedRightWindowId.flatMap { right.contains($0) ? $0 : nil } ?? right.first
        guard
            setSharedTerminalLayout(
                sessionName: request.sessionName,
                leftWindowId: request.leftWindowId,
                rightWindowIds: right,
                selectedRightWindowId: selected,
                splitRatio: request.splitRatio
            ), let layout = sharedTerminalLayouts[sessionName],
            let committed = sharedTerminalLayoutForViewer(sessionName: sessionName) else { return nil }
        let edit = viewerTerminalEdit(layout, previousLeftWindowID: previous?.leftWindowId, windows: windows)
        guard let folder = sharedTerminalLayoutFolders[sessionName] else {
            viewerLayoutsAwaitingFolder[sessionName] = edit
            return committed
        }
        viewerLayoutsAwaitingFolder[sessionName] = nil
        viewerTerminalLayoutEdits[sessionName, default: [:]][folder] = edit
        await persistViewerTerminalLayout(edit, sessionName: sessionName, folder: folder)
        return committed
    }

    private func viewerTerminalEdit(_ layout: SharedTerminalLayout, previousLeftWindowID: String?, windows: [LocalTmuxWindow]) -> ViewerTerminalLayoutEdit {
        ViewerTerminalLayoutEdit(
            layout: layout, previousLeftWindowID: previousLeftWindowID,
            indices: Dictionary(grouping: windows, by: \.stableId).mapValues { $0.map(\.windowIndex) },
            identity: windows.lazy.flatMap(\.panes).compactMap(\.workspaceIdentity).first
        )
    }

    private func persistViewerTerminalLayout(_ edit: ViewerTerminalLayoutEdit, sessionName: String, folder: String) async {
        guard viewerTerminalLayoutEdits[sessionName]?[folder] == edit else { return }
        let key = SavedFolderRecord.Key(host: SavedFolderRecord.localHost, folder: folder)
        await layoutStore.updateLayout(key) { saved in
            let updated = edit.applying(to: saved ?? .init())
            return saved?.isSameWorkbench(as: updated) == true ? nil : updated
        }
    }

    package func viewerTerminalLayout(after revision: UInt64?, sessionName: String, folder: String) -> ViewerTerminalLayoutEdit? {
        guard let edit = viewerTerminalLayoutEdits[sessionName]?[folder], edit.layout.revision > (revision ?? 0) else { return nil }
        return edit
    }

    /// Establishes an explicit authoritative terminal layout for every live
    /// session, including sessions that are not selected in the Host UI.
    ///
    /// Persistence reads are single-flight per session. This method is cheap to
    /// call after every pane refresh; existing canonical layouts are never
    /// overwritten, so a layout changed by either peer always wins over a late
    /// disk read.
    package var defersWorkspaceLayoutInitialization = false

    public func initializeSharedTerminalLayoutsIfNeeded() {
        guard !defersWorkspaceLayoutInitialization else { return }
        let windowsBySession = layoutWindowsBySession
        let liveSessionNames = Set(windowsBySession.keys)
        sharedLayoutsAwaitingFolder.formIntersection(liveSessionNames)
        sharedTerminalLayoutFolders = sharedTerminalLayoutFolders.filter { liveSessionNames.contains($0.key) }

        let staleTaskSessionNames = sharedTerminalLayoutInitializationTasks.keys.filter {
            !liveSessionNames.contains($0)
        }
        for sessionName in staleTaskSessionNames {
            sharedTerminalLayoutInitializationTasks.removeValue(forKey: sessionName)?.cancel()
        }

        for (sessionName, windows) in windowsBySession {
            guard
                sharedTerminalLayouts[sessionName] == nil || sharedLayoutsAwaitingFolder.contains(sessionName),
                sharedTerminalLayoutInitializationTasks[sessionName] == nil
            else { continue }

            guard let folder = layoutFolder(in: windows) else {
                guard sharedTerminalLayouts[sessionName] == nil else { continue }
                // tmux normally supplies a current path. If it temporarily
                // cannot, there is no persistence key to read, but the Host can
                // still remove ambiguity by publishing an explicit unsplit
                // layout for the live windows.
                if
                    let request = SharedTerminalLayoutMapper.sharedTerminalLayoutRequest(
                        from: nil,
                        sessionName: sessionName,
                        windows: terminalWindows(from: windows)
                    ),
                    setSharedTerminalLayout(
                        sessionName: request.sessionName,
                        leftWindowId: request.leftWindowId,
                        rightWindowIds: request.rightWindowIds,
                        selectedRightWindowId: request.selectedRightWindowId,
                        splitRatio: request.splitRatio
                    ) {
                    sharedLayoutsAwaitingFolder.insert(sessionName)
                    Task { await onSharedTerminalLayoutInitialized?() }
                }
                continue
            }

            let key = SavedFolderRecord.Key(host: SavedFolderRecord.localHost, folder: folder)
            sharedTerminalLayoutInitializationTasks[sessionName] = Task { [weak self] in
                guard let self else { return }
                let savedLayout = await layoutStore.record(key)?.layout
                guard !Task.isCancelled else { return }

                // Re-resolve from the current pane snapshot after the await. A
                // session can disappear, be renamed, or gain/lose windows while
                // the layout store is loading.
                let currentWindows = layoutWindows(forSession: sessionName)
                sharedTerminalLayoutInitializationTasks.removeValue(forKey: sessionName)
                guard
                    !currentWindows.isEmpty,
                    sharedTerminalLayouts[sessionName] == nil || sharedLayoutsAwaitingFolder.contains(sessionName)
                else { return }
                guard layoutFolder(in: currentWindows) == folder else {
                    initializeSharedTerminalLayoutsIfNeeded()
                    return
                }

                let request = SharedTerminalLayoutMapper.sharedTerminalLayoutRequest(
                    from: savedLayout,
                    sessionName: sessionName,
                    windows: terminalWindows(from: currentWindows)
                )
                guard let request else { return }
                let changed = setSharedTerminalLayout(
                    sessionName: request.sessionName,
                    leftWindowId: request.leftWindowId,
                    rightWindowIds: request.rightWindowIds,
                    selectedRightWindowId: request.selectedRightWindowId,
                    splitRatio: request.splitRatio
                )
                sharedTerminalLayoutFolders[sessionName] = folder
                if changed {
                    await onSharedTerminalLayoutInitialized?()
                }
            }
        }
    }

    package func layoutWindows(forSession sessionName: String) -> [LocalTmuxWindow] {
        layoutWindowsBySession[sessionName] ?? []
    }

    package func sharedTerminalLayoutsForViewers() -> [String: SharedTerminalLayout] {
        Dictionary(uniqueKeysWithValues: sharedTerminalLayouts.keys.compactMap { session in
            sharedTerminalLayoutForViewer(sessionName: session).map { (session, $0) }
        })
    }

    package func sharedTerminalLayoutForViewer(sessionName: String) -> SharedTerminalLayout? {
        guard let layout = sharedTerminalLayouts[sessionName] else { return nil }
        var seen: Set<String> = []
        let members = layoutWindows(forSession: sessionName).map(\.stableId).filter { seen.insert($0).inserted }
        return SharedTerminalLayout(
            leftWindowId: layout.leftWindowId, rightWindowIds: layout.rightWindowIds,
            selectedRightWindowId: layout.selectedRightWindowId, splitRatio: layout.splitRatio,
            revision: layout.revision, sessionWindowIds: members
        )
    }

    package func layoutFolder(forSession sessionName: String) -> String? {
        layoutFolder(in: layoutWindows(forSession: sessionName))
    }

    private func terminalWindows(from windows: [LocalTmuxWindow]) -> [SharedTerminalLayoutMapper.TerminalWindow] {
        windows.map {
            SharedTerminalLayoutMapper.TerminalWindow(
                index: $0.windowIndex,
                stableId: $0.stableId,
                isActive: $0.isWindowActive
            )
        }
    }

    private func layoutFolder(in windows: [LocalTmuxWindow]) -> String? {
        guard
            let active = windows.first(where: \.isWindowActive) ?? windows.first,
            let pane = active.activePane
        else { return nil }
        return LayoutFolderKey.canonicalize(
            paneStates[pane.paneId]?.agentSession?.detectedProjectPath ?? pane.currentPath
        )
    }

    // MARK: - Periodic Session Validation

    /// Starts a background task that periodically validates sessions against actual tmux panes.
    /// Sessions for panes that no longer exist are automatically removed.
    public func startPeriodicSessionValidation() {
        // Cancel any existing task
        sessionValidationTask?.cancel()

        sessionValidationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(self?.validationInterval ?? 5))

                guard !Task.isCancelled, let self else { break }

                // Refresh panes and update state. Right-click context menus
                // host their own NSMenu (see StableContextMenu) so SwiftUI
                // reconciliation from this refresh no longer dismisses an
                // open popup mid-hover.
                let panes = await self.tmuxService.refreshPanes()
                self.updatePaneStates(from: panes, observedAt: self.tmuxService.lastRefreshStartedAt)
                await self.refreshGitBranches()
            }
        }
    }

    /// Stops the periodic session validation task.
    public func stopPeriodicSessionValidation() {
        sessionValidationTask?.cancel()
        sessionValidationTask = nil
    }

    /// Periodically reconciles pane classifications against running agent
    /// processes. The provider is evaluated on every pass so enabling or
    /// disabling a plugin does not leave a stale process-name snapshot.
    public func startPeriodicAgentReconciliation(
        processNamesProvider: @escaping @MainActor @Sendable () -> [String: [String]]
    ) {
        agentReconciliationTask?.cancel()

        agentReconciliationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.agentReconciliationInterval)

                guard !Task.isCancelled, let self else { break }
                await self.refreshDetectedAgentSessions(processNamesByPlugin: processNamesProvider())
                let questionsChanged = await self.reconcileResolvedQuestions()
                if await self.reconcileAbortedOrFailedTurns() || questionsChanged {
                    await self.onAgentProcessReconciliationChanged?()
                }
                await self.onPeriodicAgentReconciliationTick?()
            }
        }
    }

    /// Stops the periodic agent process reconciliation task.
    public func stopPeriodicAgentReconciliation() {
        agentReconciliationTask?.cancel()
        agentReconciliationTask = nil
    }

    package func hasDetectedAgentProcess(inPane paneID: String) -> Bool {
        lastDetectedAgentProcesses[paneID] != nil
    }

    package func currentAgentBinding(forPane paneID: String) -> AgentProcessBinding? {
        guard
            let pane = paneStates[paneID], let workspace = pane.workspaceIdentity,
            let detected = lastDetectedAgentProcesses[paneID],
            let binding = AgentProcessBinding(paneID: paneID, workspacePane: workspace, detected: detected, runtimeID: agentIdentities.runtimeID),
            pane.agentSession?.pluginID == binding.pluginID,
            pane.agentSession?.processRuntimeID == binding.runtimeID else { return nil }
        return binding
    }

    /// Recovery completes only after the current native identity has been saved.
    package func registeredAgentSource(forPane paneID: String) async -> AgentForkSource? {
        guard
            let pane = paneStates[paneID], let detected = lastDetectedAgentProcesses[paneID],
            let identity = await agentIdentities.currentIdentity(in: pane, detected: detected),
            currentAgentBinding(forPane: paneID)?.matches(identity) == true,
            paneStates[paneID].flatMap(AgentForkSource.init(pane:)) == identity.source else { return nil }
        return identity.source
    }

    /// A previously verified observation may prove its own exit after the PID is gone.
    package func recordedAgentBinding(forPane paneID: String) -> AgentProcessBinding? {
        guard
            let pane = paneStates[paneID], let workspace = pane.workspaceIdentity,
            let runtime = pane.agentSession?.processRuntimeID,
            let detected = lastDetectedAgentProcesses[paneID], detected.pluginID == pane.agentSession?.pluginID else { return nil }
        return AgentProcessBinding(paneID: paneID, workspacePane: workspace, detected: detected, runtimeID: { _ in runtime })
    }

    package func rejectsConversationReplay(_ event: PluginEvent, peer: PluginIngressPeer) -> Bool {
        guard
            let paneID = event.tmuxPane, let binding = currentAgentBinding(forPane: paneID),
            binding.pluginID == event.pluginID, let pid = Int32(binding.processID),
            peer.contains(processID: pid, runtimeID: binding.runtimeID),
            var evidence = conversationEvidence[paneID], evidence.runtimeID == binding.runtimeID else { return false }
        return !evidence.accept(event, nativeConversationID: nil, source: peer.processes.first)
    }

    /// Called on the main actor with no suspension between revalidation and mutation.
    package func acceptCurrentEvent(
        _ event: PluginEvent,
        binding: AgentProcessBinding,
        peer: PluginIngressPeer,
        nativeConversationID: String?,
        recordSequence: Bool = true
    ) -> AgentEventContext? {
        guard
            nativeConversationID == nil || nativeConversationID == event.sessionID,
            let current = currentAgentBinding(forPane: binding.paneID),
            current.pluginID == event.pluginID, current.runtimeID == binding.runtimeID,
            current.workspacePane.isSamePane(as: binding.workspacePane),
            let pid = Int32(current.processID), peer.contains(processID: pid, runtimeID: current.runtimeID),
            let pane = paneStates[binding.paneID] else { return nil }
        let isObservedNativeState = peer.processes.first?.processID == pid && event.nativeStateRevision != nil
        if isObservedNativeState, event.state == .idle {
            switch pane.agentSession?.state {
            case .doneWorking,
                 .idle,
                 nil:
                return nil
            case .working,
                 .awaitingPermission,
                 .awaitingReplies,
                 .awaitingPlanApproval:
                break
            }
        }
        if var evidence = conversationEvidence[binding.paneID], evidence.runtimeID == binding.runtimeID {
            if
                isObservedNativeState,
                event.state == .working || event.state == .idle,
                let revision = event.nativeStateRevision, evidence.conversationID == event.sessionID,
                !evidence.acceptsNativeStateObservation(revision) {
                return nil
            }
            guard evidence.accept(event, nativeConversationID: nativeConversationID, source: peer.processes.first, recordSequence: recordSequence) else { return nil }
            conversationEvidence[binding.paneID] = evidence
        } else {
            let previous = pane.claudeSessionID
            if
                let previous, previous != event.sessionID, nativeConversationID == nil,
                event.conversationStarted != true, event.workflow?.kind != .submitted {
                return nil
            }
            conversationEvidence[binding.paneID] = .init(
                runtimeID: binding.runtimeID,
                conversationID: event.sessionID,
                latestSource: peer.processes.first,
                latestSequence: recordSequence ? event.sourceSequence : nil
            )
        }
        if CodexProcessSessionReader.supports(pluginID: event.pluginID), let workflow = event.workflow, workflow.kind == .submitted {
            conversationEvidence[binding.paneID]?.submittedTurnID = UUID(uuidString: workflow.nativeTurnID)
        }
        if pane.claudeSessionID != event.sessionID {
            replaceAgentConversation(event.sessionID, binding: current)
        }
        if case .doneWorking = event.state, let revision = event.nativeStateRevision {
            conversationEvidence[binding.paneID]?.completedNativeState(revision)
        }
        let completion: PluginWorkflowTurn?
        if case .doneWorking = event.state {
            if let failed = event.workflow, failed.kind == .failed {
                completion = .init(nativeTurnID: failed.nativeTurnID, transcriptPath: failed.transcriptPath)
            } else {
                completion = event.completionTurn
            }
        } else {
            completion = nil
        }
        return AgentEventContext(binding: current, conversationID: event.sessionID, completionTurn: completion)
    }

    /// Adopt a new conversation only while the pane still matches the verified read.
    package func refreshVerifiedConversation(_ sessionID: String, replacing previous: AgentSessionIdentity, processNamesByPlugin: [String: [String]]) async {
        let paneID = previous.source.paneID
        guard
            !Task.isCancelled, sessionID != previous.source.sessionID, UUID(uuidString: sessionID) != nil,
            let binding = currentAgentBinding(forPane: paneID), binding.matches(previous),
            paneStates[paneID].flatMap(AgentForkSource.init(pane:)) == previous.source else { return }
        var evidence = conversationEvidence[paneID] ?? .init(runtimeID: binding.runtimeID, conversationID: previous.source.sessionID)
        if evidence.runtimeID != binding.runtimeID || evidence.conversationID != previous.source.sessionID {
            evidence = .init(runtimeID: binding.runtimeID, conversationID: previous.source.sessionID)
        }
        evidence.switchConversation(to: sessionID)
        conversationEvidence[paneID] = evidence
        replaceAgentConversation(sessionID, binding: binding, projectPath: paneStates[paneID]?.agentSession?.detectedProjectPath)
        await rememberAgentSessionIdentity(forPane: paneID, processNamesByPlugin: processNamesByPlugin)
        await onAgentProcessReconciliationChanged?()
    }

    private func replaceAgentConversation(_ sessionID: String, binding: AgentProcessBinding, projectPath: String? = nil) {
        let paneID = binding.paneID
        // First native-ID discovery and /new keep this running Agent's manual choice.
        let yoloMode = isYoloModeEnabled(for: paneID)
        approvalRecovery.retireOtherConversations(binding: binding, keeping: sessionID)
        _ = clearAgentSessionState(forPane: paneID, retiringProcess: false)
        invalidateSavedConversation(forPane: paneID)
        updateSession(paneId: paneID) { session in
            session.pluginID = binding.pluginID
            session.processRuntimeID = binding.runtimeID
            session.detectedProjectPath = projectPath
        }
        paneStates[paneID]?.yoloMode = yoloMode
        approvalRecovery.saveYolo(yoloMode, binding: binding)
        paneStates[paneID]?.claudeSessionID = sessionID
    }

    @discardableResult
    package func reconcileResolvedQuestions(forPane paneID: String? = nil) async -> Bool {
        @Dependency(CodexTurnStateClient.self) var turns
        var changed = false
        for (id, pane) in paneStates where paneID == nil || paneID == id {
            guard
                !Task.isCancelled, let pending = pane.agentSession?.pendingQuestionIDs, !pending.isEmpty,
                let binding = currentAgentBinding(forPane: id), CodexProcessSessionReader.supports(pluginID: binding.pluginID),
                let conversation = pane.claudeSessionID else { continue }
            let context = AgentEventContext(binding: binding, conversationID: conversation)
            let resolved = await turns.resolvedQuestionIDs(binding.processID, binding.runtimeID, conversation, pending)
            guard !Task.isCancelled, context.matches(paneStates[id], runtimeID: agentIdentities.runtimeID) else { continue }
            var resolvedAnyOnPane = false
            for question in resolved where paneStates[id]?.agentSession?.pendingQuestionIDs?.contains(question) == true {
                paneStates[id]?.agentSession?.resolveQuestion(question)
                changed = true
                resolvedAnyOnPane = true
            }
            if
                resolvedAnyOnPane,
                paneStates[id]?.agentSession?.hasPendingQuestions != true,
                paneStates[id]?.agentSession?.state.openForm == nil {
                await onQuestionsResolved?(id)
            }
        }
        return changed
    }

    package func reconcileAbortedOrFailedTurns(forPane requestedPaneID: String? = nil) async -> Bool {
        var changed = false
        for paneID in conversationEvidence.keys where requestedPaneID == nil || requestedPaneID == paneID {
            if await reconcileFinishedTurn(forPane: paneID) {
                changed = true
            }
        }
        return changed
    }

    /// A missing Stop can also leave a workflow's completed turn marked Working.
    /// This only corrects readiness. The result still needs separate verification.
    package func reconcileFinishedTurn(forPane paneID: String, workflowTurn: UUID? = nil) async -> Bool {
        @Dependency(CodexTurnStateClient.self) var turns
        guard
            !Task.isCancelled, paneStates[paneID]?.agentSession?.state == .working,
            let evidence = conversationEvidence[paneID], let turnID = evidence.submittedTurnID,
            workflowTurn == nil || workflowTurn == turnID,
            let binding = currentAgentBinding(forPane: paneID), CodexProcessSessionReader.supports(pluginID: binding.pluginID),
            binding.runtimeID == evidence.runtimeID else { return false }
        let context = AgentEventContext(binding: binding, conversationID: evidence.conversationID)
        let check = workflowTurn == nil ? turns.wasAbortedOrFailed : turns.turnEnded
        guard
            context.matches(paneStates[paneID], runtimeID: agentIdentities.runtimeID),
            await check(binding.processID, binding.runtimeID, context.conversationID, turnID),
            !Task.isCancelled, conversationEvidence[paneID]?.submittedTurnID == turnID,
            context.matches(paneStates[paneID], runtimeID: agentIdentities.runtimeID),
            paneStates[paneID]?.agentSession?.state == .working else { return false }
        applyState(pluginID: binding.pluginID, sessionID: context.conversationID, state: .idle, tmuxPane: paneID, projectPath: nil)
        return true
    }

    @discardableResult
    package func refreshDetectedAgentSessions(
        processNamesByPlugin: [String: [String]],
        refreshSnapshot: Bool = false,
        verifyingConversationForProcessID: String? = nil
    ) async -> [String: TmuxService.DetectedAgentPane]? {
        guard
            let scan = await tmuxService.detectAgentProcessScanIfAvailable(
                processNamesByPlugin: processNamesByPlugin, refreshSnapshot: refreshSnapshot
            ), !Task.isCancelled else { return nil }
        let panes = scan.detected
        let matchedPanes = panes.filter { paneId, info in
            info.matchesWorkspaceServer(paneStates[paneId]?.workspaceIdentity)
        }
        let changed = reconcileDetectedAgentSessions(
            panes,
            paneLiveness: scan.paneLiveness,
            capturedAt: scan.capturedAt
        )
        let restored = await restoreNativeAgentIdentities(from: matchedPanes, processNamesByPlugin: processNamesByPlugin, verifyingConversationForProcessID: verifyingConversationForProcessID)
        let targetsChanged = refreshAgentControlTargets()
        if changed || restored || targetsChanged {
            await onAgentProcessReconciliationChanged?()
        }
        return Task.isCancelled ? nil : matchedPanes
    }

    /// Probes the live rollout writer once for a non-native Codex/Traex pane
    /// whose current `(runtimeID, claudeSessionID)` does not yet have a matching
    /// verified writer (or when an explicit verification was requested).
    private func verifyNonNativeControlWriterIfNeeded(
        paneID: String,
        info: TmuxService.DetectedAgentPane,
        verifyingConversationForProcessID: String?,
        probedInThisRefresh: inout Set<String>
    ) async {
        guard !probedInThisRefresh.contains(paneID) else { return }
        guard CodexProcessSessionReader.supports(pluginID: info.pluginID) else { return }
        guard
            info.processIDs.count == 1,
            let pidString = info.processIDs.first,
            let pid = Int32(pidString),
            let runtime = agentIdentities.runtimeID(pidString) else {
            clearVerifiedWriter(forPane: paneID)
            return
        }
        if nativeControlIdentityLookup?(info.pluginID, paneID, pid, runtime) != nil {
            return
        }
        guard
            let cachedSessionID = paneStates[paneID]?.claudeSessionID,
            AgentControlConversationValidation.isVerifiedConversationID(cachedSessionID, pluginID: info.pluginID, paneID: paneID) else {
            return
        }
        let explicitlyRequested = verifyingConversationForProcessID == pidString
        if !explicitlyRequested, verifiedWriterSessionID(forPane: paneID, runtimeID: runtime) == cachedSessionID {
            return
        }
        probedInThisRefresh.insert(paneID)
        let writerID = await agentIdentities.codexSessionID(pidString, runtime)
        guard
            !Task.isCancelled,
            lastDetectedAgentProcesses[paneID]?.pluginID == info.pluginID,
            lastDetectedAgentProcesses[paneID]?.processIDs == info.processIDs,
            agentIdentities.runtimeID(pidString) == runtime else {
            clearVerifiedWriter(forPane: paneID)
            return
        }
        if
            let writerID,
            AgentControlConversationValidation.isVerifiedConversationID(writerID, pluginID: info.pluginID, paneID: paneID) {
            recordVerifiedWriter(paneID: paneID, runtimeID: runtime, sessionID: writerID)
        } else {
            clearVerifiedWriter(forPane: paneID)
        }
    }

    /// Recomputes `PaneState.agentControlTarget` for every pane from live native
    /// control bindings or verified session identity. Never touches `claudeSessionID`.
    @discardableResult
    package func refreshAgentControlTargets() -> Bool {
        var updated = paneStates
        var changed = false
        for paneID in paneStates.keys {
            let desired = computeAgentControlTarget(forPane: paneID)
            if updated[paneID]?.agentControlTarget != desired {
                updated[paneID]?.agentControlTarget = desired
                changed = true
            }
        }
        if changed {
            paneStates = updated
        }
        return changed
    }

    package func liveAgentControlTarget(forPane paneID: String) -> AgentSessionControlTarget? {
        computeAgentControlTarget(forPane: paneID)
    }

    private func computeAgentControlTarget(forPane paneID: String) -> AgentSessionControlTarget? {
        guard
            let pane = paneStates[paneID],
            let session = pane.agentSession,
            let workspace = pane.workspaceIdentity,
            let binding = currentAgentBinding(forPane: paneID),
            binding.pluginID == session.pluginID,
            binding.workspacePane.isSamePane(as: workspace),
            !binding.runtimeID.isEmpty,
            let pid = Int32(binding.processID) else {
            return nil
        }
        if let native = nativeControlIdentityLookup?(session.pluginID, paneID, pid, binding.runtimeID) {
            switch native.state {
            case let .verified(conversationID):
                if
                    let claudeID = pane.claudeSessionID,
                    AgentControlConversationValidation.isVerifiedConversationID(claudeID, pluginID: session.pluginID, paneID: paneID),
                    claudeID != conversationID {
                    return nil
                }
                return AgentSessionControlTarget(
                    workspacePane: workspace,
                    pluginID: session.pluginID,
                    runtimeID: binding.runtimeID,
                    conversationID: conversationID
                )
            case .initialUnbound,
                 .switching,
                 .unknown:
                return nil
            }
        }
        guard
            let conversationID = pane.claudeSessionID,
            AgentControlConversationValidation.isVerifiedConversationID(conversationID, pluginID: session.pluginID, paneID: paneID) else {
            return nil
        }
        if CodexProcessSessionReader.supports(pluginID: session.pluginID) {
            guard verifiedWriterSessionID(forPane: paneID, runtimeID: binding.runtimeID) == conversationID else {
                return nil
            }
        }
        return AgentSessionControlTarget(
            workspacePane: workspace,
            pluginID: session.pluginID,
            runtimeID: binding.runtimeID,
            conversationID: conversationID
        )
    }

    @discardableResult
    package func invalidateSavedConversation(forPane paneID: String, unlessCurrent: Bool = false) -> Task<Void, Never>? {
        guard let identity = paneStates[paneID]?.workspaceIdentity else { return nil }
        if !unlessCurrent {
            rememberedAgentIdentities.removeValue(forKey: paneID)
        }
        let previous = identityWrites[paneID]?.task
        if !unlessCurrent {
            previous?.cancel()
        }
        let id = UUID()
        let task = Task { [weak self, agentIdentities] in
            defer {
                if self?.identityWrites[paneID]?.id == id {
                    self?.identityWrites[paneID]?.task = nil
                }
            }
            // Finish any already-enqueued save before invalidating its record.
            await previous?.value
            // An older recovery snapshot must not revoke a newer verified hook.
            if
                unlessCurrent, let self, let pane = paneStates[paneID],
                let detected = lastDetectedAgentProcesses[paneID],
                let current = await agentIdentities.currentIdentity(in: pane, detected: detected),
                paneStates[paneID].flatMap(AgentForkSource.init(pane:)) == current.source,
                lastDetectedAgentProcesses[paneID]?.pluginID == detected.pluginID,
                lastDetectedAgentProcesses[paneID]?.processIDs == detected.processIDs,
                agentIdentities.runtimeID(current.processID) == current.runtimeID {
                return
            }
            self?.rememberedAgentIdentities.removeValue(forKey: paneID)
            await agentIdentities.invalidate(identity.paneID)
        }
        identityWrites[paneID] = (id, nil, task)
        return task
    }

    package func rememberAgentSessionIdentity(
        forPane paneID: String,
        processNamesByPlugin: [String: [String]],
        recoveredIdentity: AgentSessionIdentity? = nil
    ) async {
        guard
            let pane = paneStates[paneID], let source = AgentForkSource(pane: pane),
            recoveredIdentity == nil || recoveredIdentity?.source == source,
            let names = processNamesByPlugin[source.pluginID], !names.isEmpty,
            let expectedRuntime = pane.agentSession?.processRuntimeID
        else { return }
        if let pending = identityWrites[paneID], pending.source == source, let task = pending.task {
            await task.value
        }
        if
            let remembered = rememberedAgentIdentities[paneID], remembered.source == source,
            agentIdentities.runtimeID(remembered.processID) == remembered.runtimeID {
            return
        }
        let previous = identityWrites[paneID]?.task
        let id = UUID()
        let task = Task { [weak self] in
            // A late write for an old conversation must never replace its successor.
            await previous?.value
            guard
                !Task.isCancelled, let self,
                paneStates[paneID].flatMap(AgentForkSource.init(pane:)) == source,
                let detected = await tmuxService.detectAgentPanesIfAvailable(
                    processNamesByPlugin: [source.pluginID: names], refreshSnapshot: true
                )?[paneID],
                detected.processIDs.count == 1, let pid = detected.processIDs.first,
                let runtime = agentIdentities.runtimeID(pid), runtime == expectedRuntime,
                recoveredIdentity == nil || (recoveredIdentity?.processID == pid && recoveredIdentity?.runtimeID == runtime),
                !Task.isCancelled,
                paneStates[paneID].flatMap(AgentForkSource.init(pane:)) == source,
                paneStates[paneID]?.agentSession?.processRuntimeID == expectedRuntime
            else { return }
            let identity = AgentSessionIdentity(source: source, processID: pid, runtimeID: runtime)
            if
                await agentIdentities.save(identity),
                paneStates[paneID].flatMap(AgentForkSource.init(pane:)) == source {
                rememberedAgentIdentities[paneID] = identity
            }
        }
        identityWrites[paneID] = (id, source, task)
        await task.value
        if identityWrites[paneID]?.id == id {
            identityWrites[paneID] = (id, nil, nil)
        }
    }

    private func restoreNativeAgentIdentities(
        from detected: [String: TmuxService.DetectedAgentPane],
        processNamesByPlugin: [String: [String]],
        verifyingConversationForProcessID: String?
    ) async -> Bool {
        var changed = false
        var probedInThisRefresh: Set<String> = []
        for (paneID, info) in detected {
            // Resource authorization only needs the calling process's pane;
            // avoid probing unrelated Antigravity/Codex panes on its critical path.
            if let targetProcessID = verifyingConversationForProcessID, info.processIDs != [targetProcessID] {
                continue
            }
            // Read after pending writes. Keep the last write ID even after it
            // finishes so an earlier read cannot restore an obsolete record.
            let write = identityWrites[paneID]
            if let task = write?.task {
                await task.value
                guard identityWrites[paneID]?.id == write?.id else { continue }
            }
            let sessionBeforeLoad = paneStates[paneID]?.claudeSessionID
            let identity = await agentIdentities.load(paneID)
            guard !Task.isCancelled, identityWrites[paneID]?.id == write?.id else { continue }
            if !processDetectedPaneIds.contains(paneID) {
                if
                    !Task.isCancelled, let pane = paneStates[paneID],
                    let source = AgentForkSource(pane: pane), source.pluginID == info.pluginID,
                    info.processIDs.count == 1, let pid = info.processIDs.first,
                    let runtime = agentIdentities.runtimeID(pid), pane.agentSession?.processRuntimeID == runtime {
                    let current = identity?.current(in: pane, detected: info, runtimeID: runtime)
                    if let current, current.source == identity?.source {
                        await verifyNonNativeControlWriterIfNeeded(paneID: paneID, info: info, verifyingConversationForProcessID: verifyingConversationForProcessID, probedInThisRefresh: &probedInThisRefresh)
                        continue
                    }
                    // Retry missing writes from authenticated hook state. Codex also
                    // proves that /new has not since changed its active writer.
                    if current == nil, info.pluginID == "codex" {
                        probedInThisRefresh.insert(paneID)
                        let owns = await agentIdentities.codexOwnsSession(pid, runtime, source.sessionID)
                        guard !Task.isCancelled else { continue }
                        if !owns {
                            clearVerifiedWriter(forPane: paneID)
                            continue
                        }
                        recordVerifiedWriter(paneID: paneID, runtimeID: runtime, sessionID: source.sessionID)
                    }
                    guard
                        !Task.isCancelled, !processDetectedPaneIds.contains(paneID),
                        paneStates[paneID].flatMap(AgentForkSource.init(pane:)) == source,
                        paneStates[paneID]?.agentSession?.processRuntimeID == runtime,
                        agentIdentities.runtimeID(pid) == runtime
                    else { continue }
                    rememberedAgentIdentities.removeValue(forKey: paneID)
                    await rememberAgentSessionIdentity(
                        forPane: paneID, processNamesByPlugin: processNamesByPlugin,
                        recoveredIdentity: .init(source: source, processID: pid, runtimeID: runtime)
                    )
                }
                await verifyNonNativeControlWriterIfNeeded(paneID: paneID, info: info, verifyingConversationForProcessID: verifyingConversationForProcessID, probedInThisRefresh: &probedInThisRefresh)
                continue
            }
            guard
                let pane = paneStates[paneID], pane.claudeSessionID == sessionBeforeLoad,
                lastDetectedAgentProcesses[paneID]?.pluginID == info.pluginID,
                lastDetectedAgentProcesses[paneID]?.processIDs == info.processIDs
            else { continue }
            // Resource authorization must refresh a process-detected conversation:
            // /new and /resume can change its writer without replacing the process.
            let verifiesWriter = info.pluginID == "antigravity" || (CodexProcessSessionReader.supports(pluginID: info.pluginID) && verifyingConversationForProcessID.map { info.processIDs == [$0] } == true)
            var verifiedSessionID: String?
            if verifiesWriter, info.processIDs.count == 1, let pid = info.processIDs.first, let runtime = agentIdentities.runtimeID(pid) {
                probedInThisRefresh.insert(paneID)
                verifiedSessionID = await agentIdentities.nativeSessionID(pluginID: info.pluginID, processID: pid, runtimeID: runtime)
                guard
                    !Task.isCancelled, processDetectedPaneIds.contains(paneID),
                    identityWrites[paneID]?.id == write?.id, paneStates[paneID]?.claudeSessionID == pane.claudeSessionID,
                    lastDetectedAgentProcesses[paneID]?.pluginID == info.pluginID,
                    lastDetectedAgentProcesses[paneID]?.processIDs == info.processIDs,
                    agentIdentities.runtimeID(pid) == runtime else { continue }
                if CodexProcessSessionReader.supports(pluginID: info.pluginID) {
                    if
                        let verifiedSessionID,
                        AgentControlConversationValidation.isVerifiedConversationID(verifiedSessionID, pluginID: info.pluginID, paneID: paneID) {
                        recordVerifiedWriter(paneID: paneID, runtimeID: runtime, sessionID: verifiedSessionID)
                    } else {
                        clearVerifiedWriter(forPane: paneID)
                    }
                }
            }
            if
                let identity, !verifiesWriter || verifiedSessionID == identity.source.sessionID,
                identity.matches(pane: pane, detected: info, runtimeID: agentIdentities.runtimeID(identity.processID)) {
                // Restore only the join key, never old working/approval/notification state.
                if pane.claudeSessionID != identity.source.sessionID {
                    paneStates[paneID]?.claudeSessionID = identity.source.sessionID
                    changed = true
                }
                if reconcileRecoveredApproval(forPane: paneID) {
                    changed = true
                }
                if
                    let current = paneStates[paneID].flatMap({ identity.current(in: $0, detected: info, runtimeID: agentIdentities.runtimeID(identity.processID)) }),
                    current.source != identity.source {
                    await rememberAgentSessionIdentity(forPane: paneID, processNamesByPlugin: processNamesByPlugin, recoveredIdentity: current)
                }
                // Cold-start recovery from persisted disk identity has not yet verified
                // the live rollout writer in this Host run. Probe once so matching
                // sessions publish `agentControlTarget` while steady refreshes stay 0-probe.
                await verifyNonNativeControlWriterIfNeeded(paneID: paneID, info: info, verifyingConversationForProcessID: verifyingConversationForProcessID, probedInThisRefresh: &probedInThisRefresh)
                continue
            }
            if pane.claudeSessionID != nil {
                paneStates[paneID]?.claudeSessionID = nil
                paneStates[paneID]?.telemetry = nil
                rememberedAgentIdentities.removeValue(forKey: paneID)
                clearVerifiedWriter(forPane: paneID)
                changed = true
            }
            if verifiesWriter, verifiedSessionID == nil {
                continue
            }
            guard
                AgentSessionIdentityClient.supportsNativeDiscovery(pluginID: info.pluginID), info.processIDs.count == 1, let pid = info.processIDs.first,
                let runtime = agentIdentities.runtimeID(pid) else { continue }
            probedInThisRefresh.insert(paneID)
            let rawSessionID = verifiesWriter ? verifiedSessionID : await agentIdentities.nativeSessionID(pluginID: info.pluginID, processID: pid, runtimeID: runtime)
            guard
                !Task.isCancelled, processDetectedPaneIds.contains(paneID),
                identityWrites[paneID]?.id == write?.id,
                lastDetectedAgentProcesses[paneID]?.pluginID == info.pluginID,
                lastDetectedAgentProcesses[paneID]?.processIDs == info.processIDs,
                agentIdentities.runtimeID(pid) == runtime,
                var current = paneStates[paneID], current.claudeSessionID == nil,
                current.sessionName == pane.sessionName, current.stableWindowId == pane.stableWindowId,
                current.workspaceIdentity == pane.workspaceIdentity
            else { continue }
            guard let sessionID = rawSessionID else {
                if CodexProcessSessionReader.supports(pluginID: info.pluginID) {
                    clearVerifiedWriter(forPane: paneID)
                }
                continue
            }
            current.claudeSessionID = sessionID
            guard let source = AgentForkSource(pane: current) else {
                if CodexProcessSessionReader.supports(pluginID: info.pluginID) {
                    clearVerifiedWriter(forPane: paneID)
                }
                continue
            }
            paneStates[paneID]?.claudeSessionID = sessionID
            if CodexProcessSessionReader.supports(pluginID: info.pluginID) {
                recordVerifiedWriter(paneID: paneID, runtimeID: runtime, sessionID: sessionID)
            }
            changed = true
            _ = reconcileRecoveredApproval(forPane: paneID)
            await rememberAgentSessionIdentity(
                forPane: paneID, processNamesByPlugin: processNamesByPlugin,
                recoveredIdentity: .init(source: source, processID: pid, runtimeID: runtime)
            )
        }
        return changed
    }

    // MARK: - Session Management

    /// Updates the agent session for the given pane ID, creating pane state if needed.
    /// Encapsulates the copy-mutate-reassign pattern for struct values in dictionaries.
    /// - Parameters:
    ///   - paneId: The tmux pane ID
    ///   - update: A closure that mutates the session
    private func updateSession(paneId: String, _ update: (inout AgentSession) -> Void) {
        let previousPluginID = paneStates[paneId]?.agentSession?.pluginID
        var session = paneStates[paneId]?.agentSession ?? AgentSession(paneId: paneId)
        update(&session)
        var state = paneStates[paneId] ?? PaneState(paneId: paneId)
        state.agentSession = session
        if previousPluginID != session.pluginID {
            state.yoloMode = settings.yoloModeDefaultPluginIDs.contains(session.pluginID)
        }
        paneStates[paneId] = state
    }

    private static func uniqueValue<T: Hashable>(_ values: [T]) -> T? {
        let unique = Set(values)
        return unique.count == 1 ? unique.first : nil
    }

    /// Reconciles process-detected agent panes without overriding plugin-owned
    /// sessions. New detections fill hook gaps; vanished processes only clear
    /// sessions that a previous process scan created.
    /// - Parameter panes: Mapping of pane ID to the detected plugin id and cwd.
    /// - Returns: whether any pane's terminal/agent classification or detected
    ///   metadata changed.
    @discardableResult
    public func reconcileDetectedAgentSessions(
        _ panes: [String: TmuxService.DetectedAgentPane],
        paneLiveness: [String: TmuxService.PaneProcessLiveness]? = nil,
        capturedAt: ContinuousClock.Instant? = nil
    ) -> Bool {
        batchingDerivedSync {
            let scanServerID = Self.uniqueValue(
                (panes.values.compactMap(\.serverID) + (paneLiveness?.values.compactMap(\.serverID) ?? []))
                    .filter { !$0.isEmpty }
            )
            let scanServerProcessID = Self.uniqueValue(
                panes.values.compactMap(\.serverProcessID) + (paneLiveness?.values.compactMap(\.serverProcessID) ?? [])
            )

            @MainActor
            func serverMatches(paneId: String) -> Bool {
                guard let workspace = paneStates[paneId]?.workspaceIdentity else { return true }
                let detectedServerID = panes[paneId]?.serverID ?? paneLiveness?[paneId]?.serverID ?? scanServerID
                let detectedServerProcessID = panes[paneId]?.serverProcessID ?? paneLiveness?[paneId]?.serverProcessID ?? scanServerProcessID
                return TmuxService.matchesWorkspaceServer(
                    workspace,
                    serverID: detectedServerID,
                    serverProcessID: detectedServerProcessID
                )
            }

            let matchedPanes = panes.filter { serverMatches(paneId: $0.key) }
            let detectedPaneIds = Set(matchedPanes.keys)
            var changed = false

            for (paneId, processIDs) in suppressedAgentProcessIDs where serverMatches(paneId: paneId) {
                let remaining = processIDs.intersection(matchedPanes[paneId]?.processIDs ?? [])
                suppressedAgentProcessIDs[paneId] = remaining.isEmpty ? nil : remaining
            }
            let previousProcesses = lastDetectedAgentProcesses
            var updatedLastDetected = matchedPanes
            for (paneId, previous) in previousProcesses where !serverMatches(paneId: paneId) {
                updatedLastDetected[paneId] = previous
            }
            lastDetectedAgentProcesses = updatedLastDetected

            // Clear only sessions created by this fallback. A transient `ps` miss
            // must never erase a plugin-owned working/waiting state.
            for paneId in processDetectedPaneIds.subtracting(detectedPaneIds) where serverMatches(paneId: paneId) {
                processDetectedPaneIds.remove(paneId)
                changed = clearAgentSessionState(forPane: paneId) || changed
            }

            for (paneId, info) in matchedPanes {
                guard
                    paneStates[paneId] != nil,
                    !info.processIDs.isSubset(of: suppressedAgentProcessIDs[paneId] ?? [])
                else { continue }

                let runtime = info.processIDs.count == 1 ? info.processIDs.first.flatMap(agentIdentities.runtimeID) : nil
                if let runtime, let previous = paneStates[paneId]?.agentSession {
                    let replaced = previous.pluginID != info.pluginID
                        || previous.processRuntimeID.map { $0 != runtime } == true
                        || (previousProcesses[paneId].map {
                            $0.pluginID == previous.pluginID && $0.processIDs != info.processIDs
                        } ?? false)
                    if replaced {
                        // A verified successor supersedes hook ownership too. Do not
                        // combine its runtime with the old conversation or approval.
                        changed = clearAgentSessionState(forPane: paneId) || changed
                        invalidateSavedConversation(forPane: paneId)
                        processDetectedPaneIds.remove(paneId)
                    }
                }
                // A cached PID can outlive its process. Keep the last verified owner
                // until a successor is verified or SessionEnd clears the session.
                if let runtime, paneStates[paneId]?.agentSession?.processRuntimeID != runtime {
                    paneStates[paneId]?.agentSession?.processRuntimeID = runtime
                    changed = true
                }

                if processDetectedPaneIds.contains(paneId) {
                    guard var session = paneStates[paneId]?.agentSession else {
                        processDetectedPaneIds.remove(paneId)
                        continue
                    }
                    if previousProcesses[paneId]?.processIDs != info.processIDs || session.pluginID != info.pluginID {
                        paneStates[paneId]?.claudeSessionID = nil
                        paneStates[paneId]?.telemetry = nil
                        rememberedAgentIdentities.removeValue(forKey: paneId)
                        changed = true
                    }
                    guard
                        session.pluginID != info.pluginID
                        || session.detectedProjectPath != info.path
                    else { continue }
                    session.pluginID = info.pluginID
                    session.detectedProjectPath = info.path
                    updateSession(paneId: paneId) { $0 = session }
                    changed = true
                } else if paneStates[paneId]?.agentSession == nil {
                    updateSession(paneId: paneId) { session in
                        session.detectedProjectPath = info.path
                        session.pluginID = info.pluginID
                        session.processRuntimeID = runtime
                    }
                    processDetectedPaneIds.insert(paneId)
                    changed = true
                } else if
                    let session = paneStates[paneId]?.agentSession,
                    session.pluginID == info.pluginID,
                    info.processIDs.count == 1,
                    let pid = info.processIDs.first,
                    let runtime {
                    verifiedHookOwners[paneId] = VerifiedHookOwner(
                        pluginID: info.pluginID,
                        processID: pid,
                        runtimeID: runtime
                    )
                } else if verifiedHookOwners[paneId] != nil {
                    // Any detected Agent process breaks consecutive dead-shell scans,
                    // even when multiple peers or a short-lived process prevent verifying
                    // a single runtime ID on this tick.
                    verifiedHookOwners[paneId]?.firstDeadObservedAt = nil
                    verifiedHookOwners[paneId]?.lastDeadObservedAt = nil
                    verifiedHookOwners[paneId]?.consecutiveDeadScans = 0
                }
            }

            if let paneLiveness {
                let scanTime = capturedAt ?? .now
                for paneId in Array(verifiedHookOwners.keys) where matchedPanes[paneId] == nil {
                    guard serverMatches(paneId: paneId) else { continue }
                    guard
                        !processDetectedPaneIds.contains(paneId),
                        let session = paneStates[paneId]?.agentSession,
                        var owner = verifiedHookOwners[paneId],
                        owner.pluginID == session.pluginID else {
                        verifiedHookOwners.removeValue(forKey: paneId)
                        continue
                    }
                    guard let liveness = paneLiveness[paneId] else {
                        continue
                    }
                    if agentIdentities.runtimeID(owner.processID) == owner.runtimeID {
                        owner.firstDeadObservedAt = nil
                        owner.lastDeadObservedAt = nil
                        owner.consecutiveDeadScans = 0
                        verifiedHookOwners[paneId] = owner
                        continue
                    }
                    if liveness.isDead {
                        changed = clearAgentSessionState(forPane: paneId) || changed
                        invalidateSavedConversation(forPane: paneId)
                        continue
                    }
                    guard EditorOverride.isKnownShell(liveness.foregroundCommand) else {
                        owner.firstDeadObservedAt = nil
                        owner.lastDeadObservedAt = nil
                        owner.consecutiveDeadScans = 0
                        verifiedHookOwners[paneId] = owner
                        continue
                    }
                    if let firstDead = owner.firstDeadObservedAt {
                        if let lastDead = owner.lastDeadObservedAt, scanTime <= lastDead {
                            continue
                        }
                        owner.consecutiveDeadScans += 1
                        owner.lastDeadObservedAt = scanTime
                        if owner.consecutiveDeadScans >= 2, scanTime - firstDead >= Self.hookDeadGracePeriod {
                            changed = clearAgentSessionState(forPane: paneId) || changed
                            invalidateSavedConversation(forPane: paneId)
                        } else {
                            verifiedHookOwners[paneId] = owner
                        }
                    } else {
                        owner.firstDeadObservedAt = scanTime
                        owner.lastDeadObservedAt = scanTime
                        owner.consecutiveDeadScans = 1
                        verifiedHookOwners[paneId] = owner
                    }
                }
            }

            for paneID in matchedPanes.keys {
                restoreProcessApprovals(paneID: paneID)
            }
            return changed
        }
    }

    /// Ends the agent session on a pane: removes its `AgentSession` so the sidebar
    /// row reverts from the idle/working status indicator to the plain terminal
    /// glyph, and drops the pane's session-scoped guard state. This is the
    /// agent-blind equivalent of the legacy `claudeSession = nil` on `SessionEnd`;
    /// it's driven by the `.sessionEnded` app action (Claude's hook, or Codex's
    /// process-exit monitor), NOT by a `working == false` status (a `Stop` leaves
    /// the session alive and idle — only an end removes it). The pane state itself
    /// is kept (the terminal is still open); it's reclaimed separately when the
    /// pane closes.
    /// - Returns: whether a session was actually removed (so the caller can push
    ///   updated state to viewers only when something changed).
    @discardableResult
    public func endAgentSession(forPane paneId: String) -> Bool {
        guard let session = paneStates[paneId]?.agentSession else { return false }
        processDetectedPaneIds.remove(paneId)
        if let detected = lastDetectedAgentProcesses[paneId], detected.pluginID == session.pluginID {
            suppressedAgentProcessIDs[paneId] = detected.processIDs
        }
        return clearAgentSessionState(forPane: paneId)
    }

    private func removeApprovalRecovery(forPane paneId: String, workspace: WorkspacePaneIdentity?) {
        if let binding = recordedAgentBinding(forPane: paneId) {
            approvalRecovery.remove(binding)
        }
        if let owner = recoveredApprovalOwners[paneId] {
            approvalRecovery.remove(owner: owner)
        }
        if let hookOwner = verifiedHookOwners[paneId], let workspace {
            approvalRecovery.remove(owner: AgentApprovalRecovery.Owner(
                workspace: workspace,
                pluginID: hookOwner.pluginID,
                processID: hookOwner.processID,
                runtimeID: hookOwner.runtimeID
            ))
        }
    }

    private func clearAgentSessionState(forPane paneId: String, retiringProcess: Bool = true) -> Bool {
        guard var pane = paneStates[paneId], pane.agentSession != nil else { return false }
        onAgentSessionWillClear?(pane)
        if retiringProcess {
            removeApprovalRecovery(forPane: paneId, workspace: pane.workspaceIdentity)
            recoveredApprovalOwners.removeValue(forKey: paneId)
        }
        questionSequences.removeValue(forKey: paneId)
        identityWrites[paneId]?.task?.cancel()
        rememberedAgentIdentities.removeValue(forKey: paneId)
        verifiedWriterSessionsByPane.removeValue(forKey: paneId)
        verifiedHookOwners.removeValue(forKey: paneId)

        var updated = paneStates
        pane.agentSession = nil
        pane.agentControlTarget = nil
        pane.yoloMode = false
        // Drop the OTEL telemetry joined to this session (issue #597) so a fresh
        // session in the same pane doesn't inherit the prior meter / mode.
        pane.telemetry = nil
        pane.permissionMode = nil
        pane.permissionModeTrigger = nil
        pane.claudeSessionID = nil
        // The end-of-turn recap (issue #598) belongs to the session just ended.
        pane.recap = nil
        // So does any manual "Set State" override (issue #695): without this
        // the sidebar would keep showing the stale override on what is now a
        // plain terminal pane. Session-wide, matching how the override is
        // applied and cleared elsewhere.
        pane.cliSessionState = nil
        updated[paneId] = pane
        if !pane.sessionName.isEmpty {
            for (otherId, otherPane) in updated where otherPane.sessionName == pane.sessionName && otherPane.cliSessionState != nil {
                updated[otherId]?.cliSessionState = nil
            }
        }
        paneStates = updated
        return true
    }

    // MARK: - OTEL Telemetry Join + Stamp (issue #597)

    /// Resolves the unique pane bound to `sessionID`. Returns `.ambiguous` when
    /// multiple panes share the same `claudeSessionID` (e.g., duplicate resume),
    /// matching `AgentID.resolve` semantics so callers never pick an arbitrary pane.
    public func resolvePaneId(forClaudeSessionID sessionID: String) -> AgentResolution<String> {
        guard !sessionID.isEmpty else { return .missing }
        var matched: String?
        for (paneId, state) in paneStates where state.claudeSessionID == sessionID {
            if matched != nil {
                return .ambiguous
            }
            matched = paneId
        }
        return matched.map(AgentResolution.found) ?? .missing
    }

    /// Returns the unique pane currently bound to `sessionID`, or `nil` when
    /// missing or ambiguous across multiple panes.
    public func paneId(forClaudeSessionID sessionID: String) -> String? {
        switch resolvePaneId(forClaudeSessionID: sessionID) {
        case let .found(paneId):
            ambiguousClaudeSessionIDs.remove(sessionID)
            return paneId
        case .missing:
            ambiguousClaudeSessionIDs.remove(sessionID)
            return nil
        case .ambiguous:
            if ambiguousClaudeSessionIDs.count >= 128 {
                ambiguousClaudeSessionIDs.removeAll(keepingCapacity: true)
            }
            if ambiguousClaudeSessionIDs.insert(sessionID).inserted {
                logger.warning("Multiple panes match claudeSessionID; refusing to stamp telemetry/mode")
            }
            return nil
        }
    }

    /// Stamps accumulated OTEL telemetry onto the pane bound to `sessionID`.
    /// - Returns: the stamped pane id, or `nil` if no pane is bound to the id
    ///   (so the caller can skip the viewer push).
    @discardableResult
    public func applyTelemetry(_ telemetry: SessionTelemetry, forClaudeSessionID sessionID: String) -> String? {
        guard let paneId = paneId(forClaudeSessionID: sessionID) else { return nil }
        var merged = telemetry
        merged.lastLocalRoundDurationMs = paneStates[paneId]?.telemetry?.lastLocalRoundDurationMs
        paneStates[paneId]?.telemetry = merged
        return paneId
    }

    package func recordLocalRound(_ event: PluginEvent, runtimeID: String) {
        localRoundTimer.retain(panes: Set(paneStates.keys))
        guard let duration = localRoundTimer.observe(event, runtimeID: runtimeID), let paneID = event.tmuxPane else { return }
        var telemetry = paneStates[paneID]?.telemetry ?? SessionTelemetry()
        telemetry.lastLocalRoundDurationMs = duration
        paneStates[paneID]?.telemetry = telemetry
    }

    /// Records a permission-mode change on the pane bound to `sessionID`.
    /// - Returns: the stamped pane id, or `nil` if no pane is bound to the id.
    @discardableResult
    public func applyPermissionMode(
        _ mode: String,
        trigger: String?,
        forClaudeSessionID sessionID: String
    ) -> String? {
        guard let paneId = paneId(forClaudeSessionID: sessionID), var pane = paneStates[paneId] else { return nil }
        if pane.permissionMode != mode || pane.permissionModeTrigger != trigger {
            pane.permissionMode = mode
            pane.permissionModeTrigger = trigger
            paneStates[paneId] = pane
        }
        return paneId
    }

    /// The project folder name for the pane bound to `sessionID`, used to label
    /// milestone notifications. Falls back to `nil` when unknown.
    public func projectName(forClaudeSessionID sessionID: String) -> String? {
        guard let paneId = paneId(forClaudeSessionID: sessionID) else { return nil }
        return paneStates[paneId]?.agentSession?.displayName
    }

    /// The detected project path for the pane bound to `sessionID` — the
    /// aggregation key for the cross-session usage store (issue #598). `nil` when
    /// no pane is bound or no project was detected.
    public func detectedProjectPath(forClaudeSessionID sessionID: String) -> String? {
        guard let paneId = paneId(forClaudeSessionID: sessionID) else { return nil }
        return paneStates[paneId]?.agentSession?.detectedProjectPath
    }

    /// Stamps an end-of-turn recap onto a pane by its tmux pane id (issue #598).
    /// Keyed by pane (not the Claude session.id) because the recap is built from
    /// the `doneWorking` plugin state, which is already pane-addressed.
    public func applyRecap(_ recap: SessionRecap, forPane paneId: String) {
        guard paneStates[paneId] != nil else { return }
        paneStates[paneId]?.recap = recap
    }

    // MARK: - Plugin State (in-process plugin runtime)

    /// Applies a session-state update produced by the in-process plugin runtime
    /// (spec §5, `PluginEvent.state`). This is the SOLE state driver: it ensures
    /// the pane has an `AgentSession` (so the pane registers as an active session
    /// and counts toward attention/sleep-prevention), then sets the session's
    /// `state` directly. `isWorking` / `needsAttention` are derived from it, and
    /// the open response form (if any) rides the `awaiting*` cases — so opening or
    /// retracting a form is just "the state changed", with no separate map.
    ///
    /// The pane is keyed by `tmuxPane`. Setting any state also clears a stale CLI
    /// override on this pane and its session siblings so plugin activity wins over
    /// a prior `session.set_state` from the CLI.
    ///
    /// - Parameters:
    ///   - pluginID: The plugin that produced the state (owns the session).
    ///   - sessionID: The plugin's opaque session id (informational here).
    ///   - state: The session's new `AgentState`.
    ///   - tmuxPane: The pane this state targets (the session key).
    ///   - projectPath: Optional project path, recorded on the session so the
    ///     sidebar can render a name before any tmux refresh tick.
    ///   - permissionMode: The session's current permission mode, when the
    ///     originating hook carried one (`UserPromptSubmit`/`PreToolUse`/
    ///     `PostToolUse`/`Stop`). `nil` leaves the existing value unchanged — this
    ///     is the hook-channel seed so a non-default starting mode shows its chip
    ///     without waiting for an OTEL `permission_mode_changed` (issue #597).
    public func applyState(
        pluginID: String,
        sessionID: String,
        state: AgentState,
        tmuxPane: String?,
        projectPath: String?,
        permissionMode: String? = nil,
        receivedAt: Date = Date(),
        completionTurn: PluginWorkflowTurn? = nil
    ) {
        guard let paneId = tmuxPane, !paneId.isEmpty else {
            logger.debug("Dropping plugin state with no tmuxPane", metadata: [
                "pluginID": "\(pluginID)",
                "sessionID": "\(sessionID)",
            ])
            return
        }

        batchingDerivedSync {
            // A plugin state is authoritative. It upgrades a process-detected
            // session to plugin ownership and proves any prior end suppression stale.
            processDetectedPaneIds.remove(paneId)
            suppressedAgentProcessIDs.removeValue(forKey: paneId)
            if let owner = verifiedHookOwners[paneId] {
                if owner.pluginID != pluginID || agentIdentities.runtimeID(owner.processID) != owner.runtimeID {
                    verifiedHookOwners.removeValue(forKey: paneId)
                } else {
                    verifiedHookOwners[paneId]?.firstDeadObservedAt = nil
                    verifiedHookOwners[paneId]?.lastDeadObservedAt = nil
                    verifiedHookOwners[paneId]?.consecutiveDeadScans = 0
                }
            } else if
                let detected = lastDetectedAgentProcesses[paneId],
                detected.pluginID == pluginID,
                detected.processIDs.count == 1,
                let pid = detected.processIDs.first,
                let runtime = agentIdentities.runtimeID(pid),
                paneStates[paneId]?.agentSession?.processRuntimeID.map({ $0 == runtime }) ?? true {
                verifiedHookOwners[paneId] = VerifiedHookOwner(
                    pluginID: pluginID,
                    processID: pid,
                    runtimeID: runtime
                )
            }

            // Ensure a session exists for this pane and set the state directly. Record
            // the project path so the sidebar has a name before the next tmux refresh
            // confirms the pane.
            var paneState = paneStates[paneId] ?? PaneState(paneId: paneId)
            let previousPluginID = paneState.agentSession?.pluginID
            let previousClaudeSessionID = paneState.claudeSessionID
            var session = paneState.agentSession ?? AgentSession(paneId: paneId)
            if previousClaudeSessionID != sessionID {
                session.pendingQuestionIDs = nil
            }
            session.pluginID = pluginID
            if let projectPath, !projectPath.isEmpty {
                session.detectedProjectPath = projectPath
            }
            session.state = state
            if case .doneWorking = state {
                session.completionTurn = completionTurn
                session.completionID = UUID()
            } else {
                session.completionTurn = nil
                session.completionID = nil
            }
            paneState.agentSession = session
            if previousPluginID != session.pluginID {
                paneState.yoloMode = settings.yoloModeDefaultPluginIDs.contains(session.pluginID)
            }

            // A new turn started — drop any end-of-turn recap (issue #598) so the
            // card doesn't linger over an active turn. A fresh `doneWorking` restamps
            // it from the updated telemetry.
            if case .working = state {
                paneState.recap = nil
            }

            // Persist the hook `session_id` as the join key for the OTEL telemetry
            // channel (issue #597). When it changes (a new session via `/clear` or
            // resume) the accumulated meter belongs to the prior session, so reset it
            // — the next `api_request` for the new id repopulates a fresh meter.
            if previousClaudeSessionID != sessionID {
                paneState.claudeSessionID = sessionID
                paneState.telemetry = nil
                paneState.recap = nil
                paneState.permissionMode = nil
                paneState.permissionModeTrigger = nil
            }

            // Seed the current permission mode from the hook channel (issue #597).
            // Only the four tool/prompt/stop events carry it; others pass nil, which
            // must NOT clobber a mode already known (incl. one just learned from an
            // OTEL `permission_mode_changed`). Stamped after the session-id reset above
            // so a fresh session's first hook wins. (`default` is stamped and renders
            // its own gray-shield chip; only a truly unknown/empty mode shows nothing.)
            if let permissionMode {
                paneState.permissionMode = permissionMode
            }

            // Session discovery/start and marking handled are not task activity.
            if state != .idle {
                let received = Date(timeIntervalSince1970: receivedAt.timeIntervalSince1970.rounded(.down))
                let activity = max(received, paneState.lastAgentActivityAt ?? .distantPast)
                paneState.lastAgentActivityAt = activity
                if let workspacePaneID = paneState.workspaceIdentity?.paneID {
                    agentActivity.record(activity, for: workspacePaneID)
                }
            }

            paneStates[paneId] = paneState

            _ = refreshAgentControlTargets()
            if let observed = paneStates[paneId] {
                onAgentSessionObserved?(observed)
            }

            // A definitive state wins over any CLI-driven override so subsequent
            // plugin activity is reflected.
            clearCLISessionState(forSessionOfPane: paneId)
        }
    }

    package func observeResourceRoomNames(_ names: Set<String>) {
        observedResourceSessionNames.formUnion(names)
    }

    package func reconcileLocalResourceRoomOrder(resourceSessionNames: Set<String>) {
        settings.reconcileLocalRoomOrder(
            previousPaneStates: paneStates,
            panes: tmuxService.panes,
            previousResourceSessionNames: observedResourceSessionNames,
            resourceSessionNames: resourceSessionNames
        )
        observedResourceSessionNames = resourceSessionNames
    }

    /// Updates the terminal title for a pane.
    /// - Parameters:
    ///   - paneId: The tmux pane ID
    ///   - title: The new terminal title
    public func updateTerminalTitle(paneId: String, title: String) {
        let stableTitle = TerminalTitleStabilizer.stabilize(title)
        guard let current = paneStates[paneId], current.terminalTitle != stableTitle else { return }
        paneStates[paneId]?.terminalTitle = stableTitle
    }

    /// Updates the `OSC 9;4` progress signal for a pane. `.removed` clears it.
    /// Returns `true` if the stored value actually changed; the caller can use
    /// that to decide whether to push session state to viewers.
    @discardableResult
    public func setPaneProgress(_ progress: TerminalProgressState, for paneId: String) -> Bool {
        guard paneStates[paneId] != nil else { return false }
        let normalized: TerminalProgressState? = progress == .removed ? nil : progress
        if paneStates[paneId]?.progress == normalized {
            return false
        }
        paneStates[paneId]?.progress = normalized
        return true
    }

    /// The `pendingSessionCount` high-water mark last observed by
    /// `pendingCountDecrease()`. Seeded at 0 (a fresh launch has no pending
    /// sessions; even if it did, the first call self-corrects).
    private var lastPendingCount = 0

    /// Returns the current `pendingSessionCount` *only when it has dropped*
    /// since the previous call, otherwise `nil` — and advances the high-water
    /// mark either way.
    ///
    /// The iOS app icon badge is driven solely by APNs pushes carrying a badge.
    /// A needs-attention *increase* always arrives with its own notification
    /// (Stop / permission / question), whose alert push carries the badge up;
    /// a *decrease* — the agent resumed, a session ended, or the user handled
    /// it on another device — has no notification of its own, so it is the only
    /// case that needs an explicit silent badge push. Reporting decreases only
    /// (and deduplicating against the high-water mark) keeps the badge in sync
    /// without flooding APNs' background-push budget on every state tick.
    ///
    /// Not `@discardableResult`: dropping the return value would advance the
    /// high-water mark *and* swallow the decrease, so callers must broadcast it.
    public func pendingCountDecrease() -> Int? {
        let count = pendingSessionCount
        defer { lastPendingCount = count }
        return count < lastPendingCount ? count : nil
    }

    /// All sessions sorted with attention-needing sessions first
    public var sortedSessions: [AgentSession] {
        paneStates.values
            .compactMap(\.agentSession)
            .sorted {
                if $0.needsAttention != $1.needsAttention {
                    return $0.needsAttention
                }
                return $0.paneId < $1.paneId
            }
    }

    // MARK: - Mark Handled

    /// The latest activity time used for sorting, shared with Viewers through
    /// the pane snapshot. Plugin state and tmux window activity both advance it;
    /// viewing does not.
    public func lastActivity(for paneId: String) -> Date? {
        paneStates[paneId]?.lastAgentActivityAt
    }

    /// Tracks local terminal tiles that are actively focused and visible on the Mac
    /// Host so completion events can acknowledge synchronously before notification fan-out.
    package func setVisibleLocalAttentionPane(
        _ paneId: String?,
        for token: UUID,
        screenNumber: CGDirectDisplayID? = nil
    ) {
        if let paneId {
            visibleLocalAttentionPanes[token] = LocalAttentionRegistration(paneId: paneId, screenNumber: screenNumber)
        } else {
            visibleLocalAttentionPanes.removeValue(forKey: token)
        }
    }

    package func isLocalPaneActivelyViewed(_ paneId: String, isAppActive: Bool) -> Bool {
        guard isAppActive else { return false }
        let registrations = visibleLocalAttentionPanes.values.filter { $0.paneId == paneId }
        guard !registrations.isEmpty else { return false }
        return registrations.contains { userPresence.isUserPresent(screenNumber: $0.screenNumber) }
    }

    /// Synchronously acknowledges a freshly completed turn when its terminal is
    /// already visible on the active Mac Host, preventing a race where APNs fires
    /// before `VisiblePaneAttentionModifier` clears `.doneWorking` to `.idle`.
    @discardableResult
    package func acknowledgeLocallyViewedCompletionIfNeeded(paneId: String, isAppActive: Bool) -> Bool {
        guard
            isLocalPaneActivelyViewed(paneId, isAppActive: isAppActive),
            case .doneWorking = paneStates[paneId]?.agentSession?.state else { return false }
        return markRoomHandled(paneId: paneId)
    }

    /// Completion notifications are suppressed once the pane is no longer in
    /// `.doneWorking` (for example, already acknowledged by an active Mac tile,
    /// chat read, remote `MarkHandled`, or superseded by a new turn). Blocking
    /// forms and questions are never suppressed here.
    package func shouldDeliverPluginNotification(formState: AgentState?, isQuestion: Bool, paneId: String?) -> Bool {
        guard case .doneWorking = formState, !isQuestion, let paneId else { return true }
        if case .doneWorking = paneStates[paneId]?.agentSession?.state {
            return true
        }
        return false
    }

    /// Captures the active completion identity before synchronous local-view
    /// acknowledgement clears `completionID` to `nil`, so the paired
    /// `.doneWorking` → `.idle` incremental broadcast keeps the original ID on
    /// the `.doneWorking` frame while clearing it on `.idle`.
    package func preparePluginStatusBroadcast(
        paneId: String,
        state: AgentState,
        isAppActive: Bool
    ) -> (completionTurn: PluginWorkflowTurn?, completionID: UUID?, followUpState: AgentState?) {
        let completionTurn = paneStates[paneId]?.agentSession?.completionTurn
        let completionID = paneStates[paneId]?.agentSession?.completionID
        var followUpState: AgentState?
        if
            case .doneWorking = state,
            acknowledgeLocallyViewedCompletionIfNeeded(paneId: paneId, isAppActive: isAppActive) {
            followUpState = paneStates[paneId]?.agentSession?.state ?? .idle
        }
        return (completionTurn, completionID, followUpState)
    }

    /// Marks a session as handled (user has seen it). Only a finished session
    /// (`doneWorking`) goes idle; an `awaiting*` form is owed an explicit response
    /// so it survives viewing — the guard now lives inside `AgentSession.markHandled`.
    /// - Parameter paneId: The pane ID whose session should be marked handled
    @discardableResult
    public func markRoomHandled(paneId: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil, completion: MarkHandled? = nil) -> Bool {
        if let expectedWorkspacePane, paneStates[paneId]?.workspaceIdentity?.isSamePane(as: expectedWorkspacePane) != true {
            return false
        }
        if let completion {
            guard let pane = presentedPaneState(for: paneId) else {
                return !(completion.isConditional || completion.requiresCompletionIDCapability || completion.completedAttentionOnly == true)
            }
            guard completion.matches(pane) else { return false }
        }
        let previousState = paneStates[paneId]?.agentSession?.state
        paneStates[paneId]?.agentSession?.markHandled()
        if completion?.completedAttentionOnly == true {
            return paneStates[paneId]?.agentSession?.state != previousState
        }
        return true
    }

    // MARK: - CLI Session State Override

    /// Sets the CLI-driven session state override for a pane. Pass `nil` to
    /// clear the override and revert to whatever the underlying Claude session
    /// (or absence of one) reports. No-op if the pane isn't tracked yet —
    /// callers should refresh tmux state first so `sessionName` is populated;
    /// otherwise the session-wide hook clearing in `handleHookEvent` can't
    /// match siblings.
    /// - Parameters:
    ///   - state: The override to apply, or `nil` to clear.
    ///   - paneId: The pane to apply the override to.
    /// - Returns: `true` when an existing pane was updated.
    @discardableResult
    public func setCLISessionState(_ state: CLIRoomState?, for paneId: String) -> Bool {
        guard let current = paneStates[paneId] else { return false }
        if current.cliSessionState != state {
            paneStates[paneId]?.cliSessionState = state
        }
        return true
    }

    /// Sets the CLI-driven session state override across a validated list of pane
    /// IDs in a single `paneStates` mutation so derived state recomputes at most
    /// once. Existing panes whose override already matches `state` are still
    /// counted in the return value without triggering a redundant write or sync.
    @discardableResult
    public func setCLISessionState(_ state: CLIRoomState?, forPanes paneIDs: [String]) -> Int {
        applyCLISessionState(state, to: paneIDs).matched
    }

    /// Applies a manual state override to every pane in a session, then pushes
    /// the change to connected viewers. Used by the "Set State" context menu
    /// (issue #695); `nil` clears the override, reverting to the agent-driven
    /// state. Unlike color/emoji this is NOT persisted to tmux — it's a transient
    /// override, and any later plugin state update (`applyState`) or agent
    /// session end (`endAgentSession`) clears it, so the live agent always wins
    /// over the manual choice. Applied to every pane so it survives switching
    /// windows and matches the session-wide clear in `clearCLISessionState`.
    /// - Parameters:
    ///   - state: The override to apply, or `nil` to clear.
    ///   - sessionName: The tmux session name.
    @discardableResult
    public func setCLISessionState(_ state: CLIRoomState?, forSession sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) -> Bool {
        let paneIDs = sessionPaneIDs(named: sessionName, matching: expectedWorkspacePane)
        guard !paneIDs.isEmpty else { return false }
        let result = applyCLISessionState(state, to: paneIDs)
        if result.changed {
            Task { await onSessionMetadataChanged?() }
        }
        return true
    }

    private func applyCLISessionState(_ state: CLIRoomState?, to paneIDs: [String]) -> (matched: Int, changed: Bool) {
        var updated = paneStates
        var matched = 0
        var changed = false
        for paneID in paneIDs {
            guard let current = updated[paneID] else { continue }
            matched += 1
            if current.cliSessionState != state {
                updated[paneID]?.cliSessionState = state
                changed = true
            }
        }
        if changed {
            paneStates = updated
        }
        return (matched, changed)
    }

    private func sessionPaneIDs(named name: String, matching identity: WorkspacePaneIdentity?) -> [String] {
        paneStates.compactMap { paneID, state in
            guard state.sessionName == name else {
                return nil
            }
            if let identity, !identity.isSameSession(as: state.workspaceIdentity) {
                return nil
            }
            return paneID
        }
    }

    /// Clears the manual state override on `paneId` and every sibling pane in
    /// its session. The sidebar aggregates the override across every pane in
    /// the session (and `setCLISessionState(_:forSession:)` stamps them all),
    /// so a single-pane clear would leave a stale copy visible on a sibling.
    /// Falls back to just the pane when its session name isn't known yet.
    private func clearCLISessionState(forSessionOfPane paneId: String) {
        let sessionName = paneStates[paneId]?.sessionName
        if let sessionName, !sessionName.isEmpty {
            var updated = paneStates
            var changed = false
            for (otherId, paneState) in updated where paneState.sessionName == sessionName && paneState.cliSessionState != nil {
                updated[otherId]?.cliSessionState = nil
                changed = true
            }
            if changed {
                paneStates = updated
            }
        } else if paneStates[paneId]?.cliSessionState != nil {
            paneStates[paneId]?.cliSessionState = nil
        }
    }

    @ObservationIgnored private var approvalRecovery = AgentApprovalRecovery()
    @ObservationIgnored private var recoveredApprovalOwners: [String: AgentApprovalRecovery.Owner] = [:]

    package func nativePermissionDecision(_ event: PluginEvent, request: NativePermissionRequest, eligible: Bool) -> Bool {
        guard
            let context = AgentEventContext.current,
            agentIdentities.runtimeID(request.bridgeProcessID) == request.bridgeRuntimeID,
            context.matches(paneStates[context.binding.paneID], runtimeID: agentIdentities.runtimeID),
            event.pluginID == context.binding.pluginID, event.sessionID == context.conversationID else { return false }
        logger.info("Native permission YOLO request=\(request.id) eligible=\(eligible) enabled=\(isYoloModeEnabled(for: context.binding.paneID))")
        return approvalRecovery.decide(
            request,
            binding: context.binding,
            conversationID: context.conversationID,
            enabled: eligible && isYoloModeEnabled(for: context.binding.paneID),
            yolo: isYoloModeEnabled(for: context.binding.paneID),
            receivedAt: request.receivedAt
        )
    }

    package func recordNativeApprovalCompletion(_ event: PluginEvent, context: AgentEventContext) {
        let turnEnded: Bool
        if case .doneWorking = event.state {
            turnEnded = true
        } else {
            turnEnded = false
        }
        let completed = approvalRecovery.complete(
            binding: context.binding,
            conversationID: context.conversationID,
            toolID: event.completedNativeToolID,
            toolFingerprint: event.completedNativePermissionFingerprint,
            turnEnded: turnEnded
        )
        for requestID in completed {
            logger.info("Native permission completed request=\(requestID) phase=\(turnEnded ? "turn" : "tool") completedAt=\(Date().timeIntervalSince1970)")
        }
    }

    /// Called after native conversation discovery, including a /new while the
    /// Host was offline. Only our recovered warning may be cleared here.
    @discardableResult
    package func reconcileRecoveredApproval(forPane paneID: String) -> Bool {
        guard let binding = currentAgentBinding(forPane: paneID), let conversation = paneStates[paneID]?.claudeSessionID else { return false }
        approvalRecovery.retireOtherConversations(binding: binding, keeping: conversation)
        guard
            case let .awaitingPermission(request, _) = paneStates[paneID]?.agentSession?.state,
            request.requiresNativeApproval == true,
            approvalRecovery.restored(binding)?.requests.contains(where: { $0.conversationID == conversation && $0.completedAt == nil }) != true else { return false }
        paneStates[paneID]?.agentSession?.state = .idle
        return true
    }

    private func restoreProcessApprovals(paneID: String) {
        guard let binding = currentAgentBinding(forPane: paneID) else { return }
        let owner = AgentApprovalRecovery.Owner(binding)
        guard recoveredApprovalOwners[paneID] != owner else { return }
        recoveredApprovalOwners[paneID] = owner
        if let saved = approvalRecovery.restored(binding) {
            paneStates[paneID]?.yoloMode = saved.yolo
            if let pending = saved.requests.last(where: { $0.completedAt == nil }) {
                paneStates[paneID]?.agentSession?.state = .awaitingPermission(.nativeApprovalRecovery, requestID: pending.id)
            }
        } else {
            approvalRecovery.saveYolo(isYoloModeEnabled(for: paneID), binding: binding)
        }
    }

    // MARK: - Yolo Mode

    /// Sets yolo mode for a pane's agent session.
    /// When enabled, auto-approvable permission requests are approved by the
    /// plugin path (the app calls `deliverResponse(.permission(.allow))` for an
    /// `isAutoApprovable` request on a yolo pane — spec §6), so this method only
    /// records the flag.
    /// - Parameters:
    ///   - enabled: Whether to enable or disable yolo mode
    ///   - paneId: The pane ID to set yolo mode for
    @discardableResult
    public func setYoloMode(enabled: Bool, for paneId: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) -> Bool {
        if let expectedWorkspacePane, paneStates[paneId]?.workspaceIdentity?.isSamePane(as: expectedWorkspacePane) != true {
            return false
        }
        if paneStates[paneId] != nil {
            paneStates[paneId]?.yoloMode = enabled
        } else {
            // Create minimal state if needed
            paneStates[paneId] = PaneState(paneId: paneId, yoloMode: enabled)
        }
        if let binding = currentAgentBinding(forPane: paneId) {
            approvalRecovery.saveYolo(enabled, binding: binding)
        }
        return true
    }

    /// Whether yolo mode is enabled for the given pane
    public func isYoloModeEnabled(for paneId: String) -> Bool {
        paneStates[paneId]?.yoloMode ?? false
    }

    // MARK: - Session Descriptions

    /// Sets a custom description for a session, updating every pane in every window
    /// of that session so the description survives switching windows/tabs.
    /// The description is persisted as a tmux user option so it survives app restarts.
    /// - Parameters:
    ///   - description: The description text, or nil to clear
    ///   - sessionName: The tmux session name
    public func setSessionDescription(_ description: String?, for sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        let identity = expectedWorkspacePane ?? paneStates.values.first(where: { $0.sessionName == sessionName })?.workspaceIdentity
        let value = description?.isEmpty == true ? nil : description
        try await tmuxService.setSessionDescription(value, for: sessionName, expectedWorkspacePane: identity)
        var updated = paneStates
        var changed = false
        for paneID in sessionPaneIDs(named: sessionName, matching: identity) where updated[paneID]?.customDescription != value {
            updated[paneID]?.customDescription = value
            changed = true
        }
        if changed {
            paneStates = updated
        }
        await onSessionMetadataChanged?()
    }

    // MARK: - Session Colors

    /// Sets a custom color for a session, applied to every pane so it survives
    /// switching windows. Persisted as a tmux user option (see `TmuxService`).
    /// - Parameters:
    ///   - color: The color, or nil to clear
    ///   - sessionName: The tmux session name
    public func setSessionColor(_ color: RoomColor?, for sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        let identity = expectedWorkspacePane ?? paneStates.values.first(where: { $0.sessionName == sessionName })?.workspaceIdentity
        let value = color
        try await tmuxService.setSessionColor(value, for: sessionName, expectedWorkspacePane: identity)
        var updated = paneStates
        var changed = false
        for paneID in sessionPaneIDs(named: sessionName, matching: identity) where updated[paneID]?.customColor != value {
            updated[paneID]?.customColor = value
            changed = true
        }
        if changed {
            paneStates = updated
        }
        await onSessionMetadataChanged?()
    }

    // MARK: - Session Emoji

    /// Sets a custom emoji for a session, applied to every pane so it survives
    /// switching windows. Persisted as a tmux user option (see `TmuxService`).
    /// - Parameters:
    ///   - emoji: The emoji string, or nil/empty to clear
    ///   - sessionName: The tmux session name
    public func setSessionEmoji(_ emoji: String?, for sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        let identity = expectedWorkspacePane ?? paneStates.values.first(where: { $0.sessionName == sessionName })?.workspaceIdentity
        let value = emoji?.isEmpty == true ? nil : emoji
        try await tmuxService.setSessionEmoji(value, for: sessionName, expectedWorkspacePane: identity)
        var updated = paneStates
        var changed = false
        for paneID in sessionPaneIDs(named: sessionName, matching: identity) where updated[paneID]?.customEmoji != value {
            updated[paneID]?.customEmoji = value
            changed = true
        }
        if changed {
            paneStates = updated
        }
        await onSessionMetadataChanged?()
    }

    // MARK: - Session Pinning & Activity

    /// Persists pinned state for a session across all panes (`@ctrlx-pinned`).
    public func setSessionPinned(
        _ pinned: Bool,
        for sessionName: String,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        broadcast: Bool = true
    ) async throws {
        let identity = expectedWorkspacePane ?? paneStates.values.first(where: { $0.sessionName == sessionName })?.workspaceIdentity
        try await tmuxService.setSessionPinned(pinned, for: sessionName, expectedWorkspacePane: identity)
        let value: Bool? = pinned ? true : nil
        var updated = paneStates
        var changed = false
        for paneID in sessionPaneIDs(named: sessionName, matching: identity) where updated[paneID]?.isPinned != value {
            updated[paneID]?.isPinned = value
            changed = true
        }
        if changed {
            paneStates = updated
        }
        if broadcast {
            await onSessionMetadataChanged?()
        }
    }

    /// Marks that an all-viewer `SessionStateMessage` broadcast has completed.
    /// Only clears pending activity flags whose revision was already captured in
    /// that broadcast; newer activity updates remain scheduled for delivery.
    public func recordSessionStateBroadcast(coveringRevision: UInt64? = nil, at now: Date? = nil) {
        let timestamp = now ?? activityNow()
        let covered = coveringRevision ?? sessionActivityRevision
        lastActivityBroadcastAt = max(lastActivityBroadcastAt, timestamp)
        if let pending = pendingImmediateActivityRevision, covered >= pending {
            pendingImmediateActivityRevision = nil
        }
        if let pending = pendingDeferredActivityRevision, covered >= pending {
            pendingDeferredActivityRevision = nil
        }
        if pendingImmediateActivityRevision == nil, pendingDeferredActivityRevision == nil {
            cancelScheduledActivityBroadcast()
        } else {
            // Re-evaluate deadline relative to the new broadcast timestamp.
            cancelScheduledActivityBroadcast()
            evaluatePendingActivityBroadcast(now: timestamp)
        }
    }

    /// Returns the persisted user interaction timestamp for a durable room ID.
    public func lastUserInteraction(forSessionID sessionID: UUID) -> Date? {
        roomInteractions.lastInteraction(for: sessionID)
    }

    /// Removes persisted user interaction history when a room is explicitly closed.
    public func removeUserInteraction(forSessionID sessionID: UUID) {
        roomInteractions.remove(for: sessionID)
        if lastRecordedInteraction?.roomKey == "id:\(sessionID.uuidString)" {
            lastRecordedInteraction = nil
        }
    }

    /// Returns the persisted per-pane user interaction timestamp for a durable `paneUUID`.
    public func lastPaneInteraction(forPaneUUID paneUUID: UUID) -> Date? {
        paneInteractions.lastInteraction(for: paneUUID)
    }

    /// Returns the persisted per-pane user interaction timestamp in Unix milliseconds
    /// for a durable `paneUUID`.
    public func lastPaneInteractionMs(forPaneUUID paneUUID: UUID) -> Int64? {
        paneInteractions.lastInteractionMs(for: paneUUID)
    }

    private struct PaneInteractionUpdate {
        let recorded: Bool
        let switchedPane: Bool
        let withinSamePaneCooldown: Bool
    }

    /// Records a per-pane user interaction timestamp keyed strictly by durable `paneUUID`
    /// independently of the 10-second session-level cooldown, so rapidly switching between
    /// two Agents in the same Folder/Room or alternating across Hosts preserves millisecond
    /// ordering and triggers a coalesced Viewer broadcast without mutating session-level
    /// `lastUserInteractionAt`.
    @discardableResult
    public func recordPaneUserInteraction(
        paneID: String? = nil,
        paneUUID: UUID? = nil,
        at now: Date? = nil
    ) -> Bool {
        let rawNow = now ?? activityNow()
        let result = recordPaneUserInteractionState(
            paneID: paneID,
            paneUUID: paneUUID,
            at: rawNow,
            syncLivePaneStateOnCooldown: true
        )
        guard result.recorded else { return false }
        sessionActivityRevision &+= 1
        pendingImmediateActivityRevision = sessionActivityRevision
        evaluatePendingActivityBroadcast(now: max(rawNow, lastActivityBroadcastAt))
        return true
    }

    private func recordPaneUserInteractionState(
        paneID: String?,
        paneUUID: UUID?,
        at rawNow: Date,
        syncLivePaneStateOnCooldown: Bool
    ) -> PaneInteractionUpdate {
        let resolvedPaneUUID: UUID
        let liveRuntimePaneID: String?
        if let paneUUID {
            if let liveMatch = paneStates.first(where: { $0.value.workspaceIdentity?.paneID == paneUUID }) {
                guard liveMatch.value.orbieHostID == nil else {
                    return .init(recorded: false, switchedPane: false, withinSamePaneCooldown: false)
                }
                liveRuntimePaneID = liveMatch.key
            } else if let tmuxMatch = tmuxService.panes.first(where: { $0.workspaceIdentity?.paneID == paneUUID }) {
                guard tmuxMatch.orbieHostID == nil else {
                    return .init(recorded: false, switchedPane: false, withinSamePaneCooldown: false)
                }
                liveRuntimePaneID = nil
            } else {
                // Guard against recycled raw `%N`: if `paneID` now belongs to a different
                // durable pane UUID, do not credit it.
                if
                    let paneID,
                    let current = paneStates[paneID],
                    current.workspaceIdentity?.paneID != nil,
                    current.workspaceIdentity?.paneID != paneUUID {
                    return .init(recorded: false, switchedPane: false, withinSamePaneCooldown: false)
                }
                liveRuntimePaneID = nil
            }
            resolvedPaneUUID = paneUUID
        } else if let paneID, let state = paneStates[paneID] {
            guard state.orbieHostID == nil, let uuid = state.workspaceIdentity?.paneID else {
                return .init(recorded: false, switchedPane: false, withinSamePaneCooldown: false)
            }
            resolvedPaneUUID = uuid
            liveRuntimePaneID = paneID
        } else if let paneID, let tmuxPane = tmuxService.panes.first(where: { $0.paneId == paneID }) {
            guard tmuxPane.orbieHostID == nil, let uuid = tmuxPane.workspaceIdentity?.paneID else {
                return .init(recorded: false, switchedPane: false, withinSamePaneCooldown: false)
            }
            resolvedPaneUUID = uuid
            liveRuntimePaneID = nil
        } else {
            return .init(recorded: false, switchedPane: false, withinSamePaneCooldown: false)
        }

        // Always record the latest monotonic millisecond timestamp in memory (disk writes
        // stay throttled in `PaneInteractionStore`) so cross-device visits to another Host
        // are never outranked by a dropped same-pane interaction.
        guard let recordedMs = paneInteractions.record(rawNow, for: resolvedPaneUUID) else {
            return .init(recorded: false, switchedPane: false, withinSamePaneCooldown: false)
        }

        let switchedPane = lastRecordedPaneInteraction?.paneUUID != resolvedPaneUUID
        let withinSamePaneCooldown = !switchedPane
            && lastRecordedPaneInteraction.map {
                rawNow >= $0.date && rawNow.timeIntervalSince($0.date) < Self.samePaneInteractionCooldown
            } == true
        let shouldSyncLivePaneState = syncLivePaneStateOnCooldown || switchedPane || !withinSamePaneCooldown
        if shouldSyncLivePaneState {
            if rawNow >= (lastRecordedPaneInteraction?.date ?? .distantPast) {
                lastRecordedPaneInteraction = (resolvedPaneUUID, rawNow)
            }
            if
                let liveRuntimePaneID,
                var state = paneStates[liveRuntimePaneID],
                state.workspaceIdentity?.paneID == resolvedPaneUUID,
                state.lastPaneInteractionAtMs != recordedMs {
                state.lastPaneInteractionAtMs = recordedMs
                paneStates[liveRuntimePaneID] = state
            }
        }

        return .init(
            recorded: true,
            switchedPane: switchedPane,
            withinSamePaneCooldown: withinSamePaneCooldown
        )
    }

    /// Records a real user interaction targeting a tmux pane (terminal input,
    /// chat message, prompt response, window creation, etc.).
    @discardableResult
    public func recordUserInteraction(paneID: String, at now: Date? = nil) -> Bool {
        if let state = paneStates[paneID], !state.sessionName.isEmpty {
            guard state.orbieHostID == nil else { return false }
            return recordUserInteraction(
                sessionName: state.sessionName,
                sessionID: state.workspaceIdentity?.sessionID,
                isOrbie: false,
                paneID: paneID,
                paneUUID: state.workspaceIdentity?.paneID,
                at: now
            )
        }
        if let pane = tmuxService.panes.first(where: { $0.paneId == paneID }) {
            guard pane.orbieHostID == nil else { return false }
            return recordUserInteraction(
                sessionName: pane.sessionName,
                sessionID: pane.workspaceIdentity?.sessionID,
                isOrbie: false,
                paneID: paneID,
                paneUUID: pane.workspaceIdentity?.paneID,
                at: now
            )
        }
        return false
    }

    /// Records a real Host-side user interaction for a room (terminal or resource-only)
    /// and, when a target pane is supplied, also updates per-pane recency keyed by
    /// durable `paneUUID` in the same coalesced Viewer broadcast.
    @discardableResult
    public func recordUserInteraction(
        sessionName: String,
        sessionID: UUID? = nil,
        isOrbie: Bool = false,
        paneID: String? = nil,
        paneUUID: UUID? = nil,
        at now: Date? = nil
    ) -> Bool {
        guard !isOrbie else { return false }
        let resolvedSessionID = sessionID
            ?? paneStates.values.first(where: { $0.sessionName == sessionName && $0.workspaceIdentity != nil })?.workspaceIdentity?.sessionID
            ?? tmuxService.panes.first(where: { $0.sessionName == sessionName && $0.workspaceIdentity != nil })?.workspaceIdentity?.sessionID
        guard !sessionName.isEmpty || resolvedSessionID != nil else { return false }

        // Orbie system rooms never enter Recent (they only surface in Active
        // when waiting for human input/approval), so skip interaction churn.
        let matchesOrbiePane = paneStates.values.contains { state in
            let matches: Bool = if let resolvedSessionID {
                state.workspaceIdentity?.sessionID == resolvedSessionID
                    || (state.workspaceIdentity == nil && !sessionName.isEmpty && state.sessionName == sessionName)
            } else {
                state.sessionName == sessionName
            }
            return matches && state.orbieHostID != nil
        } || tmuxService.panes.contains { pane in
            let matches: Bool = if let resolvedSessionID {
                pane.workspaceIdentity?.sessionID == resolvedSessionID
                    || (pane.workspaceIdentity == nil && !sessionName.isEmpty && pane.sessionName == sessionName)
            } else {
                pane.sessionName == sessionName
            }
            return matches && pane.orbieHostID != nil
        }
        guard !matchesOrbiePane else { return false }

        let rawNow = now ?? activityNow()
        let paneResult: PaneInteractionUpdate = if paneID != nil || paneUUID != nil {
            recordPaneUserInteractionState(
                paneID: paneID,
                paneUUID: paneUUID,
                at: rawNow,
                syncLivePaneStateOnCooldown: false
            )
        } else {
            .init(recorded: false, switchedPane: false, withinSamePaneCooldown: false)
        }

        let timestamp = Date(timeIntervalSince1970: rawNow.timeIntervalSince1970.rounded(.down))
        let roomKey = resolvedSessionID.map { "id:\($0.uuidString)" } ?? "name:\(sessionName)"

        let previousForRoom: Date? = if let resolvedSessionID {
            [
                roomInteractions.lastInteraction(for: resolvedSessionID),
                sessionName.isEmpty ? nil : fallbackInteractionsBySessionName[sessionName],
            ].compactMap { $0 }.max()
        } else {
            fallbackInteractionsBySessionName[sessionName]
        }

        let switchedRoom = lastRecordedInteraction?.roomKey != roomKey
        var roomRecorded = false
        let roomBlockedByCooldown = !switchedRoom
            && previousForRoom.map { timestamp.timeIntervalSince($0) < Self.sameRoomInteractionCooldown } == true
        if !roomBlockedByCooldown {
            if timestamp > (previousForRoom ?? .distantPast) {
                if let resolvedSessionID {
                    roomInteractions.record(timestamp, for: resolvedSessionID)
                    if !sessionName.isEmpty {
                        fallbackInteractionsBySessionName.removeValue(forKey: sessionName)
                    }
                } else {
                    fallbackInteractionsBySessionName[sessionName] = timestamp
                }
                lastRecordedInteraction = (roomKey, timestamp)

                var updated = paneStates
                var panesChanged = false
                for (id, var state) in updated where !state.sessionName.isEmpty {
                    let matches: Bool = if let resolvedSessionID {
                        state.workspaceIdentity?.sessionID == resolvedSessionID
                            || (state.workspaceIdentity == nil && !sessionName.isEmpty && state.sessionName == sessionName)
                    } else {
                        state.sessionName == sessionName
                    }
                    guard matches, state.lastUserInteractionAt != timestamp else { continue }
                    state.lastUserInteractionAt = timestamp
                    updated[id] = state
                    panesChanged = true
                }
                if panesChanged {
                    paneStates = updated
                }

                onRoomInteractionUpdated?(resolvedSessionID, sessionName, timestamp)
                roomRecorded = true
            } else if switchedRoom {
                lastRecordedInteraction = (roomKey, previousForRoom ?? timestamp)
            }
        }

        let paneRecordedOutsideCooldown = paneResult.recorded && !paneResult.withinSamePaneCooldown
        if roomRecorded || paneRecordedOutsideCooldown {
            let roomNeedsImmediate = roomRecorded && (
                switchedRoom
                    || previousForRoom.map { timestamp.timeIntervalSince($0) >= Self.interactionDeferredInterval } ?? true
            )
            let needsImmediateWakeup = roomNeedsImmediate || (paneRecordedOutsideCooldown && paneResult.switchedPane)
            sessionActivityRevision &+= 1
            if needsImmediateWakeup {
                pendingImmediateActivityRevision = sessionActivityRevision
            } else {
                pendingDeferredActivityRevision = sessionActivityRevision
            }
            evaluatePendingActivityBroadcast(now: max(rawNow, lastActivityBroadcastAt))
            return true
        }
        if paneResult.recorded {
            // The newer per-pane timestamp is already stored in `paneInteractions` and
            // overlaid onto full Viewer snapshots; schedule a coalesced deferred broadcast
            // while preserving the 10-second same-room/same-pane return contract.
            sessionActivityRevision &+= 1
            pendingDeferredActivityRevision = sessionActivityRevision
            evaluatePendingActivityBroadcast(now: max(rawNow, lastActivityBroadcastAt))
        }
        return false
    }

    /// Evaluates whether a pending interaction broadcast is due now or needs a
    /// single coalesced timer scheduled for the remaining throttle interval.
    package func evaluatePendingActivityBroadcast(now: Date? = nil) {
        let timestamp = now ?? activityNow()
        let elapsed = timestamp.timeIntervalSince(lastActivityBroadcastAt)
        if pendingImmediateActivityRevision != nil {
            if elapsed >= Self.interactionImmediateThrottle {
                fireSessionActivityWakeup(at: timestamp)
            } else {
                schedulePendingActivityBroadcast(at: lastActivityBroadcastAt.addingTimeInterval(Self.interactionImmediateThrottle), now: timestamp)
            }
        } else if pendingDeferredActivityRevision != nil {
            if elapsed >= Self.interactionDeferredInterval {
                fireSessionActivityWakeup(at: timestamp)
            } else {
                schedulePendingActivityBroadcast(at: lastActivityBroadcastAt.addingTimeInterval(Self.interactionDeferredInterval), now: timestamp)
            }
        }
    }

    private func fireSessionActivityWakeup(at now: Date) {
        cancelScheduledActivityBroadcast()
        lastActivityBroadcastAt = now
        // Retain pending revisions until an all-viewer broadcast confirms
        // coverage via `recordSessionStateBroadcast(coveringRevision:at:)`.
        onSessionActivityWakeup?()
    }

    private func schedulePendingActivityBroadcast(at deadline: Date, now: Date) {
        if let existing = scheduledActivityBroadcastDeadline, existing <= deadline, pendingActivityBroadcastTask != nil {
            return
        }
        cancelScheduledActivityBroadcast()
        scheduledActivityBroadcastDeadline = deadline
        let delay = max(0, deadline.timeIntervalSince(now))
        pendingActivityBroadcastTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.activitySleep(.milliseconds(Int64((delay * 1_000).rounded(.up))))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self.pendingActivityBroadcastTask = nil
            self.scheduledActivityBroadcastDeadline = nil
            self.evaluatePendingActivityBroadcast(now: self.activityNow())
        }
    }

    private func cancelScheduledActivityBroadcast() {
        pendingActivityBroadcastTask?.cancel()
        pendingActivityBroadcastTask = nil
        scheduledActivityBroadcastDeadline = nil
    }

    // MARK: - Git Branch Detection

    package func trackGitDirectory(_ path: String?, for viewID: UUID) {
        visibleGitDirectories[viewID] = path
    }

    package func refreshGitBranches() async {
        let refreshID = UUID()
        gitRefreshID = refreshID
        let paths = paneStates.compactMapValues { state in
            state.currentPath.flatMap { $0.isEmpty ? nil : $0 }
        }
        let result = await worktreeStatus.refresh(Array(Set(paths.values).union(visibleGitDirectories.values)))
        guard gitRefreshID == refreshID else { return }

        // Read again after I/O: a pane may have moved or received newer agent
        // state while Git was running. Never overwrite that newer state.
        var updated = paneStates
        var changed = false
        for (paneID, path) in paths {
            guard var state = updated[paneID], state.currentPath == path else { continue }
            let location = result.locations[path]
            if state.gitBranch != location?.branch || state.gitWorktreePath != location?.root {
                state.gitBranch = location?.branch
                state.gitWorktreePath = location?.root
                updated[paneID] = state
                changed = true
            }
        }
        if changed {
            paneStates = updated
        }
        let roots = result.locations.mapValues(\.root)
        if gitWorktreePathsByDirectory != roots {
            gitWorktreePathsByDirectory = roots
        }
        if worktreeRepositories != result.repositories {
            worktreeRepositories = result.repositories
            changed = true
        }
        if changed {
            await onSessionMetadataChanged?()
        }
    }
}

#if DEBUG
    package extension MirrorWindowManager {
        /// SwiftUI-preview seam (DEBUG only): inject fully-formed pane states so a
        /// preview can render every row variant without driving the live tmux,
        /// hook, or OTEL pipelines. `paneStates` is otherwise `private(set)`; this
        /// is never called from shipping code.
        func setPaneStatesForPreview(_ states: [PaneState]) {
            guard !states.isEmpty else { return }
            var updated = paneStates
            for state in states {
                updated[state.paneId] = state
            }
            paneStates = updated
        }
    }
#endif
