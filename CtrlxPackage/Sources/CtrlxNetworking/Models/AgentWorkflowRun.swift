import Foundation

public enum AgentWorkflowRunStatus: String, Codable, Sendable {
    case running
    case paused
    case finishing
    case completed
    case ended

    public var isTerminal: Bool {
        self == .completed || self == .ended
    }
}

public enum AgentWorkflowInvocationStatus: String, Codable, Sendable {
    case pending
    case writing
    case awaitingAcceptance
    case running
    case succeeded
    case failed
    case uncertain
    case cancelled
}

public struct AgentWorkflowResult: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let invocationID: UUID
    public let nativeTurnID: String?
    public let text: String
    public let attachmentIDs: [UUID]
    public let completedAt: Date
    public let operatorConfirmedAt: Date?
    /// Set by the Host only after verifying an artifact-required release manifest.
    public var candidateVerified: Bool?

    public init(
        id: UUID = UUID(),
        invocationID: UUID,
        nativeTurnID: String?,
        text: String,
        attachmentIDs: [UUID] = [],
        completedAt: Date,
        operatorConfirmedAt: Date? = nil,
        candidateVerified: Bool? = nil
    ) {
        self.id = id
        self.invocationID = invocationID
        self.nativeTurnID = nativeTurnID
        self.text = text
        self.attachmentIDs = attachmentIDs
        self.completedAt = completedAt
        self.operatorConfirmedAt = operatorConfirmedAt
        self.candidateVerified = candidateVerified
    }
}

public struct AgentWorkflowSource: Codable, Equatable, Sendable {
    public let nodeID: UUID
    public let agentInstanceID: UUID?
    public let resultID: UUID

    public init(nodeID: UUID, agentInstanceID: UUID?, resultID: UUID) {
        self.nodeID = nodeID
        self.agentInstanceID = agentInstanceID
        self.resultID = resultID
    }
}

public struct AgentWorkflowDelivery: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let runID: UUID
    public let round: Int
    public let invocationID: UUID
    public var toAgentID: UUID?
    public let sources: [AgentWorkflowSource]
    public let input: AgentWorkflowInput

    public init(
        id: UUID = UUID(),
        runID: UUID,
        round: Int,
        invocationID: UUID,
        toAgentID: UUID?,
        sources: [AgentWorkflowSource],
        input: AgentWorkflowInput
    ) {
        self.id = id
        self.runID = runID
        self.round = round
        self.invocationID = invocationID
        self.toAgentID = toAgentID
        self.sources = sources
        self.input = input
    }
}

/// The current native turn of a multi-reply step. The initial receipt remains
/// on the invocation; only an explicitly selected turn can supply its result.
public struct AgentWorkflowStepTurn: Codable, Equatable, Sendable {
    public let id: String
    public let transcriptPath: String
    public let prompt: String
    public var completionRequested = false
    public var stopped = false

    public init(id: String, transcriptPath: String, prompt: String) {
        self.id = id
        self.transcriptPath = transcriptPath
        self.prompt = prompt
    }
}

public struct AgentWorkflowAcceptanceDecision: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Equatable, Sendable {
        case passed
        case returnToLoop
    }

    public let outcome: Outcome
    public let reason: String?
    public let decidedAt: Date

    public init(outcome: Outcome, reason: String? = nil, decidedAt: Date) {
        self.outcome = outcome
        self.reason = reason
        self.decidedAt = decidedAt
    }
}

public struct AgentWorkflowInvocation: Codable, Equatable, Identifiable, Sendable {
    public enum RetryFeedbackSkipState: String, Codable, Equatable, Sendable {
        case notAttempted
        case attempted
    }

    public let id: UUID
    public let nodeID: UUID
    public let round: Int
    public var delivery: AgentWorkflowDelivery
    public var instance: AgentWorkflowInstance?
    public let createdAt: Date
    public var status: AgentWorkflowInvocationStatus
    public var nativeTurnID: String?
    public var nativeTranscriptPath: String?
    public var stepTurn: AgentWorkflowStepTurn?
    /// Native interruption keeps this invocation open for verified follow-up turns.
    public var interruptedTurnID: String?
    public var interruptionResumeRequested: Bool?
    public var interruptionContinued: Bool?
    /// A Continue reminder was attempted for this turn. Keep it across Host
    /// restarts so an unconfirmed terminal write is not automatically repeated.
    public var continuationTurnID: String?
    public var continuationInstance: AgentWorkflowInstance?
    /// Persist before automatic Exit and Resume; an interrupted restart is not replayable.
    public var automaticResumeAttempted: Bool?
    /// Persisted write-ahead progress for Antigravity auto-retry rating-survey dismissal.
    /// Legacy records decode as `nil` (treated conservatively as unprovable after restart).
    public var retryFeedbackSkipState: RetryFeedbackSkipState?
    /// Total number of progress check-ins sent for this invocation (automatic + manual, persisted across restarts).
    public var checkInCount: Int?
    /// Number of automatic progress check-ins sent for this invocation (separate from manual check-ins).
    public var automaticCheckInCount: Int?
    /// Consecutive automatic progress check-ins sent since the last verified independent
    /// progress or confirmed manual check-in. Explicit `0` after reset distinguishes
    /// reset invocations from legacy records (`nil`), which fall back to `automaticCheckInCount`.
    public var consecutiveAutomaticCheckInCount: Int?
    /// Timestamp of the latest progress check-in written to this invocation's Agent.
    public var lastCheckInAt: Date?
    /// True while a written progress check-in is waiting for the Agent's follow-up turn.
    public var checkInPending: Bool?
    /// Exact Host-delivered progress check-in prompt awaiting one-shot acceptance on `replyEnded` steps.
    public var pendingCheckInPrompt: String?
    /// Set when a running invocation has been escalated as stalled (no progress past threshold/limit).
    public var stalledSince: Date?
    /// Human-readable reason explaining why this running invocation was flagged as stalled.
    public var stallReason: String?
    public var approval: AgentWorkflowApproval?
    /// Explicit acceptance verification outcome recorded for a loop-reentry source step
    /// (`passed` via `complete-step` or `returnToLoop` via `return-to-loop`).
    public var acceptanceDecision: AgentWorkflowAcceptanceDecision?

    public var resultTurnID: String? {
        stepTurn?.id ?? nativeTurnID
    }

    public var resultTranscriptPath: String? {
        stepTurn?.transcriptPath ?? nativeTranscriptPath
    }

    public var effectiveConsecutiveAutomaticCheckInCount: Int {
        max(0, consecutiveAutomaticCheckInCount ?? automaticCheckInCount ?? 0)
    }

    /// Older in-flight calls received attachment lookup instructions as text.
    /// Native image numbers can continue across turns in the same CLI.
    public var nativeImageNumbers: [Int]?
    /// Async questions may outlive a working/idle state update. Do not infer
    /// a missing completion from idle alone after this task has asked one.
    public var hasAskedQuestion: Bool?
    public var result: AgentWorkflowResult?
    public var issue: String?

    public init(id: UUID, nodeID: UUID, round: Int, delivery: AgentWorkflowDelivery, createdAt: Date) {
        self.id = id
        self.nodeID = nodeID
        self.round = round
        self.delivery = delivery
        self.createdAt = createdAt
        self.status = .pending
    }

    public func submissionText(pluginID: String) -> String {
        if let nativeImageNumbers {
            return AgentWorkflowPrompt.submittedText(delivery.input, pluginID: pluginID, imageNumbers: nativeImageNumbers)
        }
        return delivery.input.text
    }
}

public struct AgentWorkflowFinishRequest: Codable, Equatable, Sendable {
    public let invocationID: UUID
    public let reason: String
    public let requestedAt: Date

    public init(invocationID: UUID, reason: String, requestedAt: Date) {
        self.invocationID = invocationID
        self.reason = reason
        self.requestedAt = requestedAt
    }
}

/// Verified live source Agent identity pinned at Start time for `.agent` Fork auto-create roles,
/// ensuring delayed lazy Fork rejects a source tab that switched sessions or restarted.
public struct AgentWorkflowPinnedForkSource: Codable, Equatable, Sendable {
    public let agentID: AgentID
    public let pluginID: String
    public let processID: Int32
    public let processRuntimeID: String
    public let conversationID: String
    public let paneID: String
    public let workspacePane: WorkspacePaneIdentity?
    public let workingDirectory: String
    public let hostID: UUID

    public init(
        agentID: AgentID,
        pluginID: String,
        processID: Int32,
        processRuntimeID: String,
        conversationID: String,
        paneID: String,
        workspacePane: WorkspacePaneIdentity? = nil,
        workingDirectory: String,
        hostID: UUID
    ) {
        self.agentID = agentID
        self.pluginID = pluginID
        self.processID = processID
        self.processRuntimeID = processRuntimeID
        self.conversationID = conversationID
        self.paneID = paneID
        self.workspacePane = workspacePane
        self.workingDirectory = workingDirectory
        self.hostID = hostID
    }

    public init(_ instance: AgentWorkflowInstance) {
        self.init(
            agentID: instance.agentID,
            pluginID: instance.pluginID,
            processID: instance.processID,
            processRuntimeID: instance.processRuntimeID,
            conversationID: instance.conversationID,
            paneID: instance.paneID,
            workspacePane: instance.workspacePane,
            workingDirectory: instance.workingDirectory,
            hostID: instance.hostID
        )
    }

    public func matches(_ instance: AgentWorkflowInstance) -> Bool {
        agentID == instance.agentID
            && hostID == instance.hostID
            && pluginID == instance.pluginID
            && processID == instance.processID
            && processRuntimeID == instance.processRuntimeID
            && !conversationID.isEmpty
            && conversationID == instance.conversationID
            && (workspacePane.map { $0.isSamePane(as: instance.workspacePane) } ?? true)
    }
}

/// Preserved child session metadata when a side-effectful native Fork already created a
/// conversation before tmux window launch failed, preventing blind duplicate Fork or Fresh fallback.
public struct AgentWorkflowForkRecoverySession: Codable, Equatable, Sendable {
    public let sessionID: String
    public let targetAccountLabel: String
    public let recoveryCommand: String

    public init(sessionID: String, targetAccountLabel: String, recoveryCommand: String) {
        self.sessionID = sessionID
        self.targetAccountLabel = targetAccountLabel
        self.recoveryCommand = recoveryCommand
    }
}

/// Durable tracking for a role configured to launch an Agent on demand during a run.
/// Keeping `creationID` and `paneID` across Host restarts ensures retries adopt the
/// original tab instead of creating duplicate Agents.
public struct AgentWorkflowProvisionedRole: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case launching
        case bound
    }

    public enum RecycleStatus: String, Codable, Sendable {
        case pending
        case recycled
        case skipped
    }

    public let roleID: UUID
    public let creationID: UUID
    public let pluginID: String
    public var workingDirectory: String
    public var paneID: String?
    public var serverID: String?
    public var status: Status
    public let startedAt: Date
    public var boundAgentID: AgentID?
    /// Process runtime identity bound when auto-creation succeeded; guards first-step
    /// model-switch bypass against an Agent restarted inside the same tmux pane.
    public var boundProcessRuntimeID: String?
    /// First process runtime identity observed during startup readiness wait before binding;
    /// kept separate from `boundProcessRuntimeID` so first-step model-switch verification is
    /// unchanged while auto-recycle can reject same-engine replacement processes (R1).
    public var observedProcessRuntimeID: String?
    /// Confirmed model/effort supplied at launch time for this freshly spawned Agent.
    public var launchedModelSelection: AgentModelSelection?
    /// Owning Host UUID for this provisioned role (defaults to Coordinator Host when `nil`).
    public var hostID: UUID?
    /// Copied from the launch spec at launch time so auto-recycle survives clearing `agentLaunchSpecs` on bind.
    public var autoRecycle: Bool?
    /// Terminal recycle outcome for auto-recycle roles.
    public var recycleStatus: RecycleStatus?
    /// Human-readable reason when auto-recycle was skipped or completed.
    public var recycleDetail: String?
    /// Durably latched when human terminal input takes over this auto-created pane (survives Host restart).
    public var humanTakenOver: Bool?
    /// Preserved child session metadata if native Fork succeeded before tmux launch failed.
    public var forkRecoverySession: AgentWorkflowForkRecoverySession?
    /// Persisted anti-duplicate-Fork guard when a side-effectful native Fork failed with unknown
    /// copy outcome (e.g., ACP timeout) so Continue refuses automatic re-Forking (R7).
    public var forkCopyBlockedReason: String?

    public init(
        roleID: UUID,
        creationID: UUID,
        pluginID: String,
        workingDirectory: String,
        paneID: String? = nil,
        serverID: String? = nil,
        status: Status = .launching,
        startedAt: Date,
        boundAgentID: AgentID? = nil,
        boundProcessRuntimeID: String? = nil,
        observedProcessRuntimeID: String? = nil,
        launchedModelSelection: AgentModelSelection? = nil,
        hostID: UUID? = nil,
        autoRecycle: Bool? = nil,
        recycleStatus: RecycleStatus? = nil,
        recycleDetail: String? = nil,
        humanTakenOver: Bool? = nil,
        forkRecoverySession: AgentWorkflowForkRecoverySession? = nil,
        forkCopyBlockedReason: String? = nil
    ) {
        self.roleID = roleID
        self.creationID = creationID
        self.pluginID = pluginID
        self.workingDirectory = workingDirectory
        self.paneID = paneID
        self.serverID = serverID
        self.status = status
        self.startedAt = startedAt
        self.boundAgentID = boundAgentID
        self.boundProcessRuntimeID = boundProcessRuntimeID
        self.observedProcessRuntimeID = observedProcessRuntimeID
        self.launchedModelSelection = launchedModelSelection
        self.hostID = hostID
        self.autoRecycle = autoRecycle
        self.recycleStatus = recycleStatus
        self.recycleDetail = recycleDetail
        self.humanTakenOver = humanTakenOver
        self.forkRecoverySession = forkRecoverySession
        self.forkCopyBlockedReason = forkCopyBlockedReason
    }
}

/// Authoritative Host snapshot shared with Mac and iOS. A paused run keeps its
/// instance reservations; ending releases them without terminating the Agents.
public struct AgentWorkflowRun: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var definition: AgentWorkflowDefinition
    public var instances: [AgentWorkflowInstance]
    public let createdAt: Date
    public var authorizationExpiresAt: Date
    public var revision: Int
    /// Changes for workflow control, independently of receipt verification.
    public var controlRevision: Int?
    /// Preserve manual/restart pause intent even when a late failure replaces its issue.
    public var automaticRetrySuppressed: Bool?
    /// Set during Host restart restoration for runs that were active (or still recovering)
    /// before restart; isolates them from normal scheduling/retry until post-boot recovery settles.
    public var restartRecoveryPending: Bool?
    /// Maps `nodeID -> failedInvocationID` for `.pending` invocations scheduled by automatic retry
    /// so a Host restart before `.writing` can reconstruct verified input authority without resending.
    public var pendingAutomaticRetrySources: [UUID: UUID]?
    public var round: Int
    public var roundLimit: Int
    public var status: AgentWorkflowRunStatus
    public var issue: String?
    public var invocations: [AgentWorkflowInvocation]
    public var finishRequest: AgentWorkflowFinishRequest?
    public var loopExitRequest: AgentWorkflowFinishRequest?
    /// Tracks lazily provisioned auto-create roles by role UUID.
    public var provisionedRoles: [UUID: AgentWorkflowProvisionedRole]?
    /// Resolved working directories pinned at start time for auto-created roles so
    /// delayed provisioning and restarts never silently drift to another directory.
    public var pinnedAutoCreateDirectories: [UUID: String]?
    /// Verified live source identities pinned at start time for `.agent` Fork auto-create roles.
    public var pinnedForkSources: [UUID: AgentWorkflowPinnedForkSource]?
    /// Authoritative logical Workspace Room ownership for this run (`WorkspaceRoom.id`, D1).
    /// Required for all new runs; `nil` only on legacy pre-v19 runs migrated from older ledgers.
    public var roomID: UUID?
    /// Optional display-name snapshot of `roomID` captured at start/update time so deleted or
    /// renamed Rooms remain identifiable in Run history and details (AC2).
    public var roomName: String?
    /// Normalized preset options applied when starting a built-in preset configuration.
    public var presetOptions: AgentWorkflowPresetOptions?

    /// Effective Room ID, falling back to legacy v18 `definition.legacyRoomID` before migration.
    public var effectiveRoomID: UUID? {
        roomID ?? definition.legacyRoomID
    }

    /// `true` whenever this run involves any Participant Host other than the Coordinator Host.
    /// Used for legacy Viewer capability gating and cross-Host membership enforcement (D1/D6).
    public var isCrossHost: Bool {
        let localHostID = definition.hostID
        if instances.contains(where: { $0.hostID != localHostID }) {
            return true
        }
        if definition.hasCrossHostBindings {
            return true
        }
        if let provisioned = provisionedRoles, provisioned.values.contains(where: { ($0.hostID ?? localHostID) != localHostID }) {
            return true
        }
        if invocations.contains(where: { $0.instance.map { $0.hostID != localHostID } == true }) {
            return true
        }
        return false
    }

    public var hasExitedLoop: Bool {
        guard let request = loopExitRequest else { return false }
        return invocations.contains { $0.id == request.invocationID && $0.status == .succeeded }
    }

    /// Verified succeeded `Verify test cases` invocation in `round` that decided `.returnToLoop`.
    public func loopReentryInvocation(inRound round: Int) -> AgentWorkflowInvocation? {
        guard let sourceID = definition.loopReentrySourceNodeID else { return nil }
        return invocations.last {
            $0.nodeID == sourceID
                && $0.round == round
                && $0.status == .succeeded
                && $0.acceptanceDecision?.outcome == .returnToLoop
        }
    }

    /// All rounds strictly before `round` (ascending, deduplicated) in which `Verify test cases`
    /// succeeded with `.returnToLoop`.
    public func acceptanceReentryRounds(beforeRound round: Int) -> [Int] {
        guard let sourceID = definition.loopReentrySourceNodeID else { return [] }
        let rounds = Set(
            invocations.compactMap { call -> Int? in
                guard
                    call.nodeID == sourceID,
                    call.round < round,
                    call.status == .succeeded,
                    call.acceptanceDecision?.outcome == .returnToLoop else { return nil }
                return call.round
            }
        )
        return rounds.sorted()
    }

    /// Most recent round strictly before `round` in which `Verify test cases` returned to the loop.
    public func lastAcceptanceReentryRound(beforeRound round: Int) -> Int? {
        acceptanceReentryRounds(beforeRound: round).last
    }

    /// Whether the acceptance verification step has already succeeded in any earlier round.
    public func hasCompletedAcceptanceVerification(beforeRound round: Int) -> Bool {
        guard let sourceID = definition.loopReentrySourceNodeID else { return false }
        return invocations.contains {
            $0.nodeID == sourceID && $0.round < round && $0.status == .succeeded
        }
    }

    public var usesAcceptanceFeature: Bool {
        definition.usesAcceptanceFeature || presetOptions?.acceptance == true
    }

    public var activeNodeIDs: Set<UUID> {
        hasExitedLoop ? definition.afterLoopNodeIDs : definition.activeNodeIDs(round: round)
    }

    public var awaitingStepCompletionCalls: [AgentWorkflowInvocation] {
        guard status == .running else { return [] }
        return invocations.filter {
            $0.round == round && $0.status == .running
                && $0.stepTurn?.stopped == true && $0.stepTurn?.completionRequested == false
                && $0.hasAskedQuestion != true
        }
    }

    public var hasAwaitingStepCompletion: Bool {
        !awaitingStepCompletionCalls.isEmpty
    }

    public var stalledCalls: [AgentWorkflowInvocation] {
        guard [.running, .finishing].contains(status) else { return [] }
        return invocations.filter {
            $0.round == round && $0.status == .running && $0.stalledSince != nil
                && $0.stepTurn?.stopped != true && $0.hasAskedQuestion != true
        }
    }

    public var hasStalledStep: Bool {
        !stalledCalls.isEmpty
    }

    public func canCheckProgress(for invocation: AgentWorkflowInvocation) -> Bool {
        status == .running
            && invocation.round == round
            && invocation.status == .running
            && invocation.stepTurn?.stopped != true
            && invocation.hasAskedQuestion != true
            && !definition.requiresApproval(invocation.nodeID)
            && invocation.stepTurn?.completionRequested != true
            && invocation.acceptanceDecision == nil
            && finishRequest?.invocationID != invocation.id
            && loopExitRequest?.invocationID != invocation.id
    }

    /// Whether this invocation belongs to an explicit multi-turn step or an interrupted step
    /// that accepts general human/agent follow-up turns in the same tab.
    /// Protected approval actions never accept cross-turn or continuation takeover.
    public func isMultiTurnStep(for invocation: AgentWorkflowInvocation) -> Bool {
        guard !definition.requiresApproval(invocation.nodeID) else { return false }
        return definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit
            || invocation.interruptedTurnID != nil
    }

    /// Whether this invocation may retain a persisted `stepTurn` in the ledger.
    public func allowsStepTurn(for invocation: AgentWorkflowInvocation) -> Bool {
        definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit
            || invocation.interruptedTurnID != nil
            || invocation.checkInPending == true
            || (invocation.checkInCount ?? 0) > 0
    }

    /// Whether this invocation may currently accept a follow-up submission in its tab.
    /// Steps holding an unresolved background reply only accept an authorized Host progress check-in.
    public func allowsStepContinuation(
        for invocation: AgentWorkflowInvocation,
        hasUnresolvedBackgroundTurn: Bool = false
    ) -> Bool {
        guard !definition.requiresApproval(invocation.nodeID) else { return false }
        if isMultiTurnStep(for: invocation), !hasUnresolvedBackgroundTurn {
            return true
        }
        return invocation.checkInPending == true && invocation.pendingCheckInPrompt?.isEmpty == false
    }

    /// Whether a specific native submission text is authorized to take over this invocation's turn.
    /// `replyEnded` steps — and any step holding an unresolved background reply — accept only
    /// an unconsumed, exact Host-delivered progress check-in once.
    public func acceptsStepContinuation(
        for invocation: AgentWorkflowInvocation,
        submittedText: String,
        hasUnresolvedBackgroundTurn: Bool = false
    ) -> Bool {
        guard !definition.requiresApproval(invocation.nodeID) else { return false }
        if isMultiTurnStep(for: invocation), !hasUnresolvedBackgroundTurn {
            return true
        }
        guard
            invocation.checkInPending == true,
            let expected = invocation.pendingCheckInPrompt, !expected.isEmpty else {
            return false
        }
        return submittedText == expected
    }

    public func instance(for invocation: AgentWorkflowInvocation) -> AgentWorkflowInstance? {
        invocation.instance ?? instances.first { $0.id == invocation.delivery.toAgentID }
    }

    /// Cumulative automatic progress check-ins across all invocations of the same node
    /// in the same round (including failed retries), enforcing the step-level hard cap.
    public func automaticCheckInCount(forNodeID nodeID: UUID, round: Int) -> Int {
        invocations.reduce(0) { total, invocation in
            guard invocation.nodeID == nodeID, invocation.round == round else { return total }
            return total + max(0, invocation.automaticCheckInCount ?? 0)
        }
    }

    public init(
        id: UUID = UUID(),
        definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        createdAt: Date,
        authorizationExpiresAt: Date,
        roomID: UUID? = nil,
        roomName: String? = nil
    ) {
        self.id = id
        self.definition = definition
        self.instances = instances
        self.createdAt = createdAt
        self.authorizationExpiresAt = authorizationExpiresAt
        self.revision = 1
        self.round = 1
        self.roundLimit = definition.loop?.maximumRounds ?? 1
        self.status = .running
        self.invocations = []
        self.roomID = roomID
        self.roomName = roomName
    }
}
