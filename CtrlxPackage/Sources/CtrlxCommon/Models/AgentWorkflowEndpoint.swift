import CtrlxNetworking
import Foundation

/// Mac Host and both Viewers share the same operator API. The route ID belongs
/// to the client; response.hostID is the durable identity used for mutations.
@MainActor
public struct AgentWorkflowEndpoint: Identifiable {
    public let id: String
    public let name: String
    private let connected: @MainActor @Sendable () -> Bool
    private let supported: @MainActor @Sendable () -> Bool
    private let ready: @MainActor @Sendable () -> Bool
    private let supportsDirectoryGuardCheck: @MainActor @Sendable () -> Bool
    private let hostHomeDirectoryProvider: @MainActor @Sendable () -> String?
    private let perform: @MainActor @Sendable (ManageAgentWorkflows) async throws -> AgentWorkflowResponse

    public var isConnected: Bool {
        connected()
    }

    public var isSupported: Bool {
        supported()
    }

    public var isReady: Bool {
        isConnected && ready()
    }

    public var supportsDirectoryGuard: Bool {
        supportsDirectoryGuardCheck()
    }

    public var hostHomeDirectory: String? {
        hostHomeDirectoryProvider()
    }

    public init(
        id: String, name: String,
        connected: @escaping @MainActor @Sendable () -> Bool,
        supported: @escaping @MainActor @Sendable () -> Bool,
        ready: @escaping @MainActor @Sendable () -> Bool = { true },
        supportsDirectoryGuard: @escaping @MainActor @Sendable () -> Bool = { true },
        hostHomeDirectory: @escaping @MainActor @Sendable () -> String? = { nil },
        perform: @escaping @MainActor @Sendable (ManageAgentWorkflows) async throws -> AgentWorkflowResponse
    ) {
        self.id = id
        self.name = name
        self.connected = connected
        self.supported = supported
        self.ready = ready
        self.supportsDirectoryGuardCheck = supportsDirectoryGuard
        self.hostHomeDirectoryProvider = hostHomeDirectory
        self.perform = perform
    }

    public func request(_ operation: ManageAgentWorkflows.Operation, hostID: UUID? = nil) async throws -> AgentWorkflowResponse {
        guard isConnected else { throw AgentWorkflowError("The Host is offline. Its workflows continue there.") }
        guard isReady else { throw AgentWorkflowError("Waiting for the Host's workflow information.") }
        guard isSupported else { throw AgentWorkflowError("Update the Host Mac to manage Agent workflows.") }
        if case let .save(definition, _, clearWorkingDirectory) = operation {
            let (normalized, clearedByBlank) = definition.normalizingWorkingDirectoryForSave()
            if !supportsDirectoryGuard, normalized.workingDirectory != nil || clearedByBlank || clearWorkingDirectory == true {
                throw AgentWorkflowError("Update CtrlX on the Host Mac to save a workflow target working directory.")
            }
            guard !(clearWorkingDirectory == true && normalized.workingDirectory != nil) else {
                throw AgentWorkflowError("Cannot both set and clear a workflow target working directory.")
            }
            try AgentWorkflowWire.validate(normalized)
        }
        if
            case let .start(_, _, _, _, _, _, _, _, _, allowDirectoryMismatch, confirmedDirectoryFingerprint) = operation,
            !supportsDirectoryGuard,
            allowDirectoryMismatch == true || confirmedDirectoryFingerprint != nil {
            throw AgentWorkflowError("Update CtrlX on the Host Mac to confirm cross-directory workflow starts.")
        }
        let command = ManageAgentWorkflows(operation, expectedHostID: hostID)
        guard try JSONEncoder().encode(command).count <= command.maximumEncodedBytes else {
            throw AgentWorkflowError("The workflow request is too large.")
        }
        let response = try await perform(command)
        guard response.version == AgentWorkflowWire.version, hostID == nil || response.hostID == hostID else {
            throw AgentWorkflowError("The Host or workflow protocol changed. Reload before continuing.")
        }
        return response
    }

    public static func remote(_ host: PairedHost, manager: ViewerConnectionManager?) -> Self {
        let connection = manager?.connection(for: host.id)
        return Self(
            id: host.id, name: host.displayName,
            connected: { connection?.isHostConnected == true },
            supported: { connection?.relayClient.hostAgentWorkflowVersion == AgentWorkflowWire.version },
            ready: { connection?.relayClient.hasReceivedSessionState == true },
            supportsDirectoryGuard: { connection?.relayClient.hostSupportsWorkflowDirectoryGuard == true },
            hostHomeDirectory: { connection?.relayClient.hostHomeDirectory }
        ) { command in
            guard let connection else { throw ViewerRelayClientError.notConnected }
            let response = try await connection.relayClient.sendCommand(command, paneId: "", timeout: 30).get()
            guard response.success, let workflow = response.agentWorkflow else {
                throw AgentWorkflowError(response.error ?? "The Host did not return workflow data.")
            }
            return workflow
        }
    }
}

struct AgentWorkflowRetryConfirmation: Equatable, Sendable {
    let hostID: UUID
    let runID: UUID
    let revision: Int
    let retryStepNames: [String]
    let message: String
}

extension AgentWorkflowEndpoint {
    func continueWorkflow(
        runID: UUID,
        hostID: UUID,
        roundLimit: Int? = nil,
        authorizationExpiresAt: Date? = nil,
        confirmedRetry: AgentWorkflowRetryConfirmation? = nil
    ) async throws -> AgentWorkflowResponse {
        let current = try await request(.run(runID), hostID: hostID)
        try Task.checkCancellation()
        guard let state = current.run, state.summary.id == runID else { throw AgentWorkflowError("The Host did not return this workflow.") }
        guard state.summary.status == .paused, !state.summary.requiresActionReview, current.backgroundResultInvocation == nil else { return current }
        let currentRetrySteps = state.retryableFailedStepNames
        if let confirmedRetry {
            guard
                confirmedRetry.hostID == hostID,
                confirmedRetry.runID == runID,
                state.summary.revision == confirmedRetry.revision,
                currentRetrySteps == confirmedRetry.retryStepNames else {
                return current
            }
        } else if !currentRetrySteps.isEmpty {
            return current
        }
        let expectedRevision = confirmedRetry?.revision ?? state.summary.revision
        let operation: ManageAgentWorkflows.Operation
        if let authorizationExpiresAt {
            operation = .renewAndResume(runID, expectedRevision: expectedRevision, roundLimit: roundLimit, authorizationExpiresAt: authorizationExpiresAt)
        } else {
            guard state.summary.authorizationExpiresAt > Date() else { return current }
            operation = .resume(runID, expectedRevision: expectedRevision, roundLimit: roundLimit)
        }
        do {
            let response = try await request(operation, hostID: hostID)
            try Task.checkCancellation()
            guard response.run?.summary.id == runID else { throw AgentWorkflowError("The Host did not return this workflow.") }
            return response
        } catch {
            try Task.checkCancellation()
            // A background Stop can become uncertain after the preflight read.
            if
                let latest = try? await request(.run(runID), hostID: hostID),
                latest.run?.summary.id == runID, latest.backgroundResultInvocation != nil {
                try Task.checkCancellation()
                return latest
            }
            throw error
        }
    }

    func setWorkflowPaused(_ paused: Bool, runID: UUID, hostID: UUID) async throws -> AgentWorkflowRunState {
        let current = try await request(.run(runID), hostID: hostID)
        guard let state = current.run else { throw AgentWorkflowError("The Host did not return this workflow.") }
        guard !state.summary.status.isTerminal else { return state }
        // Keep the clicked intent and run identity when another operator changes state.
        if (state.summary.status == .paused) == paused {
            return state
        }
        if state.summary.requiresActionReview {
            throw AgentWorkflowError("Open the workflow and review the protected action.")
        }
        let operation: ManageAgentWorkflows.Operation = paused
            ? .pause(runID, expectedRevision: state.summary.revision)
            : .resume(runID, expectedRevision: state.summary.revision, roundLimit: nil)
        guard let updated = try await request(operation, hostID: hostID).run else {
            throw AgentWorkflowError("The Host did not return this workflow.")
        }
        return updated
    }
}

extension AgentWorkflowResponse {
    var backgroundResultInvocation: AgentWorkflowInvocationSummary? {
        guard let run, run.summary.status == .paused else { return nil }
        let ids = backgroundResultInvocationIDs ?? []
        return run.nodes.compactMap(\.invocation).first {
            $0.round == run.summary.round
                && [.uncertain, .running].contains($0.status)
                && ids.contains($0.id)
        }
    }
}

extension AgentWorkflowRunSummary {
    var requiresActionReview: Bool {
        pendingApprovalID != nil || blockedApprovedAction == true
    }
}

extension AgentWorkflowRunState {
    /// Current-round Agent steps that Continue will retry together.
    var retryableFailedStepNames: [String] {
        guard summary.status == .paused else { return [] }
        return nodes.compactMap { node in
            guard
                node.kind == .agent,
                node.requiresApproval != true,
                !node.isSkipped,
                let invocation = node.invocation,
                invocation.round == summary.round,
                invocation.status == .failed else { return nil }
            return node.name
        }
    }

    var succeededStepNamesInCurrentRound: [String] {
        nodes.compactMap { node in
            guard
                let invocation = node.invocation,
                invocation.round == summary.round,
                invocation.status == .succeeded else { return nil }
            return node.name
        }
    }

    var continueRetryConfirmationMessage: String? {
        let retrying = retryableFailedStepNames
        guard !retrying.isEmpty else { return nil }
        let succeeded = succeededStepNamesInCurrentRound
        let retryList = retrying.joined(separator: ", ")
        if succeeded.isEmpty {
            return "Steps that will be retried: \(retryList).\nAlready succeeded steps will not be rerun."
        }
        return "Steps that will be retried: \(retryList).\nAlready succeeded steps (\(succeeded.joined(separator: ", "))) will not be rerun."
    }

    func retryConfirmation(hostID: UUID) -> AgentWorkflowRetryConfirmation? {
        guard let message = continueRetryConfirmationMessage else { return nil }
        return .init(
            hostID: hostID,
            runID: summary.id,
            revision: summary.revision,
            retryStepNames: retryableFailedStepNames,
            message: message
        )
    }
}
