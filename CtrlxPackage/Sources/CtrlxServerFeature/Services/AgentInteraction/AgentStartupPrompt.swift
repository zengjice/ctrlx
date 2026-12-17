import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// Startup menus can precede conversation discovery. Their keys never authorize a message paste.
enum AgentStartupPrompt: Sendable {
    case skipUpdate
    case trustFolder

    typealias AuthorizeFolder = @Sendable (AgentProcessBinding) async throws -> Bool

    struct Snapshot: Sendable {
        let binding: AgentProcessBinding
        let directory: String
        let terminal: AgentWorkflowTerminalCapture

        func matches(_ original: AgentWorkflowInstance) -> Bool {
            let screen = terminal
            return binding.paneID == original.paneID && binding.workspacePane.isSamePane(as: original.workspacePane)
                && binding.pluginID == original.pluginID && !binding.runtimeID.isEmpty && binding.runtimeID != original.processRuntimeID
                && directory.utf8.elementsEqual(original.workingDirectory.utf8) && !screen.inCopyMode && !screen.cursorVisible
                && (20...4_096).contains(screen.width) && (1...512).contains(screen.height)
                && (0..<screen.width).contains(screen.cursorX) && (0..<screen.height).contains(screen.cursorY)
        }
    }

    @MainActor
    static func handleIfPresent(
        original: AgentWorkflowInstance, provider: any AgentWorkflowProviding, pending: Set<Self>,
        authorizeFolder: AuthorizeFolder? = nil,
        gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        validate: @escaping @MainActor @Sendable () async throws -> Void,
        capture: @escaping @MainActor @Sendable () async throws -> Snapshot?,
        send: @escaping @MainActor @Sendable (Self, Snapshot, AgentWorkflowInputGate.Claim) async throws -> Void
    ) async throws -> Self? {
        try Task.checkCancellation()
        try gate.validate(claim)
        guard claim.paneID == original.paneID else { throw AgentRestartError("The recovery terminal changed.") }
        guard let first = try await capture(), first.matches(original) else { return nil }
        let lines = first.terminal.plainLines
        guard lines.count >= first.terminal.height else { return nil }
        let visible = Array(lines.prefix(first.terminal.height))
        let action: Self
        if pending.contains(.skipUpdate), provider.isSkippableStartupUpdate(visible) {
            action = .skipUpdate
        } else {
            guard
                pending.contains(.trustFolder), authorizeFolder != nil,
                let recognizer = provider as? any AgentStartupFolderTrustProviding,
                recognizer.isStartupFolderTrust(visible, directory: first.directory) else { return nil }
            @Dependency(WorkspaceAgentProcessClient.self) var processes
            let invocation = try await processes.invocation(first.binding.processID, first.binding.runtimeID)
            guard recognizer.isFolderTrustResume(invocation, conversationID: original.conversationID, directory: first.directory) else { return nil }
            action = .trustFolder
        }
        return try await gate.workflow(claim) { @MainActor in
            try await validate()
            guard
                let current = try await capture(), current.matches(original),
                current.binding.processID == first.binding.processID, current.binding.runtimeID == first.binding.runtimeID,
                current.terminal == first.terminal else { return nil }
            try await validate()
            if action == .trustFolder {
                guard try await authorizeFolder?(current.binding) == true else { return nil }
                // Directory checks can suspend while the user pauses the workflow.
                try await validate()
            }
            try Task.checkCancellation()
            try gate.validate(claim)
            try await send(action, current, claim)
            return action
        }
    }

    @MainActor
    func send(
        _ snapshot: Snapshot, tmuxService: TmuxService, gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        authorizeTrust: AgentWorkflowAutoResume.AuthorizeTrust?
    ) async throws {
        let commands = try commands(paneID: snapshot.binding.paneID, capture: snapshot.terminal)
        let authorization = self == .trustFolder ? try await authorizeTrust?() : nil
        _ = try await tmuxService.runWorkspaceCommand(commands, target: snapshot.binding.paneID, identity: snapshot.binding.workspacePane) { launch in
            @Dependency(AgentSessionIdentityClient.self) var identities
            try Task.checkCancellation()
            try gate.perform(claim) {
                guard identities.runtimeID(snapshot.binding.processID) == snapshot.binding.runtimeID else {
                    throw AgentRestartError("The Agent process changed before handling its startup prompt.")
                }
                if let authorization {
                    try authorization.perform(launch)
                } else {
                    try launch()
                }
            }
        }
    }

    func commands(paneID: String, capture: AgentWorkflowTerminalCapture) throws -> [[String]] {
        let command = capture.foregroundCommand
        guard
            !command.isEmpty, command.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }) else { throw AgentRestartError("The foreground Agent command could not be verified.") }
        var conditions = [
            "#{==:#{pane_current_command},\(command)}", "#{==:#{pane_in_mode},0}", "#{==:#{cursor_flag},0}",
            "#{==:#{cursor_x},\(capture.cursorX)}", "#{==:#{cursor_y},\(capture.cursorY)}",
            "#{==:#{pane_width},\(capture.width)}", "#{==:#{pane_height},\(capture.height)}",
        ]
        if self == .trustFolder {
            conditions.append("#{==:#{alternate_on},1}")
        }
        let condition = conditions.dropFirst().reduce(conditions[0]) { "#{&&:\($0),\($1)}" }
        let key = self == .skipUpdate ? "Escape" : "Enter"
        return [WorkspaceTerminalInputGuard.arguments(target: paneID, condition: condition, commands: [["send-keys", "-t", paneID, key]])]
    }
}
