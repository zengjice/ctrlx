import CtrlxNetworking
import Foundation

/// A preview and its acknowledgement belong to one Host/path inspection.
package struct RoomWorktreeState {
    package struct Query: Equatable {
        package let hostID: String
        package let path: String
        package let enabled: Bool
        package let unavailableReason: String?
        package var retry = 0

        package init(hostID: String, path: String, enabled: Bool, unavailableReason: String?, retry: Int = 0) {
            self.hostID = hostID
            self.path = path
            self.enabled = enabled
            self.unavailableReason = unavailableReason
            self.retry = retry
        }
    }

    package private(set) var query: Query?
    package private(set) var requestID: UUID?
    package private(set) var plan: AgentForkWorktree?
    package private(set) var error: String?
    package private(set) var isLoading = false
    package var allowUncommittedChanges = false

    package init() { }

    package mutating func begin(_ query: Query) -> UUID {
        let id = UUID()
        self.query = query
        requestID = id
        plan = nil
        error = nil
        allowUncommittedChanges = false
        isLoading = query.enabled && query.unavailableReason == nil && RoomDirectoryPath.isValid(query.path)
        return id
    }

    package mutating func finish(_ id: UUID, plan: AgentForkWorktree) {
        guard requestID == id else { return }
        self.plan = plan
        isLoading = false
    }

    package mutating func fail(_ id: UUID, message: String) {
        guard requestID == id else { return }
        error = message
        isLoading = false
    }

    package func request(for query: Query, name: String) throws -> ForkAgentSession.Worktree {
        guard
            query.enabled, query.unavailableReason == nil,
            self.query == query, !isLoading, let plan else {
            throw AgentForkError("Check the selected directory before creating a worktree.")
        }
        return try plan.request(name: name.trimmingCharacters(in: .whitespacesAndNewlines), allowUncommittedChanges: allowUncommittedChanges)
    }
}
