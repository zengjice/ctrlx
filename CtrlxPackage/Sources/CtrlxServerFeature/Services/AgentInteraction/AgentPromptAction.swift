import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// Menus may precede conversation discovery. Their keys never submit a message.
extension AgentPromptAction {
    typealias AuthorizeFolder = @Sendable (AgentProcessBinding) async throws -> Bool
    typealias AuthorizeWrite = @Sendable () async throws -> AgentWorkflowWriteAuthorization
    typealias CheckWrite = @MainActor @Sendable () throws -> Void

    struct Snapshot: Sendable {
        let binding: AgentProcessBinding
        let directory: String
        let terminal: AgentWorkflowTerminalCapture

        func matches(_ original: AgentWorkflowInstance, resuming: Bool) -> Bool {
            let screen = terminal
            return binding.paneID == original.paneID && binding.workspacePane.isSamePane(as: original.workspacePane)
                && binding.pluginID == original.pluginID && !binding.runtimeID.isEmpty
                && (resuming ? binding.runtimeID != original.processRuntimeID : binding.matches(original))
                && directory.utf8.elementsEqual(original.workingDirectory.utf8) && !screen.inCopyMode
                && (20...4_096).contains(screen.width) && (1...512).contains(screen.height)
                && (0..<screen.width).contains(screen.cursorX) && (0..<screen.height).contains(screen.cursorY)
        }
    }

    @MainActor
    static func handleIfPresent(
        original: AgentWorkflowInstance, provider: any AgentPromptProviding, pending: Set<Self>, resuming: Bool = true,
        initial: Snapshot? = nil,
        authorizeFolder: AuthorizeFolder? = nil,
        authorize: @escaping @MainActor @Sendable (Self) async throws -> AgentWorkflowWriteAuthorization? = { _ in nil },
        gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        validate: @escaping @MainActor @Sendable () async throws -> Void,
        capture: @escaping @MainActor @Sendable () async throws -> Snapshot?,
        send: @escaping @MainActor @Sendable (Self, Snapshot, AgentWorkflowInputGate.Claim, AgentWorkflowWriteAuthorization?) async throws -> Void
    ) async throws -> Self? {
        try Task.checkCancellation()
        try gate.validate(claim)
        guard claim.paneID == original.paneID else { throw AgentRestartError("The recovery terminal changed.") }
        let captured: Snapshot?
        if let initial {
            captured = initial
        } else {
            captured = try await capture()
        }
        guard let first = captured, first.matches(original, resuming: resuming) else { return nil }
        let lines = first.terminal.plainLines
        guard lines.count >= first.terminal.height else { return nil }
        let visible = Array(lines.prefix(first.terminal.height))
        guard let action = provider.promptAction(in: visible, directory: first.directory), pending.contains(action) else { return nil }
        if action == .skipFeedback {
            guard first.terminal.bracketedPaste != false else { return nil }
            if let workflow = provider as? any AgentWorkflowProviding {
                guard first.terminal.cursorX != workflow.workflowComposer.prompt.count || !first.terminal.cursorVisible else { return nil }
            }
        } else {
            guard !first.terminal.cursorVisible else { return nil }
        }
        if action == .trustFolder {
            guard
                pending.contains(.trustFolder), authorizeFolder != nil,
                let recognizer = provider as? any AgentStartupFolderTrustProviding,
                recognizer.isStartupFolderTrust(visible, directory: first.directory) else { return nil }
            @Dependency(WorkspaceAgentProcessClient.self) var processes
            let invocation = try await processes.invocation(first.binding.processID, first.binding.runtimeID)
            guard recognizer.isFolderTrustResume(invocation, conversationID: original.conversationID, directory: first.directory) else { return nil }
        }
        return try await gate.workflow(claim) { @MainActor in
            try await validate()
            let authorization = try await authorize(action)
            try await validate()
            // Slow readiness checks finish before the final menu comparison.
            guard
                let current = try await capture(), current.matches(original, resuming: resuming),
                current.binding.processID == first.binding.processID, current.binding.runtimeID == first.binding.runtimeID,
                current.terminal == first.terminal else { return nil }
            if action == .trustFolder {
                guard try await authorizeFolder?(current.binding) == true else { return nil }
                // Capture and directory inspection can suspend while the caller changes.
                try await validate()
            }
            try Task.checkCancellation()
            try gate.validate(claim)
            try await send(action, current, claim, authorization)
            return action
        }
    }

    @MainActor
    func send(
        _ snapshot: Snapshot, tmuxService: TmuxService, gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        authorization: AgentWorkflowWriteAuthorization? = nil, checkWrite: @escaping CheckWrite = { }
    ) async throws {
        let commands = try commands(paneID: snapshot.binding.paneID, capture: snapshot.terminal)
        try checkWrite()
        let result = try await tmuxService.runWorkspaceCommand(commands, target: snapshot.binding.paneID, identity: snapshot.binding.workspacePane) { launch in
            @Dependency(AgentSessionIdentityClient.self) var identities
            try Task.checkCancellation()
            try gate.perform(claim) {
                guard identities.runtimeID(snapshot.binding.processID) == snapshot.binding.runtimeID else {
                    throw AgentRestartError("The Agent process changed before handling its startup prompt.")
                }
                try checkWrite()
                if let authorization {
                    try authorization.perform(launch)
                } else {
                    try launch()
                }
            }
        }
        guard ![WorkspaceTerminalInputGuard.rejection, AgentWorkflowTmuxSubmission.rejection].contains(result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw AgentRestartError("The terminal changed before handling its prompt.")
        }
    }

    func commands(paneID: String, capture: AgentWorkflowTerminalCapture) throws -> [[String]] {
        let key: String
        switch self {
        case .skipFeedback:
            return try AgentWorkflowTmuxSubmission.guardedCommands(
                [["send-keys", "-t", paneID, "-l", "0"]], paneID: paneID, capture: capture
            )
        case .skipUpdate:
            key = "Escape"
        case .trustFolder:
            key = "Enter"
        }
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
        return [WorkspaceTerminalInputGuard.arguments(target: paneID, condition: condition, commands: [["send-keys", "-t", paneID, key]])]
    }
}
