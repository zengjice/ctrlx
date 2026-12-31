import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// A retry may dismiss a rating survey, never submit the task through it.
@MainActor
package enum AgentWorkflowRetryFeedback {
    package typealias Authorize = AgentPromptAction.AuthorizeWrite
    package typealias Skip = @Sendable (AgentWorkflowInstance, AgentWorkflowInputGate.Claim, @escaping Authorize) async throws -> Bool

    package static func skipIfPresent(
        instance: AgentWorkflowInstance, provider: any AgentWorkflowProviding,
        gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        capture: @escaping @MainActor @Sendable () async throws -> AgentWorkflowTerminalCapture,
        inspect: @escaping @MainActor @Sendable () async throws -> AgentWorkflowInstance,
        authorize: @escaping Authorize,
        send: @escaping @MainActor @Sendable (AgentPromptAction.Snapshot, AgentWorkflowWriteAuthorization) async throws -> Void
    ) async throws -> Bool {
        guard let recognizer = provider as? any AgentPromptProviding, !instance.conversationID.isEmpty else { return false }
        let action: AgentPromptAction?
        do {
            action = try await AgentPromptAction.handleIfPresent(
                original: instance, provider: recognizer, pending: [.skipFeedback], resuming: false, authorize: { _ in
                    try await authorize()
                },
                gate: gate, claim: claim, validate: {
                    let live = try await inspect()
                    guard live.matchesBinding(instance), live.readiness == .unavailable, live.capabilityIssue == nil else {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                }, capture: {
                    let terminal = try await capture()
                    guard
                        let binding = AgentProcessBinding(
                            paneID: instance.paneID, workspacePane: instance.workspacePane,
                            detected: .init(path: instance.workingDirectory, pluginID: instance.pluginID, processIDs: [String(instance.processID)]),
                            runtimeID: { _ in instance.processRuntimeID }
                        ) else { return nil }
                    return .init(binding: binding, directory: instance.workingDirectory, terminal: terminal)
                }, send: { _, snapshot, _, prepared in
                    guard let authorization = prepared else { throw AgentWorkflowError("The feedback write was not authorized.") }
                    try await send(snapshot, authorization)
                }
            )
        } catch is AgentWorkflowInspectionUnavailable {
            return false
        }
        return action == .skipFeedback
    }
}
