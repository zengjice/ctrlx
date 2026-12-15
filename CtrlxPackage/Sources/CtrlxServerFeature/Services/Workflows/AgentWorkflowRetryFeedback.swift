import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// A retry may dismiss a rating survey, never submit the task through it.
@MainActor
enum AgentWorkflowRetryFeedback {
    typealias Authorize = @Sendable () async throws -> AgentWorkflowWriteAuthorization
    typealias Skip = @Sendable (AgentWorkflowInstance, AgentWorkflowInputGate.Claim, @escaping Authorize) async throws -> Bool

    static func skipIfPresent(
        instance: AgentWorkflowInstance, provider: any AgentWorkflowProviding,
        gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        capture: @escaping @MainActor @Sendable () async throws -> AgentWorkflowTerminalCapture,
        inspect: @escaping @MainActor @Sendable () async throws -> AgentWorkflowInstance,
        authorize: @escaping Authorize,
        send: @escaping @MainActor @Sendable ([[String]], AgentWorkflowWriteAuthorization) async throws -> Void
    ) async throws -> Bool {
        guard
            let provider = provider as? any AgentWorkflowRetryFeedbackProviding,
            claim.paneID == instance.paneID, !instance.conversationID.isEmpty else { return false }
        let first = try await capture()
        let lines = first.plainLines
        guard
            !first.inCopyMode, first.bracketedPaste != false,
            (20...4_096).contains(first.width), (1...512).contains(first.height),
            (0..<first.width).contains(first.cursorX), (0..<first.height).contains(first.cursorY),
            first.cursorX != provider.workflowComposer.prompt.count || !first.cursorVisible,
            lines.count >= first.height,
            provider.isSkippableRetryFeedback(Array(lines.prefix(first.height))) else { return false }
        return try await gate.workflow(claim) { @MainActor in
            let live = try await inspect()
            guard
                live.matchesBinding(instance), live.paneID == instance.paneID,
                live.readiness == .unavailable, live.capabilityIssue == nil,
                try await capture() == first else { return false }
            let commands = try commands(paneID: instance.paneID, capture: first)
            try Task.checkCancellation()
            try gate.validate(claim)
            let authorization = try await authorize()
            try await send(commands, authorization)
            return true
        }
    }

    nonisolated static func commands(paneID: String, capture: AgentWorkflowTerminalCapture) throws -> [[String]] {
        try AgentWorkflowTmuxSubmission.guardedCommands(
            [["send-keys", "-t", paneID, "-l", "0"]], paneID: paneID, capture: capture
        )
    }
}
