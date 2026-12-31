import Foundation

package enum WorkspaceRecoveryPolicy {
    package enum Action: Equatable {
        case observe
        case restore
        case offerRestore
        case disabled
    }

    /// Caller must first obtain a successful tmux read. A read error is never an
    /// empty state and must not be passed to this policy as a missing server.
    package static func startup(snapshot: WorkspaceRecoverySnapshot?, live: WorkspaceTmuxState, bootID: String, mode: WorkspaceRecoveryMode) -> Action {
        guard mode != .disabled else { return .disabled }
        guard let snapshot, !snapshot.sessions.isEmpty else { return .observe }
        if snapshot.recovery != nil {
            return .restore
        }
        if snapshot.bootID != bootID {
            return .restore
        }
        if snapshot.serverID == live.serverID {
            return .observe
        }
        // A server restart in the same OS boot is not authorization to replay
        // deleted sessions. Keep the snapshot and offer an explicit recovery.
        return .offerRestore
    }

    package static func containsSavedStructure(_ sessions: [WorkspaceRecoverySession], live: WorkspaceTmuxState) -> Bool {
        return sessions.allSatisfy { saved in
            guard !live.incompleteSessionIDs.contains(saved.id), let session = live.sessions.first(where: { $0.id == saved.id }) else { return false }
            if let owner = saved.orbieHostID, session.orbieHostID != owner {
                return false
            }
            return saved.windows.allSatisfy { window in
                containsSavedWindow(window, sessionID: saved.id, live: live)
            }
        }
    }

    package static func containsSavedWindow(_ window: WorkspaceRecoveryWindow, sessionID: UUID, live: WorkspaceTmuxState) -> Bool {
        guard
            !live.incompleteWindowIDs.contains(window.id),
            let session = live.sessions.first(where: { $0.id == sessionID }),
            let current = session.windows.first(where: { $0.id == window.id && $0.index == window.index }) else { return false }
        return Set(window.panes.map(\.id)).isSubset(of: Set(current.panes.map(\.id)))
    }

    /// Live identities own their current positions. Reserve a different slot for
    /// missing windows rather than moving or replacing work started during recovery.
    package static func reconcilingWindowIndices(_ sessions: [WorkspaceRecoverySession], live: WorkspaceTmuxState) -> [WorkspaceRecoverySession] {
        sessions.map { saved in
            guard let current = live.sessions.first(where: { $0.id == saved.id }) else { return saved }
            var session = saved
            var occupied = Set(current.windows.map(\.index))
            var nextIndex = (occupied.union(saved.windows.map(\.index)).max() ?? -1) + 1
            for index in session.windows.indices {
                if let window = current.windows.first(where: { $0.id == session.windows[index].id }) {
                    session.windows[index].index = window.index
                } else {
                    if occupied.contains(session.windows[index].index) {
                        session.windows[index].index = nextIndex
                        nextIndex += 1
                    }
                    occupied.insert(session.windows[index].index)
                }
            }
            return session
        }
    }
}
