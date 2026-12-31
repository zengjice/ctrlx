import CtrlxNetworking
import Foundation

extension TmuxService {
    /// Full routes include linked windows which the normal UI catalog deduplicates.
    package static func movableAgentPanes(_ routes: [PaneInfo]) -> [PaneInfo] {
        let windows = Dictionary(grouping: routes, by: \.tmuxWindowId)
        let panes = Dictionary(grouping: routes, by: \.paneId)
        return routes.filter {
            $0.workspaceIdentity != nil && $0.orbieHostID == nil && $0.tmuxWindowId != nil &&
                windows[$0.tmuxWindowId]?.count == 1 && panes[$0.paneId]?.count == 1
        }
    }

    package func moveAgentTab(
        _ request: MoveAgentTab,
        to room: ResourceRoom,
        createSession: Bool,
        validate: @MainActor () throws -> Void
    ) async throws {
        let routes = try await readWorkspacePanes()
        let destination = routes.filter { $0.workspaceIdentity?.sessionID == room.id }
        guard
            let source = Self.movableAgentPanes(routes).first(where: {
                $0.paneId == request.paneID && $0.workspaceIdentity == request.source
            }), let window = source.tmuxWindowId, room.id != request.source.sessionID, room.orbieHostID == nil,
            createSession == destination.isEmpty,
            destination.allSatisfy({ $0.sessionName == room.name && $0.orbieHostID == nil && $0.tmuxServerID == request.source.serverID }),
            !routes.contains(where: { $0.sessionName == room.name && $0.workspaceIdentity?.sessionID != room.id }) else {
            throw TmuxError.commandFailed(message: "The Agent or its room changed. Refresh the tabs and try again.")
        }
        let target = Self.sessionTarget(room.name)
        let ordinary = "#{&&:#{==:#{\(WorkspaceTmuxRecovery.orbieHostKey)},},#{==:#{session_grouped},0}}"
        let commands: [[String]]
        if let anchor = destination.first?.workspaceIdentity, let last = destination.map(\.windowIndex).max() {
            guard last < Int(Int32.max) else { throw TmuxError.commandFailed(message: "The destination has no free tab index.") }
            // A bare session target fills the first index gap, not necessarily the end.
            let move = ["move-window", "-d", "-s", window, "-t", "\(target)\(last + 1)"]
            let guarded = WorkspaceTerminalInputGuard.arguments(target: target, condition: ordinary, commands: [move])
            commands = try [WorkspaceTerminalInputGuard.arguments(target: target, identity: anchor, scope: .session, commands: [guarded])]
        } else {
            // Keep creation, placement and cleanup in one tmux command queue.
            // A conflicting new-session aborts the queue. Only our short-lived
            // placeholder can be removed, even with non-zero base-index.
            // new-session expands tmux formats in -s, even for quoted names.
            let literalName = room.name.replacingOccurrences(of: "#", with: "##")
            let token = UUID().uuidString
            let cleanup = WorkspaceTerminalInputGuard.arguments(
                target: target, condition: "#{==:#{@ctrlx-creation-id},\(token)}", commands: [["kill-pane", "-t", target]]
            )
            commands = [
                ["new-session", "-d", "-x", String(source.width), "-y", String(source.height), "-s", literalName, "/bin/sleep", "10"],
                ["set-option", "-t", target, WorkspaceTmuxRecovery.sessionKey, room.id.uuidString],
                ["set-option", "-p", "-t", target, "@ctrlx-creation-id", token],
                ["move-window", "-d", "-s", window, "-t", target],
                cleanup,
            ]
        }

        let layout = "#{&&:#{==:#{window_panes},1},#{&&:#{==:#{window_linked},0},#{==:#{pane_dead},0}}}"
        let valid = WorkspaceTerminalInputGuard.arguments(
            target: source.paneId, condition: "#{&&:\(ordinary),\(layout)}", commands: commands
        )
        let originalRoom = try WorkspaceTerminalInputGuard.arguments(target: source.paneId, identity: request.source, scope: .session, commands: [valid])
        let originalWindow = try WorkspaceTerminalInputGuard.arguments(target: source.paneId, identity: request.source, scope: .window, commands: [originalRoom])
        try validate()
        _ = try await runWorkspaceCommand([originalWindow], target: source.paneId, identity: request.source)
    }
}
