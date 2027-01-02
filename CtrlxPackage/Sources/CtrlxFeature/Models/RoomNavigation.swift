import CtrlxCommon
import CtrlxNetworking
import Foundation

struct WorkspaceRoomNavigation: Hashable, Sendable {
    let roomID: UUID
    var initialSelectedAgentID: AgentID?
    /// Unique token for explicit Agent-targeted jumps so repeated notifications
    /// or workflow taps recreate `.id(destination)` even within the same Room.
    var selectionNonce: UUID?

    init(roomID: UUID, initialSelectedAgentID: AgentID? = nil, selectionNonce: UUID? = nil) {
        self.roomID = roomID
        self.initialSelectedAgentID = initialSelectedAgentID
        self.selectionNonce = selectionNonce
    }
}

enum IOSNavigationRecoveryPolicy {
    /// Cold-start session recovery only runs before any explicit navigation and
    /// never while an external notification (deep link, workflow, or dashboard)
    /// is pending, so auto-recovery cannot consume or cancel an in-flight push tap.
    static func shouldRestoreSavedSession(
        attemptedRecovery: Bool,
        navigationDepth: Int,
        hasPendingExternalNavigation: Bool
    ) -> Bool {
        !attemptedRecovery && navigationDepth == 0 && !hasPendingExternalNavigation
    }
}

enum IOSWorkspaceNavigationDestination: Hashable, Sendable {
    case workspaceRoom(WorkspaceRoomNavigation)
    case folder(RoomNavigation)
    case unavailable(String)

    /// Routes any Agent claimed by an active unified `WorkspaceRoom` into that
    /// Room so `WindowLayoutView`'s claimed-pane filter never lands the user on
    /// an empty fallback Folder screen.
    ///
    /// When a durable `AgentID` is attached to the jump (bell, push, workflow,
    /// Orbie Agent, or tab move), re-validates that exact UUID against the
    /// latest `catalog` rather than looking up raw tmux `%N` numbers, so a
    /// recycled pane number on reconnect can never redirect to another Agent.
    static func resolve(
        _ destination: RoomNavigation,
        targetAgentID: AgentID? = nil,
        catalog: ViewerWorkspaceCatalog?,
        panes: [PaneState] = [],
        rooms: [WorkspaceRoom],
        allowsWorkspaceRoom: Bool = true
    ) -> Self {
        let explicitAgentID = targetAgentID ?? destination.targetAgentID
        if let explicitAgentID {
            guard
                let catalog,
                let liveRoute = catalog.resolve(agentID: explicitAgentID, pairID: destination.hostId).value else {
                return .unavailable(NotificationNavigation.Issue.targetUnavailable.message)
            }
            if
                allowsWorkspaceRoom,
                case let .openWorkspaceRoom(roomID, agentID) = WorkspaceRoomHandoffReturnTarget.resolve(
                    currentRoomID: nil,
                    targetAgentID: explicitAgentID,
                    rooms: rooms
                ) {
                return .workspaceRoom(WorkspaceRoomNavigation(
                    roomID: roomID,
                    initialSelectedAgentID: agentID,
                    selectionNonce: UUID()
                ))
            }
            let updatedReference: ViewerWorkspaceReference? = if destination.reference?.paneID != nil {
                catalog.reference(paneID: liveRoute.paneID)
            } else {
                catalog.reference(paneID: liveRoute.paneID)?.sessionReference ?? destination.reference
            }
            let updatedFolder = RoomNavigation(
                sessionName: liveRoute.sessionName,
                hostId: destination.hostId,
                reference: updatedReference,
                restoresSelection: destination.restoresSelection,
                paneSelection: destination.paneSelection.map { _ in .init(paneID: liveRoute.paneID) },
                orbieConversationID: destination.orbieConversationID,
                targetAgentID: explicitAgentID
            )
            return .folder(updatedFolder)
        }

        if
            allowsWorkspaceRoom,
            let reference = destination.reference,
            reference.pairID == destination.hostId,
            let paneUUID = reference.paneID {
            let durableAgentID = AgentID(hostID: reference.hostID, paneID: paneUUID)
            if
                case let .openWorkspaceRoom(roomID, agentID) = WorkspaceRoomHandoffReturnTarget.resolve(
                    currentRoomID: nil,
                    targetAgentID: durableAgentID,
                    rooms: rooms
                ) {
                return .workspaceRoom(WorkspaceRoomNavigation(
                    roomID: roomID,
                    initialSelectedAgentID: agentID,
                    selectionNonce: UUID()
                ))
            }
        }
        if destination.reference?.paneID == nil {
            switch matchRawPaneInExpectedSession(destination, catalog: catalog, panes: panes) {
            case .mismatchedSession:
                return .unavailable(NotificationNavigation.Issue.targetUnavailable.message)
            case let .matched(verifiedAgentID):
                if let verifiedAgentID {
                    return resolve(
                        destination,
                        targetAgentID: verifiedAgentID,
                        catalog: catalog,
                        panes: panes,
                        rooms: rooms,
                        allowsWorkspaceRoom: allowsWorkspaceRoom
                    )
                }
            case .notFound:
                break
            }
        }
        return .folder(destination)
    }

    /// Returns the destination's durable `AgentID`, preferring explicit `targetAgentID`
    /// and falling back to session-verified raw `%N` matching when a delayed Host snapshot
    /// arrives after an archived-Agent launch receipt.
    static func resolvedTargetAgentID(
        for destination: RoomNavigation,
        catalog: ViewerWorkspaceCatalog?,
        panes: [PaneState] = []
    ) -> AgentID? {
        if let explicit = destination.targetAgentID {
            return explicit
        }
        if
            let reference = destination.reference,
            reference.pairID == destination.hostId,
            let paneUUID = reference.paneID {
            return AgentID(hostID: reference.hostID, paneID: paneUUID)
        }
        if
            case let .matched(verifiedAgentID) = matchRawPaneInExpectedSession(
                destination,
                catalog: catalog,
                panes: panes
            ) {
            return verifiedAgentID
        }
        return nil
    }

    private enum RawPaneSessionMatch {
        case notFound
        case mismatchedSession
        case matched(AgentID?)
    }

    private static func matchRawPaneInExpectedSession(
        _ destination: RoomNavigation,
        catalog: ViewerWorkspaceCatalog?,
        panes: [PaneState]
    ) -> RawPaneSessionMatch {
        guard let paneID = destination.paneSelection?.paneID, !paneID.isEmpty else {
            return .notFound
        }
        let expectedSessionID = destination.expectedSessionID ?? destination.reference?.sessionID
        let expectedSessionName = destination.sessionName

        if let catalog, let liveRef = catalog.reference(paneID: paneID) {
            let matchesSession: Bool = if let expectedSessionID {
                liveRef.sessionID == expectedSessionID
            } else if !expectedSessionName.isEmpty {
                catalog.sessionName(for: liveRef) == expectedSessionName
            } else {
                true
            }
            guard matchesSession else { return .mismatchedSession }
            let verifiedAgentID = liveRef.paneID.map { AgentID(hostID: liveRef.hostID, paneID: $0) }
            return .matched(verifiedAgentID)
        }

        if let pane = panes.first(where: { $0.paneId == paneID }) {
            let matchesSession: Bool = if let expectedSessionID, let paneSessionID = pane.workspaceIdentity?.sessionID {
                paneSessionID == expectedSessionID
            } else if !expectedSessionName.isEmpty {
                pane.sessionName == expectedSessionName
            } else {
                true
            }
            guard matchesSession else { return .mismatchedSession }
            if
                let catalog,
                let paneUUID = pane.workspaceIdentity?.paneID {
                let candidate = AgentID(hostID: catalog.scope.hostID, paneID: paneUUID)
                if catalog.resolve(agentID: candidate, pairID: destination.hostId).value != nil {
                    return .matched(candidate)
                }
            }
            return .matched(nil)
        }

        return .notFound
    }
}

enum IOSWorkspaceRoomReturnDestination: Equatable, Sendable {
    case selectMemberInCurrentRoom(AgentID)
    case openWorkspaceRoom(WorkspaceRoomNavigation)
    case openFallbackFolder(RoomNavigation)
    case unavailable(String)

    /// Resolves a returned Agent navigation inside an active unified `WorkspaceRoom`
    /// against the latest `catalog` via `IOSWorkspaceNavigationDestination.resolve`.
    static func resolve(
        currentRoomID: UUID,
        target: RoomNavigation,
        catalog: ViewerWorkspaceCatalog?,
        panes: [PaneState],
        rooms: [WorkspaceRoom],
        allowsWorkspaceRoom: Bool = true
    ) -> Self {
        switch IOSWorkspaceNavigationDestination.resolve(
            target,
            catalog: catalog,
            panes: panes,
            rooms: rooms,
            allowsWorkspaceRoom: allowsWorkspaceRoom
        ) {
        case let .workspaceRoom(roomNav):
            if roomNav.roomID == currentRoomID, let agentID = roomNav.initialSelectedAgentID {
                return .selectMemberInCurrentRoom(agentID)
            }
            return .openWorkspaceRoom(roomNav)
        case let .folder(folderNav):
            return .openFallbackFolder(folderNav)
        case let .unavailable(message):
            return .unavailable(message)
        }
    }
}

struct RoomNavigation: Hashable, Sendable {
    struct PaneSelection: Hashable, Sendable {
        let paneID: String
        let id = UUID()
    }

    let sessionName: String
    let hostId: String
    var reference: ViewerWorkspaceReference? = nil
    var restoresSelection = false
    var paneSelection: PaneSelection? = nil
    var orbieConversationID: String? = nil
    var targetAgentID: AgentID?
    /// Preserves the Host receipt's durable session UUID even when the initial catalog
    /// did not yet contain that session (e.g. delayed snapshot or restored hidden room),
    /// so later raw `%N` resolution still rejects same-name, different-UUID collisions.
    var expectedSessionID: UUID?

    /// Resolves the live session name that `RoomWorkspaceDestination` may mount.
    /// When `expectedSessionID` is set without an existing `reference`, only mounts
    /// once `catalog` confirms that exact session UUID—never falling back to a
    /// different session sharing the same `sessionName`.
    func resolvedMountedSessionName(
        reference: ViewerWorkspaceReference?,
        catalog: ViewerWorkspaceCatalog?
    ) -> String? {
        if let reference {
            return catalog?.sessionName(for: reference)
        }
        if let expectedSessionID {
            guard let catalog else { return nil }
            let expectedRef = ViewerWorkspaceReference(
                pairID: hostId,
                hostID: catalog.scope.hostID,
                sessionID: expectedSessionID
            )
            return catalog.sessionName(for: expectedRef)
        }
        return sessionName
    }

    /// Resolves an `observedReference` when `reference == nil`, ensuring any
    /// `expectedSessionID` binds only to that durable UUID rather than by name.
    func observedWorkspaceReference(in catalog: ViewerWorkspaceCatalog?) -> ViewerWorkspaceReference? {
        guard let catalog else { return nil }
        if let expectedSessionID {
            let expectedRef = ViewerWorkspaceReference(
                pairID: hostId,
                hostID: catalog.scope.hostID,
                sessionID: expectedSessionID
            )
            return catalog.sessionName(for: expectedRef) != nil ? expectedRef : nil
        }
        return catalog.reference(sessionName: sessionName)
    }

    static func workflow(instance: AgentWorkflowInstance, hostID: String, catalog: ViewerWorkspaceCatalog?) -> Self? {
        guard
            let catalog, catalog.pairID == hostID, catalog.scope.hostID == instance.hostID,
            let reference = catalog.reference(paneID: instance.paneID),
            let route = catalog.resolve(reference), route.identity.isSamePane(as: instance.workspacePane) else { return nil }
        // A fresh pane request also replaces a reused Room destination on repeated step taps.
        return .init(
            sessionName: route.sessionName, hostId: hostID, reference: reference.sessionReference,
            paneSelection: .init(paneID: route.paneID),
            targetAgentID: instance.agentID
        )
    }

    static func notification(agentID: AgentID?, hostID: String, catalog: ViewerWorkspaceCatalog?, orbiter: OrbiterNotificationTarget? = nil) -> Self? {
        guard let catalog else { return nil }
        if let orbiter {
            guard let conversation = catalog.orbieConversation(orbiter: orbiter, pairID: hostID) else { return nil }
            return .init(sessionName: "", hostId: hostID, orbieConversationID: conversation)
        }
        guard let agentID else { return nil }
        if let conversation = catalog.orbieConversation(agentID: agentID, pairID: hostID) {
            return .init(sessionName: "", hostId: hostID, orbieConversationID: conversation)
        }
        guard let route = catalog.resolve(agentID: agentID, pairID: hostID).value else { return nil }
        return .init(
            sessionName: route.sessionName,
            hostId: hostID,
            reference: catalog.reference(paneID: route.paneID),
            paneSelection: .init(paneID: route.paneID),
            targetAgentID: agentID
        )
    }

    static func archivedAgentLaunch(
        result: ArchivedAgentLaunchResult,
        hostID: String,
        catalog: ViewerWorkspaceCatalog?,
        panes: [PaneState]
    ) -> Self {
        let reference: ViewerWorkspaceReference? = catalog.flatMap { catalog in
            let candidate = ViewerWorkspaceReference(pairID: hostID, hostID: catalog.scope.hostID, sessionID: result.roomID)
            return catalog.sessionName(for: candidate) != nil ? candidate : nil
        }
        let matchedAgentID: AgentID? = {
            guard !result.paneID.isEmpty, let hostUUID = catalog?.scope.hostID else { return nil }
            if
                let pane = panes.first(where: {
                    $0.paneId == result.paneID && $0.workspaceIdentity?.sessionID == result.roomID
                }),
                let paneUUID = pane.workspaceIdentity?.paneID {
                return AgentID(hostID: hostUUID, paneID: paneUUID)
            }
            if
                let ref = catalog?.reference(paneID: result.paneID),
                let paneUUID = ref.paneID,
                ref.sessionID == result.roomID {
                return AgentID(hostID: hostUUID, paneID: paneUUID)
            }
            return nil
        }()
        return .init(
            sessionName: result.roomName,
            hostId: hostID,
            reference: reference,
            paneSelection: result.paneID.isEmpty ? nil : .init(paneID: result.paneID),
            targetAgentID: matchedAgentID,
            expectedSessionID: result.roomID
        )
    }

    /// True when an archived-Agent launch cannot be fulfilled by in-place selection inside
    /// the current `WindowLayoutView` and must route via `onOpenRoom`:
    /// - the launched Agent belongs to another physical session;
    /// - the current view is pane-scoped inside a unified Room (`scopedPaneID != nil`) and
    ///   the launched Agent is a different pane/Agent from that isolated scope; or
    /// - the current view is an unassigned Folder (`scopedPaneID == nil`) and the launched
    ///   Agent is claimed by an allowed unified Room.
    static func shouldRouteArchivedLaunchViaNavigation(
        result: ArchivedAgentLaunchResult,
        navigation: Self,
        currentSessionName: String,
        currentSessionID: UUID?,
        scopedPaneID: String?,
        scopedAgentID: AgentID?,
        allowsWorkspaceRoom: Bool,
        rooms: [WorkspaceRoom]
    ) -> Bool {
        let isDifferentRoom = result.roomName != currentSessionName
            || (currentSessionID != nil && result.roomID != currentSessionID)
        if isDifferentRoom {
            return true
        }
        if let scopedPaneID {
            if !result.paneID.isEmpty, result.paneID != scopedPaneID {
                return true
            }
            if let scopedAgentID, let targetAgentID = navigation.targetAgentID, targetAgentID != scopedAgentID {
                return true
            }
            return false
        }
        guard
            allowsWorkspaceRoom,
            let targetAgentID = navigation.targetAgentID else {
            return false
        }
        return rooms.contains { $0.contains(hostID: targetAgentID.hostID, paneID: targetAgentID.paneID) }
    }
}

enum PendingArchivedLaunchResolution: Equatable, Sendable {
    case waiting
    case selectInPlace(windowID: String, paneID: String)
    case openRoomNavigation(RoomNavigation)

    /// Reconciles a delayed same-session archived-Agent launch once the Host snapshot arrives.
    /// Unclaimed panes remain in `visibleWindows` and select in place; Room-claimed panes are
    /// filtered out of an unassigned Folder's `visibleWindows`, so matching them in
    /// `unfilteredWindows` promotes the pending wait into Room navigation.
    static func resolve(
        target: PendingArchivedLaunchTarget,
        hostID: String,
        visibleWindows: [TmuxWindow],
        unfilteredWindows: [TmuxWindow],
        catalog: ViewerWorkspaceCatalog?,
        panes: [PaneState],
        scopedPaneID: String?,
        allowsWorkspaceRoom: Bool,
        rooms: [WorkspaceRoom]
    ) -> Self {
        if let window = visibleWindows.first(where: { target.matches(window: $0, hostID: hostID) }) {
            return .selectInPlace(windowID: window.id, paneID: target.paneID)
        }
        guard
            scopedPaneID == nil,
            allowsWorkspaceRoom,
            unfilteredWindows.contains(where: { target.matches(window: $0, hostID: hostID) }) else {
            return .waiting
        }
        let navigation = RoomNavigation.archivedAgentLaunch(
            result: ArchivedAgentLaunchResult(
                roomID: target.roomID,
                roomName: target.roomName,
                windowID: target.windowID,
                paneID: target.paneID,
                alreadyRunning: true
            ),
            hostID: hostID,
            catalog: catalog,
            panes: panes
        )
        guard
            let targetAgentID = navigation.targetAgentID,
            rooms.contains(where: { $0.contains(hostID: targetAgentID.hostID, paneID: targetAgentID.paneID) }) else {
            return .waiting
        }
        return .openRoomNavigation(navigation)
    }
}
