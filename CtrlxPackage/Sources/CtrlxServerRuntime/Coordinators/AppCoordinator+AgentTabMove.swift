import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import Foundation

extension AppCoordinator {
    package var agentTabMoveCatalog: AgentTabMoveCatalog? {
        guard
            agentNotes.hasReadableCatalog, workspaceRecovery?.hostID != nil, workspaceRecovery?.phase == .ready,
            tmuxService.hasAuthoritativePaneSnapshot else { return nil }
        let routes = tmuxService.layoutPanes
        let roles = Set(orbieChatTargets.map { $0.agentID.paneID })
        let excluded = Set(routes.compactMap { pane -> UUID? in
            guard let identity = pane.workspaceIdentity, roles.contains(identity.paneID) else { return nil }
            return identity.sessionID
        })
        let ordinary = Set(resourceRooms.availableSessions.filter { $0.orbieHostID == nil }.map(\.id)).subtracting(excluded)
        let sources = TmuxService.movableAgentPanes(routes).compactMap { pane -> UUID? in
            guard
                let identity = pane.workspaceIdentity, ordinary.contains(identity.sessionID),
                !agentNotes.hasPendingLegacyMigration(forPaneID: identity.paneID),
                let state = windowManager.paneStates[pane.paneId], state.workspaceIdentity == identity,
                state.agentSession != nil else { return nil }
            return identity.paneID
        }
        let resources = independentResourceCatalog
        let retained = Set(resources.files.compactMap(\.resourceSessionID)
            + resources.browsers.compactMap(\.resourceSessionID)
            + resources.simulators.compactMap(\.resourceSessionID))
        let counts = Dictionary(grouping: routes.compactMap { $0.workspaceIdentity?.sessionID }, by: { $0 })
        let empty = ordinary.filter { id in
            counts[id]?.count == 1
                && !retained.contains(id)
                && !agentNotes.hasNotesOrPendingMigration(for: .init(hostID: nil, roomID: id))
        }
        return .init(paneIDs: Set(sources), roomIDs: ordinary, disappearingRoomIDs: empty)
    }

    package func remoteAgentTabMoveBlockReason(paneID: UUID, pairID: String) -> String? {
        guard agentNotes.hasReadableCatalog else {
            return agentNotes.issue ?? "Room notes are still loading. Try moving this tab again shortly."
        }
        if agentNotes.hasPendingLegacyMigration(forPaneID: paneID, hostID: pairID) {
            return "Finish migrating this tab’s saved Room notes before moving it to another Room."
        }
        return nil
    }

    package func remoteAgentTabMoveOptions(for pane: PaneState, pairID: String) -> AgentTabMoveOptions? {
        guard
            let client = viewerConnectionManager?.connection(for: pairID)?.relayClient,
            client.isHostConnected,
            let paneID = pane.workspaceIdentity?.paneID,
            remoteAgentTabMoveBlockReason(paneID: paneID, pairID: pairID) == nil else { return nil }
        return client.workspaceInputState.agentTabMoveOptions(for: pane)
    }

    package func moveRemoteAgentTab(_ request: MoveAgentTab, pairID: String) async throws {
        if let reason = remoteAgentTabMoveBlockReason(paneID: request.source.paneID, pairID: pairID) {
            throw ViewerRelayClientError.commandFailed(reason)
        }
        guard let connections = viewerConnectionManager, let store = remoteRoomStore else {
            throw ViewerRelayClientError.notConnected
        }
        _ = try await connections.moveAgentTab(request, pairID: pairID, store: store)
    }

    package func moveAgentTab(_ request: MoveAgentTab) async throws {
        guard let recovery = workspaceRecovery, recovery.hostID == request.hostID else {
            throw TmuxError.commandFailed(message: "The original Host workspace is unavailable.")
        }
        // Once admitted, a Viewer disconnect must not cancel reconciliation
        // or leave a committed move out of the recovery journal.
        try Task.checkCancellation()
        let result = await Task { @MainActor in
            try await recovery.performTabMove { confirm in
                try await self.applyAgentTabMove(request, confirm: confirm)
            }
        }.result
        await connectedViewerManager?.pushSessionStateToAll()
        try result.get()
    }

    private func applyAgentTabMove(_ request: MoveAgentTab, confirm: (PaneInfo) -> Void) async throws {
        let sourceID = request.source.sessionID
        let changed = TmuxError.commandFailed(message: "The Agent or room changed. Refresh the tabs and try again.")
        guard
            workspaceRecovery?.hostID == request.hostID, agentTabMoveCatalog?.allows(request) == true,
            windowManager.paneStates[request.paneID]?.workspaceIdentity == request.source else { throw changed }
        let room: ResourceRoom
        let createSession: Bool
        switch request.destination {
        case let .room(id):
            room = try resourceRooms.resolve(id)
            try validateSameDirectoryForPhysicalTabMove(paneID: request.paneID, source: request.source, destination: room)
            createSession = !tmuxService.layoutPanes.contains { $0.workspaceIdentity?.sessionID == id }
        case let .newRoom(name):
            let name = try TmuxService.validatedSessionName(name)
            guard !resourceRooms.sessions.contains(where: { $0.name == name }) else {
                throw TmuxError.invalidSessionName(reason: "a room with this name already exists")
            }
            room = .init(id: UUID(), name: name, directory: "")
            createSession = true
        }
        let ids: Set<UUID> = [sourceID, room.id]
        try sessionTabLayouts.beginMove(between: ids)
        defer { sessionTabLayouts.endMove(between: ids) }
        // Keep the original room and its notes alive through intermediate discovery.
        _ = try resourceRooms.reserve(sourceID)
        var failure: Error?
        do {
            try await tmuxService.moveAgentTab(request, to: room, createSession: createSession) {
                guard
                    self.workspaceRecovery?.hostID == request.hostID, self.agentTabMoveCatalog?.allows(request) == true,
                    self.windowManager.paneStates[request.paneID]?.workspaceIdentity == request.source else { throw changed }
                switch request.destination {
                case let .room(id):
                    guard try self.resourceRooms.resolve(id).name == room.name else { throw changed }
                case .newRoom:
                    guard !self.resourceRooms.sessions.contains(where: { $0.name == room.name }) else { throw changed }
                }
            }
        } catch {
            failure = error
        }

        await tmuxService.refreshAfterTabMove()
        let panes = tmuxService.panes
        updateResourceRooms(panes)
        resourceRooms.release(sourceID)
        refreshResourceRooms()
        windowManager.updatePaneStates(from: panes)
        hostFileTabs.updateRoutes(panes)
        agentBrowser.updateBrowserRoutes(panes)
        agentSimulator.updateSimulatorRoutes(panes)
        let matches = tmuxService.layoutPanes.filter { request.source.isSamePane(as: $0.workspaceIdentity) }
        guard
            matches.count == 1, let moved = matches.first, let identity = moved.workspaceIdentity,
            moved.paneId == request.paneID, identity.sessionID == room.id,
            request.matchesDestination(identity, name: moved.sessionName) else {
            throw failure ?? TmuxError.commandFailed(message: "The move could not be verified. Check the Agent’s current room before retrying.")
        }
        confirm(moved)
        if await paneStreamManager.hasActiveStream(paneId: moved.paneId) {
            await paneStreamManager.startMonitoring(panes: [moved])
        }
        try sessionTabLayouts.recordMove(from: sourceID, to: room.id, window: identity.windowID, catalogs: roomTabCatalogs)
        recordRoomUserInteraction(paneID: moved.paneId, sessionName: moved.sessionName, sessionID: room.id)
    }

    /// Host-authoritative single-Directory guard for physical `move-window` operations (`#8b`).
    /// Rejects cross-directory or unknown-directory physical moves from any client (Mac or iOS,
    /// drag or context menu) so two distinct directories can never be mixed into one tmux session.
    private func validateSameDirectoryForPhysicalTabMove(
        paneID: String,
        source: WorkspacePaneIdentity,
        destination room: ResourceRoom
    ) throws {
        let mismatch = TmuxError.commandFailed(
            message: "Cannot physically move an Agent into a directory with a different working path. Use Move to Room instead."
        )
        guard
            let sourcePane = tmuxService.layoutPanes.first(where: { $0.paneId == paneID && $0.workspaceIdentity == source }) else {
            throw mismatch
        }
        let sourceRaw = (sourcePane.directoryPath ?? sourcePane.currentPath).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceRaw.isEmpty else {
            throw mismatch
        }
        let sourceCanonical = HostDirectoryPath.canonicalize(sourceRaw)

        let targetPanes = tmuxService.layoutPanes.filter { $0.workspaceIdentity?.sessionID == room.id }
        let targetCanonical: String
        if !targetPanes.isEmpty {
            let anchors = Set(targetPanes.compactMap(\.directoryPath).compactMap { raw -> String? in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : HostDirectoryPath.canonicalize(trimmed)
            })
            if !anchors.isEmpty {
                guard anchors == [sourceCanonical] else { throw mismatch }
                return
            }
            let livePaths = Set(targetPanes.compactMap { pane -> String? in
                let trimmed = pane.currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : HostDirectoryPath.canonicalize(trimmed)
            })
            guard livePaths == [sourceCanonical] else { throw mismatch }
            return
        } else {
            let targetRaw = room.directory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !targetRaw.isEmpty else { throw mismatch }
            targetCanonical = HostDirectoryPath.canonicalize(targetRaw)
        }
        guard sourceCanonical == targetCanonical else {
            throw mismatch
        }
    }
}
