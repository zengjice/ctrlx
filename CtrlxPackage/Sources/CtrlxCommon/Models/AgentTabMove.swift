import CtrlxNetworking
import Foundation

/// Captured when the menu opens. A later catalog must not retarget the action.
public struct AgentTabMoveOptions: Identifiable, Sendable {
    public var id: WorkspacePaneIdentity {
        source
    }

    public let rooms: [ResourceRoom]
    public let removesSourceRoom: Bool
    public let hostID: UUID
    public let paneID: String
    public let source: WorkspacePaneIdentity

    public init?(pane: PaneState, hostID: UUID, rooms: [ResourceRoom], moves: AgentTabMoveCatalog?) {
        guard
            let moves, let identity = pane.workspaceIdentity, pane.agentSession != nil,
            moves.paneIDs.contains(identity.paneID) else { return nil }
        let available = rooms.filter { moves.roomIDs.contains($0.id) && $0.orbieHostID == nil }
        guard available.contains(where: { $0.id == identity.sessionID }) else { return nil }
        self.rooms = available
        self.removesSourceRoom = moves.disappearingRoomIDs.contains(identity.sessionID)
        self.hostID = hostID
        self.paneID = pane.paneId
        self.source = identity
    }

    public func request(_ destination: MoveAgentTab.Destination) -> MoveAgentTab {
        .init(hostID: hostID, paneID: paneID, source: source, destination: destination)
    }

    public var explanation: String {
        removesSourceRoom
            ? "The working directory stays the same. The empty source room will disappear."
            : "The working directory stays the same."
    }
}

public extension ViewerWorkspaceInputState {
    func agentTabMoveOptions(for pane: PaneState) -> AgentTabMoveOptions? {
        guard
            let catalog, let source = pane.workspaceIdentity, let route = catalog.routes[source.paneID],
            route.identity == source, route.paneID == pane.paneId else { return nil }
        return .init(pane: pane, hostID: catalog.scope.hostID, rooms: catalog.resourceRooms, moves: agentTabMoves)
    }

    func canMoveAgentTab(_ request: MoveAgentTab, paneID: String) -> Bool {
        guard
            agentTabMoves?.allows(request) == true, let catalog, request.hostID == catalog.scope.hostID,
            let route = catalog.routes[request.source.paneID] else { return false }
        return request.paneID == paneID && route.paneID == paneID && route.identity == request.source
    }
}

public extension MoveAgentTab {
    func matchesDestination(_ identity: WorkspacePaneIdentity, name: String) -> Bool {
        guard identity.isSamePane(as: source), identity.isSameWindow(as: source), identity.sessionID != source.sessionID else { return false }
        switch destination {
        case let .room(id): return identity.sessionID == id
        case let .newRoom(requested): return name == requested.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func movedRoute(in catalog: ViewerWorkspaceCatalog?, pairID: String) -> ViewerWorkspaceCatalog.Route? {
        guard
            let catalog, catalog.pairID == pairID, catalog.scope.hostID == hostID,
            let route = catalog.routes[source.paneID], route.paneID == paneID,
            matchesDestination(route.identity, name: route.sessionName) else { return nil }
        return route
    }
}

public extension ViewerConnectionManager {
    /// The catalog, not the command receipt, is the authority for navigation.
    /// Never replay a move after losing its reply.
    func moveAgentTab(_ request: MoveAgentTab, pairID: String, store: RoomStore) async throws -> ViewerWorkspaceCatalog.Route {
        guard
            let client = connection(for: pairID)?.relayClient, client.isHostConnected,
            client.workspaceInputState.catalog?.pairID == pairID else { throw ViewerRelayClientError.notConnected }
        let epoch = client.hostConnectionEpoch
        let result = await client.sendCommand(
            request,
            paneId: request.paneID,
            inputBinding: .pane(pairID: pairID, hostID: request.hostID, identity: request.source),
            expectedHostConnectionEpoch: epoch
        )
        func currentRoute() -> ViewerWorkspaceCatalog.Route? {
            guard
                let latest = connection(for: pairID)?.relayClient, latest.isHostConnected,
                latest.workspaceInputState.agentTabMoves != nil,
                let route = request.movedRoute(in: latest.workspaceInputState.catalog, pairID: pairID),
                request.movedRoute(in: store.workspaceCatalogsByHost[pairID], pairID: pairID) == route else { return nil }
            return route
        }
        try Task.checkCancellation()
        if case let .failure(error as ViewerRelayClientError) = result, case .commandFailed = error {
            await requestSessionState(for: pairID)
            throw error
        }
        if let route = currentRoute() {
            return route
        }
        await requestSessionState(for: pairID)
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            if let route = currentRoute() {
                return route
            }
        }
        throw ViewerRelayClientError.commandFailed("Could not confirm the Agent’s new room. Check its current tab before retrying.")
    }
}
