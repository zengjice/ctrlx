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
