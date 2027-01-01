import Clocks
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation

enum NotificationNavigation {
    struct Snapshot {
        var isConnected: Bool
        var id: UUID?
        var catalog: ViewerWorkspaceCatalog?
    }

    struct RoomOwnership: Equatable {
        var rooms: [WorkspaceRoom]
        var allowsWorkspaceRoom: Bool
        var isAuthoritative: Bool
        var isRefreshing: Bool

        init(
            rooms: [WorkspaceRoom],
            allowsWorkspaceRoom: Bool = true,
            isAuthoritative: Bool = true,
            isRefreshing: Bool = false
        ) {
            self.rooms = rooms
            self.allowsWorkspaceRoom = allowsWorkspaceRoom
            self.isAuthoritative = isAuthoritative
            self.isRefreshing = isRefreshing
        }
    }

    enum ResolvedTarget: Equatable, Sendable {
        case orbieChat(hostID: String, conversationID: String, hostUUID: UUID?)
        case workspaceRoom(WorkspaceRoomNavigation)
        case folder(RoomNavigation)
    }

    enum Issue: String, Error {
        case missingIdentity
        case hostNotConnected
        case directoryNotReady
        case targetUnavailable

        var message: String {
            switch self {
            case .missingIdentity:
                "The tab location could not be verified. Open it from the Host's room list."
            case .hostNotConnected:
                "Could not connect to the Host. Connect to it and try again."
            case .directoryNotReady:
                "The Host's room list is still syncing. Wait for it to load and try again."
            case .targetUnavailable:
                "This tab is no longer available on the Host. Choose another tab from its room list."
            }
        }
    }

    /// Resolves a notification into its final destination (Orbie chat, unified
    /// `WorkspaceRoom`, or unassigned Host Folder). When Room ownership is not
    /// yet authoritatively confirmed (cold launch, reconnect, or revision lag),
    /// waits for a bounded, cancellable Rooms refresh before deciding so a
    /// claimed Agent does not flash or trap on an empty fallback Folder.
    @MainActor
    static func resolveTarget(
        agentID: AgentID?,
        hostID: String,
        orbiter: OrbiterNotificationTarget? = nil,
        snapshot: () -> Snapshot,
        requestSnapshot: () async -> Bool,
        roomOwnership: () -> RoomOwnership,
        refreshRoomOwnership: @escaping @MainActor () async -> Void
    ) async throws -> Result<ResolvedTarget, Issue> {
        let hostResult = try await resolve(
            agentID: agentID,
            hostID: hostID,
            orbiter: orbiter,
            snapshot: snapshot,
            requestSnapshot: requestSnapshot
        )
        let destination: RoomNavigation
        switch hostResult {
        case let .success(value):
            destination = value
        case let .failure(issue):
            return .failure(issue)
        }
        if let conversationID = destination.orbieConversationID {
            return .success(.orbieChat(
                hostID: destination.hostId,
                conversationID: conversationID,
                hostUUID: orbiter?.hostID ?? agentID?.hostID
            ))
        }

        var ownership = roomOwnership()
        if !ownership.isAuthoritative {
            @MainActor
            final class RefreshStatus {
                var finished = false
            }
            @Dependency(\.continuousClock) var continuousClock
            let clock = AnyClock(continuousClock)
            let roomDeadline = clock.now.advanced(by: .seconds(5))
            var refreshStarted = false
            let refreshStatus = RefreshStatus()
            var refreshTask: Task<Void, Never>?
            defer { refreshTask?.cancel() }

            while clock.now < roomDeadline {
                try Task.checkCancellation()
                ownership = roomOwnership()
                if ownership.isAuthoritative {
                    break
                }
                if !refreshStarted, !ownership.isRefreshing {
                    refreshStarted = true
                    refreshTask = Task { @MainActor in
                        await refreshRoomOwnership()
                        refreshStatus.finished = true
                    }
                }
                if refreshStarted, refreshStatus.finished, !ownership.isRefreshing {
                    ownership = roomOwnership()
                    break
                }
                try await clock.sleep(for: .milliseconds(50))
            }
            try Task.checkCancellation()
            ownership = roomOwnership()
        }

        let latestCatalog = snapshot().catalog
        switch IOSWorkspaceNavigationDestination.resolve(
            destination,
            targetAgentID: agentID,
            catalog: latestCatalog,
            rooms: ownership.rooms,
            allowsWorkspaceRoom: ownership.allowsWorkspaceRoom
        ) {
        case let .workspaceRoom(roomDestination):
            return .success(.workspaceRoom(roomDestination))
        case let .folder(folderDestination):
            return .success(.folder(folderDestination))
        case .unavailable:
            return .failure(.targetUnavailable)
        }
    }

    /// A cached list cannot prove that a notified pane still exists. Request a
    /// fresh snapshot after connection, including when its contents are unchanged.
    @MainActor
    static func resolve(
        agentID: AgentID?, hostID: String, orbiter: OrbiterNotificationTarget? = nil,
        snapshot: () -> Snapshot,
        requestSnapshot: () async -> Bool
    ) async throws -> Result<RoomNavigation, Issue> {
        try Task.checkCancellation()
        guard agentID != nil || orbiter != nil else { return .failure(.missingIdentity) }
        @Dependency(\.continuousClock) var continuousClock
        let clock = AnyClock(continuousClock)
        let deadline = clock.now.advanced(by: .seconds(15))
        var requested = false
        var previousSnapshotID: UUID?
        while clock.now < deadline {
            try Task.checkCancellation()
            let current = snapshot()
            if !current.isConnected {
                requested = false
            } else if !requested {
                previousSnapshotID = current.id
                requested = await requestSnapshot()
                try Task.checkCancellation()
            }
            let refreshed = snapshot()
            if requested, refreshed.isConnected, let id = refreshed.id, id != previousSnapshotID, let catalog = refreshed.catalog {
                if let destination = RoomNavigation.notification(agentID: agentID, hostID: hostID, catalog: catalog, orbiter: orbiter) {
                    return .success(destination)
                }
                return .failure(.targetUnavailable)
            }
            try await clock.sleep(for: .milliseconds(200))
        }
        try Task.checkCancellation()
        return .failure(snapshot().isConnected ? .directoryNotReady : .hostNotConnected)
    }
}
