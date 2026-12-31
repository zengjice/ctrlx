import CtrlxServerCore
import CtrlxNetworking
import Foundation

extension TmuxService {
    /// A Chat key is tied to its verified Agent, unlike ordinary Terminal input.
    package nonisolated func sendChatNavigation(
        _ key: TmuxKey, instance: AgentWorkflowInstance,
        verify: @escaping @MainActor @Sendable () async throws -> AgentWorkflowTerminalCapture,
        launch: @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void
    ) async throws {
        guard key == .up || key == .down, let gate = workflowInputGate else {
            throw AgentWorkflowError("Agent navigation is not ready.")
        }
        let result = try await gate.chatNavigation(instance) {
            try gate.checkChatNavigation(instance)
            let capture = try await verify()
            let commands = try AgentWorkflowTmuxSubmission.guardedCommands(
                [["send-keys", "-t", instance.paneID, "--", key.tmuxKeyName]], paneID: instance.paneID, capture: capture
            )
            let arguments = try WorkspaceTerminalInputGuard.arguments(target: instance.paneID, identity: instance.workspacePane, commands: commands)
            return try await self.runTmuxCommand(arguments) { start in
                try gate.performChatNavigation(instance) { try launch(start) }
            }
        }
        guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
        try WorkspaceTerminalInputGuard.validate(output: result.stdoutString)
        guard result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) != AgentWorkflowTmuxSubmission.rejection else {
            throw AgentWorkflowInputNotWritten(reason: "The foreground Agent or terminal input mode changed. Navigation was not sent.")
        }
    }
}
