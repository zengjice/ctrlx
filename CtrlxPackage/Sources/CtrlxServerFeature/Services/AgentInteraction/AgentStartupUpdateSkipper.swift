import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Startup menus can precede native conversation discovery. This proof authorizes
/// only skipping an update in the newly launched process, never a message paste.
@MainActor
enum AgentStartupUpdateSkipper {
    struct Snapshot: Sendable {
        let binding: AgentProcessBinding
        let directory: String
        let terminal: AgentWorkflowTerminalCapture

        func matches(_ original: AgentWorkflowInstance, provider: any AgentWorkflowProviding) -> Bool {
            let screen = terminal
            return binding.paneID == original.paneID && binding.workspacePane.isSamePane(as: original.workspacePane)
                && binding.pluginID == original.pluginID && binding.runtimeID != original.processRuntimeID
                && directory == original.workingDirectory && !screen.inCopyMode && !screen.cursorVisible
                && (20...4_096).contains(screen.width) && (1...512).contains(screen.height)
                && (0..<screen.width).contains(screen.cursorX) && (0..<screen.height).contains(screen.cursorY)
                && screen.plainLines.count >= screen.height
                && provider.isSkippableStartupUpdate(Array(screen.plainLines.prefix(screen.height)))
        }
    }

    static func skipIfPresent(
        original: AgentWorkflowInstance, provider: any AgentWorkflowProviding,
        gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        validate: @escaping @MainActor @Sendable () async throws -> Void,
        capture: @escaping @MainActor @Sendable () async throws -> Snapshot?,
        send: @escaping @MainActor @Sendable (Snapshot, AgentWorkflowInputGate.Claim) async throws -> Void
    ) async throws -> Bool {
        try Task.checkCancellation()
        try gate.validate(claim)
        guard claim.paneID == original.paneID else { throw AgentRestartError("The recovery terminal changed.") }
        guard let first = try await capture(), first.matches(original, provider: provider) else { return false }
        return try await gate.workflow(claim) { @MainActor in
            try await validate()
            guard
                let current = try await capture(), current.matches(original, provider: provider),
                current.binding.processID == first.binding.processID, current.binding.runtimeID == first.binding.runtimeID,
                current.terminal == first.terminal else { return false }
            try await validate()
            try Task.checkCancellation()
            try gate.validate(claim)
            try await send(current, claim)
            return true
        }
    }

    static func commands(paneID: String, capture: AgentWorkflowTerminalCapture) throws -> [[String]] {
        let command = capture.foregroundCommand
        guard
            !command.isEmpty, command.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }) else { throw AgentRestartError("The foreground Agent command could not be verified.") }
        let conditions = [
            "#{==:#{pane_current_command},\(command)}", "#{==:#{pane_in_mode},0}", "#{==:#{cursor_flag},0}",
            "#{==:#{cursor_x},\(capture.cursorX)}", "#{==:#{cursor_y},\(capture.cursorY)}",
            "#{==:#{pane_width},\(capture.width)}", "#{==:#{pane_height},\(capture.height)}",
        ]
        let condition = conditions.dropFirst().reduce(conditions[0]) { "#{&&:\($0),\($1)}" }
        return [WorkspaceTerminalInputGuard.arguments(target: paneID, condition: condition, commands: [["send-keys", "-t", paneID, "Escape"]])]
    }
}
