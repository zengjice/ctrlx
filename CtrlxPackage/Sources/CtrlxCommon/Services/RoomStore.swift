import CtrlxNetworking
import Foundation

/// Composite identity for a pane originating from a specific host.
///
/// A viewer can be connected to several hosts at once, and tmux assigns
/// pane IDs independently on each host (both `%0`, `%1`, etc. are reused).
/// Keying only by `paneId` across hosts makes them collide, so the viewer
/// stores panes under `(pairId, paneId)` — the `pairId` uniquely identifies
/// both the host and the user account on that host via the pairing flow.
public struct PaneKey: Hashable, Sendable {
    public let pairId: String
    public let paneId: String

    public init(pairId: String, paneId: String) {
        self.pairId = pairId
        self.paneId = paneId
    }
}

/// Equatable routing snapshot for remote panes and Host scopes.
/// Used by root workspace observers so activity/render updates do not invalidate `MainView`.
public struct RemoteRoomRoutingSnapshot: Equatable, Sendable {
    public struct Location: Equatable, Sendable {
        public let sessionName: String
        public let windowID: String
        public let identity: WorkspacePaneIdentity?

        public init(sessionName: String, windowID: String, identity: WorkspacePaneIdentity?) {
            self.sessionName = sessionName
            self.windowID = windowID
            self.identity = identity
        }
    }

    public let locations: [PaneKey: Location]
    public let scopes: [String: WorkspaceIdentityScope]

    public init(locations: [PaneKey: Location] = [:], scopes: [String: WorkspaceIdentityScope] = [:]) {
        self.locations = locations
        self.scopes = scopes
    }

    public init(panes: [PaneKey: PaneState], scopes: [String: WorkspaceIdentityScope] = [:]) {
        self.locations = panes.mapValues {
            Location(sessionName: $0.sessionName, windowID: $0.windowId, identity: $0.workspaceIdentity)
        }
        self.scopes = scopes
    }
}

/// Manages local session state received from multiple host servers.
///
/// This store maintains a synchronized view of Claude Code sessions and hook events
/// that are relayed from hosts through the external server, grouped by source host.
@Observable
@MainActor
final public class RoomStore {
    // MARK: - Properties

    private let logger = Logger(label: "com.jicezeng.ctrlx.sessionstore")

    /// Per-pane state keyed by `(pairId, paneId)` to disambiguate panes
    /// whose IDs collide across hosts.
    public private(set) var resourceRoomsByHost: [String: [ResourceRoom]] = [:] {
        didSet {
            resourceRoomsShadow = resourceRoomsByHost
            cachedRoomsByHost.removeAll(keepingCapacity: true)
            syncSidebarState()
        }
    }

    public private(set) var paneStates: [PaneKey: PaneState] = [:] {
        didSet {
            paneStatesShadow = paneStates
            cachedWindowsByHost.removeAll(keepingCapacity: true)
            cachedRoomsByHost.removeAll(keepingCapacity: true)
            syncDerivedPaneState()
        }
    }

    /// Scalar attention count across all Hosts, updated only when the count changes.
    public private(set) var pendingSessionCount = 0
    /// Per-Host attention summary (count + question flag), updated only when changed.
    public private(set) var pendingAttentionSummaryByHost: [String: PendingAttentionSummary] = [:]
    /// Routing-only snapshot of remote panes and Host identity scopes.
    public private(set) var routingSnapshot = RemoteRoomRoutingSnapshot()
    /// Revision that increments only when sidebar-visible remote pane or resource fields change.
    public private(set) var sidebarRevision: UInt64 = 0
    /// Agent image targets keyed by `(pairId, sessionName)`, updated only when targets change.
    public private(set) var agentImageTargetsByRoom: [RemoteRoomKey: [AgentImageTarget]] = [:]

    public struct RemoteRoomKey: Hashable, Sendable {
        public let pairId: String
        public let sessionName: String

        public init(pairId: String, sessionName: String) {
            self.pairId = pairId
            self.sessionName = sessionName
        }
    }

    @ObservationIgnored private var paneStatesShadow: [PaneKey: PaneState] = [:]
    @ObservationIgnored private var resourceRoomsShadow: [String: [ResourceRoom]] = [:]
    @ObservationIgnored private var sidebarPaneDigest: [PaneKey: SidebarPaneProjection] = [:]
    @ObservationIgnored private var sidebarResourceDigest: [String: [ResourceRoom]] = [:]
    @ObservationIgnored private var cachedWindowsByHost: [String: [TmuxWindow]] = [:]
    @ObservationIgnored private var cachedRoomsByHost: [String: [RemoteRoom]] = [:]
    @ObservationIgnored private var cachedSidebarRoomsByHost: [String: [RemoteRoom]] = [:]
    public private(set) var workspaceCatalogsByHost: [String: ViewerWorkspaceCatalog] = [:] {
        didSet {
            workspaceScopesShadow = workspaceCatalogsByHost.mapValues(\.scope)
            syncRoutingSnapshot()
        }
    }

    @ObservationIgnored private var workspaceScopesShadow: [String: WorkspaceIdentityScope] = [:]
    /// Changes even when a fresh snapshot contains the same routes, or cannot form a catalog.
    public private(set) var sessionSnapshotIDsByHost: [String: UUID] = [:]
    private var lastWorkspaceScopeByHost: [String: WorkspaceIdentityScope] = [:]

    /// Paths are meaningful only within their source Host.
    public private(set) var worktreeRepositoriesByHost: [String: [RepositoryWorktreeStatus]] = [:]

    /// Agent projects grouped by source host's pairId
    public private(set) var agentProjectsByHost: [String: [AgentProject]] = [:]

    /// Plugin presentations keyed by plugin id, full-replaced on each
    /// `plugin_presentations` push (spec §7.3). In-memory only — the host
    /// re-pushes the complete set on every viewer connect. The sidebar reads
    /// the icon/name/color for a session's `pluginID` from here.
    public private(set) var presentationsByPluginID: [String: PluginPresentation] = [:]

    /// Launch choices must belong to the target Host, never the last Host to push.
    private var launchAgentsByHost: [String: [RoomLaunchAgent]] = [:]

    /// Home directory path for each host, keyed by pairId
    public private(set) var homeDirectoryByHost: [String: String] = [:]
    public private(set) var hostsSupportingDirectoryBrowsing: Set<String> = []
    public private(set) var hostsSupportingDirectoryCreation: Set<String> = []
    public private(set) var hostsSupportingSessionWorktrees: Set<String> = []
    public private(set) var hostsSupportingSessionPinning: Set<String> = []
    public private(set) var hostsSupportingAgentWindowLaunch: Set<String> = []
    public private(set) var hostsSupportingAgentFork: Set<String> = []
    public private(set) var hostsSupportingAgentHandoff: Set<String> = []
    public private(set) var hostsSupportingSameAgentContextFork: Set<String> = []
    public private(set) var hostsSupportingAgentForkModelCustomization: Set<String> = []
    public private(set) var forkModelCustomizationPluginIDsByHost: [String: Set<String>] = [:]

    /// D07: Per-plugin Fork model customization capability for a connected Host.
    /// Older Hosts advertising `supportsAgentForkModelCustomization: true` without
    /// `agentForkModelCustomizationPluginIDs` support Codex and Claude Code only.
    public func forkModelCustomizationPluginIDs(for hostID: String) -> Set<String> {
        guard hostsSupportingAgentForkModelCustomization.contains(hostID) else { return [] }
        return forkModelCustomizationPluginIDsByHost[hostID] ?? ["codex", "claude-code"]
    }
    public private(set) var hostsSupportingAgentRestart: Set<String> = []
    public private(set) var hostsSupportingAgentLogout: Set<String> = []
    public private(set) var hostsSupportingAgentForkDirectory: Set<String> = []

    /// Cross-session cost/usage rollup per host (issue #598), from each host's
    /// `SessionStateMessage.usageOverview`. Absent for hosts that don't send one
    /// (older peers), so the overview surface degrades gracefully.
    public private(set) var usageOverviewByHost: [String: UsageOverview] = [:]

    /// Each host's sidebar sort mode, from `SessionStateMessage.sidebarSortMode`.
    /// Retained as Host metadata; the iOS list uses its own activity-first rule.
    /// Absent for older hosts or an unknown future mode.
    public private(set) var sidebarSortModeByHost: [String: SidebarSortMode] = [:]

    /// Host-owned tab orders and groups, keyed by persistent session ID.
    public private(set) var roomTabLayoutsByHost: [String: [UUID: RoomTabLayout]] = [:]
    /// Host-owned terminal layouts, grouped by source Host and session name.
    public private(set) var sharedTerminalLayoutsByHost: [String: [String: SharedTerminalLayout]] = [:]

    /// A missing Host entry means the peer uses client-local shortcut preferences.
    public private(set) var agentModelShortcutsByHost: [String: [UUID: AgentModelShortcutPreferences]] = [:]

    public func acceptAgentModelShortcuts(_ value: AgentModelShortcutPreferences, pane: WorkspacePaneIdentity, hostID: String, scope: WorkspaceIdentityScope) {
        guard
            let catalog = workspaceCatalogsByHost[hostID], catalog.scope == scope,
            pane.isSamePane(as: catalog.routes[pane.paneID]?.identity),
            pane.isSameWindow(as: catalog.routes[pane.paneID]?.identity),
            let current = agentModelShortcutsByHost[hostID]?[pane.windowID],
            (value.revision ?? 0) >= (current.revision ?? 0), value != current
        else { return }
        agentModelShortcutsByHost[hostID]?[pane.windowID] = value
    }

    /// Distinguishes a new Host publishing an empty layout dictionary from an
    /// older Host whose optional wire field is absent. Never send the new
    /// command to a peer that has not advertised support.
    private var hostsSupportingSharedTerminalLayouts: Set<String> = []

    /// Hosts that have sent at least one full state update
    private var hostsWithReceivedState: Set<String> = []

    /// Most recent full `SessionStateMessage` per paired Host, exposing Host
    /// capability flags and resource catalogs to local CLI bridging.
    public private(set) var latestSessionStateByHost: [String: SessionStateMessage] = [:]

    /// The agent's last-turn summary text, cached per pane so it outlives the
    /// transient `AgentState.doneWorking(summary:)` that carries it. Viewing a
    /// finished session flips its state to `.idle` (`markHandled`) and navigating
    /// away tears down the `SessionDetailService` holding the in-flight copy — so
    /// without this cache the reply-after-stop box comes back empty on re-entry
    /// (issue #707). Lifecycle mirrors `PaneState.recap`: stamped when a turn
    /// finishes with a message, cleared when a new turn starts (`working`) or the
    /// session ends.
    private struct LegacyAttributionContext: Equatable {
        let preStatusBaseline: AcceptedSnapshotBaseline
        let replacedConfirmedConversationID: String?
        let statusTimestampSecond: TimeInterval
        var skippedPreStatusSnapshot = false
    }

    private struct CachedTurnSummary: Equatable {
        let text: String
        let pluginID: String
        var conversationID: String?
        let completionTurn: PluginWorkflowTurn?
        var legacyAttribution: LegacyAttributionContext?
        var tentativeRolloverSecond: TimeInterval?
    }

    private enum LegacySummaryConfirmation {
        case none(skippedPreStatusSnapshot: Bool)
        case confirmed
        case tentativeRollover(TimeInterval)
    }

    private struct AcceptedSnapshotBaseline: Equatable {
        let conversationID: String?
        let pluginID: String?
        let state: AgentState?
        let completionTurn: PluginWorkflowTurn?
        let pendingQuestionIDs: Set<String>
        let recap: SessionRecap?
        let telemetry: SessionTelemetry?
        let activitySecond: TimeInterval?

        init(paneState: PaneState) {
            self.conversationID = paneState.claudeSessionID?.isEmpty == false ? paneState.claudeSessionID : nil
            self.pluginID = paneState.agentSession?.pluginID
            self.state = paneState.agentSession?.state
            self.completionTurn = paneState.agentSession?.completionTurn
            self.pendingQuestionIDs = Set(paneState.agentSession?.pendingQuestionIDs ?? [])
            self.recap = paneState.recap
            self.telemetry = paneState.telemetry
            self.activitySecond = paneState.lastAgentActivityAt.map { $0.timeIntervalSince1970.rounded(.down) }
        }

        /// Compares pane session state without `pendingQuestionIDs` or `recap`,
        /// so a late question-only `.working` snapshot cannot masquerade as a brand-new
        /// turn after a newer `.doneWorking` status already landed in the same second.
        func matchesSessionState(_ other: Self) -> Bool {
            conversationID == other.conversationID &&
                pluginID == other.pluginID &&
                state == other.state &&
                activitySecond == other.activitySecond
        }

        /// Compares pane session state and pending questions, excluding `recap`
        /// so recap updates never alter stale-snapshot filtering.
        func matchesSessionStateAndQuestions(_ other: Self) -> Bool {
            matchesSessionState(other) && pendingQuestionIDs == other.pendingQuestionIDs
        }
    }

    private struct PendingIncrementalStatus: Equatable {
        let state: AgentState
        let pluginID: String
        let conversationID: String?
        /// Latest whole-second Host timestamp seen from a non-idle incremental
        /// status since the last accepted snapshot. `.idle` statuses do not update
        /// `PaneState.lastAgentActivityAt` on the Host, so they never advance this.
        let latestNonIdleTimestampSecond: TimeInterval?
        /// Tracks `.doneWorking` and `.idle` incremental updates since the last
        /// accepted snapshot so `.idle` snapshots only confirm legacy summary
        /// ownership when backed by positive single-completion evidence.
        let completionCount: Int
        let sawIdle: Bool
        let sawIdleBeforeCompletion: Bool
    }

    private var lastTurnSummaryByPane: [PaneKey: CachedTurnSummary] = [:]
    @ObservationIgnored
    private var lastAcceptedSnapshotByPane: [PaneKey: AcceptedSnapshotBaseline] = [:]
    @ObservationIgnored
    private var pendingStatusByPane: [PaneKey: PendingIncrementalStatus] = [:]

    // MARK: - Computed Properties (All Hosts Combined)

    /// All panes combined from all hosts
    public var panes: [PaneState] {
        Array(paneStates.values)
    }

    /// All agent projects combined from all hosts
    public var agentProjects: [AgentProject] {
        agentProjectsByHost.values.flatMap { $0 }
    }

    /// Panes without agent sessions (plain terminals)
    public var plainTerminalPanes: [PaneState] {
        paneStates.values.filter { $0.agentSession == nil }
    }

    /// Whether there are any sessions or panes to display
    public var hasRooms: Bool {
        !paneStates.isEmpty || resourceRoomsByHost.values.contains { !$0.isEmpty }
    }

    /// Total number of agent sessions
    public var sessionCount: Int {
        paneStates.values.filter { $0.agentSession != nil }.count
    }

    /// Total number of items to display (Claude sessions + plain terminals)
    public var totalItemCount: Int {
        paneStates.count
    }

    // MARK: - Per-Host Computed Properties

    /// Get agent sessions for a specific host, sorted by display name.
    public func agentSessions(for hostId: String) -> [(paneId: String, session: AgentSession)] {
        paneStates
            .filter { $0.key.pairId == hostId }
            .compactMap { key, state -> (paneId: String, session: AgentSession)? in
                guard let session = state.agentSession else { return nil }
                return (paneId: key.paneId, session: session)
            }
            .sorted { lhs, rhs in
                lhs.session.displayName.localizedCaseInsensitiveCompare(rhs.session.displayName) == .orderedAscending
            }
    }

    /// Get plain terminal panes (no agent session) for a specific host
    public func panes(for hostId: String) -> [PaneState] {
        paneStates
            .filter { $0.key.pairId == hostId && $0.value.agentSession == nil }
            .map(\.value)
    }

    /// Get all pane states for a specific host grouped by tmux window
    public func windows(for hostId: String) -> [TmuxWindow] {
        let states = paneStates
        if let cached = cachedWindowsByHost[hostId] {
            return cached
        }
        let hostPanes = states
            .filter { $0.key.pairId == hostId }
            .map(\.value)
        let result = TmuxWindow.groupPanes(hostPanes)
        cachedWindowsByHost[hostId] = result
        return result
    }

    /// Get all pane states for a specific host grouped by tmux session
    public func rooms(for hostId: String) -> [RemoteRoom] {
        _ = paneStates
        let resources = resourceRoomsByHost[hostId] ?? []
        if let cached = cachedRoomsByHost[hostId] {
            return cached
        }
        let result = RemoteRoom.groupWindows(windows(for: hostId), resources: resources)
        cachedRoomsByHost[hostId] = result
        return result
    }

    /// Sidebar-scoped view of remote rooms that only tracks `sidebarRevision`,
    /// ignoring non-sidebar pane updates (dimensions, recap, telemetry, etc.).
    public func roomsForSidebar(for hostId: String) -> [RemoteRoom] {
        _ = sidebarRevision
        if let cached = cachedSidebarRoomsByHost[hostId] {
            return cached
        }
        let hostPanes = paneStatesShadow
            .filter { $0.key.pairId == hostId }
            .map(\.value)
        let windows = TmuxWindow.groupPanes(hostPanes)
        let resources = resourceRoomsShadow[hostId] ?? []
        let result = RemoteRoom.groupWindows(windows, resources: resources)
        cachedSidebarRoomsByHost[hostId] = result
        return result
    }

    public func pendingAttentionSummary(for hostIDs: [String]) -> PendingAttentionSummary {
        hostIDs.reduce(PendingAttentionSummary()) { total, hostID in
            total + (pendingAttentionSummaryByHost[hostID] ?? PendingAttentionSummary())
        }
    }

    public func agentImageTargets(forHost hostId: String, sessionName: String) -> [AgentImageTarget] {
        agentImageTargetsByRoom[RemoteRoomKey(pairId: hostId, sessionName: sessionName)] ?? []
    }

    private func syncDerivedPaneState() {
        var summaries: [String: PendingAttentionSummary] = [:]
        var totalPending = 0
        var targetsByRoom: [RemoteRoomKey: [(windowIndex: Int, paneIndex: Int, paneID: String, target: AgentImageTarget)]] = [:]
        for (hostID, entries) in Dictionary(grouping: paneStatesShadow, by: \.key.pairId) {
            let panes = entries.map(\.value)
            let summary = panes.pendingAttentionSummary
            if !summary.isEmpty {
                summaries[hostID] = summary
                totalPending += summary.count
            }
            for pane in panes where !pane.sessionName.isEmpty {
                guard let target = AgentImageTarget(pane: pane) else { continue }
                let roomKey = RemoteRoomKey(pairId: hostID, sessionName: pane.sessionName)
                targetsByRoom[roomKey, default: []].append((pane.windowIndex, pane.paneIndex, pane.paneId, target))
            }
        }
        let sortedTargets = targetsByRoom.mapValues { list in
            list.sorted {
                ($0.windowIndex, $0.paneIndex, $0.paneID) < ($1.windowIndex, $1.paneIndex, $1.paneID)
            }.map(\.target)
        }
        if agentImageTargetsByRoom != sortedTargets {
            agentImageTargetsByRoom = sortedTargets
        }
        if pendingAttentionSummaryByHost != summaries {
            pendingAttentionSummaryByHost = summaries
        }
        if pendingSessionCount != totalPending {
            pendingSessionCount = totalPending
        }
        syncRoutingSnapshot()
        syncSidebarState()
    }

    private func syncRoutingSnapshot() {
        let next = RemoteRoomRoutingSnapshot(panes: paneStatesShadow, scopes: workspaceScopesShadow)
        if routingSnapshot != next {
            routingSnapshot = next
        }
    }

    private func syncSidebarState() {
        let nextPanes = paneStatesShadow.mapValues(SidebarPaneProjection.init(pane:))
        if sidebarPaneDigest != nextPanes || sidebarResourceDigest != resourceRoomsShadow {
            sidebarPaneDigest = nextPanes
            sidebarResourceDigest = resourceRoomsShadow
            cachedSidebarRoomsByHost.removeAll(keepingCapacity: true)
            sidebarRevision &+= 1
        }
    }

    public func room(named name: String, hostId: String) -> RemoteRoom? {
        let states = paneStates
        let resources = resourceRoomsByHost[hostId] ?? []
        if let cached = cachedRoomsByHost[hostId] {
            return cached.first { $0.sessionName == name }
        }
        let selected = states.filter { $0.key.pairId == hostId && $0.value.sessionName == name }.map(\.value)
        return RemoteRoom.groupWindows(
            TmuxWindow.groupPanes(selected), resources: resources.filter { $0.name == name }
        ).first
    }

    /// Get a single window by ID for a specific host, without grouping all panes
    public func window(id windowId: String, hostId: String) -> TmuxWindow? {
        let windowPanes = paneStates
            .filter { $0.key.pairId == hostId && $0.value.windowId == windowId }
            .map(\.value)
            .sorted { $0.paneIndex < $1.paneIndex }
        guard let first = windowPanes.first else { return nil }
        return TmuxWindow(
            id: windowId,
            sessionName: first.sessionName,
            windowIndex: first.windowIndex,
            windowName: first.windowName,
            windowLayout: first.windowLayout,
            isWindowActive: first.isWindowActive,
            panes: windowPanes
        )
    }

    /// Get agent projects for a specific host
    public func projects(for hostId: String) -> [AgentProject] {
        agentProjectsByHost[hostId] ?? []
    }

    /// The cross-session usage overview for a specific host, if it sent one
    /// (issue #598).
    public func usageOverview(for hostId: String) -> UsageOverview? {
        usageOverviewByHost[hostId]
    }

    /// The sidebar sort mode a host pushed with its session state, if any.
    public func sidebarSortMode(for hostId: String) -> SidebarSortMode? {
        sidebarSortModeByHost[hostId]
    }

    public func sharedTerminalLayout(for hostId: String, sessionName: String) -> SharedTerminalLayout? {
        sharedTerminalLayoutsByHost[hostId]?[sessionName]
    }

    /// Adopt a commit before its full snapshot without crossing a replaced session or Host.
    public func acceptSharedTerminalLayout(_ layout: SharedTerminalLayout, sessionName: String, binding: ViewerWorkspaceInputBinding) {
        guard
            case let .session(pair, host, identity) = binding,
            let catalog = workspaceCatalogsByHost[pair], catalog.scope.hostID == host,
            let reference = catalog.reference(sessionName: sessionName), let route = catalog.resolve(reference),
            identity.isSameSession(as: route.identity),
            let current = sharedTerminalLayoutsByHost[pair]?[sessionName],
            layout.revision >= current.revision, layout != current
        else { return }
        sharedTerminalLayoutsByHost[pair]?[sessionName] = layout
    }

    public func supportsSharedTerminalLayouts(for hostId: String) -> Bool {
        hostsSupportingSharedTerminalLayouts.contains(hostId)
    }

    /// Whether the Host has established an authoritative layout for this exact
    /// session. Host-level feature support alone is insufficient: immediately
    /// after a Host restart the optional dictionary can be present but the
    /// session entry can still be waiting on persistence hydration. A Viewer
    /// must not turn that temporary absence into an unsplit write.
    public func hasAuthoritativeSharedTerminalLayout(
        for hostId: String,
        sessionName: String
    ) -> Bool {
        hostsSupportingSharedTerminalLayouts.contains(hostId)
            && sharedTerminalLayoutsByHost[hostId]?[sessionName] != nil
    }

    /// Check if a host has any sessions or panes
    public func hasRooms(for hostId: String) -> Bool {
        paneStates.keys.contains { $0.pairId == hostId }
    }

    /// Whether a full session state has been received from the given host
    public func hasReceivedState(for hostId: String) -> Bool {
        hostsWithReceivedState.contains(hostId)
    }

    // MARK: - Initialization

    public init() { }

    // MARK: - State Management

    /// Handle a per-session state update from a host (the agent-blind plugin
    /// status message — replaces the old hook-event path). The `AgentState`
    /// carries the open response form via its `awaiting*` cases, so moving to any
    /// non-awaiting state retracts the form automatically.
    public func handleAgentStatus(_ status: AgentSessionStatusMessage) {
        let hostId = status.pairId
        let paneId = status.sessionId
        let key = PaneKey(pairId: hostId, paneId: paneId)

        let previousPlugin = lastTurnSummaryByPane[key]?.pluginID ?? paneStates[key]?.agentSession?.pluginID
        let pluginChanged = previousPlugin != nil && previousPlugin != status.pluginId
        let previousConversation: String? = if let cachedID = lastTurnSummaryByPane[key]?.conversationID, !cachedID.isEmpty {
            cachedID
        } else if let paneConversation = paneStates[key]?.claudeSessionID, !paneConversation.isEmpty {
            paneConversation
        } else {
            nil
        }
        let incomingConversation = status.conversationID?.isEmpty == false ? status.conversationID : nil
        let conversationChanged =
            incomingConversation != nil &&
            previousConversation != nil &&
            previousConversation != incomingConversation
        if pluginChanged || conversationChanged {
            lastTurnSummaryByPane.removeValue(forKey: key)
            paneStates[key]?.recap = nil
        }

        // Upsert the agent session within the pane state, setting its state.
        var session = paneStates[key]?.agentSession ?? AgentSession(paneId: paneId, pluginID: status.pluginId)
        if pluginChanged {
            session.processRuntimeID = nil
        }
        session.pluginID = status.pluginId
        session.state = status.state
        session.completionTurn = status.completionTurn

        if paneStates[key] != nil {
            paneStates[key]?.agentSession = session
        } else {
            paneStates[key] = PaneState(paneId: paneId, agentSession: session)
        }
        switch status.state {
        case .working:
            paneStates[key]?.recap = nil
        case let .doneWorking(summary) where summary?.isEmpty ?? true:
            paneStates[key]?.recap = nil
        case .doneWorking,
             .idle,
             .awaitingPlanApproval,
             .awaitingPermission,
             .awaitingReplies:
            break
        }

        let previousConfirmedConversation = lastTurnSummaryByPane[key]?.conversationID
        let statusSecond = status.timestamp.timeIntervalSince1970.rounded(.down)
        let previousPending = pendingStatusByPane[key]
        let previousNonIdleSecond = previousPending?.latestNonIdleTimestampSecond
        let latestNonIdleSecond: TimeInterval? = if status.state != .idle {
            previousNonIdleSecond.map { max($0, statusSecond) } ?? statusSecond
        } else {
            previousNonIdleSecond
        }
        let isDoneWorking = if case .doneWorking = status.state {
            true
        } else {
            false
        }
        let completionCount = (previousPending?.completionCount ?? 0) + (isDoneWorking ? 1 : 0)
        let sawIdle = (previousPending?.sawIdle ?? false) || status.state == .idle
        let sawIdleBeforeCompletion: Bool = if isDoneWorking {
            previousPending?.sawIdle ?? false
        } else {
            previousPending?.sawIdleBeforeCompletion ?? false
        }
        let legacyAttribution: LegacyAttributionContext? = if
            isDoneWorking,
            incomingConversation == nil,
            status.completionTurn == nil,
            completionCount == 1,
            !sawIdleBeforeCompletion,
            let preStatusBaseline = lastAcceptedSnapshotByPane[key] {
            LegacyAttributionContext(
                preStatusBaseline: preStatusBaseline,
                replacedConfirmedConversationID: previousConfirmedConversation,
                statusTimestampSecond: statusSecond
            )
        } else {
            nil
        }

        // Keep the durable last-turn summary (issue #707) in step with the state:
        // a finished turn stamps its message; a new turn clears it.
        updateLastTurnSummary(
            for: key,
            from: status.state,
            pluginID: status.pluginId,
            conversationID: status.conversationID,
            completionTurn: status.completionTurn,
            legacyAttribution: legacyAttribution
        )

        pendingStatusByPane[key] = PendingIncrementalStatus(
            state: status.state,
            pluginID: status.pluginId,
            conversationID: incomingConversation,
            latestNonIdleTimestampSecond: latestNonIdleSecond,
            completionCount: completionCount,
            sawIdle: sawIdle,
            sawIdleBeforeCompletion: sawIdleBeforeCompletion
        )
    }

    /// Handle a full session state update from a host
    public func handleStateUpdate(_ state: SessionStateMessage) {
        let hostId = state.pairId
        latestSessionStateByHost[hostId] = state
        sessionSnapshotIDsByHost[hostId] = UUID()
        let incomingResources = state.independentResources?.rooms ?? []
        if resourceRoomsByHost[hostId] != incomingResources {
            resourceRoomsByHost[hostId] = incomingResources
        }
        let catalog = ViewerWorkspaceCatalog(state: state)
        let previousScope = lastWorkspaceScopeByHost[hostId]
        let workspaceChanged = catalog.map { previousScope != nil && previousScope != $0.scope } ?? false
        if workspaceCatalogsByHost[hostId] != catalog {
            workspaceCatalogsByHost[hostId] = catalog
        }
        if let scope = catalog?.scope, lastWorkspaceScopeByHost[hostId] != scope {
            lastWorkspaceScopeByHost[hostId] = scope
        }
        if workspaceChanged {
            agentModelShortcutsByHost.removeValue(forKey: hostId)
            // Layout revisions and finished-turn summaries belong to a tmux
            // incarnation, not to whichever pane reuses its numeric route.
            roomTabLayoutsByHost.removeValue(forKey: hostId)
            sharedTerminalLayoutsByHost.removeValue(forKey: hostId)
            lastTurnSummaryByPane = lastTurnSummaryByPane.filter { $0.key.pairId != hostId }
            lastAcceptedSnapshotByPane = lastAcceptedSnapshotByPane.filter { $0.key.pairId != hostId }
            pendingStatusByPane = pendingStatusByPane.filter { $0.key.pairId != hostId }
        }

        logger.info(
            "Received full room state from host \(hostId): \(state.paneStates.count) panes, \(state.agentProjects?.count ?? 0) projects"
        )

        // Build new state atomically to avoid UI flicker from clear-then-repopulate.
        // Drop this host's existing panes first, then add the incoming ones keyed by `(hostId, paneId)`.
        var newPaneStates = paneStates.filter { $0.key.pairId != hostId }

        var stalePanes: Set<PaneKey> = []
        for (paneId, paneState) in state.paneStates {
            let key = PaneKey(pairId: hostId, paneId: paneId)
            if let old = paneStates[key] {
                if
                    Self.isStaleSnapshot(
                        pending: pendingStatusByPane[key],
                        baseline: lastAcceptedSnapshotByPane[key],
                        cached: lastTurnSummaryByPane[key],
                        old: old,
                        incoming: paneState
                    ) {
                    stalePanes.insert(key)
                    // Keep the newer incremental agent state and recap intact while
                    // still letting unrelated pane metadata update.
                    var merged = paneState
                    merged.agentSession = old.agentSession
                    merged.recap = old.recap
                    newPaneStates[key] = merged
                    continue
                }
                if
                    let cached = lastTurnSummaryByPane[key],
                    Self.shouldInvalidateCachedSummary(
                        cached,
                        from: old,
                        to: paneState,
                        pending: pendingStatusByPane[key]
                    ) {
                    lastTurnSummaryByPane.removeValue(forKey: key)
                }
            }
            newPaneStates[key] = paneState
        }

        paneStates = newPaneStates

        // Keep the last-turn summary cache (issue #707) aligned with the snapshot:
        // refresh it from each pane's state, and drop panes that ended (no agent
        // session) or vanished so a reused pane never inherits a stale summary.
        for (paneId, paneState) in state.paneStates {
            let key = PaneKey(pairId: hostId, paneId: paneId)
            if stalePanes.contains(key) {
                continue
            }
            pendingStatusByPane.removeValue(forKey: key)
            let previousBaseline = lastAcceptedSnapshotByPane[key]
            let incomingBaseline = AcceptedSnapshotBaseline(paneState: paneState)
            lastAcceptedSnapshotByPane[key] = incomingBaseline
            if let session = paneState.agentSession {
                updateLastTurnSummary(
                    for: key,
                    from: session.state,
                    pluginID: session.pluginID,
                    conversationID: paneState.claudeSessionID,
                    completionTurn: session.completionTurn
                )
                if
                    session.state == .idle,
                    var cached = lastTurnSummaryByPane[key],
                    cached.pluginID == session.pluginID,
                    let incomingConversation = incomingBaseline.conversationID {
                    if cached.conversationID == nil {
                        switch Self.evaluateLegacySummaryConfirmation(
                            cached: cached,
                            incomingConversation: incomingConversation,
                            incomingTurn: session.completionTurn,
                            incomingRecap: incomingBaseline.recap,
                            incomingTelemetry: incomingBaseline.telemetry,
                            incomingCLISessionState: paneState.cliSessionState,
                            incomingActivity: incomingBaseline.activitySecond,
                            snapshotMayPredateRecentStatus: state.mayPredateRecentStatusPaneIDs.contains(paneId),
                            previousBaseline: previousBaseline
                        ) {
                        case .confirmed:
                            cached.conversationID = incomingConversation
                            cached.legacyAttribution = nil
                            cached.tentativeRolloverSecond = nil
                            lastTurnSummaryByPane[key] = cached
                        case let .tentativeRollover(rolloverSecond):
                            cached.conversationID = incomingConversation
                            cached.legacyAttribution = nil
                            cached.tentativeRolloverSecond = rolloverSecond
                            lastTurnSummaryByPane[key] = cached
                        case let .none(skippedPreStatusSnapshot):
                            if skippedPreStatusSnapshot, var attribution = cached.legacyAttribution {
                                attribution.skippedPreStatusSnapshot = true
                                cached.legacyAttribution = attribution
                                lastTurnSummaryByPane[key] = cached
                            }
                        }
                    } else if let rolloverSecond = cached.tentativeRolloverSecond {
                        if
                            incomingConversation != cached.conversationID ||
                            (incomingBaseline.activitySecond.map { $0 >= rolloverSecond } ?? false) {
                            cached.conversationID = incomingConversation
                            cached.tentativeRolloverSecond = nil
                            lastTurnSummaryByPane[key] = cached
                        }
                    }
                }
            } else {
                lastTurnSummaryByPane.removeValue(forKey: key)
            }
        }
        for key in lastTurnSummaryByPane.keys.filter({ $0.pairId == hostId && paneStates[$0] == nil }) {
            lastTurnSummaryByPane.removeValue(forKey: key)
        }
        for key in lastAcceptedSnapshotByPane.keys.filter({ $0.pairId == hostId && paneStates[$0] == nil }) {
            lastAcceptedSnapshotByPane.removeValue(forKey: key)
        }
        for key in pendingStatusByPane.keys.filter({ $0.pairId == hostId && paneStates[$0] == nil }) {
            pendingStatusByPane.removeValue(forKey: key)
        }

        if worktreeRepositoriesByHost[hostId] != state.worktreeRepositories {
            worktreeRepositoriesByHost[hostId] = state.worktreeRepositories
        }
        let incomingProjects = state.agentProjects ?? []
        if agentProjectsByHost[hostId] != incomingProjects {
            agentProjectsByHost[hostId] = incomingProjects
        }
        setCapability(\.hostsSupportingAgentFork, hostId: hostId, supported: state.supportsAgentFork == true)
        setCapability(\.hostsSupportingSameAgentContextFork, hostId: hostId, supported: state.supportsSameAgentContextFork == true)
        setCapability(\.hostsSupportingAgentForkModelCustomization, hostId: hostId, supported: state.supportsAgentForkModelCustomization == true)
        if state.supportsAgentForkModelCustomization == true {
            let plugins = Set(state.agentForkModelCustomizationPluginIDs ?? ["codex", "claude-code"])
            if forkModelCustomizationPluginIDsByHost[hostId] != plugins {
                forkModelCustomizationPluginIDsByHost[hostId] = plugins
            }
        } else if forkModelCustomizationPluginIDsByHost[hostId] != nil {
            forkModelCustomizationPluginIDsByHost.removeValue(forKey: hostId)
        }
        setCapability(\.hostsSupportingAgentHandoff, hostId: hostId, supported: state.supportsAgentHandoff == true)
        setCapability(\.hostsSupportingAgentRestart, hostId: hostId, supported: state.supportsAgentRestart == true)
        setCapability(\.hostsSupportingAgentLogout, hostId: hostId, supported: state.supportsAgentLogout == true)
        setCapability(\.hostsSupportingAgentForkDirectory, hostId: hostId, supported: state.supportsAgentForkDirectory == true)
        setCapability(\.hostsSupportingAgentWindowLaunch, hostId: hostId, supported: state.supportsAgentWindowLaunch == true)
        if homeDirectoryByHost[hostId] != state.homeDirectory {
            homeDirectoryByHost[hostId] = state.homeDirectory
        }
        setCapability(\.hostsSupportingDirectoryBrowsing, hostId: hostId, supported: state.supportsDirectoryBrowsing == true)
        setCapability(\.hostsSupportingDirectoryCreation, hostId: hostId, supported: state.supportsDirectoryCreation == true)
        setCapability(\.hostsSupportingSessionWorktrees, hostId: hostId, supported: state.supportsSessionWorktrees == true)
        setCapability(\.hostsSupportingSessionPinning, hostId: hostId, supported: state.supportsSessionPinning == true)
        if usageOverviewByHost[hostId] != state.usageOverview {
            usageOverviewByHost[hostId] = state.usageOverview
        }
        // An unrecognized raw value (newer host with a future mode) parses to
        // nil and clears the stored Host preference.
        let incomingSortMode = state.sidebarSortMode.flatMap(SidebarSortMode.init(rawValue:))
        if sidebarSortModeByHost[hostId] != incomingSortMode {
            sidebarSortModeByHost[hostId] = incomingSortMode
        }
        if var layouts = state.sessionTabLayouts {
            for (id, current) in roomTabLayoutsByHost[hostId] ?? [:] {
                if let incoming = layouts[id], incoming.revision < current.revision {
                    layouts[id] = current
                }
            }
            if roomTabLayoutsByHost[hostId] != layouts {
                roomTabLayoutsByHost[hostId] = layouts
            }
        } else if roomTabLayoutsByHost[hostId] != nil {
            roomTabLayoutsByHost.removeValue(forKey: hostId)
        }
        if let layouts = state.sharedTerminalLayouts {
            var accepted = layouts
            for (sessionName, current) in sharedTerminalLayoutsByHost[hostId] ?? [:] {
                if let incoming = accepted[sessionName], incoming.revision < current.revision {
                    accepted[sessionName] = current
                }
            }
            if sharedTerminalLayoutsByHost[hostId] != accepted {
                sharedTerminalLayoutsByHost[hostId] = accepted
            }
            setCapability(\.hostsSupportingSharedTerminalLayouts, hostId: hostId, supported: true)
        } else {
            if sharedTerminalLayoutsByHost[hostId] != nil {
                sharedTerminalLayoutsByHost.removeValue(forKey: hostId)
            }
            setCapability(\.hostsSupportingSharedTerminalLayouts, hostId: hostId, supported: false)
        }
        setCapability(\.hostsWithReceivedState, hostId: hostId, supported: true)

        if let incoming = state.agentModelShortcuts, let catalog {
            let windows = Set(catalog.routes.values.map { $0.identity.windowID })
            var accepted = incoming.filter { windows.contains($0.key) }
            for (id, current) in agentModelShortcutsByHost[hostId] ?? [:] {
                if let value = accepted[id], (value.revision ?? 0) < (current.revision ?? 0) {
                    accepted[id] = current
                }
            }
            if agentModelShortcutsByHost[hostId] != accepted {
                agentModelShortcutsByHost[hostId] = accepted
            }
        } else if agentModelShortcutsByHost[hostId] != nil {
            agentModelShortcutsByHost.removeValue(forKey: hostId)
        }

        // Open response forms ride `AgentSession.state` inside `paneStates`, so a
        // form that opened while we were disconnected is replayed for free as part
        // of the snapshot above — no separate reconcile needed.
    }

    private func setCapability(
        _ keyPath: ReferenceWritableKeyPath<RoomStore, Set<String>>,
        hostId: String,
        supported: Bool
    ) {
        guard self[keyPath: keyPath].contains(hostId) != supported else { return }
        if supported {
            self[keyPath: keyPath].insert(hostId)
        } else {
            self[keyPath: keyPath].remove(hostId)
        }
    }

    /// Clear all sessions and panes for a specific host
    public func clearRooms(for hostId: String) {
        latestSessionStateByHost.removeValue(forKey: hostId)
        sessionSnapshotIDsByHost.removeValue(forKey: hostId)
        agentModelShortcutsByHost.removeValue(forKey: hostId)
        resourceRoomsByHost.removeValue(forKey: hostId)
        workspaceCatalogsByHost.removeValue(forKey: hostId)
        paneStates = paneStates.filter { $0.key.pairId != hostId }
        lastTurnSummaryByPane = lastTurnSummaryByPane.filter { $0.key.pairId != hostId }
        lastAcceptedSnapshotByPane = lastAcceptedSnapshotByPane.filter { $0.key.pairId != hostId }
        pendingStatusByPane = pendingStatusByPane.filter { $0.key.pairId != hostId }

        worktreeRepositoriesByHost.removeValue(forKey: hostId)

        // Clear stored projects
        agentProjectsByHost.removeValue(forKey: hostId)
        launchAgentsByHost.removeValue(forKey: hostId)
        homeDirectoryByHost.removeValue(forKey: hostId)
        setCapability(\.hostsSupportingDirectoryBrowsing, hostId: hostId, supported: false)
        setCapability(\.hostsSupportingDirectoryCreation, hostId: hostId, supported: false)
        setCapability(\.hostsSupportingSessionWorktrees, hostId: hostId, supported: false)
        setCapability(\.hostsSupportingAgentWindowLaunch, hostId: hostId, supported: false)
        setCapability(\.hostsSupportingAgentFork, hostId: hostId, supported: false)
        setCapability(\.hostsSupportingAgentHandoff, hostId: hostId, supported: false)
        setCapability(\.hostsSupportingSameAgentContextFork, hostId: hostId, supported: false)
        setCapability(\.hostsSupportingAgentForkModelCustomization, hostId: hostId, supported: false)
        forkModelCustomizationPluginIDsByHost.removeValue(forKey: hostId)
        setCapability(\.hostsSupportingAgentRestart, hostId: hostId, supported: false)
        setCapability(\.hostsSupportingAgentLogout, hostId: hostId, supported: false)
        setCapability(\.hostsSupportingAgentForkDirectory, hostId: hostId, supported: false)
        setCapability(\.hostsSupportingSessionPinning, hostId: hostId, supported: false)
        usageOverviewByHost.removeValue(forKey: hostId)
        sidebarSortModeByHost.removeValue(forKey: hostId)
        roomTabLayoutsByHost.removeValue(forKey: hostId)
        sharedTerminalLayoutsByHost.removeValue(forKey: hostId)
        setCapability(\.hostsSupportingSharedTerminalLayouts, hostId: hostId, supported: false)
        setCapability(\.hostsWithReceivedState, hostId: hostId, supported: false)

        logger.info("Cleared all sessions for host: \(hostId)")
    }

    /// Get a session by host and pane ID
    public func session(for paneId: String, hostId: String) -> AgentSession? {
        paneStates[PaneKey(pairId: hostId, paneId: paneId)]?.agentSession
    }

    /// Get the pane state by host and pane ID
    public func paneState(for paneId: String, hostId: String) -> PaneState? {
        paneStates[PaneKey(pairId: hostId, paneId: paneId)]
    }

    /// The cached last-turn summary for a pane (issue #707), if the agent finished
    /// a turn with a message and nothing new has started since. Unlike the live
    /// `AgentState.doneWorking(summary:)`, this survives the `doneWorking → idle`
    /// flip that viewing triggers, so the reply-after-stop box can still show the
    /// agent's last message after the user navigates away and back.
    public func lastTurnSummary(for paneId: String, hostId: String) -> String? {
        lastTurnSummaryByPane[PaneKey(pairId: hostId, paneId: paneId)]?.text
    }

    /// Tracks the last-turn summary cache against an incoming agent state: a
    /// finished turn (`doneWorking`) stamps its message and owning conversation;
    /// a new turn (`working`) clears it. `idle` and the `awaiting*` states leave
    /// it untouched so the summary survives the `doneWorking → idle` flip that
    /// viewing triggers.
    private func updateLastTurnSummary(
        for key: PaneKey,
        from state: AgentState,
        pluginID: String,
        conversationID: String?,
        completionTurn: PluginWorkflowTurn?,
        legacyAttribution: LegacyAttributionContext? = nil
    ) {
        let normalizedConversation = conversationID?.isEmpty == false ? conversationID : nil
        switch state {
        case let .doneWorking(summary):
            if let summary, !summary.isEmpty {
                lastTurnSummaryByPane[key] = CachedTurnSummary(
                    text: summary,
                    pluginID: pluginID,
                    conversationID: normalizedConversation,
                    completionTurn: completionTurn,
                    legacyAttribution: normalizedConversation == nil ? legacyAttribution : nil
                )
            } else {
                // A message-less stop is still a new turn boundary: drop any
                // prior turn's summary so it isn't misattributed to this stop.
                lastTurnSummaryByPane.removeValue(forKey: key)
            }
        case .working:
            lastTurnSummaryByPane.removeValue(forKey: key)
        case .idle,
             .awaitingPlanApproval,
             .awaitingPermission,
             .awaitingReplies:
            break
        }
    }

    /// Returns whether an incoming pane snapshot was captured before a newer
    /// incremental status already received for this pane — covering both explicit
    /// conversation switches (newer Hosts with `conversationID`) and in-flight
    /// snapshots from older Hosts (3.1.50 without `conversationID`) across both
    /// cross-second and same-second transitions.
    private static func isStaleSnapshot(
        pending: PendingIncrementalStatus?,
        baseline: AcceptedSnapshotBaseline?,
        cached: CachedTurnSummary?,
        old: PaneState,
        incoming: PaneState
    ) -> Bool {
        if let oldWorkspace = old.workspaceIdentity, !oldWorkspace.isSamePane(as: incoming.workspaceIdentity) {
            return false
        }
        guard let incomingSession = incoming.agentSession else {
            return false
        }

        if let cached, isStalePreSwitchSnapshot(cached: cached, old: old, incoming: incoming) {
            return true
        }

        guard let pending, let nonIdleSecond = pending.latestNonIdleTimestampSecond else {
            return false
        }

        let incomingBaseline = AcceptedSnapshotBaseline(paneState: incoming)
        let incomingActivity = incomingBaseline.activitySecond

        if let incomingActivity {
            // A snapshot whose Host activity timestamp is at least 2 seconds older
            // than the latest non-idle incremental status was captured before that
            // status, regardless of whether the reply text happens to match (leaving
            // a 1-second margin for `T.999s` applyState -> `(T+1).000s` rollover).
            if incomingActivity < nonIdleSecond - 1 {
                return true
            }
            if incomingSession.state != .idle, incomingActivity < nonIdleSecond {
                // Any real non-idle transition occurring after `pending` cannot have
                // an earlier whole-second `lastAgentActivityAt`, and repeating the
                // earlier pre-status baseline is provably stale even on matching text.
                if incomingSession.state != pending.state || baseline?.matchesSessionStateAndQuestions(incomingBaseline) == true {
                    return true
                }
            }
        }

        // Same-second stale non-idle snapshot:
        // - When `incomingSession.state != pending.state`, compare session state
        //   without `pendingQuestionIDs` so an in-flight `.working` snapshot whose
        //   only delta is resolved questions cannot wipe a newer `.doneWorking`
        //   summary (`P2-13`).
        // - When `incomingSession.state == pending.state`, block only identical
        //   `.doneWorking` baselines (`repeat0`: `"Done" -> "Done"`) while letting
        //   repeated `.working` snapshots clear `pending` so subsequent question-only
        //   updates (`pendingQuestionIDs`) are never masked (`P2-12`).
        // Never reject a same-second, 1s-rollover, or nil-activity `.idle` snapshot:
        // `markRoomHandled` does not advance `lastAgentActivityAt`.
        let isDoneWorking = if case .doneWorking = incomingSession.state {
            true
        } else {
            false
        }
        if
            let baseline,
            incomingSession.state != .idle,
            incomingActivity != nil {
            if incomingSession.state != pending.state, baseline.matchesSessionState(incomingBaseline) {
                return true
            }
            if isDoneWorking, baseline.matchesSessionStateAndQuestions(incomingBaseline) {
                return true
            }
        }

        return false
    }

    /// Evaluates whether an accepted `.idle` snapshot provides positive evidence
    /// that an unattributed legacy summary (`conversationID == nil`) belongs to
    /// `incomingConversation`, without misattributing a delayed pre-status `.idle`
    /// snapshot of an earlier conversation or discarding attribution evidence when
    /// a delayed pre-status snapshot is skipped.
    private static func evaluateLegacySummaryConfirmation(
        cached: CachedTurnSummary,
        incomingConversation: String,
        incomingTurn: PluginWorkflowTurn?,
        incomingRecap: SessionRecap?,
        incomingTelemetry: SessionTelemetry?,
        incomingCLISessionState: CLIRoomState?,
        incomingActivity: TimeInterval?,
        snapshotMayPredateRecentStatus: Bool,
        previousBaseline: AcceptedSnapshotBaseline?
    ) -> LegacySummaryConfirmation {
        // When the completion status carried a native turn ID (Codex / Claude Code
        // Stop hooks on 3.1.50+), `markHandled()` preserves that turn on the read
        // `.idle` snapshot, whereas delayed old-conversation snapshots and newly
        // switched conversations carry a different or nil turn.
        if let cachedTurn = cached.completionTurn {
            return incomingTurn == cachedTurn ? .confirmed : .none(skippedPreStatusSnapshot: false)
        }
        if previousBaseline?.conversationID != incomingConversation {
            return .confirmed
        }
        guard let attribution = cached.legacyAttribution else {
            return .none(skippedPreStatusSnapshot: false)
        }
        // `applyState(.doneWorking, completionTurn: nil)` clears any prior turn ID
        // on the Host, so a snapshot still carrying one (or marked as a preempted
        // Viewer refresh) predates this completion and must not claim ownership for
        // the old conversation. Retain `legacyAttribution` for the real post-read
        // snapshot.
        if incomingTurn != nil || snapshotMayPredateRecentStatus {
            return .none(skippedPreStatusSnapshot: true)
        }
        let preBaseline = attribution.preStatusBaseline
        let incomingRecapSummary = incomingRecap?.summary?.isEmpty == false ? incomingRecap?.summary : nil
        let activityStrictlyAdvanced = if let incomingActivity, let previousActivity = preBaseline.activitySecond {
            incomingActivity > previousActivity
        } else {
            false
        }
        // On 3.1.50+, `AppCoordinator` stamps `SessionRecap(telemetry:summary:)`
        // on every `.doneWorking(summary)` whenever cumulative telemetry is
        // positive (`tokensUsed > 0`). Thus when both the pre-status baseline and
        // this same-conversation snapshot carry positive telemetry:
        // - A missing recap or one whose summary mismatches `cached.text`
        //   provably predates this completion.
        // - Replaying `preBaseline.recap` verbatim without advancing activity
        //   while its recorded counters lag `preBaseline.telemetry` on any
        //   non-reset counter also provably predates this completion (`P2-07`:
        //   same-text reply with late usage).
        // Conversely, a newly stamped matching recap (`incomingRecap !=
        // preBaseline.recap`) was written after `preBaseline` and must confirm
        // `A` even if `OTLPTelemetryAccumulator` eviction reset A's counters and
        // post-completion usage later climbed back to `>= preStatus` (`P2-09`).
        if
            let preTelemetry = preBaseline.telemetry,
            preTelemetry.tokensUsed > 0,
            let incomingTelemetry,
            incomingTelemetry.tokensUsed > 0 {
            if incomingRecapSummary != cached.text {
                return .none(skippedPreStatusSnapshot: true)
            }
            if
                incomingRecap == preBaseline.recap,
                !activityStrictlyAdvanced,
                Self.recapPredatesTelemetry(incomingRecap, preStatus: preTelemetry, incoming: incomingTelemetry) {
                return .none(skippedPreStatusSnapshot: true)
            }
        }
        // When telemetry produced a recap on 3.1.50, `applyRecap` stamps the turn's
        // summary and cumulative usage verbatim and `markHandled()` preserves it on
        // `.idle`. Any change in the recap (text or usage counters) matching
        // `cached.text` positively attributes this turn to `incomingConversation`.
        if
            let incomingRecap,
            let incomingRecapSummary,
            incomingRecapSummary == cached.text,
            incomingRecap != preBaseline.recap {
            return .confirmed
        }
        // Without positive telemetry, a contradicting non-empty recap still
        // identifies a pre-status snapshot on first sight; only a clean follow-up
        // carrying `preBaseline.recap` verbatim after skipping a pre-status
        // snapshot may fall through.
        if let incomingRecapSummary, incomingRecapSummary != cached.text {
            let untouchedPriorRecapAfterSkippedSnapshot =
                attribution.skippedPreStatusSnapshot &&
                incomingRecap == preBaseline.recap
            if !untouchedPriorRecapAfterSkippedSnapshot {
                return .none(skippedPreStatusSnapshot: true)
            }
        }
        if preBaseline.state == .working {
            return .confirmed
        }
        // Both `markHandled()` and `setCLISessionState()` preserve an existing
        // `completionTurn`, whereas `applyState(.doneWorking, completionTurn: nil)`
        // clears it. Seeing a prior non-nil turn vanish on the same conversation
        // positively confirms the turn-less completion even if the user set a
        // manual room override before the first post-read snapshot shipped.
        if preBaseline.completionTurn != nil, incomingTurn == nil {
            return .confirmed
        }
        if let incomingActivity {
            if let previousActivity = preBaseline.activitySecond {
                if incomingActivity > previousActivity {
                    return .confirmed
                }
            } else {
                return .confirmed
            }
        }
        // Same-second or 1-second send-rollover consecutive direct read on an
        // already-idle conversation whose previous summary was confirmed on
        // `incomingConversation`.
        // - A non-nil `cliSessionState` here (where neither state, activity, nor
        //   recap advanced) indicates a pre-status manual room-state broadcast
        //   (`applyState(.doneWorking)` clears `cliSessionState` to `nil`), so
        //   skip it while retaining `legacyAttribution`.
        // - A 1-second delta with unchanged activity always confirms tentatively
        //   (even after an earlier skipped snapshot, e.g. when a 3.1.50 Host shares
        //   one pre-status build across a broadcast and Viewer refresh) so an
        //   immediately following switch whose activity advanced to
        //   `statusTimestampSecond` can reclaim ownership, while silent switches
        //   (unchanged activity) clear.
        if
            preBaseline.state == .idle,
            attribution.replacedConfirmedConversationID == incomingConversation,
            let incomingActivity,
            incomingActivity == preBaseline.activitySecond,
            attribution.statusTimestampSecond >= incomingActivity {
            if incomingCLISessionState != nil {
                return .none(skippedPreStatusSnapshot: true)
            }
            let delta = attribution.statusTimestampSecond - incomingActivity
            if delta == 0 {
                return .confirmed
            }
            if delta == 1 {
                return .tentativeRollover(attribution.statusTimestampSecond)
            }
        }
        return .none(skippedPreStatusSnapshot: false)
    }

    private static func recapPredatesTelemetry(
        _ recap: SessionRecap?,
        preStatus: SessionTelemetry,
        incoming: SessionTelemetry
    ) -> Bool {
        guard let recap else { return true }
        return (incoming.tokensUsed >= preStatus.tokensUsed && recap.tokensUsed < preStatus.tokensUsed) ||
            (incoming.costUSD >= preStatus.costUSD && recap.costUSD < preStatus.costUSD) ||
            (incoming.toolInvocations >= preStatus.toolInvocations && recap.toolInvocations < preStatus.toolInvocations) ||
            (incoming.commitCount >= preStatus.commitCount && recap.commitCount < preStatus.commitCount) ||
            (incoming.pullRequestCount >= preStatus.pullRequestCount && recap.pullRequestCount < preStatus.pullRequestCount) ||
            (incoming.activeTimeSeconds >= preStatus.activeTimeSeconds && recap.activeTimeSeconds < preStatus.activeTimeSeconds) ||
            (incoming.linesAdded >= preStatus.linesAdded && recap.linesAdded < preStatus.linesAdded) ||
            (incoming.linesRemoved >= preStatus.linesRemoved && recap.linesRemoved < preStatus.linesRemoved)
    }

    /// Returns whether an incoming snapshot still describes the pre-switch
    /// conversation on the same physical pane while `cached` already holds a
    /// newer conversation's summary received via incremental status.
    private static func isStalePreSwitchSnapshot(
        cached: CachedTurnSummary,
        old: PaneState,
        incoming: PaneState
    ) -> Bool {
        if let oldWorkspace = old.workspaceIdentity, !oldWorkspace.isSamePane(as: incoming.workspaceIdentity) {
            return false
        }
        guard
            let cachedConversation = cached.conversationID, !cachedConversation.isEmpty,
            let oldConversation = old.claudeSessionID, !oldConversation.isEmpty,
            let incomingConversation = incoming.claudeSessionID, !incomingConversation.isEmpty else {
            return false
        }
        return oldConversation == incomingConversation && cachedConversation != incomingConversation
    }

    /// Returns whether an updated snapshot invalidates `cached` because the pane
    /// represents a different physical pane, process incarnation, plugin, or
    /// conversation — while preserving a summary that already belongs to the
    /// incoming conversation/plugin (e.g. when a new conversation's incremental
    /// completion arrived ahead of its first full snapshot).
    private static func shouldInvalidateCachedSummary(
        _ cached: CachedTurnSummary,
        from old: PaneState,
        to incoming: PaneState,
        pending: PendingIncrementalStatus?
    ) -> Bool {
        if let oldWorkspace = old.workspaceIdentity, !oldWorkspace.isSamePane(as: incoming.workspaceIdentity) {
            return true
        }
        let oldPlugin = old.agentSession?.pluginID
        let incomingPlugin = incoming.agentSession?.pluginID
        let oldConversation = old.claudeSessionID?.isEmpty == false ? old.claudeSessionID : nil
        let incomingConversation = incoming.claudeSessionID?.isEmpty == false ? incoming.claudeSessionID : nil
        let cachedMatchesNewPlugin =
            incomingPlugin != nil &&
            incomingPlugin != oldPlugin &&
            cached.pluginID == incomingPlugin
        let cachedMatchesNewConversation =
            incomingConversation != nil &&
            incomingConversation != oldConversation &&
            cached.conversationID == incomingConversation
        // On 3.1.50 legacy Hosts, `markRoomHandled` never emits `status(.idle)`,
        // so a standalone `.idle` status with no new completion signals `SessionStart`.
        // Likewise, when the cached summary carries a native `completionTurn`, a
        // snapshot for another conversation with a different (or nil) turn cannot
        // belong to that completion.
        let standaloneIdlePending = pending?.state == .idle && pending?.completionCount == 0
        let turnMismatchOnSwitch =
            cached.completionTurn != nil &&
            incoming.agentSession?.completionTurn != cached.completionTurn
        let cachedIsUnconfirmedLegacyForSamePlugin =
            cached.conversationID == nil &&
            incomingPlugin != nil &&
            cached.pluginID == incomingPlugin &&
            !standaloneIdlePending &&
            !turnMismatchOnSwitch
        let incomingActivity = incoming.lastAgentActivityAt.map { $0.timeIntervalSince1970.rounded(.down) }
        let oldActivity = old.lastAgentActivityAt.map { $0.timeIntervalSince1970.rounded(.down) }
        let tentativeRolloverReclaimedBySwitch: Bool = {
            guard
                let rolloverSecond = cached.tentativeRolloverSecond,
                incoming.agentSession?.state == .idle,
                incomingPlugin != nil,
                cached.pluginID == incomingPlugin,
                incomingConversation != nil,
                incomingConversation != oldConversation,
                !standaloneIdlePending,
                !turnMismatchOnSwitch,
                incoming.agentSession?.completionTurn == nil,
                let incomingActivity,
                incomingActivity >= rolloverSecond else {
                return false
            }
            if let oldActivity, incomingActivity <= oldActivity {
                return false
            }
            if
                let recapSummary = incoming.recap?.summary,
                !recapSummary.isEmpty,
                recapSummary != cached.text {
                return false
            }
            return true
        }()

        if let oldPlugin, incomingPlugin != oldPlugin, cached.pluginID != incomingPlugin {
            return true
        }
        if oldConversation != nil, incomingConversation != oldConversation {
            if let incomingConversation {
                if
                    cached.conversationID != incomingConversation,
                    !cachedIsUnconfirmedLegacyForSamePlugin,
                    !tentativeRolloverReclaimedBySwitch {
                    return true
                }
            } else if !(cached.conversationID == nil && cachedMatchesNewPlugin) {
                return true
            }
        }
        if
            let oldRuntime = old.agentSession?.processRuntimeID, !oldRuntime.isEmpty,
            incoming.agentSession?.processRuntimeID != oldRuntime,
            !cachedMatchesNewConversation,
            !cachedMatchesNewPlugin,
            !(cachedIsUnconfirmedLegacyForSamePlugin && incomingConversation != nil && incomingConversation != oldConversation),
            !tentativeRolloverReclaimedBySwitch {
            return true
        }
        return false
    }

    /// Check if a pane is currently active (has an agent session)
    public func isPaneActive(paneId: String, hostId: String) -> Bool {
        paneStates[PaneKey(pairId: hostId, paneId: paneId)]?.agentSession != nil
    }

    /// Check if yolo mode is enabled for a pane (as reported by the host)
    public func isYoloModeEnabled(paneId: String, hostId: String) -> Bool {
        paneStates[PaneKey(pairId: hostId, paneId: paneId)]?.yoloMode ?? false
    }

    /// Marks a session as handled (user has seen it) locally. Only a finished
    /// session (`doneWorking`) goes idle; an `awaiting*` form is owed an explicit
    /// response so it survives viewing — the guard now lives inside
    /// `AgentSession.markHandled`.
    @discardableResult
    public func markRoomHandled(paneId: String, hostId: String, completion: MarkHandled? = nil) -> Bool {
        let key = PaneKey(pairId: hostId, paneId: paneId)
        guard let pane = paneStates[key], completion?.matches(pane) != false else { return false }
        paneStates[key]?.agentSession?.markHandled()
        return true
    }

    /// A chat read is committed locally before synchronization, like terminal reads.
    public func acknowledgeChatReply(_ completion: MarkHandled, connection: ViewerConnection) {
        guard
            let instance = completion.expectedInstance,
            let binding = chatReplyReadBinding(instance: instance, connection: connection) else { return }
        guard markRoomHandled(paneId: instance.paneID, hostId: connection.id, completion: completion) else { return }
        Task {
            if case let .failure(error) = await connection.sendCommand(completion, paneId: instance.paneID, inputBinding: binding) {
                logger.warning("Could not synchronize the viewed Agent reply: \(error)")
            }
        }
    }

    func chatReplyReadBinding(instance: AgentWorkflowInstance?, connection: ViewerConnection?) -> ViewerWorkspaceInputBinding? {
        guard
            let instance, let connection, connection.isHostConnected, connection.isRelayConnected,
            connection.relayClient.workspaceInputState.supportsConditionalMarkHandled else { return nil }
        let binding = connection.relayClient.workspaceInputState.binding(paneID: instance.paneID)
        do {
            _ = try binding.expectedPane(current: .pane(pairID: connection.id, hostID: instance.hostID, identity: instance.workspacePane))
        } catch { return nil }
        return binding
    }

    // MARK: - Plugin Presentations

    /// Full-replace the plugin presentation cache from a `plugin_presentations`
    /// push. Always the complete enabled set (spec §7.2/§7.3).
    public func handlePluginPresentations(_ message: PluginPresentationsMessage) {
        presentationsByPluginID = Dictionary(
            message.presentations.map { ($0.id, $0) },
            uniquingKeysWith: { _, last in last }
        )
        launchAgentsByHost[message.pairId] = presentationsByPluginID.values
            .map {
                RoomLaunchAgent(
                    id: $0.id,
                    name: $0.displayName,
                    providers: $0.providers ?? [],
                    defaultProviderID: $0.defaultProviderID
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The presentation for a plugin id, if cached.
    public func presentation(forPluginID pluginID: String) -> PluginPresentation? {
        presentationsByPluginID[pluginID]
    }

    public func launchAgents(for hostId: String) -> [RoomLaunchAgent] {
        launchAgentsByHost[hostId] ?? []
    }

    /// Both Viewer platforms must gate the optional plugin field; old Hosts
    /// would otherwise silently create an ordinary shell instead of an agent.
    public func agentWindowLaunchUnavailableReason(hostID: String, isConnected: Bool) -> String? {
        guard isConnected else {
            return "Host is offline. Reconnect before starting an agent."
        }
        guard hostsSupportingAgentWindowLaunch.contains(hostID) else {
            return "Update this Host to create Agent tabs. New Terminal is still available."
        }
        return nil
    }

    public func agentRestartUnavailableReason(hostID: String, isConnected: Bool, logoutBeforeResume: Bool = false) -> String? {
        guard isConnected else { return "Host is offline. Reconnect before restarting an Agent." }
        guard hasReceivedState(for: hostID) else { return "Wait for the Host's room state before restarting an Agent." }
        guard hostsSupportingAgentRestart.contains(hostID) else { return "Update this Host to exit and resume Agent conversations." }
        if logoutBeforeResume, !hostsSupportingAgentLogout.contains(hostID) {
            return "Update this Host to log out and resume Agent conversations."
        }
        return nil
    }

    public func agentForkUnavailableReason(
        hostID: String,
        isConnected: Bool,
        requiresDirectory: Bool = false,
        requiresHandoff: Bool = false,
        requiresModelCustomization: Bool = false,
        pluginID: String? = nil
    ) -> String? {
        guard isConnected else { return "Host is offline. Reconnect before forking an Agent." }
        guard hostsSupportingAgentFork.contains(hostID) else { return "Update this Host to fork Agent conversations." }
        if requiresDirectory, !hostsSupportingAgentForkDirectory.contains(hostID) {
            return "Update this Host to fork into another directory."
        }
        if requiresHandoff, !hostsSupportingAgentHandoff.contains(hostID) {
            return "Update this Host to hand off conversations across Agents."
        }
        if requiresModelCustomization {
            let allowed = forkModelCustomizationPluginIDs(for: hostID)
            let supported = pluginID.map { allowed.contains($0) } ?? !allowed.isEmpty
            if !supported {
                return "Update this Host to customize Model and Reasoning Effort when Forking."
            }
        }
        return nil
    }

    // MARK: - Response Storage (iOS only)

    #if os(iOS)
        /// Stored responses for interactive response requests, keyed by the
        /// request id of the originating `AgentResponseRequest`. iOS-only because
        /// only the iOS app has the interactive response flow.
        private var requestResponses: [String: ResponseType] = [:]

        /// Get the stored response for a request id, if any.
        public func response(forRequestID requestID: String) -> ResponseType? {
            requestResponses[requestID]
        }

        /// Store a response for a request id.
        public func setResponse(_ response: ResponseType?, forRequestID requestID: String) {
            if let response {
                requestResponses[requestID] = response
            } else {
                requestResponses.removeValue(forKey: requestID)
            }
        }
    #endif
}
