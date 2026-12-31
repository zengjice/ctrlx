import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCommon
import CtrlxNetworking
import Foundation

/// Snapshot of user-driven workspace navigation, focus, and split state used to
/// detect any navigation or split change that occurred while Quick Fork was in flight
/// (including round-trip switches such as `A -> B -> A` or closing and reopening a split).
/// Deliberately excludes `WorkbenchTabStore`'s recovery interaction counter so
/// in-place clicks/right-clicks inside a remote terminal never trigger false interruption.
struct QuickForkInteractionSnapshot: Equatable, Sendable {
    let hostID: String?
    let sessionName: String?
    let activeTerminalWindowID: String?
    let isRightPaneFocused: Bool
    let isSplit: Bool
    let rightSide: Set<TabDragPayload>
    let selectedRight: TabDragPayload?
    let focusedPaneID: String?
    let detachedSelectionRevision: Int?
    let navigationRevision: Int

    func differsInUserIntent(from initial: Self) -> Bool {
        if
            hostID != initial.hostID
            || sessionName != initial.sessionName
            || activeTerminalWindowID != initial.activeTerminalWindowID
            || isRightPaneFocused != initial.isRightPaneFocused
            || isSplit != initial.isSplit
            || rightSide != initial.rightSide
            || selectedRight != initial.selectedRight
            || detachedSelectionRevision != initial.detachedSelectionRevision
            || navigationRevision != initial.navigationRevision {
            return true
        }
        if let initialPane = initial.focusedPaneID, let currentPane = focusedPaneID, currentPane != initialPane {
            return true
        }
        return false
    }
}

/// Identifies a tmux server and session incarnation so runtime window/pane IDs
/// recorded for Quick Fork never leak across a tmux restart or recreated room.
struct QuickForkInstanceScope: Hashable, Sendable {
    let hostID: String?
    let sessionName: String
    let serverID: String?
    let sessionID: UUID?

    init(
        hostID: String?,
        sessionName: String,
        serverID: String? = nil,
        sessionID: UUID? = nil
    ) {
        self.hostID = hostID
        self.sessionName = sessionName
        self.serverID = serverID
        self.sessionID = sessionID
    }

    func matches(
        hostID: String?,
        sessionName: String,
        serverID: String?,
        sessionID: UUID?
    ) -> Bool {
        guard self.hostID == hostID, self.sessionName == sessionName, self.serverID == serverID else {
            return false
        }
        if let expectedSession = self.sessionID, let liveSession = sessionID, expectedSession != liveSession {
            return false
        }
        return true
    }

    /// Resolves the live tmux instance scope for a snapshot window. When a newly
    /// created window's first frame lacks `workspaceIdentity` (e.g. a concurrent
    /// refresh between identity assignment and re-query), falls back to the
    /// same-frame Room's unique verified identity while preserving cross-server
    /// and recreated-room isolation.
    static func resolve(
        hostID: String?,
        sessionName: String,
        activeIdentities: [WorkspacePaneIdentity],
        roomIdentities: [WorkspacePaneIdentity],
        fallbackServerID: String? = nil
    ) -> Self {
        if let active = uniqueIdentity(in: activeIdentities) {
            return Self(hostID: hostID, sessionName: sessionName, serverID: active.serverID, sessionID: active.sessionID)
        }
        let room = uniqueIdentity(in: roomIdentities)
        let serverID = fallbackServerID ?? room?.serverID
        let sessionID = (serverID != nil && room?.serverID == serverID) ? room?.sessionID : nil
        return Self(hostID: hostID, sessionName: sessionName, serverID: serverID, sessionID: sessionID)
    }

    private static func uniqueIdentity(in identities: [WorkspacePaneIdentity]) -> (serverID: String, sessionID: UUID?)? {
        let servers = Set(identities.map(\.serverID))
        guard servers.count == 1, let serverID = servers.first else { return nil }
        let sessions = Set(identities.map(\.sessionID))
        return (serverID, sessions.count == 1 ? sessions.first : nil)
    }
}

/// Identifies a window created by Quick Fork so trailing tmux active-window
/// snapshots for that window do not hijack user selection via `followsActive`.
struct QuickForkCreatedWindowKey: Hashable, Sendable {
    let scope: QuickForkInstanceScope
    let windowID: String
}

/// Identifies a Host-confirmed pane created by Quick Fork so late-arriving
/// window snapshots after `.notVisibleYet` still avoid stealing focus via `followsActive`.
struct QuickForkCreatedPaneKey: Hashable, Sendable {
    let scope: QuickForkInstanceScope
    let paneID: String
}

/// Tracks an active Quick Fork request across asynchronous Host creation and
/// tmux pane snapshot reconciliation.
struct QuickForkTracking: Equatable, Sendable {
    let requestID: UUID
    let origin: QuickForkOrigin
    let initialSnapshot: QuickForkInteractionSnapshot
    var didUserInterrupt = false
    var isInFlight = true
    var createdWindowID: String?

    mutating func observe(_ snapshot: QuickForkInteractionSnapshot) {
        guard isInFlight, !didUserInterrupt else { return }
        if snapshot.differsInUserIntent(from: initialSnapshot) {
            didUserInterrupt = true
        }
    }

    mutating func markUserInterrupted() {
        guard isInFlight else { return }
        didUserInterrupt = true
    }
}

/// Coordinates Quick Fork with `MainView`'s local and remote `followsActive`
/// reconciliation across both the main window and detached windows so tmux's
/// automatic activation of Quick Fork's `new-window` neither overwrites a
/// user-selected tab nor suppresses unrelated concurrent or post-restart windows.
struct QuickForkActiveWindowGuard: Equatable, Sendable {
    private struct InFlightFork: Equatable, Sendable {
        let scope: QuickForkInstanceScope
        let expectedWindowName: String?
        var returnedToMain: Set<DetachedTerminalTarget> = []
    }

    private struct RecentExpectedWindow: Equatable, Sendable {
        let scope: QuickForkInstanceScope
        let windowName: String
    }

    private var inFlight: [UUID: InFlightFork] = [:]
    private var recentExpectedWindows: [RecentExpectedWindow] = []
    private var recentCreatedWindows: [QuickForkCreatedWindowKey] = []
    private var recentCreatedPanes: [QuickForkCreatedPaneKey] = []

    mutating func begin(
        requestID: UUID,
        hostID: String?,
        sessionName: String,
        serverID: String? = nil,
        sessionID: UUID? = nil,
        expectedWindowName: String? = nil
    ) {
        inFlight[requestID] = InFlightFork(
            scope: QuickForkInstanceScope(
                hostID: hostID,
                sessionName: sessionName,
                serverID: serverID,
                sessionID: sessionID
            ),
            expectedWindowName: expectedWindowName
        )
    }

    mutating func recordCreatedPane(
        hostID: String?,
        sessionName: String,
        serverID: String? = nil,
        sessionID: UUID? = nil,
        paneID: String
    ) {
        let key = QuickForkCreatedPaneKey(
            scope: QuickForkInstanceScope(
                hostID: hostID,
                sessionName: sessionName,
                serverID: serverID,
                sessionID: sessionID
            ),
            paneID: paneID
        )
        recentCreatedPanes.removeAll { $0 == key }
        recentCreatedPanes.append(key)
        if recentCreatedPanes.count > 8 {
            recentCreatedPanes.removeFirst(recentCreatedPanes.count - 8)
        }
    }

    mutating func recordCreated(
        hostID: String?,
        sessionName: String,
        serverID: String? = nil,
        sessionID: UUID? = nil,
        windowID: String
    ) {
        let key = QuickForkCreatedWindowKey(
            scope: QuickForkInstanceScope(
                hostID: hostID,
                sessionName: sessionName,
                serverID: serverID,
                sessionID: sessionID
            ),
            windowID: windowID
        )
        recentCreatedWindows.removeAll { $0 == key }
        recentCreatedWindows.append(key)
        if recentCreatedWindows.count > 8 {
            recentCreatedWindows.removeFirst(recentCreatedWindows.count - 8)
        }
    }

    mutating func end(requestID: UUID) {
        guard let finished = inFlight.removeValue(forKey: requestID) else { return }
        // Retain the timestamped expected window name briefly after request completion
        // so partial failures (tmux window created, agent launch failed) or remote
        // timeouts whose snapshots arrive late still do not hijack user selection.
        if let expectedWindowName = finished.expectedWindowName, !expectedWindowName.isEmpty {
            let entry = RecentExpectedWindow(scope: finished.scope, windowName: expectedWindowName)
            recentExpectedWindows.removeAll { $0 == entry }
            recentExpectedWindows.append(entry)
            if recentExpectedWindows.count > 8 {
                recentExpectedWindows.removeFirst(recentExpectedWindows.count - 8)
            }
        }
    }

    mutating func recordUserReturnedToMain(_ target: DetachedTerminalTarget) {
        for id in inFlight.keys where inFlight[id]?.scope.hostID == target.hostID {
            inFlight[id]?.returnedToMain.insert(target)
        }
    }

    mutating func clearUserReturnedToMain(_ target: DetachedTerminalTarget) {
        for id in inFlight.keys where inFlight[id]?.scope.hostID == target.hostID {
            inFlight[id]?.returnedToMain.remove(target)
        }
    }

    func wasExplicitlyReturnedToMain(requestID: UUID?, hostID: String?, windowID: String) -> Bool {
        guard
            let requestID,
            let target = DetachedTerminalTarget(hostID: hostID, windowID: windowID) else { return false }
        return inFlight[requestID]?.returnedToMain.contains(target) == true
    }

    func shouldFollowActive(
        baseFollowsActive: Bool,
        hostID: String?,
        sessionName: String,
        serverID: String? = nil,
        sessionID: UUID? = nil,
        previousWindowIDs: Set<String>,
        newActiveWindowID: String?,
        newActiveWindowName: String? = nil,
        newActiveWindowPaneIDs: Set<String> = []
    ) -> Bool {
        guard baseFollowsActive, let newActiveWindowID else { return baseFollowsActive }
        guard !previousWindowIDs.contains(newActiveWindowID) else { return baseFollowsActive }
        if let newActiveWindowName {
            if inFlight.values.contains(where: {
                $0.expectedWindowName == newActiveWindowName
                    && $0.scope.matches(hostID: hostID, sessionName: sessionName, serverID: serverID, sessionID: sessionID)
            }) {
                return false
            }
            if recentExpectedWindows.contains(where: {
                $0.windowName == newActiveWindowName
                    && $0.scope.matches(hostID: hostID, sessionName: sessionName, serverID: serverID, sessionID: sessionID)
            }) {
                return false
            }
        }
        if newActiveWindowPaneIDs.contains(where: { paneID in
            recentCreatedPanes.contains {
                $0.paneID == paneID
                    && $0.scope.matches(hostID: hostID, sessionName: sessionName, serverID: serverID, sessionID: sessionID)
            }
        }) {
            return false
        }
        if recentCreatedWindows.contains(where: {
            $0.windowID == newActiveWindowID
                && $0.scope.matches(hostID: hostID, sessionName: sessionName, serverID: serverID, sessionID: sessionID)
        }) {
            return false
        }
        return baseFollowsActive
    }
}

enum QuickForkOwnershipResolution: Equatable, Sendable {
    /// Proceed with `decision`, calling `adopt(select: decision.selectsDetachedWindow)`
    /// only when `needsAdoption` is true.
    case proceed(decision: QuickForkPlacementDecision, needsAdoption: Bool)
    /// Another window already claimed the newly created Fork tab (or the user
    /// explicitly returned it to the main window); leave it there and report
    /// background completion without reclaiming or refocusing it.
    case claimedElsewhere
}

/// Captures the user's active workbench state at the instant Quick Fork is invoked
/// so completion can honor any navigation, focus, or split changes made while waiting.
struct QuickForkOrigin: Equatable, Sendable {
    let hostID: String?
    let sessionName: String
    let sourceWindowID: String
    let sourceOnRight: Bool
    let wasSplit: Bool
    let opensInSplit: Bool
    let focusedPaneID: String?

    func placementDecision(live: QuickForkLiveState, didUserInterrupt: Bool = false) -> QuickForkPlacementDecision {
        guard
            !didUserInterrupt,
            live.hostID == hostID,
            live.sessionName == sessionName,
            live.ownsSourceWindow,
            live.activeTerminalWindowID == sourceWindowID,
            live.isRightPaneFocused == sourceOnRight,
            live.isSplit == wasSplit else {
            return .background
        }
        if let focusedPaneID, let livePaneID = live.focusedPaneID, livePaneID != focusedPaneID {
            return .background
        }
        if opensInSplit {
            return .foregroundSplitBesideSource
        }
        if sourceOnRight {
            return live.sourceStillOnRight ? .foregroundRightTab : .background
        }
        return .foregroundLeftTab
    }

    func resolveOwnership(
        currentWorkspaceID: UUID?,
        createdWindowOwnerID: UUID?,
        wasExplicitlyReturnedToMain: Bool = false,
        live: QuickForkLiveState,
        didUserInterrupt: Bool = false
    ) -> QuickForkOwnershipResolution {
        if let currentWorkspaceID {
            if let createdWindowOwnerID, createdWindowOwnerID != currentWorkspaceID {
                return .claimedElsewhere
            }
            if createdWindowOwnerID == nil, wasExplicitlyReturnedToMain {
                return .claimedElsewhere
            }
            let decision = placementDecision(live: live, didUserInterrupt: didUserInterrupt)
            return .proceed(decision: decision, needsAdoption: createdWindowOwnerID == nil)
        }
        if createdWindowOwnerID != nil {
            return .claimedElsewhere
        }
        let decision = placementDecision(live: live, didUserInterrupt: didUserInterrupt)
        return .proceed(decision: decision, needsAdoption: false)
    }
}

struct QuickForkLiveState: Equatable, Sendable {
    let hostID: String?
    let sessionName: String?
    let activeTerminalWindowID: String?
    let isRightPaneFocused: Bool
    let isSplit: Bool
    let ownsSourceWindow: Bool
    let sourceStillOnRight: Bool
    let focusedPaneID: String?
}

enum QuickForkPlacementDecision: Equatable, Sendable {
    case foregroundSplitBesideSource
    case foregroundLeftTab
    case foregroundRightTab
    case background

    /// Only a left/single-pane foreground tab may advance a detached window's
    /// whole-window selection; right-pane, split, and background completions
    /// must preserve the existing left selection.
    var selectsDetachedWindow: Bool {
        self == .foregroundLeftTab
    }

    var presentationOutcome: AgentForkPresentationOutcome {
        self == .background ? .createdInBackground : .presentedForeground
    }
}

enum AgentForkPresentationOutcome: Equatable, Sendable {
    case presentedForeground
    case createdInBackground
    case notVisibleYet
}

struct QuickForkProgressState: Equatable, Identifiable, Sendable {
    enum Phase: Equatable, Sendable {
        case forking
        case completed(inBackground: Bool)
    }

    static let completionDismissDelay: Duration = .milliseconds(750)

    let id: UUID
    let sourceTabName: String
    let opensInSplit: Bool
    let phase: Phase

    init(
        id: UUID = UUID(),
        sourceTabName: String,
        opensInSplit: Bool,
        phase: Phase
    ) {
        self.id = id
        self.sourceTabName = sourceTabName
        self.opensInSplit = opensInSplit
        self.phase = phase
    }

    var isForking: Bool {
        phase == .forking
    }

    var title: String {
        switch phase {
        case .forking: "Forking \(sourceTabName)…"
        case .completed: "Forked \(sourceTabName)"
        }
    }

    var subtitle: String {
        switch phase {
        case .forking:
            opensInSplit ? "Split View" : "New Tab"
        case .completed(inBackground: true):
            "Created in background"
        case .completed(inBackground: false):
            opensInSplit ? "Opened in split" : "Opened in new tab"
        }
    }

    func completed(inBackground: Bool) -> Self {
        Self(
            id: id,
            sourceTabName: sourceTabName,
            opensInSplit: opensInSplit,
            phase: .completed(inBackground: inBackground)
        )
    }

    /// Starts a new Quick Fork progress state unless one is already in flight.
    /// Allows immediate re-trigger while a previous completion banner is fading out.
    static func begin(
        current: Self?,
        sourceTabName: String,
        opensInSplit: Bool,
        id: UUID = UUID()
    ) -> Self? {
        guard current?.isForking != true else { return nil }
        return Self(id: id, sourceTabName: sourceTabName, opensInSplit: opensInSplit, phase: .forking)
    }

    static func finish(
        current: Self?,
        requestID: UUID,
        outcome: AgentForkPresentationOutcome
    ) -> Self? {
        guard let current, current.id == requestID else { return current }
        switch outcome {
        case .presentedForeground:
            return current.completed(inBackground: false)
        case .createdInBackground:
            return current.completed(inBackground: true)
        case .notVisibleYet:
            return nil
        }
    }

    static func fail(current: Self?, requestID: UUID) -> Self? {
        guard let current, current.id == requestID else { return current }
        return nil
    }

    static func dismissIfMatching(current: Self?, requestID: UUID) -> Self? {
        guard let current, current.id == requestID, !current.isForking else { return current }
        return nil
    }
}

/// Quick Fork has no form: only its new tab name differs from the source setup.
enum AgentForkShortcut {
    struct Target: Sendable {
        let source: AgentForkSource
        let tabName: String
        let hostID: String?
        let inputState: ViewerWorkspaceInputState?
        let sourceOnRight: Bool
        let wasSplit: Bool
        let opensInSplit: Bool
        let focusedPaneID: String?

        init(
            source: AgentForkSource,
            tabName: String,
            hostID: String?,
            inputState: ViewerWorkspaceInputState?,
            sourceOnRight: Bool = false,
            wasSplit: Bool = false,
            opensInSplit: Bool = false,
            focusedPaneID: String? = nil
        ) {
            self.source = source
            self.tabName = tabName
            self.hostID = hostID
            self.inputState = inputState
            self.sourceOnRight = sourceOnRight
            self.wasSplit = wasSplit
            self.opensInSplit = opensInSplit
            self.focusedPaneID = focusedPaneID
        }

        var origin: QuickForkOrigin {
            QuickForkOrigin(
                hostID: hostID,
                sessionName: source.sessionName,
                sourceWindowID: source.windowID,
                sourceOnRight: sourceOnRight,
                wasSplit: wasSplit,
                opensInSplit: opensInSplit,
                focusedPaneID: focusedPaneID
            )
        }
    }

    /// Scene menu actions can outlive the tab that registered them.
    @MainActor
    static func action(
        resolve: @escaping @MainActor () -> Target?,
        perform: @escaping @MainActor (Target, ForkAgentSession) -> Void
    ) -> @MainActor () -> Void {
        {
            guard let target = resolve() else { return }
            perform(target, request(source: target.source, tabName: target.tabName, date: Date()))
        }
    }

    static func request(source: AgentForkSource, tabName: String, date: Date, timeZone: TimeZone = .current) -> ForkAgentSession {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return ForkAgentSession(source: source, windowName: tabName + "-" + formatter.string(from: date), inheritsSourceConfiguration: true)
    }
}

extension RoomFileTabsState {
    func showForkSplit(sourceWindowID: String, forkWindowID: String) {
        rightSide.remove(.window(sourceWindowID))
        rightSide.insert(.window(forkWindowID))
        selectedRight = .window(forkWindowID)
        splitRatio = 0.5
        isRightPaneFocused = true
    }

    /// Places and focuses a Fork tab in an already-open right split pane
    /// without altering the user's existing `splitRatio`.
    func showForkOnRight(forkWindowID: String) {
        rightSide.insert(.window(forkWindowID))
        selectedRight = .window(forkWindowID)
        isRightPaneFocused = true
    }
}
