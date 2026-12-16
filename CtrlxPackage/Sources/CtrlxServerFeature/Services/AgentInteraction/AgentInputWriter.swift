import CtrlxNetworking
import Foundation

/// Terminal writes share the human-input queue; native Chat uses its own queue.
/// Callers persist intent before entering this boundary and own its authorization.
@MainActor
final class AgentInputWriter {
    typealias Submit = @MainActor @Sendable (AgentWorkflowInstance, URL, [URL], @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void, @escaping @MainActor @Sendable ([Int]) async throws -> Void) async throws -> Void
    let gate: AgentWorkflowInputGate
    typealias Inspect = @MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    private let inspect: Inspect
    private let inspectChatFollowUp: Inspect?
    private let submit: Submit
    typealias NativeSubmit = @MainActor @Sendable (AgentWorkflowInstance, UUID, URL, @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void) async throws -> Void
    private let inspectNativeChat: Inspect?
    private let submitNativeChat: NativeSubmit?
    private let nativeChatGate = AgentWorkflowInputGate()

    init(gate: AgentWorkflowInputGate, inspect: @escaping Inspect, inspectChatFollowUp: Inspect? = nil, inspectNativeChat: Inspect? = nil, submitNativeChat: NativeSubmit? = nil, submit: @escaping Submit) {
        self.gate = gate
        self.inspect = inspect
        self.inspectChatFollowUp = inspectChatFollowUp
        self.submit = submit
        self.inspectNativeChat = inspectNativeChat
        self.submitNativeChat = submitNativeChat
    }

    /// A native RPC has its own serial queue. Terminal typing never revokes it
    /// and cannot be held behind its network response.
    func writeNativeChat(instance: AgentWorkflowInstance, id: UUID, file: URL, authorize: @escaping @MainActor @Sendable () async throws -> AgentWorkflowWriteAuthorization) async throws -> Bool {
        guard instance.pluginID == "codex", let inspectNativeChat, let submitNativeChat else { return false }
        let claim = nativeChatGate.claim(paneID: instance.paneID)
        var committed = false
        do {
            try await nativeChatGate.workflow(claim) { @MainActor in
                let live = try await inspectNativeChat(instance)
                guard
                    live.matchesBinding(instance), live.workingDirectory == instance.workingDirectory,
                    live.capabilityIssue == nil, live.inputIssue == nil,
                    live.readiness == .ready || live.readiness == .busy else {
                    throw AgentWorkflowError(live.inputIssue ?? "The Agent changed or is waiting for a native question or approval. Nothing was sent.")
                }
                let authorization = try await authorize()
                try Task.checkCancellation()
                try await submitNativeChat(live, id, file) { launch in
                    try Task.checkCancellation()
                    try authorization.perform(launch)
                    committed = true
                }
            }
        } catch let error as AgentWorkflowInputNotWritten {
            throw error
        } catch {
            if !committed {
                throw AgentWorkflowInputNotWritten(reason: error.localizedDescription)
            }
            throw error
        }
        return true
    }

    static func validate(_ text: String, instance: AgentWorkflowInstance) throws {
        guard
            let limit = instance.capabilities?.maximumInputBytes, text.utf8.count <= limit,
            !text.isEmpty,
            text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t" }) else {
            throw AgentWorkflowError("The message exceeds this Agent's input limit or contains terminal control characters. Nothing was sent.")
        }
    }

    func write(
        instance: AgentWorkflowInstance,
        file: URL,
        images: [URL],
        claim: AgentWorkflowInputGate.Claim,
        chatFollowUp: Bool = false,
        authorize: @escaping @MainActor @Sendable () async throws -> AgentWorkflowWriteAuthorization,
        validate: (@Sendable () async throws -> Void)? = nil,
        configure: (@MainActor @Sendable (AgentWorkflowInstance, AgentWorkflowWriteAuthorization) async throws -> Void)? = nil,
        imagesReady: @escaping @MainActor @Sendable ([Int]) async throws -> Void = { _ in }
    ) async throws {
        var committed = false
        do {
            try await gate.workflow(claim) { @MainActor in
                let live: AgentWorkflowInstance
                if chatFollowUp {
                    guard
                        let inspectChatFollowUp = self.inspectChatFollowUp, !instance.conversationID.isEmpty,
                        instance.readiness == .busy else { throw AgentWorkflowError("Refresh the Agent before sending a follow-up.") }
                    live = try await inspectChatFollowUp(instance)
                    guard live.workingDirectory == instance.workingDirectory else { throw AgentWorkflowError("The Agent's directory changed.") }
                } else {
                    live = try await self.inspect(instance)
                }
                guard live.matchesBinding(instance), live.paneID == claim.paneID, live.capabilityIssue == nil, live.readiness == .ready else {
                    throw AgentWorkflowError("The Agent changed or its input is no longer empty. Nothing was sent.")
                }
                let authorization = try await authorize()
                guard authorization.approval?.matches(live) != false else {
                    throw AgentWorkflowError("The approved target changed before submission.")
                }
                if let validate {
                    try await validate()
                    let current = try await self.inspect(instance)
                    guard current.matchesBinding(instance), current.paneID == claim.paneID, current.workingDirectory == instance.workingDirectory, current.capabilityIssue == nil, current.readiness == .ready else {
                        throw AgentWorkflowError("The Agent changed while validating the handoff. Nothing was sent.")
                    }
                }
                if let configure {
                    try authorization.beginConfiguration()
                    defer { authorization.endConfiguration() }
                    try await configure(live, authorization)
                }
                // Model configuration can outlast the runner's preflight. Recheck the
                // approved evidence, then inspect the target again before submitting.
                if configure != nil || authorization.validateBeforeSubmit != nil {
                    try await authorization.validateBeforeSubmit?()
                    let current = try await self.inspect(instance)
                    guard authorization.approval?.matches(current) != false, current.matchesBinding(instance), current.paneID == claim.paneID, current.capabilityIssue == nil, current.readiness == .ready else {
                        throw AgentWorkflowError("The Agent changed or its input is no longer empty. Nothing was sent.")
                    }
                }
                try Task.checkCancellation()
                try self.gate.validate(claim)
                try await self.submit(live, file, images, { launch in
                    try Task.checkCancellation()
                    try self.gate.validate(claim)
                    try authorization.perform(launch)
                    committed = true
                }, imagesReady)
            }
        } catch {
            if !committed {
                throw AgentWorkflowInputNotWritten(reason: error.localizedDescription)
            }
            if !images.isEmpty, error is AgentWorkflowInputNotWritten {
                throw AgentWorkflowError(error.localizedDescription)
            }
            throw error
        }
    }
}
