import CtrlxNetworking
import Foundation

package extension AgentWorkflowRunStatus {
    var title: String {
        switch self {
        case .running: "Running"
        case .paused: "Paused"
        case .finishing: "Waiting for final answer"
        case .completed: "Completed"
        case .ended: "Ended"
        }
    }
}

/// Error thrown before a workflow request is sent to the Host (offline, not ready,
/// unsupported protocol, client-side validation, or encoded size limit).
public struct AgentWorkflowPreflightError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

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
    private let supportsRoomWorkflowsCheck: @MainActor @Sendable () -> Bool
    private let supportsRemoteModelsCheck: @MainActor @Sendable () -> Bool
    private let supportsEnhancementsCheck: @MainActor @Sendable () -> Bool
    private let supportsPresetMaxRoundsCheck: @MainActor @Sendable () -> Bool
    private let supportsAcceptanceCheck: @MainActor @Sendable () -> Bool
    private let supportsSchedulesCheck: @MainActor @Sendable () -> Bool
    private let hostHomeDirectoryProvider: @MainActor @Sendable () -> String?
    private let perform: @MainActor @Sendable (ManageAgentWorkflows) async throws -> AgentWorkflowResponse
    private let performSchedule: (@MainActor @Sendable (ManageAgentSchedules) async throws -> AgentScheduleResponse)?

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

    public var supportsRoomWorkflows: Bool {
        supportsRoomWorkflowsCheck()
    }

    public var supportsRemoteModels: Bool {
        supportsRemoteModelsCheck()
    }

    public var supportsEnhancements: Bool {
        supportsEnhancementsCheck()
    }

    public var supportsPresetMaxRounds: Bool {
        supportsPresetMaxRoundsCheck()
    }

    public var supportsAcceptance: Bool {
        supportsAcceptanceCheck()
    }

    public var supportsSchedules: Bool {
        supportsSchedulesCheck() && performSchedule != nil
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
        supportsRoomWorkflows: @escaping @MainActor @Sendable () -> Bool = { true },
        supportsRemoteModels: @escaping @MainActor @Sendable () -> Bool = { true },
        supportsEnhancements: @escaping @MainActor @Sendable () -> Bool = { true },
        supportsPresetMaxRounds: @escaping @MainActor @Sendable () -> Bool = { true },
        supportsAcceptance: @escaping @MainActor @Sendable () -> Bool = { true },
        supportsSchedules: @escaping @MainActor @Sendable () -> Bool = { false },
        hostHomeDirectory: @escaping @MainActor @Sendable () -> String? = { nil },
        perform: @escaping @MainActor @Sendable (ManageAgentWorkflows) async throws -> AgentWorkflowResponse,
        performSchedule: (@MainActor @Sendable (ManageAgentSchedules) async throws -> AgentScheduleResponse)? = nil
    ) {
        self.id = id
        self.name = name
        self.connected = connected
        self.supported = supported
        self.ready = ready
        self.supportsDirectoryGuardCheck = supportsDirectoryGuard
        self.supportsRoomWorkflowsCheck = supportsRoomWorkflows
        self.supportsRemoteModelsCheck = supportsRemoteModels
        self.supportsEnhancementsCheck = supportsEnhancements
        self.supportsPresetMaxRoundsCheck = supportsPresetMaxRounds
        self.supportsAcceptanceCheck = supportsAcceptance
        self.supportsSchedulesCheck = supportsSchedules
        self.hostHomeDirectoryProvider = hostHomeDirectory
        self.perform = perform
        self.performSchedule = performSchedule
    }

    package func prepareCommand(_ operation: ManageAgentWorkflows.Operation, hostID: UUID? = nil) throws -> ManageAgentWorkflows {
        guard isConnected else { throw AgentWorkflowError("The Host is offline. Its workflows continue there.") }
        guard isReady else { throw AgentWorkflowError("Waiting for the Host's workflow information.") }
        guard isSupported else { throw AgentWorkflowError("Update the Host Mac to manage Agent workflows.") }
        let normalizedOperation = try operation.normalizingStartPresetOptions()
        if case let .save(definition, _, clearWorkingDirectory) = normalizedOperation {
            let (normalized, clearedByBlank) = definition.normalizingWorkingDirectoryForSave()
            if !supportsDirectoryGuard, normalized.workingDirectory != nil || clearedByBlank || clearWorkingDirectory == true {
                throw AgentWorkflowError("Update CtrlX on the Host Mac to save a workflow target working folder.")
            }
            guard !(clearWorkingDirectory == true && normalized.workingDirectory != nil) else {
                throw AgentWorkflowError("Cannot both set and clear a workflow target working folder.")
            }
            try AgentWorkflowWire.validate(normalized)
        }
        if
            case let .start(_, _, _, _, _, _, _, _, _, allowDirectoryMismatch, confirmedDirectoryFingerprint, _, _) = normalizedOperation,
            !supportsDirectoryGuard,
            allowDirectoryMismatch == true || confirmedDirectoryFingerprint != nil {
            throw AgentWorkflowError("Update CtrlX on the Host Mac to confirm cross-folder workflow starts.")
        }
        if normalizedOperation.requiresRoomWorkflowCapability, !supportsRoomWorkflows {
            throw AgentWorkflowError("Update CtrlX on the Host Mac to use cross-Host Room workflows.")
        }
        if normalizedOperation.requiresRemoteWorkflowModelsCapability, !supportsRemoteModels {
            throw AgentWorkflowError("Update CtrlX on \(name) to load remote models and effort options.")
        }
        if normalizedOperation.requiresEnhancementsCapability, !supportsEnhancements {
            throw AgentWorkflowError("Update CtrlX on \(name) to use workflow auto-create Fork, auto-recycle, built-in preset options, or start-time Room selection.")
        }
        if normalizedOperation.requiresPresetMaxRoundsCapability, !supportsPresetMaxRounds {
            throw AgentWorkflowError("Update CtrlX on \(name) to customize max rounds for built-in workflows.")
        }
        if normalizedOperation.requiresAcceptanceCapability, !supportsAcceptance {
            throw AgentWorkflowError("Update CtrlX on \(name) to use workflow acceptance testing (Design/Verify test cases and return-to-loop).")
        }
        let command = ManageAgentWorkflows(
            normalizedOperation,
            expectedHostID: hostID,
            roomWorkflowVersion: supportsRoomWorkflows ? AgentWorkflowWire.roomWorkflowVersion : nil,
            workflowEnhancementsVersion: supportsEnhancements ? AgentWorkflowWire.enhancementsVersion : nil,
            workflowAcceptanceVersion: supportsAcceptance ? AgentWorkflowWire.acceptanceVersion : nil
        )
        if !normalizedOperation.isFixedSizeRead {
            guard try JSONEncoder().encode(command).count <= command.maximumEncodedBytes else {
                throw AgentWorkflowError("The workflow request is too large.")
            }
        }
        return command
    }

    package enum UncertainResponseError: LocalizedError, Equatable, Sendable {
        case protocolOrHostMismatch
        case missingWorkflowData(String?)

        package var errorDescription: String? {
            switch self {
            case .protocolOrHostMismatch:
                "The Host or workflow protocol changed. Reload before continuing."
            case let .missingWorkflowData(message):
                message ?? "The Host did not return workflow data."
            }
        }
    }

    package func sendPreparedCommand(_ command: ManageAgentWorkflows, hostID: UUID? = nil) async throws -> AgentWorkflowResponse {
        let response = try await perform(command)
        guard response.version == AgentWorkflowWire.version, hostID == nil || response.hostID == hostID else {
            throw UncertainResponseError.protocolOrHostMismatch
        }
        return response
    }

    public func request(_ operation: ManageAgentWorkflows.Operation, hostID: UUID? = nil) async throws -> AgentWorkflowResponse {
        let command = try prepareCommand(operation, hostID: hostID)
        do {
            return try await sendPreparedCommand(command, hostID: hostID)
        } catch let uncertain as UncertainResponseError {
            throw AgentWorkflowError(uncertain.localizedDescription)
        }
    }

    public func requestSchedule(
        _ operation: ManageAgentSchedules.Operation,
        hostID: UUID? = nil
    ) async throws -> AgentScheduleResponse {
        guard isConnected else { throw AgentScheduleError("The Host is offline. Its schedules continue there.", code: "offline") }
        guard isReady else { throw AgentScheduleError("Waiting for the Host's schedule information.", code: "not_ready") }
        guard supportsSchedules, let performSchedule else {
            throw AgentScheduleError("Update CtrlX on \(name) to manage Agent schedules.", code: "unsupported")
        }
        let command = ManageAgentSchedules(operation, expectedHostID: hostID)
        guard try JSONEncoder().encode(command).count <= command.maximumEncodedBytes else {
            throw AgentScheduleError("The schedule request is too large.", code: "too_large")
        }
        let response = try await performSchedule(command)
        guard response.version == AgentScheduleWire.version, hostID == nil || response.hostID == hostID else {
            throw AgentScheduleError("The Host or schedule protocol changed. Reload before continuing.", code: "host_mismatch")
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
            supportsRoomWorkflows: { connection?.relayClient.hostRoomWorkflowVersion == AgentWorkflowWire.roomWorkflowVersion },
            supportsRemoteModels: { connection?.relayClient.hostSupportsRemoteWorkflowModels == true },
            supportsEnhancements: { connection?.relayClient.hostSupportsWorkflowEnhancements == true },
            supportsPresetMaxRounds: { connection?.relayClient.hostSupportsPresetMaxRounds == true },
            supportsAcceptance: { connection?.relayClient.hostSupportsWorkflowAcceptance == true },
            supportsSchedules: { connection?.relayClient.hostAgentScheduleVersion == AgentScheduleWire.version },
            hostHomeDirectory: { connection?.relayClient.hostHomeDirectory },
            perform: { command in
                guard let connection else { throw ViewerRelayClientError.notConnected }
                let response = try await connection.relayClient.sendCommand(command, paneId: "", timeout: 30).get()
                guard response.success else {
                    throw ViewerRelayClientError.commandFailed(response.error ?? "The Host rejected the workflow command.")
                }
                guard let workflow = response.agentWorkflow else {
                    throw UncertainResponseError.missingWorkflowData(response.error)
                }
                return workflow
            },
            performSchedule: { command in
                guard let connection else { throw ViewerRelayClientError.notConnected }
                let response = try await connection.relayClient.sendCommand(command, paneId: "", timeout: 30).get()
                guard response.success else {
                    throw ViewerRelayClientError.commandFailed(response.error ?? "The Host rejected the schedule command.")
                }
                guard let schedule = response.agentSchedule else {
                    throw AgentScheduleError(response.error ?? "The Host did not return schedule data.", code: "missing_data")
                }
                return schedule
            }
        )
    }
}

package struct AgentWorkflowRetryTarget: Equatable, Sendable {
    package let nodeID: UUID
    package let invocationID: UUID
    package let stepName: String
}

package struct AgentWorkflowRetryConfirmation: Equatable, Sendable {
    package let hostID: UUID
    package let runID: UUID
    package let revision: Int
    package let retryStepNames: [String]
    package let retryTargets: [AgentWorkflowRetryTarget]
    package let message: String

    package init(
        hostID: UUID,
        runID: UUID,
        revision: Int,
        retryStepNames: [String],
        retryTargets: [AgentWorkflowRetryTarget] = [],
        message: String
    ) {
        self.hostID = hostID
        self.runID = runID
        self.revision = revision
        self.retryStepNames = retryStepNames
        self.retryTargets = retryTargets
        self.message = message
    }
}

package enum AgentWorkflowRoundLimitValidation: Equatable, Sendable {
    case valid(Int)
    case invalidFormat
    case tooSmall(minimum: Int)
    case tooLarge(maximum: Int)

    package var value: Int? {
        if case let .valid(value) = self {
            return value
        }
        return nil
    }

    package func errorMessage(requiresIncrease: Bool) -> String? {
        switch self {
        case .valid:
            nil
        case .invalidFormat:
            "Enter a whole number."
        case let .tooSmall(minimum):
            requiresIncrease
                ? "Enter a round limit of at least \(minimum)."
                : "Round limit cannot be less than \(minimum)."
        case let .tooLarge(maximum):
            "Round limit must be at most \(maximum)."
        }
    }
}

package enum AgentWorkflowRoundLimitInput {
    package static let maximumAllowed = AgentWorkflowLoop.maximumAllowedRounds
    package static let quickIncrementDeltas = [1, 3, 5]

    package static func validate(_ text: String, minimum: Int) -> AgentWorkflowRoundLimitValidation {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return .invalidFormat
        }
        guard let value = Int(trimmed) else {
            return .tooLarge(maximum: maximumAllowed)
        }
        if value > maximumAllowed {
            return .tooLarge(maximum: maximumAllowed)
        }
        if value < minimum {
            return .tooSmall(minimum: minimum)
        }
        return .valid(value)
    }

    package static func incremented(_ base: Int, by delta: Int) -> Int? {
        let (value, overflow) = base.addingReportingOverflow(delta)
        guard !overflow, value <= maximumAllowed else { return nil }
        return value
    }
}

package struct AgentWorkflowContinuePrompt: Identifiable, Equatable, Sendable {
    package let hostID: UUID
    package let runID: UUID
    package let runName: String
    package let expectedRevision: Int
    package let currentRound: Int
    package let currentRoundLimit: Int
    package let requiresRoundLimitIncrease: Bool
    package let requiresAuthorizationRenewal: Bool
    package let initialRoundLimit: Int?
    package let confirmedRetry: AgentWorkflowRetryConfirmation?
    package let authorizationUpdatedNotice: String?
    package let authorizationExpiredNotice: String?
    package let errorMessage: String?

    package var id: String {
        "\(hostID.uuidString):\(runID.uuidString)"
    }

    package var showsRoundLimitEditor: Bool {
        requiresRoundLimitIncrease || initialRoundLimit != nil
    }

    package var baseRoundLimitForIncrements: Int {
        max(currentRound, currentRoundLimit)
    }

    package var minimumRoundLimit: Int {
        requiresRoundLimitIncrease
            ? baseRoundLimitForIncrements + 1
            : currentRoundLimit
    }

    package var defaultRoundLimit: Int {
        if let initialRoundLimit, initialRoundLimit >= minimumRoundLimit {
            return initialRoundLimit
        }
        return minimumRoundLimit
    }

    package static func make(
        from state: AgentWorkflowRunState,
        hostID: UUID,
        requestedRoundLimit: Int? = nil,
        confirmedRetry: AgentWorkflowRetryConfirmation? = nil,
        now: Date = Date()
    ) -> Self? {
        guard state.summary.status == .paused, !state.summary.requiresActionReview else { return nil }
        let needsRoundLimit = state.needsHigherRoundLimit(for: requestedRoundLimit)
        let needsRenewal = state.requiresAuthorizationRenewal(now: now)
        guard needsRoundLimit || needsRenewal else { return nil }
        let requiresIncrease = state.requiresRoundLimitIncreaseToContinue
        let minimum = state.minimumRoundLimitToContinue
        let preservedLimit = requestedRoundLimit.flatMap { value in
            value >= minimum && value <= AgentWorkflowRoundLimitInput.maximumAllowed ? value : nil
        }
        return Self(
            hostID: hostID,
            runID: state.summary.id,
            runName: state.summary.name,
            expectedRevision: state.summary.revision,
            currentRound: state.summary.round,
            currentRoundLimit: state.summary.roundLimit,
            requiresRoundLimitIncrease: requiresIncrease,
            requiresAuthorizationRenewal: needsRenewal,
            initialRoundLimit: preservedLimit,
            confirmedRetry: confirmedRetry,
            authorizationUpdatedNotice: nil,
            authorizationExpiredNotice: nil,
            errorMessage: nil
        )
    }

    package func afterAuthorizationRenewed(
        _ latest: AgentWorkflowRunState,
        keptRoundLimit: Int?,
        message: String
    ) -> Self? {
        let refreshedRetry: AgentWorkflowRetryConfirmation?
        if let previousRetry = confirmedRetry {
            guard
                let currentRetry = latest.retryConfirmation(hostID: hostID),
                currentRetry.retryTargets == previousRetry.retryTargets else {
                return nil
            }
            refreshedRetry = currentRetry
        } else {
            guard latest.retryableFailedSteps.isEmpty else {
                return nil
            }
            refreshedRetry = nil
        }
        return Self(
            hostID: hostID,
            runID: runID,
            runName: latest.summary.name,
            expectedRevision: latest.summary.revision,
            currentRound: latest.summary.round,
            currentRoundLimit: latest.summary.roundLimit,
            requiresRoundLimitIncrease: latest.requiresRoundLimitIncreaseToContinue,
            requiresAuthorizationRenewal: false,
            initialRoundLimit: keptRoundLimit ?? initialRoundLimit,
            confirmedRetry: refreshedRetry,
            authorizationUpdatedNotice: "Authorization was updated, but the workflow could not continue yet. Try Continue again.",
            authorizationExpiredNotice: nil,
            errorMessage: message
        )
    }

    package func requiringAuthorizationRenewal(
        _ latest: AgentWorkflowRunState,
        keptRoundLimit: Int?
    ) -> Self {
        Self(
            hostID: hostID,
            runID: runID,
            runName: latest.summary.name,
            expectedRevision: latest.summary.revision,
            currentRound: latest.summary.round,
            currentRoundLimit: latest.summary.roundLimit,
            requiresRoundLimitIncrease: latest.requiresRoundLimitIncreaseToContinue,
            requiresAuthorizationRenewal: true,
            initialRoundLimit: keptRoundLimit ?? initialRoundLimit,
            confirmedRetry: confirmedRetry,
            authorizationUpdatedNotice: nil,
            authorizationExpiredNotice: "Workflow authorization expired while this dialog was open. Renew authorization to continue.",
            errorMessage: nil
        )
    }

    package func withError(_ message: String, keptRoundLimit: Int?) -> Self {
        Self(
            hostID: hostID,
            runID: runID,
            runName: runName,
            expectedRevision: expectedRevision,
            currentRound: currentRound,
            currentRoundLimit: currentRoundLimit,
            requiresRoundLimitIncrease: requiresRoundLimitIncrease,
            requiresAuthorizationRenewal: requiresAuthorizationRenewal,
            initialRoundLimit: keptRoundLimit ?? initialRoundLimit,
            confirmedRetry: confirmedRetry,
            authorizationUpdatedNotice: authorizationUpdatedNotice,
            authorizationExpiredNotice: authorizationExpiredNotice,
            errorMessage: message
        )
    }
}

package enum AgentWorkflowContinueError: Error, LocalizedError, Equatable {
    case authorizationRenewedButResumeFailed(latest: AgentWorkflowResponse, message: String)
    case workflowChanged(latest: AgentWorkflowResponse, message: String)
    case resumeFailed(latest: AgentWorkflowResponse?, message: String)

    package var errorDescription: String? {
        switch self {
        case let .authorizationRenewedButResumeFailed(_, message):
            "Authorization was updated, but continuing failed: \(message)"
        case let .workflowChanged(_, message),
             let .resumeFailed(_, message):
            message
        }
    }
}

package extension AgentWorkflowEndpoint {
    static func staleContinueMessage(for state: AgentWorkflowRunState) -> String {
        if state.summary.status == .paused {
            return "The workflow changed before continuing and remains paused. Review the updated state and choose Continue again."
        }
        return "The workflow changed before continuing (now \(state.summary.status.title))."
    }

    func continueWorkflow(
        runID: UUID,
        hostID: UUID,
        expectedRevision: Int? = nil,
        roundLimit: Int? = nil,
        authorizationExpiresAt: Date? = nil,
        confirmedRetry: AgentWorkflowRetryConfirmation? = nil,
        now: () -> Date = Date.init
    ) async throws -> AgentWorkflowResponse {
        let current = try await request(.run(runID), hostID: hostID)
        try Task.checkCancellation()
        let preflightNow = now()
        guard let state = current.run, state.summary.id == runID else { throw AgentWorkflowError("The Host did not return this workflow.") }
        guard state.summary.status == .paused, !state.summary.requiresActionReview, current.backgroundResultInvocation == nil else { return current }
        if let expectedRevision, state.summary.revision != expectedRevision {
            return current
        }
        let currentRetrySteps = state.retryableFailedSteps
        if let confirmedRetry {
            guard
                confirmedRetry.hostID == hostID,
                confirmedRetry.runID == runID,
                state.summary.revision == confirmedRetry.revision,
                currentRetrySteps == confirmedRetry.retryTargets else {
                return current
            }
        } else if !currentRetrySteps.isEmpty {
            return current
        }
        if let roundLimit, roundLimit < state.summary.roundLimit {
            throw AgentWorkflowContinueError.workflowChanged(
                latest: current,
                message: "The workflow's round limit is already \(state.summary.roundLimit). Review the updated state and choose Continue again."
            )
        }
        if state.needsHigherRoundLimit(for: roundLimit) {
            return current
        }
        let targetRevision = confirmedRetry?.revision ?? expectedRevision ?? state.summary.revision
        let operation: ManageAgentWorkflows.Operation
        if let authorizationExpiresAt {
            operation = .renewAndResume(runID, expectedRevision: targetRevision, roundLimit: roundLimit, authorizationExpiresAt: authorizationExpiresAt)
        } else {
            guard state.summary.authorizationExpiresAt > preflightNow else { return current }
            operation = .resume(runID, expectedRevision: targetRevision, roundLimit: roundLimit)
        }
        do {
            let response = try await request(operation, hostID: hostID)
            try Task.checkCancellation()
            guard response.run?.summary.id == runID else { throw AgentWorkflowError("The Host did not return this workflow.") }
            return response
        } catch {
            try Task.checkCancellation()
            // Re-read authoritative Host state after a failure to distinguish
            // background Stop review, persisted authorization renewal, concurrent
            // state changes, and retryable resume errors.
            if
                let latest = try? await request(.run(runID), hostID: hostID),
                let latestRun = latest.run, latestRun.summary.id == runID {
                try Task.checkCancellation()
                let postErrorNow = now()
                if latest.backgroundResultInvocation != nil {
                    return latest
                }
                if
                    let requestedExpiresAt = authorizationExpiresAt,
                    latestRun.summary.authorizationExpiresAt > state.summary.authorizationExpiresAt,
                    abs(latestRun.summary.authorizationExpiresAt.timeIntervalSince(requestedExpiresAt)) < 1,
                    latestRun.summary.authorizationExpiresAt > postErrorNow,
                    latestRun.summary.status == .paused,
                    !latestRun.summary.requiresActionReview,
                    latestRun.summary.round == state.summary.round,
                    latestRun.summary.roundLimit == state.summary.roundLimit,
                    latestRun.retryableFailedSteps == currentRetrySteps,
                    latestRun.nodeInvocationFingerprints == state.nodeInvocationFingerprints {
                    throw AgentWorkflowContinueError.authorizationRenewedButResumeFailed(
                        latest: latest,
                        message: error.localizedDescription
                    )
                }
                if latestRun.summary.revision != state.summary.revision || latestRun.summary.status != .paused {
                    throw AgentWorkflowContinueError.workflowChanged(
                        latest: latest,
                        message: Self.staleContinueMessage(for: latestRun)
                    )
                }
                throw AgentWorkflowContinueError.resumeFailed(latest: latest, message: error.localizedDescription)
            }
            throw error
        }
    }

    func setWorkflowPaused(_ paused: Bool, runID: UUID, hostID: UUID) async throws -> AgentWorkflowRunState {
        let current = try await request(.run(runID), hostID: hostID)
        guard let state = current.run else { throw AgentWorkflowError("The Host did not return this workflow.") }
        guard !state.summary.status.isTerminal else { return state }
        // Keep the clicked intent and run identity when another operator changes state.
        // A restart-recovering run stores `.paused` with `isRestartRecovering == true`;
        // clicking Pause must still send `.pause`, while Continue must not bypass recovery.
        let isOperatorPaused = state.summary.status == .paused && state.summary.isRestartRecovering != true
        if isOperatorPaused == paused {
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

package extension AgentWorkflowResponse {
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

package extension AgentWorkflowRunSummary {
    var requiresActionReview: Bool {
        pendingApprovalID != nil || blockedApprovedAction == true
    }
}

package extension AgentWorkflowRunState {
    var currentRoundSucceeded: Bool {
        let activeNodes = nodes.filter { !$0.isSkipped && $0.waitsForLoopExit != true }
        return !activeNodes.isEmpty
            && activeNodes.allSatisfy { $0.invocation?.round == summary.round && $0.invocation?.status == .succeeded }
    }

    var requiresRoundLimitIncreaseToContinue: Bool {
        summary.status == .paused
            && !summary.requiresActionReview
            && finishRequest == nil
            && summary.isLooping
            && summary.round >= summary.roundLimit
            && currentRoundSucceeded
    }

    var minimumRoundLimitToContinue: Int {
        requiresRoundLimitIncreaseToContinue
            ? max(summary.round, summary.roundLimit) + 1
            : summary.roundLimit
    }

    func needsHigherRoundLimit(for requestedRoundLimit: Int?) -> Bool {
        guard requiresRoundLimitIncreaseToContinue else { return false }
        let effective = requestedRoundLimit ?? summary.roundLimit
        return effective <= summary.round || effective < summary.roundLimit
    }

    func requiresAuthorizationRenewal(now: Date = Date()) -> Bool {
        summary.status == .paused && summary.authorizationExpiresAt <= now
    }

    struct NodeInvocationFingerprint: Equatable {
        package let nodeID: UUID
        package let invocationID: UUID?
        package let status: AgentWorkflowInvocationStatus?
    }

    var nodeInvocationFingerprints: [NodeInvocationFingerprint] {
        nodes.map { .init(nodeID: $0.id, invocationID: $0.invocation?.id, status: $0.invocation?.status) }
    }

    /// Current-round Agent steps (with node + invocation identity) that Continue will retry together.
    var retryableFailedSteps: [AgentWorkflowRetryTarget] {
        guard summary.status == .paused else { return [] }
        return nodes.compactMap { node in
            guard
                node.kind == .agent,
                node.requiresApproval != true,
                !node.isSkipped,
                let invocation = node.invocation,
                invocation.round == summary.round,
                invocation.status == .failed else { return nil }
            return .init(nodeID: node.id, invocationID: invocation.id, stepName: node.name)
        }
    }

    /// Current-round Agent steps that Continue will retry together.
    var retryableFailedStepNames: [String] {
        retryableFailedSteps.map(\.stepName)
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
        let targets = retryableFailedSteps
        return .init(
            hostID: hostID,
            runID: summary.id,
            revision: summary.revision,
            retryStepNames: targets.map(\.stepName),
            retryTargets: targets,
            message: message
        )
    }
}
