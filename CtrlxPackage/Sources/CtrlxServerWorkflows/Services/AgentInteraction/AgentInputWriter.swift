import CtrlxNetworking
import CtrlxServerCore
import Foundation

/// Terminal writes share the human-input queue; native Chat uses its own queue.
/// Callers persist intent before entering this boundary and own its authorization.
@MainActor
final package class AgentInputWriter {
    package typealias Submit = @MainActor @Sendable (AgentWorkflowInstance, URL, [URL], @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void, @escaping @MainActor @Sendable ([Int]) async throws -> Void) async throws -> Void
    package let gate: AgentWorkflowInputGate
    package typealias Inspect = @MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    private let inspect: Inspect
    private let inspectChatFollowUp: Inspect?
    private let submit: Submit
    private let submitChatFollowUp: Submit?
    package typealias NativeSubmit = @MainActor @Sendable (AgentWorkflowInstance, UUID, URL, @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void) async throws -> Void
    private let inspectNativeChat: Inspect?
    private let submitNativeChat: NativeSubmit?
    private let nativeChatGate = AgentWorkflowInputGate()

    package init(gate: AgentWorkflowInputGate, inspect: @escaping Inspect, inspectChatFollowUp: Inspect? = nil, inspectNativeChat: Inspect? = nil, submitNativeChat: NativeSubmit? = nil, submit: @escaping Submit, submitChatFollowUp: Submit? = nil) {
        self.gate = gate
        self.inspect = inspect
        self.inspectChatFollowUp = inspectChatFollowUp
        self.submit = submit
        self.submitChatFollowUp = submitChatFollowUp
        self.inspectNativeChat = inspectNativeChat
        self.submitNativeChat = submitNativeChat
    }

    /// A native RPC has its own serial queue. Ordinary UI sends pass `inputClaim == nil`
    /// so terminal typing never revokes them; callers like auto-resume supply `inputClaim`
    /// and delegation supplies `validate`, both checked inside the queue before submit.
    package func writeNativeChat(
        instance: AgentWorkflowInstance,
        id: UUID,
        file: URL,
        chatFollowUp: Bool = false,
        inputClaim: AgentWorkflowInputGate.Claim? = nil,
        checkingWorkflowAgent: AgentID? = nil,
        authorize: @escaping @MainActor @Sendable () async throws -> AgentWorkflowWriteAuthorization,
        validate: (@Sendable () async throws -> Void)? = nil,
        beforeLaunch: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws -> Bool {
        guard instance.pluginID == "codex", let inspectNativeChat, let submitNativeChat else { return false }
        let claim = nativeChatGate.claim(paneID: instance.paneID)
        var committed = false
        func verify(_ live: AgentWorkflowInstance) throws {
            guard
                live.matchesBinding(instance), live.workingDirectory == instance.workingDirectory,
                live.capabilityIssue == nil else {
                throw AgentWorkflowError("The Agent changed or is waiting for a native question or approval. Nothing was sent.")
            }
            if let inputIssue = live.inputIssue {
                throw AgentWorkflowInputNotWritten(reason: inputIssue, isTransientBusy: true)
            }
            let expectedReady = chatFollowUp ? (live.readiness == .busy) : (live.readiness == .ready)
            guard expectedReady else {
                throw AgentWorkflowInputNotWritten(
                    reason: chatFollowUp ? "The Agent is no longer working. Refresh before sending." : "The Agent became busy before this message was sent. Nothing was sent.",
                    isTransientBusy: true
                )
            }
        }
        do {
            try await nativeChatGate.workflow(claim) { @MainActor in
                if let inputClaim {
                    try self.gate.validate(inputClaim)
                }
                let live = try await inspectNativeChat(instance)
                try verify(live)
                let authorization = try await authorize()
                if let validate {
                    try await validate()
                    let current = try await inspectNativeChat(instance)
                    try verify(current)
                }
                if let inputClaim {
                    try self.gate.validate(inputClaim)
                }
                try Task.checkCancellation()
                try await submitNativeChat(live, id, file) { launch in
                    try Task.checkCancellation()
                    if let inputClaim {
                        try self.gate.perform(inputClaim, checkingWorkflowAgent: checkingWorkflowAgent) {
                            try beforeLaunch?()
                            try authorization.perform(launch)
                        }
                    } else {
                        try beforeLaunch?()
                        try authorization.perform(launch)
                    }
                    committed = true
                }
            }
        } catch let error as AgentWorkflowInputNotWritten {
            throw error
        } catch {
            if !committed {
                let transient = error.localizedDescription == AgentWorkflowInputGate.workflowReservedMessage
                    || error.localizedDescription == AgentWorkflowInputGate.terminalInputChangedMessage
                    || error.localizedDescription == AgentWorkflowInputGate.terminalInputChangedBeforeSubmissionMessage
                    || error is AgentRestartError
                throw AgentWorkflowInputNotWritten(reason: error.localizedDescription, isTransientBusy: transient)
            }
            throw error
        }
        return true
    }

    package static func validate(_ text: String, instance: AgentWorkflowInstance) throws {
        guard
            let limit = instance.capabilities?.maximumInputBytes, text.utf8.count <= limit,
            !text.isEmpty,
            text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t" }) else {
            throw AgentWorkflowError("The message exceeds this Agent's input limit or contains terminal control characters. Nothing was sent.")
        }
    }

    private func verifyWriteTarget(
        _ checked: AgentWorkflowInstance,
        against instance: AgentWorkflowInstance,
        claim: AgentWorkflowInputGate.Claim,
        approval: AgentWorkflowApproval?,
        stage: String,
        allowDeferredReadiness: Bool
    ) throws {
        guard approval?.matches(checked) != false else {
            throw AgentWorkflowError("The approved target changed before submission.")
        }
        guard checked.matchesBinding(instance), checked.paneID == claim.paneID else {
            throw AgentWorkflowError("The Agent or its conversation changed \(stage). Nothing was sent.")
        }
        guard checked.workingDirectory == instance.workingDirectory else {
            throw AgentWorkflowError("The Agent's folder changed \(stage). Nothing was sent.")
        }
        if let capabilityIssue = checked.capabilityIssue {
            throw AgentWorkflowError("\(capabilityIssue) Nothing was sent.")
        }
        switch checked.readiness {
        case .ready:
            return
        case .draft:
            throw AgentWorkflowInputNotWritten(reason: "The Agent has an unsent draft. Nothing was sent.", isTransientBusy: true)
        case .awaitingHuman:
            throw AgentWorkflowInputNotWritten(reason: "A question or permission request needs a response. Nothing was sent.", isTransientBusy: true)
        case .busy:
            if allowDeferredReadiness, approval == nil {
                try self.gate.validate(claim)
                throw AgentWorkflowRetryDeferredError(reason: "The Agent is still working.", readiness: .busy)
            }
            throw AgentWorkflowInputNotWritten(reason: "The Agent is still working. Nothing was sent.", isTransientBusy: true)
        case .unavailable:
            if AgentWorkflowComposerInspection.isCopyModeIssue(checked.inputIssue) {
                throw AgentWorkflowInputNotWritten(
                    reason: checked.inputIssue ?? AgentWorkflowComposerInspection.copyModeIssue,
                    isTransientBusy: true
                )
            }
            let reason = checked.inputIssue ?? "The terminal's empty input could not be verified. Nothing was sent."
            if allowDeferredReadiness, approval == nil {
                try self.gate.validate(claim)
                throw AgentWorkflowRetryDeferredError(reason: reason, readiness: .unavailable)
            }
            throw AgentWorkflowInputNotWritten(reason: reason, isTransientBusy: true)
        }
    }

    package func write(
        instance: AgentWorkflowInstance,
        file: URL,
        images: [URL],
        claim: AgentWorkflowInputGate.Claim,
        chatFollowUp: Bool = false,
        deferTransientReadiness: Bool = false,
        checkingWorkflowAgent: AgentID? = nil,
        authorize: @escaping @MainActor @Sendable () async throws -> AgentWorkflowWriteAuthorization,
        validate: (@Sendable () async throws -> Void)? = nil,
        configure: (@MainActor @Sendable (AgentWorkflowInstance, AgentWorkflowWriteAuthorization) async throws -> Void)? = nil,
        beforeLaunch: (@MainActor @Sendable () throws -> Void)? = nil,
        imagesReady: @escaping @MainActor @Sendable ([Int]) async throws -> Void = { _ in }
    ) async throws {
        var committed = false
        var hasApproval = false
        let allowDeferred = deferTransientReadiness && !chatFollowUp
        do {
            try await gate.workflow(claim) { @MainActor in
                let live: AgentWorkflowInstance
                let reinspect: Inspect
                if chatFollowUp {
                    guard
                        let inspectChatFollowUp = self.inspectChatFollowUp, !instance.conversationID.isEmpty,
                        instance.readiness == .busy else { throw AgentWorkflowError("Refresh the Agent before sending a follow-up.") }
                    reinspect = inspectChatFollowUp
                    live = try await inspectChatFollowUp(instance)
                    guard live.workingDirectory == instance.workingDirectory else { throw AgentWorkflowError("The Agent's folder changed.") }
                } else {
                    reinspect = self.inspect
                    live = try await self.inspect(instance)
                }
                try self.verifyWriteTarget(
                    live,
                    against: instance,
                    claim: claim,
                    approval: nil,
                    stage: "before submission",
                    allowDeferredReadiness: allowDeferred
                )
                let authorization = try await authorize()
                hasApproval = authorization.approval != nil
                guard authorization.approval?.matches(live) != false else {
                    throw AgentWorkflowError("The approved target changed before submission.")
                }
                if let validate {
                    try await validate()
                    let current = try await reinspect(instance)
                    try self.verifyWriteTarget(
                        current,
                        against: instance,
                        claim: claim,
                        approval: authorization.approval,
                        stage: "while validating the handoff",
                        allowDeferredReadiness: allowDeferred
                    )
                }
                // Protect explicit step model settings from out-of-band native switches
                // between model configuration and final task submission.
                let stepModelDelivery = configure != nil ? self.gate.beginStepModelDelivery(paneID: claim.paneID) : nil
                defer {
                    if let stepModelDelivery {
                        self.gate.endStepModelDelivery(paneID: claim.paneID, token: stepModelDelivery)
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
                    try self.verifyWriteTarget(
                        current,
                        against: instance,
                        claim: claim,
                        approval: authorization.approval,
                        stage: "before submission",
                        allowDeferredReadiness: allowDeferred
                    )
                }
                try Task.checkCancellation()
                try self.gate.validate(claim)
                let activeSubmit = chatFollowUp ? (self.submitChatFollowUp ?? self.submit) : self.submit
                try await activeSubmit(live, file, images, { launch in
                    try Task.checkCancellation()
                    try self.gate.perform(claim, checkingWorkflowAgent: checkingWorkflowAgent) {
                        try beforeLaunch?()
                        try authorization.perform(launch)
                    }
                    committed = true
                }, imagesReady)
            }
        } catch let error as AgentWorkflowAutomaticRetrySuppressedError {
            if !committed {
                throw error
            }
            throw AgentWorkflowError(error.localizedDescription)
        } catch let deferred as AgentWorkflowRetryDeferredError {
            if !committed {
                if allowDeferred, !hasApproval {
                    do {
                        try self.gate.validate(claim)
                    } catch {
                        let transient = error.localizedDescription == AgentWorkflowInputGate.workflowReservedMessage
                            || error.localizedDescription == AgentWorkflowInputGate.terminalInputChangedMessage
                            || error.localizedDescription == AgentWorkflowInputGate.terminalInputChangedBeforeSubmissionMessage
                            || error is AgentRestartError
                        throw AgentWorkflowInputNotWritten(reason: error.localizedDescription, isTransientBusy: transient)
                    }
                    throw deferred
                }
                throw AgentWorkflowInputNotWritten(reason: deferred.reason, isTransientBusy: true)
            }
            throw AgentWorkflowError(deferred.localizedDescription)
        } catch is AgentWorkflowTranscriptChangedBeforeLaunch {
            if !committed {
                throw AgentWorkflowTranscriptChangedBeforeLaunch()
            }
            throw AgentWorkflowError("The Agent's native transcript changed while preparing input. Check the draft; nothing will be resent.")
        } catch let error as AgentWorkflowInputNotWritten {
            if !committed {
                throw error
            }
            if !images.isEmpty {
                throw AgentWorkflowError(error.localizedDescription)
            }
            throw error
        } catch {
            if !committed {
                let transient = error.localizedDescription == AgentWorkflowInputGate.workflowReservedMessage
                    || error.localizedDescription == AgentWorkflowInputGate.terminalInputChangedMessage
                    || error.localizedDescription == AgentWorkflowInputGate.terminalInputChangedBeforeSubmissionMessage
                    || error is AgentRestartError
                throw AgentWorkflowInputNotWritten(reason: error.localizedDescription, isTransientBusy: transient)
            }
            throw error
        }
    }
}
