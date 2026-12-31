import CtrlxCore
import CtrlxNetworking
import Foundation
import Logging

/// All role tabs share a Host-owned session. Names are display labels, not ownership.
@MainActor
final package class OrbieSessionPlacement {
    package struct NotStarted: LocalizedError {
        package let reason: String

        package init(reason: String) {
            self.reason = reason
        }

        package var errorDescription: String? {
            reason
        }
    }

    package static let ownerOption = WorkspaceTmuxRecovery.orbieHostKey
    package let hostID: UUID
    private let tmux: TmuxService
    private var placing = false
    private var placementWaiters: [CheckedContinuation<Void, Never>] = []

    package init(hostID: UUID, tmux: TmuxService) {
        self.hostID = hostID
        self.tmux = tmux
    }

    package var sessionOptions: [String: String] {
        [Self.ownerOption: hostID.uuidString]
    }

    package func destination(anchor: WorkspacePaneIdentity?) async throws -> AgentWorkflowAgentCreation.Session? {
        let panes = try await tmux.readWorkspacePanes()
        let result = try await tmux.runTmuxCommand(["list-sessions", "-F", "#{\(WorkspaceTmuxRecovery.sessionKey)}\u{1f}#{\(Self.ownerOption)}"])
        if tmux.confirmedNoServer(result) {
            return nil
        }
        guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
        let marked = try result.stdoutString.split(separator: "\n").compactMap { line -> UUID? in
            let fields = line.split(separator: "\u{1f}", omittingEmptySubsequences: false)
            guard fields.count == 2, fields[1] == Substring(hostID.uuidString) else { return nil }
            guard let id = UUID(uuidString: String(fields[0])) else { throw AgentWorkflowError("The Orbie room has no verified persistent identity.") }
            return id
        }
        guard marked.count <= 1 else { throw AgentWorkflowError("Multiple rooms are marked as Orbie. Resolve their ownership before continuing.") }
        guard let sessionID = marked.first ?? anchor?.sessionID else { return nil }
        let candidates = panes.filter { $0.workspaceIdentity?.sessionID == sessionID }
        guard let pane = candidates.first(where: { $0.workspaceIdentity?.paneID == anchor?.paneID }) ?? candidates.first else {
            if !marked.isEmpty {
                throw AgentWorkflowError("The Orbie room could not be inspected. Refresh and try again.")
            }
            return nil
        }
        let current = try await captureRoute(pane)
        let target = TmuxService.sessionTarget(current.info.sessionName)
        let arguments = try WorkspaceTerminalInputGuard.arguments(target: target, identity: current.identity, scope: .session, commands: [
            ["set-option", "-t", TmuxService.sessionTarget(current.info.sessionName), Self.ownerOption, hostID.uuidString],
        ])
        let claim = try await tmux.runTmuxCommand(OrbieSessionOwnership.guarding(arguments, hostID: hostID, excluding: current.identity.sessionID))
        guard claim.isSuccess else { throw TmuxError.commandFailed(message: claim.stderrString) }
        try OrbieSessionOwnership.validate(output: claim.stdoutString)
        try WorkspaceTerminalInputGuard.validate(output: claim.stdoutString)
        return .init(name: current.info.sessionName, identity: current.identity, directory: current.info.currentPath)
    }

    private func captureRoute(_ pane: PaneInfo) async throws -> (info: PaneInfo, identity: WorkspacePaneIdentity) {
        guard let session = pane.tmuxSessionID, let window = pane.tmuxWindowId else { throw AgentWorkflowError("The Orbie room route is unavailable.") }
        let target = "\(session):\(window).\(pane.paneId)"
        let current = try await tmux.captureWorkspacePane(target: target, expectedServerID: pane.tmuxServerID)
        guard current.identity.isSamePane(as: pane.workspaceIdentity), current.identity.isSameSession(as: pane.workspaceIdentity) else {
            throw AgentWorkflowError("The Orbie room moved during inspection. Refresh and try again.")
        }
        return current
    }

    package func launch(
        anchor: WorkspacePaneIdentity?,
        create: @escaping @MainActor (AgentWorkflowAgentCreation.Session?) async throws -> AgentWorkflowCreatedAgent
    ) async throws -> WorkspacePaneIdentity {
        await acquirePlacement()
        defer { releasePlacement() }
        let session: AgentWorkflowAgentCreation.Session?
        do {
            try Task.checkCancellation()
            session = try await destination(anchor: anchor)
        } catch {
            throw NotStarted(reason: error.localizedDescription)
        }
        return try await verify(create(session), destination: session)
    }

    package func associate(_ source: WorkspacePaneIdentity, anchor: WorkspacePaneIdentity?, validate: @MainActor () async throws -> Void = { }) async throws -> WorkspacePaneIdentity {
        await acquirePlacement()
        defer { releasePlacement() }
        try Task.checkCancellation()
        return try await withDestination(anchor: anchor) { session in
            try await tmux.moveRolePane(source, to: session, validate: validate)
        }
    }

    private func withDestination<ResultValue>(
        anchor: WorkspacePaneIdentity?,
        operation: @MainActor (AgentWorkflowAgentCreation.Session) async throws -> ResultValue
    ) async throws -> ResultValue {
        if let existing = try await destination(anchor: anchor) {
            return try await operation(existing)
        }
        let token = UUID()
        let result: Result<ResultValue, Error>
        do {
            let created = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40, creationID: token, sessionOptions: sessionOptions)
            let current = try await tmux.captureWorkspacePane(target: created.paneId, expectedServerID: created.serverID)
            result = try .success(await operation(.init(name: current.info.sessionName, identity: current.identity, directory: current.info.currentPath)))
        } catch {
            result = .failure(error)
        }
        do {
            try await removePlaceholder(token)
        } catch {
            Logger(label: "com.jicezeng.ctrlx.orbie").warning("The temporary Orbie session terminal could not be closed: \(error)")
        }
        return try result.get()
    }

    private func removePlaceholder(_ token: UUID) async throws {
        let listing = try await tmux.runTmuxCommand(["list-panes", "-a", "-F", "\(TmuxCreatedPane.format)\u{1f}#{@ctrlx-creation-id}"])
        if tmux.confirmedNoServer(listing) {
            return
        }
        guard listing.isSuccess else { throw TmuxError.commandFailed(message: listing.stderrString) }
        let matches = Set(listing.stdoutString.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(separator: "\u{1f}", omittingEmptySubsequences: false)
            guard fields.count == 3, fields[2] == Substring(token.uuidString) else { return nil }
            return fields.prefix(2).joined(separator: "\u{1f}")
        })
        guard matches.count <= 1 else { throw AgentWorkflowError("The temporary Orbie terminal has ambiguous creation evidence.") }
        guard let match = matches.first else { return }
        let pane = try TmuxCreatedPane(output: match)
        let cleanup = WorkspaceTerminalInputGuard.arguments(target: pane.paneID, condition: "#{==:#{@ctrlx-creation-id},\(token.uuidString)}", commands: [["kill-pane", "-t", pane.paneID]])
        try await tmux.runCreatedPaneCommand([cleanup], created: pane)
    }

    /// The inspection must be inside the same serial operation as establishment:
    /// an inspection started before another creation can otherwise return stale nil.
    private func acquirePlacement() async {
        if placing {
            await withCheckedContinuation { placementWaiters.append($0) }
        } else {
            placing = true
        }
    }

    private func releasePlacement() {
        if placementWaiters.isEmpty {
            placing = false
        } else {
            placementWaiters.removeFirst().resume()
        }
    }

    private func verify(_ creation: AgentWorkflowCreatedAgent, destination: AgentWorkflowAgentCreation.Session?) async throws -> WorkspacePaneIdentity {
        guard creation.scope.hostID == hostID else { throw AgentWorkflowError("The Orbie Host changed during creation.") }
        let session: AgentWorkflowAgentCreation.Session?
        if let destination {
            session = destination
        } else {
            session = try await self.destination(anchor: nil)
        }
        let panes = try await tmux.readWorkspacePanes()
        guard
            let session, let pane = panes.first(where: {
                $0.paneId == creation.paneID && $0.tmuxServerID == creation.scope.serverID && $0.workspaceIdentity?.isSameSession(as: session.identity) == true
            }) else {
            throw AgentWorkflowError("The created Agent is outside the Orbie room. Check its existing tab before retrying.")
        }
        let current = try await captureRoute(pane)
        _ = try await tmux.runWorkspaceCommand([
            ["set-option", "-t", TmuxService.sessionTarget(current.info.sessionName), Self.ownerOption, hostID.uuidString],
        ], target: TmuxService.sessionTarget(current.info.sessionName), identity: current.identity, scope: .session)
        return current.identity
    }

    package func consolidate(_ agents: [AgentID], anchor: WorkspacePaneIdentity?) async throws {
        await acquirePlacement()
        defer { releasePlacement() }
        try Task.checkCancellation()
        let panes = try await tmux.readWorkspacePanes()
        var seen = Set<AgentID>()
        var sources: [WorkspacePaneIdentity] = []
        for agent in agents where seen.insert(agent).inserted {
            guard agent.hostID == hostID else { throw AgentWorkflowError("An Orbie tab belongs to another Host.") }
            guard let identity = panes.first(where: { $0.workspaceIdentity?.paneID == agent.paneID })?.workspaceIdentity else { continue }
            sources.append(identity)
        }
        guard !sources.isEmpty else { return }
        try await withDestination(anchor: anchor) { destination in
            for source in sources {
                _ = try await tmux.moveRolePane(source, to: destination)
            }
        }
    }
}

/// Every writer checks the full server in the same synchronous queue as its mutation.
package enum OrbieSessionOwnership {
    package static let rejection = "ctrlx-orbie-session-ownership-conflict"

    package static func guarding(_ arguments: [String], hostID: UUID, excluding sessionID: UUID? = nil, startServer: Bool = false) -> [String] {
        let owned = "#{==:#{\(WorkspaceTmuxRecovery.orbieHostKey)},\(hostID.uuidString)}"
        let conflict = sessionID.map { "#{&&:\(owned),#{!=:#{\(WorkspaceTmuxRecovery.sessionKey)},\($0.uuidString)}}" } ?? owned
        let available = "#{==:#{S:#{?\(conflict),1,}},}"
        let body = arguments.map { $0 == ";" ? ";" : $0.posixSingleQuoted }.joined(separator: " ")
        let guarded = ["if-shell", "-F", available, body, "display-message -p \(rejection)"]
        // if-shell alone cannot start an absent tmux server. It must still check
        // for a concurrent owner if another client started one after discovery.
        return (startServer ? ["start-server", ";"] : []) + guarded
    }

    package static func validate(output: String) throws {
        guard !output.split(separator: "\n").contains(Substring(rejection)) else {
            throw WorkspaceRecoveryError("Another live room already belongs to Orbie on this Host. Current terminals were kept; resolve the room ownership before retrying.")
        }
    }
}

extension TmuxService {
    /// Moves a role without restarting its process or carrying unrelated split panes along.
    package func moveRolePane(_ source: WorkspacePaneIdentity, to destination: AgentWorkflowAgentCreation.Session, validate: @MainActor () async throws -> Void = { }) async throws -> WorkspacePaneIdentity {
        let result = try await runTmuxCommand(["list-panes", "-a", "-F", Self.paneListFormat])
        guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
        let panes = result.stdoutString.split(separator: "\n").compactMap { PaneInfo(fromTmuxOutput: String($0)) }
        let matches = panes.filter { source.isSamePane(as: $0.workspaceIdentity) }
        guard matches.count == 1, let pane = matches.first, let current = pane.workspaceIdentity else {
            throw AgentWorkflowError("The role terminal is missing or linked to multiple rooms. Resolve its location before moving it.")
        }
        if current.isSameSession(as: destination.identity) {
            try await validate()
            return current
        }
        guard current.serverID == destination.identity.serverID else { throw AgentWorkflowError("The Orbie destination belongs to a different tmux server.") }
        let siblings = panes.filter { $0.tmuxWindowId == pane.tmuxWindowId }
        let target = Self.sessionTarget(destination.name)
        let commands: [[String]]
        if siblings.count == 1, let window = pane.tmuxWindowId {
            commands = [["move-window", "-d", "-s", window, "-t", target]]
        } else {
            commands = [
                ["break-pane", "-d", "-s", pane.paneId, "-t", target, "-n", pane.windowName],
                ["set-option", "-w", "-t", pane.paneId, WorkspaceTmuxRecovery.windowKey, UUID().uuidString],
            ]
        }
        let guardedLayout = WorkspaceTerminalInputGuard.arguments(target: pane.paneId, condition: "#{&&:#{==:#{window_panes},\(siblings.count)},#{==:#{window_linked},0}}", commands: commands)
        let guardedWindow = try WorkspaceTerminalInputGuard.arguments(target: pane.paneId, identity: current, scope: .window, commands: [guardedLayout])
        let guardedDestination = try WorkspaceTerminalInputGuard.arguments(target: target, identity: destination.identity, scope: .session, commands: [guardedWindow])
        try await validate()
        _ = try await runWorkspaceCommand([guardedDestination], target: pane.paneId, identity: current)
        let moved = try await captureWorkspacePane(target: pane.paneId, expectedServerID: current.serverID)
        guard source.isSamePane(as: moved.identity), moved.identity.isSameSession(as: destination.identity) else {
            throw AgentWorkflowError("The Agent moved, but its Orbie room could not be confirmed. Refresh its existing tab.")
        }
        return moved.identity
    }
}
