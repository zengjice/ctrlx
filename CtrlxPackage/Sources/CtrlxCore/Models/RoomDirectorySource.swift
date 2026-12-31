import CtrlxNetworking
import Foundation

/// The form knows only its target and directory operations, not local
/// filesystem APIs or connection routing. Each source is bound to one Host.
@MainActor
public struct RoomDirectorySource {
    public let id: String
    public let unavailableReason: String?
    public let creationUnavailableReason: String?
    public let worktreeUnavailableReason: String?
    public let prepareWorktree: (@MainActor (String) async throws -> AgentForkWorktree)?
    public let create: (@MainActor (CreateRoomDirectory) async throws -> String)?
    public let list: @MainActor (ListRoomDirectories) async throws -> RoomDirectoryListing

    public init(
        id: String,
        unavailableReason: String? = nil,
        creationUnavailableReason: String? = nil,
        create: (@MainActor (CreateRoomDirectory) async throws -> String)? = nil,
        worktreeUnavailableReason: String? = nil,
        prepareWorktree: (@MainActor (String) async throws -> AgentForkWorktree)? = nil,
        list: @escaping @MainActor (ListRoomDirectories) async throws -> RoomDirectoryListing
    ) {
        self.id = id
        self.unavailableReason = unavailableReason
        self.creationUnavailableReason = creationUnavailableReason ?? (create == nil ? "Folder creation is unavailable from this Host." : nil)
        self.create = create
        self.worktreeUnavailableReason = worktreeUnavailableReason ?? (prepareWorktree == nil ? "Worktree creation is unavailable from this Host." : nil)
        self.prepareWorktree = prepareWorktree
        self.list = list
    }

    public static func remote(hostID: String, connection: ViewerConnection?, supportsBrowsing: Bool, supportsCreation: Bool = false, supportsWorktrees: Bool = false) -> Self {
        let reason: String? = if connection?.isHostConnected != true {
            "Host is offline. Reconnect to browse its folders."
        } else if !supportsBrowsing {
            "Update this Host to browse folders. You can still enter a path manually."
        } else {
            nil
        }
        let creationReason = creationUnavailableReason(isConnected: connection?.isHostConnected == true, supportsCreation: supportsCreation)
        let worktreeReason: String? = if connection?.isHostConnected != true {
            "Host is offline. Reconnect to create worktrees."
        } else if !supportsWorktrees {
            "Update this Host to start rooms in new worktrees."
        } else {
            nil
        }
        return Self(id: hostID, unavailableReason: reason, creationUnavailableReason: creationReason, create: { request in
            if let creationReason {
                throw LookupError.unavailable(creationReason)
            }
            guard let connection, connection.isHostConnected else {
                throw LookupError.unavailable("Host is offline. Reconnect to create folders.")
            }
            try Task.checkCancellation()
            let response = try await connection.sendCommand(request, paneId: "", timeout: 10).get()
            guard let directory = response.createdDirectory else {
                throw LookupError.unavailable("The Host did not return the created folder. Refresh before retrying.")
            }
            return directory
        }, worktreeUnavailableReason: worktreeReason, prepareWorktree: { path in
            if let worktreeReason {
                throw LookupError.unavailable(worktreeReason)
            }
            guard let connection, connection.isHostConnected else {
                throw LookupError.unavailable("Host is offline. Reconnect to create worktrees.")
            }
            try Task.checkCancellation()
            let response = try await connection.sendCommand(PrepareRoomWorktree(path: path), paneId: "", timeout: 30).get()
            try Task.checkCancellation()
            guard let plan = response.sessionWorktree else {
                throw LookupError.unavailable("The Host did not return a worktree preview. Update it and retry.")
            }
            return plan
        }) { request in
            if let reason {
                throw LookupError.unavailable(reason)
            }
            guard let connection, connection.isHostConnected else {
                throw LookupError.unavailable("Host is offline. Reconnect to browse its folders.")
            }
            try Task.checkCancellation()
            let response = try await connection.sendCommand(request, paneId: "", timeout: 10).get()
            try Task.checkCancellation()
            guard let listing = response.directoryListing else {
                throw LookupError.unavailable("The Host did not return a folder listing. Update it and retry.")
            }
            return listing
        }
    }

    package static func creationUnavailableReason(isConnected: Bool, supportsCreation: Bool) -> String? {
        if !isConnected {
            return "Host is offline. Reconnect to create folders."
        }
        if !supportsCreation {
            return "Update this Host to create folders."
        }
        return nil
    }

    package enum LookupError: LocalizedError {
        case unavailable(String)
        package var errorDescription: String? {
            switch self { case let .unavailable(message): message }
        }
    }
}

/// Value-state request ownership. A late reply cannot replace a newer query,
/// including A → B → A input, retry, or a switch to another Host.
package struct RoomDirectoryBrowseState {
    package struct Query: Equatable {
        package let hostID: String
        package let path: String
        package let includeHidden: Bool
        package let unavailableReason: String?
        package var retry = 0

        package init(hostID: String, path: String, includeHidden: Bool, unavailableReason: String?, retry: Int = 0) {
            self.hostID = hostID
            self.path = path
            self.includeHidden = includeHidden
            self.unavailableReason = unavailableReason
            self.retry = retry
        }
    }

    package private(set) var query: Query?
    package private(set) var requestID: UUID?
    package private(set) var listing: RoomDirectoryListing?
    package private(set) var error: String?
    package private(set) var isLoading = false

    package init() { }

    /// Only free-form path editing needs typing debounce. Initial opens,
    /// folder/button navigation, Refresh, hidden-folder toggles, and Host
    /// availability transitions load immediately.
    package static func shouldDebounce(previous: Query?, next: Query, immediatePath: String?) -> Bool {
        guard let previous else { return false }
        let changedNonPathField = previous.hostID != next.hostID
            || previous.includeHidden != next.includeHidden
            || previous.unavailableReason != next.unavailableReason
            || previous.retry != next.retry
        if changedNonPathField {
            return false
        }
        if let immediatePath, next.path == immediatePath {
            return false
        }
        return previous.path != next.path
    }

    package mutating func begin(_ query: Query) -> UUID {
        let id = UUID()
        self.query = query
        requestID = id
        listing = nil
        error = nil
        isLoading = true
        return id
    }

    package mutating func finish(_ id: UUID, listing: RoomDirectoryListing) {
        guard requestID == id else { return }
        self.listing = listing
        isLoading = false
    }

    package mutating func fail(_ id: UUID, message: String) {
        guard requestID == id else { return }
        error = message
        isLoading = false
    }
}
