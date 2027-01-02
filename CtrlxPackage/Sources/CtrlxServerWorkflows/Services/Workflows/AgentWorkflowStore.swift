import CtrlxNetworking
import CtrlxServerCore
import Foundation
import os.lock

package struct AgentWorkflowObservation: Sendable {
    package var pluginID: String
    package var processID: Int32
    package var processRuntimeID: String
    package var workspacePane: WorkspacePaneIdentity
    package var paneID: String
    package var conversationID: String
    package var displayName: String
    package var workingDirectory: String
    package var capabilities: AgentWorkflowCapabilities?
    package var readiness: AgentWorkflowReadiness
    package var capabilityIssue: String?
    package var inputIssue: String?
    package var isStartupSplashSkeleton = false

    package init(
        pluginID: String,
        processID: Int32,
        processRuntimeID: String,
        workspacePane: WorkspacePaneIdentity,
        paneID: String,
        conversationID: String,
        displayName: String,
        workingDirectory: String,
        capabilities: AgentWorkflowCapabilities?,
        readiness: AgentWorkflowReadiness,
        capabilityIssue: String? = nil,
        inputIssue: String? = nil,
        isStartupSplashSkeleton: Bool = false
    ) {
        self.pluginID = pluginID
        self.processID = processID
        self.processRuntimeID = processRuntimeID
        self.workspacePane = workspacePane
        self.paneID = paneID
        self.conversationID = conversationID
        self.displayName = displayName
        self.workingDirectory = workingDirectory
        self.capabilities = capabilities
        self.readiness = readiness
        self.capabilityIssue = capabilityIssue
        self.inputIssue = inputIssue
        self.isStartupSplashSkeleton = isStartupSplashSkeleton
    }

    package func matchesProcess(_ instance: AgentWorkflowInstance) -> Bool {
        pluginID == instance.pluginID && processID == instance.processID
            && processRuntimeID == instance.processRuntimeID
            && workspacePane.isSamePane(as: instance.workspacePane)
    }

    package func instance(hostID: UUID, id: UUID) -> AgentWorkflowInstance {
        .init(
            id: id,
            hostID: hostID,
            pluginID: pluginID,
            processID: processID,
            processRuntimeID: processRuntimeID,
            workspacePane: workspacePane,
            paneID: paneID,
            conversationID: conversationID,
            displayName: displayName,
            workingDirectory: workingDirectory,
            capabilities: capabilities,
            readiness: readiness,
            capabilityIssue: capabilityIssue,
            inputIssue: inputIssue
        )
    }
}

package extension AgentWorkflowObservation {
    init(_ instance: AgentWorkflowInstance) {
        self.pluginID = instance.pluginID
        self.processID = instance.processID
        self.processRuntimeID = instance.processRuntimeID
        self.workspacePane = instance.workspacePane
        self.paneID = instance.paneID
        self.conversationID = instance.conversationID
        self.displayName = instance.displayName
        self.workingDirectory = instance.workingDirectory
        self.capabilities = instance.capabilities
        self.readiness = instance.readiness
        self.capabilityIssue = instance.capabilityIssue
        self.inputIssue = instance.inputIssue
    }
}

package struct AgentWorkflowContinuationFailure: Codable, Equatable, Sendable {
    package let writer: AgentWorkflowInstance
    package let submission: PluginWorkflowEvent
    package let submittedAt: Date?
    package let failure: PluginWorkflowEvent
    package let failedAt: Date?

    package var receipt: AgentWorkflowContinuationReceipt {
        .init(writer: writer, submission: submission, submittedAt: submittedAt, completion: failure, completedAt: failedAt)
    }
}

package struct AgentWorkflowContinuationReceipt: Codable, Equatable, Sendable {
    package let writer: AgentWorkflowInstance
    package let submission: PluginWorkflowEvent
    package let submittedAt: Date?
    package var completion: PluginWorkflowEvent?
    package var completedAt: Date?
    package var isRetired: Bool?
    package var nativeStart: AgentWorkflowTranscriptFile.SubmissionBoundary?

    package func identifies(_ other: Self) -> Bool {
        writer.matchesBinding(other.writer) && submission == other.submission && submittedAt == other.submittedAt
    }
}

package struct AgentWorkflowContinuationCompletion: Codable, Equatable, Sendable {
    package let writer: AgentWorkflowInstance
    package let event: PluginWorkflowEvent
    package let startedAt: Date?
}

package struct AgentWorkflowPendingReceipt: Codable, Equatable, Sendable {
    package let conversationID: String
    package let turn: PluginWorkflowTurn
    package var submittedHookStartedAt: Date?
    package var backgroundTurn: PluginWorkflowTurn?
    package var completion: PluginWorkflowEvent?
    package var stopBoundary: AgentWorkflowTranscriptFile.StopBoundary?
    package var resumedHookStartedAt: Date?
    package var completionHookStartedAt: Date?
    package var needsResultRecovery: Bool?
    package var continuationFailure: AgentWorkflowContinuationFailure?
    package var continuations: [AgentWorkflowContinuationReceipt]?
    package var continuationCompletions: [AgentWorkflowContinuationCompletion]?
    package var selectedSubmission: AgentWorkflowContinuationReceipt?
    package var originalSubmissionStart: AgentWorkflowTranscriptFile.SubmissionBoundary?

    package func isOriginalSubmission(_ entry: AgentWorkflowContinuationReceipt, prompt: String) -> Bool {
        entry.writer.conversationID == conversationID && entry.submittedAt == submittedHookStartedAt
            && AgentReplyEvidence.turn(entry.submission, id: turn.nativeTurnID, path: turn.transcriptPath)
            && AgentReplyEvidence.submission(entry.submission, prompt: prompt, acceptedTurnID: turn.nativeTurnID)
    }

    package mutating func mergeContinuations(_ entries: [AgentWorkflowContinuationReceipt], completions: [AgentWorkflowContinuationCompletion]) {
        var saved = continuations ?? []
        var events = continuationCompletions ?? []
        for entry in saved + entries {
            if let completion = entry.completion {
                let event = AgentWorkflowContinuationCompletion(writer: entry.writer, event: completion, startedAt: entry.completedAt)
                if !events.contains(event) {
                    events.append(event)
                }
            }
        }
        for event in completions where !events.contains(event) {
            events.append(event)
        }
        for entry in entries where !saved.contains(where: { $0.identifies(entry) }) {
            saved.append(entry)
        }
        if saved.allSatisfy({ $0.submittedAt != nil }) {
            saved.sort { ($0.submittedAt ?? .distantPast) < ($1.submittedAt ?? .distantPast) }
        }
        for index in saved.indices {
            let entry = saved[index]
            let owned = events.filter { event in
                guard
                    event.writer.matchesBinding(entry.writer),
                    AgentReplyEvidence.turn(event.event, id: entry.submission.nativeTurnID, path: entry.submission.transcriptPath) else { return false }
                let candidates = saved.indices.filter { candidate in
                    let receipt = saved[candidate]
                    guard
                        receipt.writer.matchesBinding(event.writer),
                        AgentReplyEvidence.turn(event.event, id: receipt.submission.nativeTurnID, path: receipt.submission.transcriptPath) else { return false }
                    guard let start = event.startedAt, let submittedAt = receipt.submittedAt else { return true }
                    return submittedAt < start
                }
                if
                    let latest = candidates.filter({ saved[$0].submittedAt != nil }).max(by: {
                        (saved[$0].submittedAt ?? .distantPast) < (saved[$1].submittedAt ?? .distantPast)
                    }) {
                    return latest == index
                }
                return candidates.last == index
            }
            // Failure wins within one submission regardless of hook delivery or launch order.
            let failures = owned.filter { $0.event.kind == .failed }
            let candidates = failures.isEmpty ? owned : failures
            let selected = candidates.max {
                if $0.startedAt != $1.startedAt {
                    return ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast)
                }
                return $0.event.text < $1.event.text
            }
            if
                saved[index].completion != selected?.event || saved[index].completedAt != selected?.startedAt,
                selected?.event.kind == .failed || selected?.event.hasPendingWork == true {
                saved[index].isRetired = nil
            }
            saved[index].completion = selected?.event
            saved[index].completedAt = selected?.startedAt
        }
        continuations = saved.isEmpty ? nil : saved
        continuationCompletions = events.isEmpty ? nil : events
    }

    package func completion(for turn: PluginWorkflowTurn) -> PluginWorkflowEvent? {
        guard let completion, AgentReplyEvidence.turn(completion, id: turn.nativeTurnID, path: turn.transcriptPath) else { return nil }
        return completion
    }

    private static func completionRank(
        _ event: PluginWorkflowEvent,
        effectiveTimestamp: Date,
        sequenceIndex: Int
    ) -> (Int, TimeInterval, Int, Int, Int, String) {
        let isFailed = event.kind == .failed ? 1 : 0
        let isFinal = !event.hasPendingWork ? 1 : 0
        let kindRank = switch event.kind {
        case .failed: 3
        case .stopCandidate: 2
        case .interrupted: 1
        case .submitted: 0
        }
        return (isFailed, effectiveTimestamp.timeIntervalSinceReferenceDate, isFinal, kindRank, sequenceIndex, event.text)
    }

    package func resolvedCompletionEvidence(
        for targetTurn: PluginWorkflowTurn
    ) -> (event: PluginWorkflowEvent, writer: AgentWorkflowInstance?)? {
        var candidates: [(event: PluginWorkflowEvent, writer: AgentWorkflowInstance?, effectiveTimestamp: Date, sequenceIndex: Int)] = []
        let direct = completion(for: targetTurn)
        let directTimestamp = direct != nil ? completionHookStartedAt : nil
        if let direct {
            candidates.append((direct, nil, directTimestamp ?? .distantPast, -1))
        }
        if let events = continuationCompletions, !events.isEmpty {
            for (index, entry) in events.enumerated() {
                guard
                    entry.event.kind != .submitted,
                    entry.writer.conversationID == conversationID,
                    AgentReplyEvidence.turn(entry.event, id: targetTurn.nativeTurnID, path: targetTurn.transcriptPath) else {
                    continue
                }
                if let resumedAt = resumedHookStartedAt {
                    guard let startedAt = entry.startedAt, startedAt > resumedAt else { continue }
                } else if stopBoundary?.nativeRecord == true, entry.event.kind == .stopCandidate, !entry.event.hasPendingWork {
                    continue
                } else if let submittedAt = submittedHookStartedAt, let startedAt = entry.startedAt {
                    guard startedAt >= submittedAt else { continue }
                }
                if
                    entry.event.kind != .failed,
                    let directTimestamp,
                    let startedAt = entry.startedAt,
                    startedAt < directTimestamp {
                    continue
                }
                let effectiveTimestamp = entry.startedAt ?? directTimestamp ?? .distantPast
                candidates.append((entry.event, entry.writer, effectiveTimestamp, index))
            }
        }
        guard
            let best = candidates.max(by: {
                Self.completionRank($0.event, effectiveTimestamp: $0.effectiveTimestamp, sequenceIndex: $0.sequenceIndex)
                    < Self.completionRank($1.event, effectiveTimestamp: $1.effectiveTimestamp, sequenceIndex: $1.sequenceIndex)
            }) else { return nil }
        return (best.event, best.writer)
    }

    package func resolvedCompletion(for targetTurn: PluginWorkflowTurn) -> PluginWorkflowEvent? {
        resolvedCompletionEvidence(for: targetTurn)?.event
    }

    package func hasUnresolvedBackgroundTurn(for targetTurn: PluginWorkflowTurn) -> Bool {
        if let resolved = resolvedCompletion(for: targetTurn) {
            return resolved.hasPendingWork && resolved.kind != .failed
        }
        return backgroundTurn == targetTurn
    }

    package func submissionReference(
        for invocation: AgentWorkflowInvocation,
        pluginID: String
    ) -> (nativeStart: AgentWorkflowTranscriptFile.SubmissionBoundary?, hookStartedAt: Date?) {
        guard
            let turnID = invocation.resultTurnID, !turnID.isEmpty,
            let path = invocation.resultTranscriptPath, !path.isEmpty else {
            return (nil, nil)
        }
        if
            let selected = selectedSubmission,
            AgentReplyEvidence.turn(selected.submission, id: turnID, path: path) {
            if let nativeStart = selected.nativeStart {
                return (nativeStart, selected.submittedAt)
            }
            if isOriginalSubmission(selected, prompt: invocation.submissionText(pluginID: pluginID)) {
                return (originalSubmissionStart, selected.submittedAt ?? submittedHookStartedAt)
            }
            return (nil, selected.submittedAt)
        }
        if turn.nativeTurnID == turnID, turn.transcriptPath == path {
            return (originalSubmissionStart, submittedHookStartedAt)
        }
        return (nil, nil)
    }
}

package extension PluginWorkflowEvent {
    func corroboratesAnswer(_ answer: String) -> Bool {
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return kind == .stopCandidate && !hasPendingWork && !candidate.isEmpty
            && candidate == answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Durable auto-recycle task persisted independently of `runs` so Host restarts,
/// `deleteRun`, concurrent End while launching, and offline Participant Hosts
/// never orphan or lose pending auto-recycle cleanup (D2).
package struct AgentWorkflowPendingRecycle: Codable, Equatable, Sendable {
    package let runID: UUID
    package let roleID: UUID
    package let roleName: String
    package let creationID: UUID
    package let hostID: UUID
    package var roomID: UUID?
    package let pluginID: String
    package var paneID: String?
    package var serverID: String?
    package var boundAgentID: AgentID?
    package var boundProcessRuntimeID: String?
    package var boundConversationID: String?
    package var humanTakenOver: Bool?
    package var startedAt: Date?
    package let enqueuedAt: Date
    package var retryCount: Int?

    package init(
        runID: UUID,
        roleID: UUID,
        roleName: String,
        creationID: UUID,
        hostID: UUID,
        roomID: UUID? = nil,
        pluginID: String,
        paneID: String? = nil,
        serverID: String? = nil,
        boundAgentID: AgentID? = nil,
        boundProcessRuntimeID: String? = nil,
        boundConversationID: String? = nil,
        humanTakenOver: Bool? = nil,
        startedAt: Date? = nil,
        enqueuedAt: Date,
        retryCount: Int? = nil
    ) {
        self.runID = runID
        self.roleID = roleID
        self.roleName = roleName
        self.creationID = creationID
        self.hostID = hostID
        self.roomID = roomID
        self.pluginID = pluginID
        self.paneID = paneID
        self.serverID = serverID
        self.boundAgentID = boundAgentID
        self.boundProcessRuntimeID = boundProcessRuntimeID
        self.boundConversationID = boundConversationID
        self.humanTakenOver = humanTakenOver
        self.startedAt = startedAt
        self.enqueuedAt = enqueuedAt
        self.retryCount = retryCount
    }
}

package struct AgentWorkflowArchive: Codable, Equatable, Sendable {
    package static let currentSchemaVersion = 19
    package var schemaVersion = Self.currentSchemaVersion
    package let hostID: UUID
    package var definitions: [AgentWorkflowDefinition] = []
    package var instances: [AgentWorkflowInstance] = []
    /// Remote Participant Host instances cached for cross-Host Room workflows.
    /// Kept separate from local `instances` so single-Host `.catalog` never leaks
    /// remote Agents and local `reconcile` never wipes remote readiness.
    package var remoteInstancesByHost: [UUID: [AgentWorkflowInstance]]?
    package var runs: [AgentWorkflowRun] = []

    package var allInstances: [AgentWorkflowInstance] {
        guard let remote = remoteInstancesByHost, !remote.isEmpty else {
            return instances
        }
        return instances + remote.values.flatMap { $0 }
    }

    /// Unified Host-side definition list combining user-saved configurations
    /// (first, preserving pagination priority) with dynamically synthesized
    /// read-only built-in preset configurations (D5). Built-ins are never written
    /// to `ledger.json`.
    package var allDefinitions: [AgentWorkflowDefinition] {
        definitions + AgentWorkflowScenario.builtInDefinitions(hostID: hostID)
    }

    /// Unified Host-side definition lookup covering both saved user definitions
    /// and dynamically synthesized built-in presets (D5).
    package func definition(id: UUID) -> AgentWorkflowDefinition? {
        if let saved = definitions.first(where: { $0.id == id }) {
            return saved
        }
        return AgentWorkflowScenario.builtIn(id: id).flatMap { try? $0.builtInDefinition(hostID: hostID) }
    }

    /// Resolves a start-time definition, expanding built-in preset options and
    /// requiring a non-nil start-time Room ID for ALL workflow runs (D1).
    package func resolvedDefinition(
        id: UUID,
        expectedRevision: Int,
        presetOptions: AgentWorkflowPresetOptions?
    ) throws -> (definition: AgentWorkflowDefinition, normalizedPresetOptions: AgentWorkflowPresetOptions?) {
        guard let base = definition(id: id), base.revision == expectedRevision else {
            throw AgentWorkflowError("The workflow changed. Reload before starting.")
        }
        if base.isReadOnlyBuiltIn {
            guard let scenario = base.builtInScenario else {
                throw AgentWorkflowError("This built-in workflow configuration is unavailable.")
            }
            let normalizedOptions = try presetOptions?.normalizedOrNil(for: scenario)
            let expanded = try scenario.builtInDefinition(hostID: hostID, options: normalizedOptions)
            return (expanded, normalizedOptions)
        }
        if let presetOptions, !presetOptions.isEmpty {
            throw AgentWorkflowError("Preset options are only supported for built-in workflow configurations.")
        }
        return (base, nil)
    }

    package func resolvedStartDefinition(
        id: UUID,
        expectedRevision: Int,
        presetOptions: AgentWorkflowPresetOptions?,
        startRoomID: UUID?
    ) throws -> (definition: AgentWorkflowDefinition, normalizedPresetOptions: AgentWorkflowPresetOptions?, normalizedStartRoomID: UUID) {
        let resolved = try resolvedDefinition(
            id: id,
            expectedRevision: expectedRevision,
            presetOptions: presetOptions
        )
        guard let startRoomID else {
            throw AgentWorkflowStartRejection("Choose a Room before starting this workflow.")
        }
        return (resolved.definition, resolved.normalizedPresetOptions, startRoomID)
    }

    package var attachments: [AgentWorkflowAttachment]?
    package var bridgeEvidence: [AgentWorkflowBridgeEvidence]?
    package var retainedRunIDs: [UUID]?
    /// Discovery uses the interaction catalog's instance IDs. Run instances
    /// use workflow IDs and may be rebound when an Agent resumes.
    package var startSelections: [UUID: [UUID: AgentWorkflowInstance]]?
    /// Per-run auto-create launch overrides supplied at start time, preserved for idempotent start retries
    /// even after a lazily provisioned role clears its entry from `run.definition.agentLaunchSpecs`.
    package var startLaunchSpecs: [UUID: [UUID: AgentWorkflowAgentLaunchSpec]]?
    /// Exact caller-supplied attachment IDs merged onto a definition's preset input at start
    /// time (when `initialInput == nil`), preserved so retries stay idempotent even after the
    /// saved definition is edited or deleted while conflicting retries are still rejected (R69).
    package var startAppendedAttachmentIDs: [UUID: [UUID]]?
    /// Explicit one-shot directory-mismatch override supplied at start time (CLI/Orbie).
    package var startAllowDirectoryMismatch: [UUID: Bool]?
    /// Confirmed directory fingerprint supplied by UI at start time for idempotent retries.
    package var startConfirmedDirectoryFingerprints: [UUID: String]?
    /// Normalized built-in preset options supplied at start time for idempotent retries (D6).
    package var startPresetOptions: [UUID: AgentWorkflowPresetOptions]?
    /// Start-time Room ID supplied when starting a built-in preset in a Room (D6).
    package var startRoomIDs: [UUID: UUID]?
    /// Durable auto-recycle queue independent of `runs` so cleanup survives `deleteRun`,
    /// Host restarts, and offline Participant Hosts (D2).
    package var pendingAutoRecycles: [AgentWorkflowPendingRecycle]?
    /// Durable remote reservation releases awaiting Participant Host confirmation (`runID -> [hostID]`),
    /// surviving `deleteRun` and Coordinator restarts so remote Agents are never leaked (#8b).
    package var pendingRemoteReleases: [UUID: [UUID]]?
    package var pendingReceipts: [UUID: AgentWorkflowPendingReceipt]?
    package var earlyCompletions: [UUID: [AgentWorkflowContinuationCompletion]]?
    package var notifications: [UUID: AgentWorkflowNotification]?
    package var completedNotificationSequence: UInt64?
    package var approvalNotifications: [UUID: [AgentWorkflowNotification]]?
    package var suppressedApprovalRunIDs: Set<UUID>?

    package func hasActiveFailure(in run: AgentWorkflowRun) -> Bool {
        if pendingFailure(in: run) != nil {
            return true
        }
        let activeNodeIDs = run.activeNodeIDs
        var latest: [UUID: AgentWorkflowInvocation] = [:]
        for call in run.invocations where call.round == run.round && activeNodeIDs.contains(call.nodeID) {
            latest[call.nodeID] = call
        }
        return latest.values.contains { $0.status == .failed }
    }

    package func activeApprovalNotifications(for run: AgentWorkflowRun) -> [AgentWorkflowNotification] {
        guard
            let events = approvalNotifications?[run.id], !events.isEmpty,
            !run.status.isTerminal, run.pendingApproval == nil,
            suppressedApprovalRunIDs?.contains(run.id) != true,
            !hasActiveFailure(in: run) else { return [] }
        if let primary = notifications?[run.id], primary.kind == .completed || run.status == .paused {
            return []
        }
        return events.filter { event in
            guard event.approvalRequestID != nil else { return false }
            if let invocationID = event.invocationID {
                return run.invocations.contains {
                    $0.id == invocationID && $0.round == run.round
                        && [.running, .uncertain, .awaitingAcceptance].contains($0.status)
                }
            }
            return true
        }
    }

    package mutating func migrateLegacyApprovalNotifications() {
        guard var legacyNotifications = notifications else { return }
        var migrated = false
        for (runID, event) in legacyNotifications where event.approvalRequestID != nil {
            var approvals = approvalNotifications?[runID] ?? []
            let duplicate = approvals.contains { existing in
                existing.id == event.id
                    || (existing.invocationID == event.invocationID && existing.approvalRequestID == event.approvalRequestID)
            }
            if !duplicate {
                approvals.append(event)
                if approvalNotifications == nil {
                    approvalNotifications = [:]
                }
                approvalNotifications?[runID] = approvals
            }
            legacyNotifications.removeValue(forKey: runID)
            migrated = true
        }
        if migrated {
            notifications = legacyNotifications.isEmpty ? nil : legacyNotifications
        }
    }

    package func notification(for runID: UUID) -> AgentWorkflowNotification? {
        let primary = notifications?[runID]
        guard let run = runs.first(where: { $0.id == runID }) else { return primary }
        if let primary, primary.kind == .completed || run.status == .paused {
            return primary
        }
        if let latestApproval = activeApprovalNotifications(for: run).last {
            return latestApproval
        }
        return primary
    }

    package var attentionRunIDs: Set<UUID> {
        Set(runs.compactMap { run in
            notification(for: run.id)?.needsAttention == true ? run.id : nil
        })
    }

    package var unreadCompletedAlerts: [AgentWorkflowCompletedAlert] {
        runs.compactMap { run in
            guard
                run.status == .completed,
                let notice = notifications?[run.id],
                notice.isUnreadCompletion,
                notice.approvalRequestID == nil,
                notice.action == nil else { return nil }
            return AgentWorkflowCompletedAlert(notification: notice)
        }
        .normalizedCompletedWorkflowAlerts()
    }

    /// Maximum `completionSequence` (0 for pre-upgrade records) among currently
    /// unread completed workflow runs, or `nil` when none are unread.
    package var unreadCompletedWatermark: UInt64? {
        var maximum: UInt64?
        for run in runs where run.status == .completed {
            guard
                let notice = notifications?[run.id],
                notice.isUnreadCompletion,
                notice.approvalRequestID == nil,
                notice.action == nil else { continue }
            let sequence = notice.completionSequence ?? 0
            maximum = maximum.map { max($0, sequence) } ?? sequence
        }
        return maximum
    }

    /// Runs that need run-level workflow attention across their panes (paused/failed runs,
    /// open approval alerts, or awaiting-reply runs whose waiting panes are unavailable/closed).
    /// When at least one waiting pane is live and available, per-pane `awaitingStepCompletion`
    /// represents the run so idle sibling panes stay quiet.
    package var runLevelAttentionRunIDs: Set<UUID> {
        runLevelAttentionRunIDs(livePaneIDs: nil)
    }

    package func runLevelAttentionRunIDs(livePaneIDs: Set<UUID>?) -> Set<UUID> {
        Set(runs.compactMap { run in
            guard let notice = notification(for: run.id), notice.needsAttention else { return nil }
            if [.running, .finishing].contains(run.status), notice.approvalRequestID == nil, notice.awaitingStepReply == true || notice.stalledStep == true {
                let isStalled = notice.awaitingStepReply != true && notice.stalledStep == true
                let candidateCalls = isStalled ? run.stalledCalls : run.awaitingStepCompletionCalls
                let hasRepresentablePane = candidateCalls.contains { call in
                    guard let bound = run.instance(for: call) else { return false }
                    let current = run.instances.first { $0.id == bound.id || $0.agentID == bound.agentID } ?? bound
                    let isAliveInCatalog = instances.contains { current.matchesBinding($0) }
                    if isStalled {
                        if let livePaneIDs {
                            return livePaneIDs.contains(current.workspacePane.paneID) && (current.readiness != .unavailable || isAliveInCatalog)
                        }
                        return current.readiness != .unavailable || isAliveInCatalog
                    }
                    guard current.readiness != .unavailable else { return false }
                    return livePaneIDs?.contains(current.workspacePane.paneID) ?? true
                }
                if hasRepresentablePane {
                    return nil
                }
            }
            return run.id
        })
    }

    package var deliverableNotifications: [AgentWorkflowNotification] {
        let primary = notifications?.values.filter { $0.viewedAt == nil } ?? []
        let approvals = runs.flatMap { activeApprovalNotifications(for: $0) }.filter { $0.viewedAt == nil }
        return (primary + approvals).sorted { $0.createdAt < $1.createdAt }
    }

    package func deliverableNotification(eventID: UUID, runID: UUID) -> AgentWorkflowNotification? {
        if let primary = notifications?[runID], primary.id == eventID {
            return primary
        }
        guard let run = runs.first(where: { $0.id == runID }) else { return nil }
        return activeApprovalNotifications(for: run).first { $0.id == eventID }
    }

    private static func sameStartSelection(
        _ lhs: [UUID: AgentWorkflowInstance]?,
        _ rhs: [UUID: AgentWorkflowInstance]?
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (left?, right?):
            guard left.count == right.count else { return false }
            return left.allSatisfy { role, expected in
                guard let candidate = right[role] else { return false }
                return expected.id == candidate.id
                    && expected.agentID == candidate.agentID
                    && expected.matchesBinding(candidate)
                    && expected.workingDirectory == candidate.workingDirectory
            }
        default:
            return false
        }
    }

    package func hasActiveApproval(for invocationID: UUID, agentID: AgentID, in run: AgentWorkflowRun) -> Bool {
        activeApprovalNotifications(for: run).contains {
            $0.invocationID == invocationID || $0.agentID == agentID
        }
    }

    package func hasActiveApproval(for invocation: AgentWorkflowInvocation, in run: AgentWorkflowRun) -> Bool {
        if let agentID = run.instance(for: invocation)?.agentID {
            return hasActiveApproval(for: invocation.id, agentID: agentID, in: run)
        }
        return activeApprovalNotifications(for: run).contains { $0.invocationID == invocation.id }
    }

    package static func isSettledInterruption(
        _ event: PluginWorkflowEvent,
        for invocation: AgentWorkflowInvocation
    ) -> Bool {
        invocation.nativeTurnID != nil
            && event.kind == .interrupted
            && invocation.interruptedTurnID == event.nativeTurnID
            && invocation.interruptionContinued != true
    }

    /// True when the invocation already has unresolved final completion evidence
    /// (not merely a bare `.submitted` receipt or an already-settled interruption)
    /// that must be reconciled rather than discarded by retry.
    package func hasPendingFinalCompletion(for invocation: AgentWorkflowInvocation) -> Bool {
        let receipt = pendingReceipts?[invocation.id]
        if invocation.nativeTurnID == nil {
            if let receipt {
                if let completion = receipt.resolvedCompletion(for: receipt.turn), !completion.hasPendingWork {
                    return true
                }
                if receipt.continuationFailure != nil || receipt.continuations?.contains(where: { $0.isRetired != true }) == true {
                    return true
                }
            }
            if
                let early = earlyCompletions?[invocation.id],
                early.contains(where: { !$0.event.hasPendingWork }) {
                return true
            }
            return false
        }
        guard
            let turnID = invocation.resultTurnID, !turnID.isEmpty,
            let path = invocation.resultTranscriptPath, !path.isEmpty else {
            return false
        }
        let turn = PluginWorkflowTurn(nativeTurnID: turnID, transcriptPath: path)
        if
            let completion = receipt?.resolvedCompletion(for: turn),
            !completion.hasPendingWork,
            !Self.isSettledInterruption(completion, for: invocation) {
            return true
        }
        if
            let early = earlyCompletions?[invocation.id],
            early.contains(where: {
                !$0.event.hasPendingWork
                    && AgentReplyEvidence.turn($0.event, id: turnID, path: path)
                    && !Self.isSettledInterruption($0.event, for: invocation)
            }) {
            return true
        }
        return false
    }

    /// True when a saved `.stopCandidate` receipt belongs to an already-stopped `.explicit`
    /// multi-turn step that has not requested completion yet and is not a failure/auth error.
    /// Restart recovery treats it as an already-observed turn stop rather than a pending final completion.
    package func isObservedExplicitTurnStop(
        for invocation: AgentWorkflowInvocation,
        in run: AgentWorkflowRun
    ) -> Bool {
        guard
            run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit,
            invocation.stepTurn?.stopped == true,
            invocation.stepTurn?.completionRequested != true,
            let turnID = invocation.resultTurnID, !turnID.isEmpty,
            let path = invocation.resultTranscriptPath, !path.isEmpty,
            let bound = run.instance(for: invocation),
            let receipt = pendingReceipts?[invocation.id],
            let completion = receipt.resolvedCompletion(for: PluginWorkflowTurn(nativeTurnID: turnID, transcriptPath: path)),
            completion.kind == .stopCandidate,
            !completion.hasPendingWork,
            !AgentAuthenticationFailure.matches(pluginID: bound.pluginID, text: completion.text) else {
            return false
        }
        if
            let early = earlyCompletions?[invocation.id],
            early.contains(where: {
                !$0.event.hasPendingWork
                    && AgentReplyEvidence.turn($0.event, id: turnID, path: path)
                    && !Self.isSettledInterruption($0.event, for: invocation)
                    && ($0.event.kind != .stopCandidate || AgentAuthenticationFailure.matches(pluginID: bound.pluginID, text: $0.event.text))
            }) {
            return false
        }
        return true
    }

    /// Returns the invocation's active turn (`resultTurnID`/`resultTranscriptPath`
    /// when accepted, or `receipt.turn` when unaccepted).
    package func activeTurn(for invocation: AgentWorkflowInvocation) -> PluginWorkflowTurn? {
        if invocation.nativeTurnID == nil {
            return pendingReceipts?[invocation.id]?.turn
        }
        guard
            let turnID = invocation.resultTurnID, !turnID.isEmpty,
            let path = invocation.resultTranscriptPath, !path.isEmpty else {
            return nil
        }
        return PluginWorkflowTurn(nativeTurnID: turnID, transcriptPath: path)
    }

    /// Returns the invocation's active unresolved background turn (direct or
    /// buffered in `continuationCompletions`), or `nil` when absent or already
    /// superseded by a final completion or failure event.
    package func unresolvedBackgroundTurn(for invocation: AgentWorkflowInvocation) -> PluginWorkflowTurn? {
        guard !hasPendingFinalCompletion(for: invocation) else { return nil }
        guard let receipt = pendingReceipts?[invocation.id], let turn = activeTurn(for: invocation) else {
            return nil
        }
        return receipt.hasUnresolvedBackgroundTurn(for: turn) ? turn : nil
    }

    /// Invocations in `run` that are actively running and have an unresolved background
    /// Stop (`hasPendingWork == true`) waiting for background tasks to finish.
    /// Paused and terminal runs never report background-wait status.
    package func backgroundWaitingInvocationIDs(in run: AgentWorkflowRun) -> Set<UUID> {
        guard [.running, .finishing].contains(run.status) else { return [] }
        return Set(run.invocations.compactMap { call in
            guard
                call.round == run.round,
                call.status == .running,
                call.stepTurn?.stopped != true,
                unresolvedBackgroundTurn(for: call) != nil else { return nil }
            return call.id
        })
    }

    package func allBackgroundWaitingInvocationIDs() -> Set<UUID> {
        runs.reduce(into: Set<UUID>()) { result, run in
            result.formUnion(backgroundWaitingInvocationIDs(in: run))
        }
    }

    /// True when the invocation has an active background Stop (`hasPendingWork == true`)
    /// for its current turn (accepted or unaccepted, direct or buffered) that has
    /// not been superseded by a final completion or failure event.
    package func hasUnresolvedBackgroundCompletion(for invocation: AgentWorkflowInvocation) -> Bool {
        guard !hasPendingFinalCompletion(for: invocation) else { return false }
        if unresolvedBackgroundTurn(for: invocation) != nil {
            return true
        }
        if
            invocation.nativeTurnID == nil,
            let early = earlyCompletions?[invocation.id],
            early.contains(where: { $0.event.hasPendingWork }) {
            return true
        }
        return false
    }

    package func existingStart(
        _ requestID: UUID, definitionID: UUID, revision: Int, initialInput: AgentWorkflowInput?,
        roleBindings: [UUID: AgentWorkflowTarget]?, roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]? = nil,
        expectedInstances: [UUID: AgentWorkflowInstance]?,
        notifyOnAgentCompletion: Bool? = nil, additionalAttachmentIDs: [UUID]? = nil,
        allowDirectoryMismatch: Bool? = nil, confirmedDirectoryFingerprint: String? = nil,
        presetOptions: AgentWorkflowPresetOptions? = nil, startRoomID: UUID? = nil
    ) throws -> AgentWorkflowRun? {
        guard let run = runs.first(where: { $0.id == requestID }) else { return nil }
        let normalizedAdditional = AgentWorkflowStore.normalizedAttachmentIDs(additionalAttachmentIDs)
        let normalizedSpecs = roleLaunchSpecs?.isEmpty == true ? nil : roleLaunchSpecs
        let normalizedAllowMismatch = allowDirectoryMismatch == true
        let normalizedFingerprint = try AgentWorkflowStore.normalizedDirectoryFingerprint(confirmedDirectoryFingerprint)
        let normalizedOptions: AgentWorkflowPresetOptions? = if let scenario = AgentWorkflowScenario.builtIn(id: definitionID) {
            try presetOptions?.normalizedOrNil(for: scenario)
        } else {
            presetOptions?.isEmpty == false ? presetOptions : nil
        }
        let storedPresetOptions = startPresetOptions?[requestID].flatMap { $0.isEmpty ? nil : $0 }
        guard
            run.definition.id == definitionID, run.definition.revision == revision,
            initialInput == nil
            ? startAppendedAttachmentIDs?[requestID] == normalizedAdditional
            : normalizedAdditional == nil && initialInput == run.definition.initialInput,
            notifyOnAgentCompletion == nil || run.definition.notifyOnAgentCompletion == notifyOnAgentCompletion,
            Self.sameStartSelection(startSelections?[requestID], expectedInstances),
            startLaunchSpecs?[requestID] == normalizedSpecs,
            (startAllowDirectoryMismatch?[requestID] ?? false) == normalizedAllowMismatch,
            startConfirmedDirectoryFingerprints?[requestID] == normalizedFingerprint,
            storedPresetOptions == normalizedOptions,
            startRoomIDs?[requestID] == startRoomID,
            roleBindings?.allSatisfy({ run.definition.agentTargets?[$0.key]?.agentID == $0.value.agentID }) ?? true else {
            throw AgentWorkflowError("This request ID already belongs to a different workflow start.")
        }
        return run
    }

    package var instancesForNames: [AgentWorkflowInstance] {
        // Current locations win; history supplies names only for absent Agents.
        var seen = Set(instances.map(\.agentID))
        return instances + runs.reversed().flatMap(\.instances).filter { seen.insert($0.agentID).inserted }
    }

    package mutating func migrateRoles(using namingInstances: [AgentWorkflowInstance]) throws {
        for index in definitions.indices {
            let previous = definitions[index]
            var candidate = previous
            candidate.migrateToRoles(from: namingInstances)
            if candidate != previous {
                candidate.revision += 1
            }
            // Migration must not make an otherwise valid archive unreadable.
            if try JSONEncoder().encode(candidate).count > AgentWorkflowWire.maximumDefinitionBytes {
                try AgentWorkflowWire.validate(previous)
                continue
            }
            try AgentWorkflowWire.validate(candidate)
            definitions[index] = candidate
        }
    }

    package func pendingFailure(for invocation: AgentWorkflowInvocation) -> PluginWorkflowEvent? {
        guard let receipt = pendingReceipts?[invocation.id] else { return nil }
        let turn: PluginWorkflowTurn
        if invocation.nativeTurnID == nil {
            turn = receipt.turn
        } else {
            guard let id = invocation.resultTurnID, let path = invocation.resultTranscriptPath else { return nil }
            turn = .init(nativeTurnID: id, transcriptPath: path)
        }
        guard let event = receipt.resolvedCompletion(for: turn), event.kind == .failed else { return nil }
        if event.nativeTurnID == invocation.interruptedTurnID, invocation.interruptionContinued != true {
            return nil
        }
        return event
    }

    package func pendingFailure(in run: AgentWorkflowRun) -> PluginWorkflowEvent? {
        run.invocations.lazy.filter { $0.round == run.round }.compactMap {
            pendingFailure(for: $0) ?? pendingReceipts?[$0.id]?.continuationFailure?.failure
                ?? pendingReceipts?[$0.id]?.continuations?.first(where: { $0.completion?.kind == .failed })?.completion
        }.first
    }
}

package protocol AgentWorkflowObservedProcessesCarrying: Error, Sendable {
    var observedByPane: [String: AgentStartupComposerSettleTracker.ProcessIdentity] { get }
}

package struct AgentWorkflowCatalogChanged: LocalizedError, AgentWorkflowObservedProcessesCarrying {
    /// Verified interactive Agent processes (`capabilityIssue == nil`) observed
    /// during this scan before ownership verification failed or another pane changed.
    /// Startup waiters use this to retain the originally observed target process
    /// identity across retries (including transient final-recheck failures) without
    /// falsely rejecting the same process when it remains alive on the next scan.
    package let observedByPane: [String: AgentStartupComposerSettleTracker.ProcessIdentity]

    package init(observedByPane: [String: AgentStartupComposerSettleTracker.ProcessIdentity] = [:]) {
        self.observedByPane = observedByPane
    }

    package init(observations: [AgentWorkflowObservation]) {
        var map: [String: AgentStartupComposerSettleTracker.ProcessIdentity] = [:]
        for observation in observations where observation.capabilityIssue == nil {
            map[observation.paneID] = .init(
                processID: observation.processID,
                processRuntimeID: observation.processRuntimeID
            )
        }
        self.observedByPane = map
    }

    package var errorDescription: String? {
        "An Agent's conversation was confirmed during inspection. Refresh the Agent list."
    }
}

/// Preserves verified interactive Agent processes observed during a catalog scan
/// when another pane's inspection throws a non-catalog error, so callers that
/// keep polling across transient scan errors (such as Handoff) still retain
/// process pinning while callers that fail loud on non-catalog errors still fail.
package struct AgentWorkflowCatalogInspectionError: LocalizedError, AgentWorkflowObservedProcessesCarrying {
    package let underlying: any Error
    package let observedByPane: [String: AgentStartupComposerSettleTracker.ProcessIdentity]

    package init(underlying: any Error, observedByPane: [String: AgentStartupComposerSettleTracker.ProcessIdentity]) {
        self.underlying = underlying
        self.observedByPane = observedByPane
    }

    package var errorDescription: String? {
        underlying.localizedDescription
    }
}

/// Owns the single-Host ledger. Each mutation writes a complete atomic snapshot
/// before exposing it; no await can interleave a check and its committed change.
/// Terminal writes happen outside this actor, after the writing intent is saved.
package struct AgentWorkflowLivePaneSnapshot: Equatable, Sendable {
    package struct PaneKey: Hashable, Sendable {
        package let workspacePane: WorkspacePaneIdentity
        package let paneID: String

        package init(workspacePane: WorkspacePaneIdentity, paneID: String) {
            self.workspacePane = workspacePane
            self.paneID = paneID
        }

        package init(_ instance: AgentWorkflowInstance) {
            self.workspacePane = instance.workspacePane
            self.paneID = instance.paneID
        }
    }

    package var sessionDirectories: [AgentWorkflowSessionReference: String]
    /// Non-nil when derived from a live tmux `readWorkspacePanes()` snapshot.
    /// Allows `start` to verify participating bound Agents' pane identities and
    /// live directories from the exact same snapshot as Room directories (R1).
    package var paneDirectories: [PaneKey: String]?

    package init(
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:],
        paneDirectories: [PaneKey: String]? = nil
    ) {
        self.sessionDirectories = sessionDirectories
        self.paneDirectories = paneDirectories
    }
}

package actor AgentWorkflowStore {
    package enum SubmissionDisposition {
        case ready
        case superseded
        case deferred
    }

    private struct Submissions {
        package let runID: UUID
        package var conversationID: String
        package var latest: PluginWorkflowTurn
        package var paths: [String: String]
    }

    package struct AutomaticInput: Sendable {
        package let instance: AgentWorkflowInstance
        package let claim: AgentWorkflowInputGate.Claim
        package let failedTurn: PluginWorkflowTurn?
        package let failedPrompt: String?

        package init(
            instance: AgentWorkflowInstance,
            claim: AgentWorkflowInputGate.Claim,
            failedTurn: PluginWorkflowTurn? = nil,
            failedPrompt: String? = nil
        ) {
            self.instance = instance
            self.claim = claim
            self.failedTurn = failedTurn
            self.failedPrompt = failedPrompt
        }

        package func validate(_ live: AgentWorkflowInstance) throws {
            guard instance.matchesBinding(live), instance.paneID == live.paneID, claim.paneID == live.paneID else {
                throw AgentWorkflowError("The Agent or terminal changed before automatic retry. Check the Agent and continue manually.")
            }
        }
    }

    package nonisolated let fileURL: URL
    package nonisolated let hostID: UUID
    package nonisolated let notificationHostName: String?
    private let migrateRolesOnLoad: Bool
    private let onCompleted: @Sendable (AgentWorkflowRun) -> Void
    private let onNotificationPending: @Sendable () -> Void
    private nonisolated let inputGate: AgentWorkflowInputGate?
    private let bootPaneGenerations: [String: UInt64]
    private nonisolated let humanEditObserverID = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    private nonisolated let pendingHumanEditTasks = OSAllocatedUnfairLock(initialState: [UUID: Task<Void, Never>]())
    private var unsavedHumanEditSuppressions: [UUID: Int?] = [:]
    private var unsavedHumanEditLoadFailurePaneIDs: [String: UInt64] = [:]
    private var automaticResumeClaims: [UUID: AgentWorkflowInputGate.Claim] = [:]
    private var pendingFailureClaims: [UUID: AgentWorkflowInputGate.Claim] = [:]
    private var restoredPendingReceiptIDs: Set<UUID> = []
    private var folderTrustWrites: [UUID: (candidate: AgentWorkflowAutoResume.Candidate, authorization: AgentWorkflowWriteAuthorization)] = [:]
    private var resumeFeedbackWrites: [UUID: (runID: UUID, controlRevision: Int?, authorization: AgentWorkflowWriteAuthorization)] = [:]
    private var provisioningFolderTrustWrites: [UUID: (runID: UUID, roleID: UUID, expectedControlRevision: Int, authorization: AgentWorkflowWriteAuthorization)] = [:]
    private var feedbackWrites: [UUID: (revision: Int, instance: AgentWorkflowInstance, authorization: AgentWorkflowWriteAuthorization)] = [:]
    private var resumedInputs: [UUID: (controlRevision: Int?, round: Int, inputs: [UUID: AutomaticInput])] = [:]
    private var archive: AgentWorkflowArchive?
    private var hasPersistedArchive = false
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    package enum CheckInAuthorizationResult: Sendable {
        case authorized(AgentWorkflowWriteAuthorization)
        case stale
        case superseded
    }

    private struct PendingCheckInAuthorization {
        package let instance: AgentWorkflowInstance
        package let rollback: AgentWorkflowExecution.CheckInRollback
        package let authorization: AgentWorkflowWriteAuthorization
        package let resultTurnID: String?
        package let transcriptPath: String?
        package let expectedLatestTurn: PluginWorkflowTurn?
        package let expectedCompletion: PluginWorkflowEvent?
        package let expectedBackgroundTurn: PluginWorkflowTurn?
        package var revoked = false
    }

    private var writeAuthorizations: [UUID: AgentWorkflowWriteAuthorization] = [:]
    private var continuationAuthorizations: [UUID: (turnID: String, instance: AgentWorkflowInstance, authorization: AgentWorkflowWriteAuthorization)] = [:]
    private var checkInAuthorizations: [UUID: PendingCheckInAuthorization] = [:]
    private var submittedTurns: [UUID: Submissions] = [:]
    /// Latest verified native submission observed on an active workflow Agent's conversation,
    /// including unrelated user tasks that must not hijack a `replyEnded` step or receive its check-ins.
    private var latestConversationTurns: [AgentID: (conversationID: String, turn: PluginWorkflowTurn)] = [:]
    package nonisolated let attachmentUploads = HostFileUploads()
    package var pendingAttachments: [UUID: PendingAttachment] = [:]
    package var busyAttachmentUploads: Set<UUID> = []
    package var attachmentExpiry: Task<Void, Never>?
    package var attachmentUploadsClosed = false

    package init(fileURL: URL, hostID: UUID, notificationHostName: String? = nil, migrateRolesOnLoad: Bool = true, inputGate: AgentWorkflowInputGate? = nil, onNotificationPending: @escaping @Sendable () -> Void = { }, onCompleted: @escaping @Sendable (AgentWorkflowRun) -> Void = { _ in }) {
        self.fileURL = fileURL
        self.hostID = hostID
        self.notificationHostName = notificationHostName
        self.migrateRolesOnLoad = migrateRolesOnLoad
        self.onCompleted = onCompleted
        self.onNotificationPending = onNotificationPending
        self.inputGate = inputGate
        self.bootPaneGenerations = inputGate?.currentGenerationsSnapshot() ?? [:]
        if let inputGate {
            let pendingTasks = pendingHumanEditTasks
            let observerID = inputGate.addOnHumanEdit { [weak self] paneID in
                guard let store = self else { return }
                let editGeneration = inputGate.claim(paneID: paneID).generation
                let taskID = UUID()
                pendingTasks.withLock { tasks in
                    tasks[taskID] = Task<Void, Never> {
                        defer { _ = pendingTasks.withLock { $0.removeValue(forKey: taskID) } }
                        try? await store.suppressAutomaticRetryForHumanEdit(paneID: paneID, editGeneration: editGeneration)
                    }
                }
            }
            humanEditObserverID.withLock { $0 = observerID }
        }
    }

    deinit {
        if let observerID = humanEditObserverID.withLock({ $0 }) {
            inputGate?.removeOnHumanEdit(observerID)
        }
    }

    package func flushPendingHumanEdits() async throws {
        while true {
            let tasks = pendingHumanEditTasks.withLock { Array($0.values) }
            guard !tasks.isEmpty else { break }
            for task in tasks {
                await task.value
            }
        }
        try retryUnsavedHumanEdits()
    }

    package func suppressAutomaticRetryForHumanEdit(paneID: String, editGeneration: UInt64) throws {
        let loaded: AgentWorkflowArchive
        do {
            loaded = try load()
        } catch {
            unsavedHumanEditLoadFailurePaneIDs[paneID] = max(
                unsavedHumanEditLoadFailurePaneIDs[paneID] ?? 0,
                editGeneration
            )
            throw error
        }
        let effectiveGeneration = max(
            unsavedHumanEditLoadFailurePaneIDs.removeValue(forKey: paneID) ?? 0,
            editGeneration
        )
        for runID in runIDsRequiringHumanEditSuppression(for: paneID, editGeneration: effectiveGeneration, in: loaded) {
            if let run = loaded.runs.first(where: { $0.id == runID }) {
                unsavedHumanEditSuppressions[runID] = run.controlRevision
            }
        }
        try retryUnsavedHumanEdits()
    }

    private func retryUnsavedHumanEdits() throws {
        guard !unsavedHumanEditLoadFailurePaneIDs.isEmpty || !unsavedHumanEditSuppressions.isEmpty else {
            return
        }
        let panesToRetry = unsavedHumanEditLoadFailurePaneIDs
        var updated = try load()
        for (paneID, editGeneration) in panesToRetry {
            for runID in runIDsRequiringHumanEditSuppression(for: paneID, editGeneration: editGeneration, in: updated) {
                if let run = updated.runs.first(where: { $0.id == runID }) {
                    unsavedHumanEditSuppressions[runID] = run.controlRevision
                }
            }
        }
        for (paneID, retriedGeneration) in panesToRetry where unsavedHumanEditLoadFailurePaneIDs[paneID] == retriedGeneration {
            unsavedHumanEditLoadFailurePaneIDs.removeValue(forKey: paneID)
        }
        guard !unsavedHumanEditSuppressions.isEmpty else { return }
        var changed = false
        var resolvedRunIDs: Set<UUID> = []
        for index in updated.runs.indices {
            let run = updated.runs[index]
            guard let expectedControlRevision = unsavedHumanEditSuppressions[run.id] else { continue }
            if run.status.isTerminal || run.automaticRetrySuppressed == true || run.controlRevision != expectedControlRevision {
                resolvedRunIDs.insert(run.id)
                continue
            }
            if run.status == .paused {
                var execution = try AgentWorkflowExecution(validating: run)
                execution.suppressAutomaticRetry()
                updated.runs[index] = execution.run
            } else {
                updated.runs[index].automaticRetrySuppressed = true
                updated.runs[index].revision += 1
            }
            resolvedRunIDs.insert(run.id)
            changed = true
        }
        let existingIDs = Set(updated.runs.map(\.id))
        for id in unsavedHumanEditSuppressions.keys where !existingIDs.contains(id) {
            resolvedRunIDs.insert(id)
        }
        if changed {
            try commit(updated)
        }
        for id in resolvedRunIDs {
            unsavedHumanEditSuppressions.removeValue(forKey: id)
        }
    }

    private func runIDsRequiringHumanEditSuppression(
        for paneID: String,
        editGeneration: UInt64,
        in archive: AgentWorkflowArchive
    ) -> Set<UUID> {
        var matched: Set<UUID> = []
        for run in archive.runs {
            guard !run.status.isTerminal, run.automaticRetrySuppressed != true else { continue }
            let latestByNode: [UUID: AgentWorkflowInvocation] = run.invocations.reduce(into: [:]) { acc, call in
                guard call.round == run.round else { return }
                acc[call.nodeID] = call
            }
            let hasFailedOnPane = run.status == .paused && latestByNode.values.contains { call in
                guard
                    call.status == .failed,
                    let bound = run.instance(for: call),
                    bound.hostID == hostID,
                    bound.paneID == paneID else { return false }
                let baseline = automaticResumeClaims[call.id]?.generation ?? bootPaneGenerations[paneID, default: 0]
                return baseline < editGeneration
            }
            // R2: Covers both created `.pending` retry invocations and the pre-prepare window
            // right after `store.resume(..., automaticRetry:)` where `latestByNode[nodeID]` is
            // still the `.failed` source invocation.
            let hasPendingRetryOnPane = run.pendingAutomaticRetrySources?.contains { nodeID, failedID in
                guard
                    let latest = latestByNode[nodeID],
                    latest.status == .pending || (latest.id == failedID && latest.status == .failed),
                    let failedCall = run.invocations.first(where: { $0.id == failedID }),
                    let bound = run.instance(for: failedCall),
                    bound.hostID == hostID,
                    bound.paneID == paneID else { return false }
                let resumedGen = resumedInputs[run.id]?.round == run.round
                    ? resumedInputs[run.id]?.inputs[nodeID]?.claim.generation
                    : nil
                let baseline = resumedGen
                    ?? automaticResumeClaims[failedID]?.generation
                    ?? bootPaneGenerations[paneID, default: 0]
                return baseline < editGeneration
            } == true
            let hasUnsettledFailureReceiptOnPane = archive.pendingFailure(in: run) != nil && run.invocations.contains { call in
                guard
                    call.round == run.round,
                    [.writing, .awaitingAcceptance, .running, .uncertain].contains(call.status),
                    let bound = run.instance(for: call),
                    bound.hostID == hostID,
                    bound.paneID == paneID else { return false }
                let hasFailureEvidence = archive.pendingFailure(for: call) != nil
                    || archive.pendingReceipts?[call.id]?.continuationFailure != nil
                    || archive.pendingReceipts?[call.id]?.continuations?.contains(where: { $0.completion?.kind == .failed }) == true
                guard hasFailureEvidence else { return false }
                let baseline = pendingFailureClaims[call.id]?.generation ?? bootPaneGenerations[paneID, default: 0]
                return baseline < editGeneration
            }
            if hasFailedOnPane || hasPendingRetryOnPane || hasUnsettledFailureReceiptOnPane {
                matched.insert(run.id)
            }
        }
        return matched
    }

    private func bootInputClaim(for paneID: String) -> AgentWorkflowInputGate.Claim {
        AgentWorkflowInputGate.Claim(paneID: paneID, generation: bootPaneGenerations[paneID, default: 0])
    }

    package func automaticResumeClaim(for invocationID: UUID) -> AgentWorkflowInputGate.Claim? {
        automaticResumeClaims[invocationID]
    }

    package func authorizeResumeFolderTrust(
        _ call: AgentWorkflowInvocation, candidate: AgentWorkflowAutoResume.Candidate, now: Date
    ) throws -> AgentWorkflowWriteAuthorization {
        let archive = try load()
        let pending = folderTrustWrites[call.id]
        guard
            let run = archive.runs.first(where: { $0.id == call.delivery.runID }),
            run.authorizationExpiresAt > now, archive.pendingFailure(in: run) == nil,
            candidate.calls.contains(call), AgentWorkflowAutoResume.owns(candidate, in: run),
            run.instance(for: call).map({ OrbieResumeFolderTrust.supportedPluginIDs.contains($0.pluginID) }) == true,
            pending == nil || (pending?.candidate == candidate && pending?.authorization.isUnused == true) else {
            throw AgentWorkflowError("The workflow is no longer authorized to confirm folder access.")
        }
        if let pending {
            return pending.authorization
        }
        let authorization = AgentWorkflowWriteAuthorization(expiresAt: run.authorizationExpiresAt)
        folderTrustWrites[call.id] = (candidate, authorization)
        return authorization
    }

    package func authorizeResumeFeedbackSkip(
        _ call: AgentWorkflowInvocation, now: Date = Date()
    ) throws -> AgentWorkflowWriteAuthorization {
        let archive = try load()
        guard
            let run = archive.runs.first(where: { $0.id == call.delivery.runID }),
            run.status == .paused, run.pendingApproval == nil, !run.hasUnresolvedApprovedAction,
            run.automaticRetrySuppressed != true, run.authorizationExpiresAt > now,
            archive.pendingFailure(in: run) == nil,
            let current = run.invocations.first(where: { $0.id == call.id }),
            current.status == .failed, current.automaticResumeAttempted == true,
            let bound = run.instance(for: current), !run.hasAskedQuestion(for: bound) else {
            throw AgentWorkflowError("The workflow is no longer authorized to skip feedback prompts.")
        }
        if let pending = resumeFeedbackWrites[call.id] {
            guard
                pending.runID == run.id,
                pending.controlRevision == run.controlRevision,
                pending.authorization.isUnused else {
                throw AgentWorkflowError("The workflow is no longer authorized to skip feedback prompts.")
            }
            return pending.authorization
        }
        let authorization = AgentWorkflowWriteAuthorization(expiresAt: run.authorizationExpiresAt)
        resumeFeedbackWrites[call.id] = (run.id, run.controlRevision, authorization)
        return authorization
    }

    /// Issues a single-use write authorization for a Workflow role provisioning folder-trust prompt.
    /// Revoked synchronously inside `commit(_:)` on Pause, End, Delete, control-revision change,
    /// or when the role finishes binding / drops `creationID`.
    package func authorizeProvisioningFolderTrust(
        runID: UUID,
        roleID: UUID,
        creationID: UUID,
        expectedControlRevision: Int,
        now: Date = Date()
    ) throws -> AgentWorkflowWriteAuthorization {
        let archive = try load()
        guard
            let run = archive.runs.first(where: { $0.id == runID }),
            run.status == .running,
            (run.controlRevision ?? 0) == expectedControlRevision,
            run.authorizationExpiresAt > now,
            let record = run.provisionedRoles?[roleID],
            record.creationID == creationID,
            record.status == .launching else {
            throw AgentWorkflowError("The workflow is no longer authorized to confirm folder access.")
        }
        if let pending = provisioningFolderTrustWrites[creationID] {
            guard
                pending.runID == runID,
                pending.roleID == roleID,
                pending.expectedControlRevision == expectedControlRevision,
                pending.authorization.isUnused else {
                throw AgentWorkflowError("The workflow is no longer authorized to confirm folder access.")
            }
            return pending.authorization
        }
        let authorization = AgentWorkflowWriteAuthorization(expiresAt: run.authorizationExpiresAt)
        provisioningFolderTrustWrites[creationID] = (runID, roleID, expectedControlRevision, authorization)
        return authorization
    }

    package var hasInputGate: Bool {
        inputGate != nil
    }

    package enum ReconstructedRetryClaimStatus: Equatable, Sendable {
        case installed
        case humanEdited
        case rejected
    }

    package func hasAutomaticResumeClaim(for invocationID: UUID) -> Bool {
        automaticResumeClaims[invocationID] != nil
    }

    package func isAutomaticResumeClaimValid(for invocationID: UUID) -> Bool {
        guard let inputGate, let claim = automaticResumeClaims[invocationID] else { return true }
        return (try? inputGate.validate(claim)) != nil
    }

    package func isBootInputClaimValid(for paneID: String) -> Bool {
        guard let inputGate else { return true }
        return (try? inputGate.validate(bootInputClaim(for: paneID))) != nil
    }

    package func hasResumedInput(runID: UUID, round: Int, nodeID: UUID) -> Bool {
        resumedInputs[runID]?.round == round && resumedInputs[runID]?.inputs[nodeID] != nil
    }

    package func isResumedInputClaimValid(runID: UUID, round: Int, nodeID: UUID) -> Bool {
        guard
            let inputGate,
            let saved = resumedInputs[runID],
            saved.round == round,
            let input = saved.inputs[nodeID] else { return true }
        return (try? inputGate.validate(input.claim)) != nil
    }

    package func hasPendingAutomaticRetrySource(for invocation: AgentWorkflowInvocation) -> Bool {
        guard let archive = try? load(),
              let run = archive.runs.first(where: { $0.id == invocation.delivery.runID }),
              run.round == invocation.round else {
            return false
        }
        return run.pendingAutomaticRetrySources?[invocation.nodeID] != nil
    }

    package func installReconstructedRetryClaim(
        runID: UUID,
        invocationID: UUID,
        expectedRevision: Int,
        expectedControlRevision: Int?,
        bound: AgentWorkflowInstance,
        live: AgentWorkflowInstance,
        transcriptSnapshot: AgentWorkflowTranscriptFile.VerifiedTranscriptSnapshot?,
        verifyAtCommit: @Sendable () -> Bool = { true }
    ) throws -> ReconstructedRetryClaimStatus {
        guard let inputGate else { return .rejected }
        let archive = try load()
        guard
            let run = archive.runs.first(where: { $0.id == runID }),
            run.status == .paused,
            run.restartRecoveryPending != true,
            run.automaticRetrySuppressed != true,
            run.pendingApproval == nil,
            !run.hasUnresolvedApprovedAction,
            run.revision == expectedRevision,
            run.controlRevision == expectedControlRevision,
            archive.pendingFailure(in: run) == nil,
            let call = run.invocations.first(where: { $0.id == invocationID }),
            call.round == run.round,
            call.status == .failed,
            call.automaticResumeAttempted != true,
            let storedBound = run.instance(for: call),
            storedBound.matchesBinding(bound),
            bound.matchesBinding(live),
            live.readiness != .draft,
            live.readiness != .awaitingHuman,
            !run.hasAskedQuestion(for: storedBound),
            archive.instances.contains(where: { $0.matchesBinding(live) && $0.paneID == live.paneID && $0.capabilityIssue == nil }),
            !isConversationSuperseded(for: live, expectedTurnID: call.resultTurnID, expectedPath: call.resultTranscriptPath),
            transcriptSnapshot?.isCurrent ?? true,
            verifyAtCommit() else {
            return .rejected
        }
        let bootClaim = bootInputClaim(for: live.paneID)
        guard (try? inputGate.validate(bootClaim)) != nil else {
            return .humanEdited
        }
        if automaticResumeClaims[invocationID] == nil {
            automaticResumeClaims[invocationID] = bootClaim
        }
        return .installed
    }

    package func feedbackClaim(for invocationID: UUID) -> AgentWorkflowInputGate.Claim? {
        guard feedbackWrites[invocationID]?.authorization.isUnused != false else { return nil }
        if feedbackWrites[invocationID] == nil {
            let skipState = archive?.runs.lazy
                .flatMap(\.invocations)
                .first(where: { $0.id == invocationID })?
                .retryFeedbackSkipState
            guard skipState == .notAttempted else { return nil }
        }
        return automaticResumeClaims[invocationID]
    }

    /// Preparation is reusable until the single Skip reaches command launch.
    /// A lost acknowledgement must not deliver a second "0" to the composer.
    package func authorizeFeedbackSkip(
        runID: UUID, invocationID: UUID, candidate: AgentWorkflowRetryPolicy.Candidate,
        configuration: AgentWorkflowRetryConfiguration, now: Date
    ) throws -> AgentWorkflowWriteAuthorization {
        var updated = try load()
        guard
            let runIndex = updated.runs.firstIndex(where: { $0.id == runID }),
            updated.runs[runIndex].authorizationExpiresAt > now, updated.pendingFailure(in: updated.runs[runIndex]) == nil,
            AgentWorkflowRetryPolicy.candidate(in: updated.runs[runIndex], configuration: configuration) == candidate,
            candidate.invocationIDs.contains(invocationID),
            let callIndex = updated.runs[runIndex].invocations.firstIndex(where: { $0.id == invocationID }),
            let bound = updated.runs[runIndex].instance(for: updated.runs[runIndex].invocations[callIndex]),
            !updated.runs[runIndex].hasAskedQuestion(for: bound),
            let live = updated.instances.first(where: bound.matchesBinding),
            live.readiness == .unavailable, live.capabilityIssue == nil,
            let claim = feedbackClaim(for: invocationID), let inputGate else {
            throw AgentWorkflowError("The rating prompt could not be safely skipped. Check the Agent terminal.")
        }
        try inputGate.validate(claim)
        if let pending = feedbackWrites[invocationID] {
            return pending.authorization
        }
        guard updated.runs[runIndex].invocations[callIndex].retryFeedbackSkipState == .notAttempted else {
            throw AgentWorkflowError("The rating prompt could not be safely skipped. Check the Agent terminal.")
        }
        let expectedRevision = updated.runs[runIndex].revision
        // Persist `.attempted` write-ahead BEFORE granting write authorization so a lost
        // acknowledgement or back-to-back Host restart never delivers a second "0".
        // Do not bump `run.revision` so an in-flight operator Pause against `expectedRevision` still succeeds.
        updated.runs[runIndex].invocations[callIndex].retryFeedbackSkipState = .attempted
        try commit(updated)
        let authorization = AgentWorkflowWriteAuthorization(expiresAt: updated.runs[runIndex].authorizationExpiresAt)
        feedbackWrites[invocationID] = (expectedRevision, live, authorization)
        return authorization
    }

    package func automaticResumeInput(for invocation: AgentWorkflowInvocation, instance: AgentWorkflowInstance) throws -> AutomaticInput? {
        guard
            let saved = resumedInputs[invocation.delivery.runID], invocation.round == saved.round,
            let input = saved.inputs[invocation.nodeID] else { return nil }
        try input.validate(instance)
        return input
    }

    package func automaticResumeInputClaim(for invocation: AgentWorkflowInvocation, instance: AgentWorkflowInstance) throws -> AgentWorkflowInputGate.Claim? {
        try automaticResumeInput(for: invocation, instance: instance)?.claim
    }

    private func validateAutomaticInputs(_ inputs: [UUID: AutomaticInput], in run: AgentWorkflowRun, instances: [AgentWorkflowInstance]) throws {
        for (nodeID, input) in inputs {
            guard
                let latest = run.invocations.last(where: { $0.nodeID == nodeID && $0.round == run.round }),
                [.failed, .pending, .writing].contains(latest.status),
                let live = instances.first(where: { $0.agentID == input.instance.agentID }) else { continue }
            try input.validate(live)
        }
    }

    package func snapshot() throws -> AgentWorkflowArchive {
        try load()
    }

    package func migrateRoles(using instances: [AgentWorkflowInstance]) throws {
        let previous = try load()
        var updated = previous
        try updated.migrateRoles(using: instances)
        if updated != previous {
            try commit(updated)
        }
    }

    /// Called after the router has matched an authenticated peer and the exact delivery text.
    package func recordPendingReceipt(_ context: AgentWorkflowTurnContext) throws -> Bool {
        var updated = try load()
        let id = context.invocation.id
        guard
            let run = updated.runs.first(where: { $0.id == context.runID }),
            let invocation = run.invocations.first(where: { $0.id == id }),
            invocation.round == run.round, invocation.nativeTurnID == nil,
            [.writing, .awaitingAcceptance, .uncertain].contains(invocation.status),
            let bound = run.instance(for: invocation), bound.matchesProcess(context.instance),
            AgentReplyEvidence.submission(context.candidate, prompt: invocation.submissionText(pluginID: bound.pluginID), acceptedTurnID: nil),
            !context.instance.conversationID.isEmpty, !context.candidate.nativeTurnID.isEmpty,
            !context.candidate.transcriptPath.isEmpty else { return false }
        var receipt = AgentWorkflowPendingReceipt(
            conversationID: context.instance.conversationID,
            turn: .init(nativeTurnID: context.candidate.nativeTurnID, transcriptPath: context.candidate.transcriptPath),
            submittedHookStartedAt: context.hookStartedAt
        )
        if let previous = updated.pendingReceipts?[id] {
            return previous.turn == receipt.turn && previous.conversationID == receipt.conversationID
        }
        let first = AgentWorkflowContinuationReceipt(writer: context.instance, submission: context.candidate, submittedAt: context.hookStartedAt)
        receipt.mergeContinuations([first], completions: updated.earlyCompletions?[id] ?? [])
        if let selected = receipt.continuations?.first {
            receipt.completion = selected.completion
            receipt.completionHookStartedAt = selected.completedAt
            receipt.backgroundTurn = selected.completion?.hasPendingWork == true ? receipt.turn : nil
        }
        receipt.continuations = nil
        updated.earlyCompletions?.removeValue(forKey: id)
        var receipts = updated.pendingReceipts ?? [:]
        receipts[id] = receipt
        updated.pendingReceipts = receipts
        try commit(updated)
        return true
    }

    package enum CompletionEvidence {
        case ignored
        case recorded(previousStop: AgentWorkflowTranscriptFile.StopBoundary?)
    }

    package func recordContinuationFailure(_ evidence: AgentWorkflowContinuationFailure, runID: UUID, invocationID: UUID) throws {
        var updated = try load()
        guard
            let run = updated.runs.first(where: { $0.id == runID }),
            let invocation = run.invocations.first(where: { $0.id == invocationID }),
            invocation.round == run.round, [.running, .uncertain].contains(invocation.status),
            let id = invocation.nativeTurnID, let path = invocation.nativeTranscriptPath,
            let bound = run.instance(for: invocation), bound.agentID == evidence.writer.agentID,
            bound.pluginID == evidence.writer.pluginID, bound.workspacePane.isSamePane(as: evidence.writer.workspacePane),
            evidence.submission.kind == .submitted, evidence.failure.kind == .failed,
            AgentReplyEvidence.turn(evidence.failure, id: evidence.submission.nativeTurnID, path: evidence.submission.transcriptPath) else { return }
        if let submittedAt = evidence.submittedAt, let failedAt = evidence.failedAt, failedAt <= submittedAt {
            return
        }
        var receipts = updated.pendingReceipts ?? [:]
        var receipt = receipts[invocationID] ?? .init(conversationID: bound.conversationID, turn: .init(nativeTurnID: id, transcriptPath: path))
        guard receipt.continuationFailure == nil else { return }
        if
            let resumedAt = receipt.resumedHookStartedAt,
            AgentReplyEvidence.turn(evidence.submission, id: invocation.resultTurnID, path: invocation.resultTranscriptPath) {
            guard let submittedAt = evidence.submittedAt, submittedAt >= resumedAt else { return }
        }
        receipt.continuationFailure = evidence
        receipts[invocationID] = receipt
        updated.pendingReceipts = receipts
        if pendingFailureClaims[invocationID] == nil, let inputGate {
            pendingFailureClaims[invocationID] = inputGate.claim(paneID: evidence.writer.paneID)
        }
        revokeWrites(in: run)
        try commit(updated)
    }

    package func saveContinuations(_ entries: [AgentWorkflowContinuationReceipt], completions: [AgentWorkflowContinuationCompletion] = [], runID: UUID, invocationID: UUID) throws {
        guard !entries.isEmpty || !completions.isEmpty else { return }
        var updated = try load()
        guard
            let run = updated.runs.first(where: { $0.id == runID }),
            let call = run.invocations.first(where: { $0.id == invocationID }),
            [.writing, .awaitingAcceptance, .running, .uncertain].contains(call.status) else { return }
        let initial: AgentWorkflowPendingReceipt
        if let existing = updated.pendingReceipts?[invocationID] {
            initial = existing
        } else {
            guard let id = call.nativeTurnID, let path = call.nativeTranscriptPath, let bound = run.instance(for: call) else {
                var events = updated.earlyCompletions?[invocationID] ?? []
                for event in completions where !events.contains(event) {
                    events.append(event)
                }
                var early = updated.earlyCompletions ?? [:]
                early[invocationID] = events
                updated.earlyCompletions = early
                try commit(updated)
                return
            }
            initial = .init(conversationID: bound.conversationID, turn: .init(nativeTurnID: id, transcriptPath: path))
        }
        var receipt = initial
        if
            let bound = run.instance(for: call),
            let turn = call.stepTurn,
            entries.contains(where: { entry in
                guard let selected = receipt.selectedSubmission else { return !entry.writer.matchesProcess(bound) }
                return !selected.identifies(entry)
            }) {
            var selected = receipt.selectedSubmission ?? .init(
                writer: bound,
                submission: .init(kind: .submitted, nativeTurnID: turn.id, transcriptPath: turn.transcriptPath, text: turn.prompt),
                submittedAt: receipt.resumedHookStartedAt ?? (turn.id == call.nativeTurnID ? receipt.submittedHookStartedAt : nil)
            )
            selected.completion = receipt.completion(for: .init(nativeTurnID: turn.id, transcriptPath: turn.transcriptPath))
            selected.completedAt = receipt.completionHookStartedAt
            selected.isRetired = entries.allSatisfy { $0.writer.matchesProcess(bound) } ? true : nil
            if receipt.continuations?.contains(where: { $0.identifies(selected) }) != true {
                receipt.mergeContinuations([selected], completions: [])
            }
        }
        receipt.mergeContinuations(entries, completions: completions)
        var receipts = updated.pendingReceipts ?? [:]
        receipts[invocationID] = receipt
        updated.pendingReceipts = receipts
        if let failedEntry = receipt.continuations?.first(where: { $0.completion?.kind == .failed }) {
            if pendingFailureClaims[invocationID] == nil, let inputGate {
                pendingFailureClaims[invocationID] = inputGate.claim(paneID: failedEntry.writer.paneID)
            }
            revokeWrites(in: run)
        }
        try commit(updated)
    }

    package func removeContinuations(_ entries: [AgentWorkflowContinuationReceipt], invocationID: UUID, keepingAccepted: Bool = false) throws {
        var updated = try load()
        guard var receipt = updated.pendingReceipts?[invocationID] else { return }
        let remaining = (receipt.continuations ?? []).filter { saved in
            (keepingAccepted && saved.isRetired == true) || !entries.contains(where: { $0.identifies(saved) })
        }
        receipt.continuations = remaining.isEmpty ? nil : remaining
        if let failure = receipt.continuationFailure, entries.contains(failure.receipt) {
            receipt.continuationFailure = nil
        }
        updated.pendingReceipts?[invocationID] = receipt
        try commit(updated)
    }

    package func retireContinuation(
        _ entry: AgentWorkflowContinuationReceipt,
        invocationID: UUID,
        nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd
    ) throws {
        var archive = try load()
        guard let index = archive.pendingReceipts?[invocationID]?.continuations?.firstIndex(of: entry) else {
            throw AgentWorkflowError("The continuation changed while verifying its completion.")
        }
        try nativeEnd.validate()
        archive.pendingReceipts?[invocationID]?.continuations?[index].isRetired = true
        try commit(archive)
    }

    package func rememberDelivery(_ proof: AgentWorkflowTranscriptFile.VerifiedSubmission, invocationID: UUID) throws {
        var archive = try load()
        guard
            var receipt = archive.pendingReceipts?[invocationID], receipt.turn == proof.turn,
            let invocation = archive.runs.lazy.flatMap(\.invocations).first(where: { $0.id == invocationID }),
            let input = proof.matchedInput, let newStart = proof.nativeStart, newStart.inputOffset != nil, proof.isCurrent,
            let writer = archive.runs.first(where: { $0.invocations.contains(where: { $0.id == invocationID }) })?.instance(for: invocation),
            input == invocation.submissionText(pluginID: writer.pluginID) else { return }
        if let existing = receipt.originalSubmissionStart {
            guard existing.identifies(newStart) else { return }
        }
        receipt.originalSubmissionStart = newStart
        if let selected = receipt.selectedSubmission, receipt.isOriginalSubmission(selected, prompt: input) {
            if let existing = selected.nativeStart {
                guard existing.identifies(newStart) else { return }
            }
            receipt.selectedSubmission?.nativeStart = newStart
        }
        if receipt != archive.pendingReceipts?[invocationID] {
            archive.pendingReceipts?[invocationID] = receipt
            try commit(archive)
        }
    }

    package func rememberSubmission(_ proof: AgentWorkflowTranscriptFile.VerifiedSubmission, invocationID: UUID) throws {
        var archive = try load()
        guard
            let selected = archive.pendingReceipts?[invocationID]?.selectedSubmission,
            selected.nativeStart == nil,
            proof.isCurrent,
            AgentReplyEvidence.turn(selected.submission, id: proof.turn.nativeTurnID, path: proof.turn.transcriptPath) else { return }
        archive.pendingReceipts?[invocationID]?.selectedSubmission?.nativeStart = proof.nativeStart
        try commit(archive)
    }

    package func failContinuation(
        _ entry: AgentWorkflowContinuationReceipt,
        runID: UUID,
        invocationID: UUID,
        reason: String,
        nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd?,
        interrupted: Bool = false,
        suppressAutomaticRetry: Bool = false
    ) throws {
        var archive = try load()
        guard
            let runIndex = archive.runs.firstIndex(where: { $0.id == runID }),
            let invocation = archive.runs[runIndex].invocations.first(where: { $0.id == invocationID }),
            invocation.nativeTurnID != nil,
            [.running, .uncertain].contains(invocation.status),
            archive.pendingReceipts?[invocationID]?.continuations?.contains(entry) == true else {
            throw AgentWorkflowError("The continuation changed while verifying its failure.")
        }
        try nativeEnd?.validate()
        var execution = try AgentWorkflowExecution(validating: archive.runs[runIndex])
        let failedTurn = PluginWorkflowTurn(
            nativeTurnID: entry.submission.nativeTurnID,
            transcriptPath: entry.submission.transcriptPath
        )
        let latestRecorded = latestConversationTurn(for: entry.writer)
        let latestIsPriorTurn = latestRecorded.map { latest in
            (latest.nativeTurnID == invocation.nativeTurnID && latest.transcriptPath == invocation.nativeTranscriptPath)
                || (latest.nativeTurnID == invocation.resultTurnID && latest.transcriptPath == invocation.resultTranscriptPath)
        } ?? false
        let supersededByStore = !latestIsPriorTurn && isConversationSuperseded(
            for: entry.writer,
            expectedTurnID: failedTurn.nativeTurnID,
            expectedPath: failedTurn.transcriptPath
        )
        try execution.failContinuation(
            invocationID: invocationID,
            instance: entry.writer,
            turn: .init(id: entry.submission.nativeTurnID, transcriptPath: entry.submission.transcriptPath, prompt: entry.submission.text),
            reason: reason,
            interrupted: interrupted,
            hasUnresolvedBackgroundTurn: archive.hasUnresolvedBackgroundCompletion(for: invocation),
            suppressAutomaticRetry: suppressAutomaticRetry || supersededByStore
        )
        if !interrupted, latestRecorded == nil || latestIsPriorTurn {
            recordLatestConversationTurn(failedTurn, for: entry.writer)
        }
        if interrupted {
            archive.pendingReceipts?[invocationID]?.continuations?.removeAll { $0 == entry }
            if archive.pendingReceipts?[invocationID]?.continuationFailure?.receipt.identifies(entry) == true {
                archive.pendingReceipts?[invocationID]?.continuationFailure = nil
            }
        }
        archive.runs[runIndex] = execution.run
        revokeWrites(in: execution.run)
        try commit(archive)
    }

    package func revokeWrites(in run: AgentWorkflowRun) {
        for call in run.invocations where call.round == run.round {
            writeAuthorizations.removeValue(forKey: call.id)?.revoke()
            continuationAuthorizations.removeValue(forKey: call.id)?.authorization.revoke()
            if var pending = checkInAuthorizations[call.id] {
                pending.authorization.revoke()
                pending.revoked = true
                checkInAuthorizations[call.id] = pending
            }
        }
    }

    @discardableResult
    package func recordCompletionEvidence(_ context: AgentWorkflowTurnContext) throws -> CompletionEvidence {
        let event = context.candidate
        guard event.kind != .submitted else { return .ignored }
        var updated = try load()
        let id = context.invocation.id
        guard
            let runIndex = updated.runs.firstIndex(where: { $0.id == context.runID }),
            let invocation = updated.runs[runIndex].invocations.first(where: { $0.id == id }),
            [.writing, .awaitingAcceptance, .uncertain, .running].contains(invocation.status) else { return .ignored }
        let run = updated.runs[runIndex]
        let turn = PluginWorkflowTurn(nativeTurnID: event.nativeTurnID, transcriptPath: event.transcriptPath)
        var receipts = updated.pendingReceipts ?? [:]
        let receipt = receipts[id]
        let savedCompletion = receipt?.completion(for: turn)
        let matchesAccepted = AgentReplyEvidence.turn(event, id: invocation.resultTurnID, path: invocation.resultTranscriptPath)
            && run.instance(for: invocation)?.matchesBinding(context.instance) == true
        guard
            matchesAccepted || (invocation.nativeTurnID == nil && receipt?.turn == turn
                && receipt?.conversationID == context.instance.conversationID) else { return .ignored }
        let previousStop = receipt?.resumedHookStartedAt == nil ? nil : receipt?.stopBoundary
        let recorded = CompletionEvidence.recorded(previousStop: previousStop)
        if let resumedAt = receipt?.resumedHookStartedAt {
            guard let hookStartedAt = context.hookStartedAt, hookStartedAt > resumedAt else { return .ignored }
        } else if
            event.kind == .stopCandidate, !event.hasPendingWork,
            receipt?.stopBoundary?.nativeRecord == true, invocation.stepTurn?.stopped == false {
            // An already-reopened ledger from an older Host has no Hook order.
            return .ignored
        }
        if event.kind != .failed, let lastHook = receipt?.completionHookStartedAt {
            guard let hook = context.hookStartedAt, hook >= lastHook else { return .ignored }
            if hook == lastHook, event != savedCompletion {
                return .ignored
            }
        }
        if savedCompletion?.kind == .failed {
            return savedCompletion == event ? recorded : .ignored
        }
        var updatedReceipt = receipt ?? .init(conversationID: context.instance.conversationID, turn: turn)
        let isMultiTurnStep = run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit
            || invocation.interruptedTurnID != nil
        let stopsStep = matchesAccepted && isMultiTurnStep && invocation.stepTurn?.stopped == false && !event.hasPendingWork
        if stopsStep {
            var execution = try AgentWorkflowExecution(validating: run)
            try execution.stopStepTurn(
                invocationID: id,
                turnID: turn.nativeTurnID,
                preservingPendingCheckIn: event.kind == .failed
            )
            updated.runs[runIndex] = execution.run
        }
        updatedReceipt.backgroundTurn = event.hasPendingWork ? turn : nil
        updatedReceipt.completion = event
        if invocation.interruptedTurnID != nil, run.status == .paused {
            updatedReceipt.needsResultRecovery = true
        }
        updatedReceipt.completionHookStartedAt = context.hookStartedAt
        var events = updatedReceipt.continuationCompletions ?? []
        let observed = AgentWorkflowContinuationCompletion(writer: context.instance, event: event, startedAt: context.hookStartedAt)
        if !events.contains(observed) {
            events.append(observed)
        }
        updatedReceipt.continuationCompletions = events
        receipts[id] = updatedReceipt
        updated.pendingReceipts = receipts
        if event.kind == .failed, pendingFailureClaims[id] == nil, let inputGate {
            pendingFailureClaims[id] = inputGate.claim(paneID: context.instance.paneID)
        }
        if event.kind == .failed, invocation.round == run.round {
            // A verified failure stops new writes across this round, even
            // while its invocation still awaits native writer inspection.
            revokeWrites(in: run)
        }
        if updatedReceipt != receipt || stopsStep {
            try commit(updated)
        }
        return recorded
    }

    package func recordVerifiedAnswer(
        runID: UUID, result: AgentWorkflowResult, instance: AgentWorkflowInstance,
        nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd?, now: Date
    ) throws {
        let archive = try load()
        let receipt = archive.pendingReceipts?[result.invocationID]
        guard receipt?.continuationFailure == nil, receipt?.continuations?.contains(where: { $0.isRetired != true }) != true else {
            throw AgentWorkflowError("A continuation failure is awaiting verification.")
        }
        try update(runID: runID) { execution in
            try nativeEnd?.validate()
            if
                let receipt, let id = result.nativeTurnID,
                let invocation = execution.run.invocations.first(where: { $0.id == result.invocationID }),
                let path = invocation.resultTranscriptPath {
                let turn = PluginWorkflowTurn(nativeTurnID: id, transcriptPath: path)
                let resolved = receipt.resolvedCompletion(for: turn)
                guard
                    !receipt.hasUnresolvedBackgroundTurn(for: turn),
                    resolved?.kind != .failed,
                    resolved?.corroboratesAnswer(result.text) != false else {
                    throw AgentWorkflowError("The Agent's final reply does not match its latest completion event.")
                }
                if receipt.resumedHookStartedAt != nil, let previous = receipt.stopBoundary {
                    guard
                        resolved?.corroboratesAnswer(result.text) == true,
                        nativeEnd?.follows(previous) == true else {
                        throw AgentWorkflowError("The Agent's final reply does not match this continuation.")
                    }
                }
            }
            if let failure = archive.pendingFailure(in: execution.run) {
                execution.pause(reason: failure.text)
            }
            try execution.succeed(result, instance: instance, now: now)
        }
    }

    package func pauseForUnverifiedResult(runID: UUID, invocationID: UUID, turn: PluginWorkflowTurn, reason: String) throws {
        var updated = try load()
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID && !$0.status.isTerminal }),
            let invocation = updated.runs[index].invocations.first(where: { $0.id == invocationID }),
            invocation.status == .running,
            invocation.resultTurnID == turn.nativeTurnID, invocation.resultTranscriptPath == turn.transcriptPath,
            let instance = updated.runs[index].instance(for: invocation) else { return }
        var receipts = updated.pendingReceipts ?? [:]
        var receipt = receipts[invocationID] ?? .init(conversationID: instance.conversationID, turn: turn)
        receipt.needsResultRecovery = true
        receipts[invocationID] = receipt
        updated.pendingReceipts = receipts
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        execution.pause(reason: reason)
        updated.runs[index] = execution.run
        try commit(updated)
    }

    /// The same turn can still resume after a native question.
    package func observeSubmission(
        _ submission: PluginWorkflowEvent, instance: AgentWorkflowInstance,
        verifiedTranscript: AgentWorkflowTranscriptFile.VerifiedSubmission? = nil,
        isSuperseded: (@Sendable (PluginWorkflowTurn, Bool) async throws -> Bool?)? = nil
    ) async throws -> SubmissionDisposition {
        let turn = PluginWorkflowTurn(nativeTurnID: submission.nativeTurnID, transcriptPath: submission.transcriptPath)
        if let verifiedTranscript, verifiedTranscript.turn != turn || !verifiedTranscript.isCurrent {
            return .deferred
        }
        let archive = try load()
        let runs = archive.runs
        // Historical receipts must not select the current turn of a later run.
        if
            runs.contains(where: { run in
                run.status.isTerminal && run.invocations.contains { invocation in
                    invocation.nativeTurnID == nil && [.writing, .awaitingAcceptance, .uncertain].contains(invocation.status)
                        && run.instance(for: invocation)?.matchesProcess(instance) == true
                        && AgentReplyEvidence.submission(submission, prompt: invocation.submissionText(pluginID: instance.pluginID), acceptedTurnID: nil)
                }
            }) {
            return .ready
        }
        guard
            let run = runs.first(where: { run in
                !run.status.isTerminal && run.definition.loopExit != nil
                    && run.instances.contains { $0.agentID == instance.agentID && $0.pluginID == instance.pluginID }
            }),
            let approval = run.invocations.last(where: {
                $0.nodeID == run.definition.loopExit?.source && $0.round == run.round
                    && run.instance(for: $0)?.agentID == instance.agentID
                    && [.writing, .awaitingAcceptance, .uncertain, .running].contains($0.status)
            }) else {
            let matchesContinuation = runs.contains { run in
                !run.status.isTerminal && run.invocations.contains {
                    $0.round == run.round && $0.status == .running && $0.stepTurn?.completionRequested == false
                        && run.acceptsStepContinuation(
                            for: $0,
                            submittedText: submission.text,
                            hasUnresolvedBackgroundTurn: archive.hasUnresolvedBackgroundCompletion(for: $0)
                        )
                        && $0.resultTurnID != turn.nativeTurnID && run.instance(for: $0)?.matchesConversation(instance) == true
                }
            }
            if matchesContinuation, let isSuperseded {
                guard let newer = try await isSuperseded(turn, true) else { return .deferred }
                if !newer {
                    recordLatestConversationTurn(turn, for: instance)
                }
                return newer ? .superseded : .ready
            }
            let hasOtherRunningTurn = runs.contains { run in
                !run.status.isTerminal && run.invocations.contains {
                    $0.round == run.round && [.running, .failed].contains($0.status)
                        && $0.resultTurnID != nil
                        && ($0.resultTurnID != turn.nativeTurnID || $0.resultTranscriptPath != turn.transcriptPath)
                        && run.instance(for: $0)?.matchesConversation(instance) == true
                }
            }
            if hasOtherRunningTurn, let isSuperseded, (try? await isSuperseded(turn, false)) == false {
                recordLatestConversationTurn(turn, for: instance)
            }
            return .ready
        }
        let history = submittedTurns[instance.id].flatMap { $0.runID == run.id ? $0 : nil }
        let prior = runs.lazy.flatMap { savedRun in
            savedRun.invocations.lazy.filter { invocation in
                guard
                    invocation.nativeTurnID == turn.nativeTurnID || invocation.resultTurnID == turn.nativeTurnID,
                    let writer = savedRun.instance(for: invocation), writer.agentID == instance.agentID else { return false }
                if writer.matchesConversation(instance) {
                    return true
                }
                // The initial receipt can precede a continuation in a different
                // native conversation. The original participant is still saved.
                return invocation.nativeTurnID == turn.nativeTurnID
                    && savedRun.instances.contains { $0.matchesConversation(instance) }
            }
        }.first
        let priorPath = prior.flatMap { $0.nativeTurnID == turn.nativeTurnID ? $0.nativeTranscriptPath : $0.resultTranscriptPath }
        if let path = history?.paths[turn.nativeTurnID] ?? priorPath, path != turn.transcriptPath {
            throw AgentWorkflowError("The native turn changed its transcript path.")
        }
        if verifiedTranscript == nil, let history, history.paths[turn.nativeTurnID] != nil {
            return history.conversationID == instance.conversationID && history.latest == turn ? .ready : .superseded
        }
        if let prior, prior.id != approval.id || approval.resultTurnID != turn.nativeTurnID {
            return .superseded
        }
        if
            verifiedTranscript == nil, let isSuperseded, prior == nil,
            let currentTurnID = approval.resultTurnID, currentTurnID != turn.nativeTurnID {
            guard let superseded = try await isSuperseded(turn, false) else { return .deferred }
            guard !superseded else { return .superseded }
            // The ledger and receipt cache may have advanced during the read.
            return try await observeSubmission(submission, instance: instance)
        }
        var paths = history?.paths ?? [:]
        paths[turn.nativeTurnID] = turn.transcriptPath
        submittedTurns[instance.id] = .init(runID: run.id, conversationID: instance.conversationID, latest: turn, paths: paths)
        recordLatestConversationTurn(turn, for: instance)
        return .ready
    }

    package func latestConversationTurn(for instance: AgentWorkflowInstance) -> PluginWorkflowTurn? {
        guard
            !instance.conversationID.isEmpty,
            let latest = latestConversationTurns[instance.agentID],
            latest.conversationID == instance.conversationID else { return nil }
        return latest.turn
    }

    package func isConversationSuperseded(for instance: AgentWorkflowInstance, expectedTurnID: String?, expectedPath: String?) -> Bool {
        guard
            !instance.conversationID.isEmpty,
            let latest = latestConversationTurns[instance.agentID],
            latest.conversationID == instance.conversationID else { return false }
        return latest.turn.nativeTurnID != expectedTurnID || latest.turn.transcriptPath != expectedPath
    }

    private func recordLatestConversationTurn(_ turn: PluginWorkflowTurn, for instance: AgentWorkflowInstance) {
        guard !instance.conversationID.isEmpty else { return }
        latestConversationTurns[instance.agentID] = (instance.conversationID, turn)
        for (id, var pending) in checkInAuthorizations where !pending.revoked && pending.instance.agentID == instance.agentID {
            let allowedTurnID = pending.expectedLatestTurn?.nativeTurnID ?? pending.resultTurnID
            let allowedPath = pending.expectedLatestTurn?.transcriptPath ?? pending.transcriptPath
            if
                pending.instance.conversationID == instance.conversationID,
                allowedTurnID != turn.nativeTurnID || allowedPath != turn.transcriptPath {
                pending.authorization.revoke()
                pending.revoked = true
                checkInAuthorizations[id] = pending
            }
        }
        if let runs = archive?.runs {
            for (runID, saved) in resumedInputs {
                guard let run = runs.first(where: { $0.id == runID }) else { continue }
                for (nodeID, input) in saved.inputs where input.instance.agentID == instance.agentID
                    && input.instance.conversationID == instance.conversationID {
                    guard let failedTurn = input.failedTurn, failedTurn != turn else { continue }
                    for call in run.invocations where call.round == saved.round && call.nodeID == nodeID && call.status == .writing {
                        writeAuthorizations.removeValue(forKey: call.id)?.revoke()
                    }
                }
            }
        }
    }

    private static func hasOtherActiveRun(
        on instance: AgentWorkflowInstance,
        excludingRunID: UUID,
        in archive: AgentWorkflowArchive
    ) -> Bool {
        archive.runs.contains { run in
            guard run.id != excludingRunID, !run.status.isTerminal else { return false }
            let matchedInstance = run.instances.contains { other in
                other.agentID == instance.agentID
                    || (!instance.conversationID.isEmpty && other.matchesConversation(instance))
            }
            if matchedInstance {
                return true
            }
            return run.invocations.contains { call in
                guard
                    call.round == run.round,
                    [.writing, .awaitingAcceptance, .running, .uncertain].contains(call.status),
                    let bound = run.instance(for: call) else { return false }
                return bound.agentID == instance.agentID
                    || (!instance.conversationID.isEmpty && bound.matchesConversation(instance))
            }
        }
    }

    package func loopExitTurn(invocationID: UUID) throws -> PluginWorkflowTurn {
        guard
            let invocation = try load().runs.lazy.flatMap(\.invocations).first(where: { $0.id == invocationID }),
            let turnID = invocation.resultTurnID, let path = invocation.resultTranscriptPath else {
            throw AgentWorkflowError("This step has no accepted Agent turn for loop exit.")
        }
        return .init(nativeTurnID: turnID, transcriptPath: path)
    }

    package func requestLoopExit(
        runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance,
        verifiedTranscript: AgentWorkflowTranscriptFile.VerifiedSubmission,
        verifiedUniqueOwnership: Bool = false,
        reason: String, now: Date
    ) throws -> AgentWorkflowRun {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        let currentRun = updated.runs[index]
        let turn = verifiedTranscript.turn
        let observed = submittedTurns[instance.id].flatMap { $0.runID == runID ? $0 : nil }
        guard
            verifiedTranscript.isCurrent,
            observed.map({ $0.conversationID == instance.conversationID && $0.latest == turn }) ?? true,
            !isConversationSuperseded(for: instance, expectedTurnID: turn.nativeTurnID, expectedPath: turn.transcriptPath),
            let invocation = currentRun.invocations.first(where: { $0.id == invocationID }),
            invocation.resultTurnID == turn.nativeTurnID, invocation.resultTranscriptPath == turn.transcriptPath else {
            throw AgentWorkflowError("The current Agent turn does not match this workflow step. Request loop exit from the accepted workflow turn.")
        }
        if updated.hasUnresolvedBackgroundCompletion(for: invocation), !verifiedUniqueOwnership {
            throw AgentWorkflowError("A background reply arrived while verifying the loop exit request. Retry from the active workflow turn, or pause the workflow to review replies.")
        }
        var execution = try AgentWorkflowExecution(validating: currentRun)
        try execution.requestFinish(invocationID: invocationID, instance: instance, reason: reason, now: now, exitsLoop: true)
        updated.runs[index] = execution.run
        try commit(updated)
        return execution.run
    }

    package func requestCompletionOrFinish(
        runID: UUID,
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        expectedResultTurnID: String?,
        expectedTranscriptPath: String?,
        expectedStepTurnID: String?,
        verifiedBackgroundTurn: AgentWorkflowTranscriptFile.VerifiedSubmission?,
        completesStep: Bool,
        reason: String,
        now: Date
    ) throws -> AgentWorkflowRun {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        let currentRun = updated.runs[index]
        guard
            let currentCall = currentRun.invocations.first(where: { $0.id == invocationID }),
            currentCall.resultTurnID == expectedResultTurnID,
            currentCall.resultTranscriptPath == expectedTranscriptPath else {
            throw AgentWorkflowError("The Agent started another turn while verifying the completion request. Retry from the current turn.")
        }
        if isConversationSuperseded(for: instance, expectedTurnID: currentCall.resultTurnID, expectedPath: currentCall.resultTranscriptPath) {
            throw AgentWorkflowError("The current Agent turn does not match this workflow step. Complete or finish from the active workflow turn, or pause the workflow to review replies.")
        }
        if updated.hasUnresolvedBackgroundCompletion(for: currentCall) {
            guard
                let verifiedBackgroundTurn,
                verifiedBackgroundTurn.turn.nativeTurnID == currentCall.resultTurnID,
                verifiedBackgroundTurn.turn.transcriptPath == currentCall.resultTranscriptPath,
                verifiedBackgroundTurn.isCurrent else {
                throw AgentWorkflowError("A background reply arrived or the native transcript changed before saving the completion request. Retry from the active workflow turn, or pause the workflow to review replies.")
            }
        } else if let verifiedBackgroundTurn, !verifiedBackgroundTurn.isCurrent {
            throw AgentWorkflowError("The native transcript changed before saving the completion request. Retry from the active workflow turn, or pause the workflow to review replies.")
        }
        var execution = try AgentWorkflowExecution(validating: currentRun)
        if completesStep {
            try execution.requestStepCompletion(invocationID: invocationID, instance: instance, turnID: expectedStepTurnID, now: now)
        } else {
            try execution.requestFinish(invocationID: invocationID, instance: instance, reason: reason, now: now)
        }
        updated.runs[index] = execution.run
        try commit(updated)
        return execution.run
    }

    package func requestLoopReentry(
        runID: UUID,
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        expectedResultTurnID: String?,
        expectedTranscriptPath: String?,
        expectedStepTurnID: String?,
        verifiedBackgroundTurn: AgentWorkflowTranscriptFile.VerifiedSubmission?,
        reason: String,
        now: Date
    ) throws -> AgentWorkflowRun {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        let currentRun = updated.runs[index]
        guard
            let currentCall = currentRun.invocations.first(where: { $0.id == invocationID }),
            currentCall.resultTurnID == expectedResultTurnID,
            currentCall.resultTranscriptPath == expectedTranscriptPath else {
            throw AgentWorkflowError("The Agent started another turn while verifying the return-to-loop request. Retry from the current turn.")
        }
        if isConversationSuperseded(for: instance, expectedTurnID: currentCall.resultTurnID, expectedPath: currentCall.resultTranscriptPath) {
            throw AgentWorkflowError("The current Agent turn does not match this workflow step. Return to the loop from the active workflow turn, or pause the workflow to review replies.")
        }
        if updated.hasUnresolvedBackgroundCompletion(for: currentCall) {
            guard
                let verifiedBackgroundTurn,
                verifiedBackgroundTurn.turn.nativeTurnID == currentCall.resultTurnID,
                verifiedBackgroundTurn.turn.transcriptPath == currentCall.resultTranscriptPath,
                verifiedBackgroundTurn.isCurrent else {
                throw AgentWorkflowError("A background reply arrived or the native transcript changed before saving the return-to-loop request. Retry from the active workflow turn, or pause the workflow to review replies.")
            }
        } else if let verifiedBackgroundTurn, !verifiedBackgroundTurn.isCurrent {
            throw AgentWorkflowError("The native transcript changed before saving the return-to-loop request. Retry from the active workflow turn, or pause the workflow to review replies.")
        }
        var execution = try AgentWorkflowExecution(validating: currentRun)
        try execution.requestLoopReentry(
            invocationID: invocationID,
            instance: instance,
            turnID: expectedStepTurnID,
            reason: reason,
            now: now
        )
        updated.runs[index] = execution.run
        try commit(updated)
        return execution.run
    }

    package func changes() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            observers[id] = continuation
            continuation.yield(())
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    package func hasAskedQuestion(for instance: AgentWorkflowInstance) throws -> Bool {
        try load().runs.contains { $0.hasAskedQuestion(for: instance) }
    }

    package func turnAwaitingStop(for instance: AgentWorkflowInstance) throws -> UUID? {
        let archive = try load()
        for run in archive.runs where !run.status.isTerminal {
            for call in run.invocations where call.round == run.round && [.running, .uncertain].contains(call.status) {
                guard
                    run.instance(for: call)?.matchesBinding(instance) == true,
                    call.nativeTurnID != nil, call.hasAskedQuestion != true, call.interruptedTurnID == nil,
                    run.definition.nodes.first(where: { $0.id == call.nodeID })?.completion != .explicit
                    || call.stepTurn?.completionRequested == true,
                    let id = call.resultTurnID, let path = call.resultTranscriptPath else { continue }
                let receipt = archive.pendingReceipts?[call.id]
                guard
                    receipt?.backgroundTurn == nil, receipt?.completion(for: .init(nativeTurnID: id, transcriptPath: path)) == nil,
                    receipt?.continuations?.contains(where: { $0.isRetired != true }) != true else { continue }
                return UUID(uuidString: id)
            }
        }
        return nil
    }

    /// Call only with a complete, verified process snapshot. Failed inspection
    /// must not be passed as an empty list (which means confirmed process exit).
    @discardableResult
    package func reconcile(_ observations: [AgentWorkflowObservation]) throws -> [AgentWorkflowInstance] {
        let previous = try load()
        var updated = previous
        var paneIDs: Set<UUID> = []
        var processIDs: Set<Int32> = []
        for observation in observations {
            guard
                observation.processID > 1, !observation.processRuntimeID.isEmpty,
                !observation.pluginID.isEmpty, !observation.paneID.isEmpty,
                !observation.conversationID.isEmpty || AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: observation.pluginID),
                paneIDs.insert(observation.workspacePane.paneID).inserted,
                processIDs.insert(observation.processID).inserted else {
                throw AgentWorkflowError("Cannot register ambiguous or unverified Agent processes.")
            }
        }
        updated.instances = try observations.map { observation in
            let existing = previous.instances.first { observation.matchesProcess($0) }
            // Readiness was checked against the old join key. Reinspect instead
            // of combining a confirmed conversation with that stale result.
            if observation.conversationID.isEmpty, let existing, !existing.conversationID.isEmpty {
                throw AgentWorkflowCatalogChanged(observations: observations)
            }
            return observation.instance(hostID: hostID, id: existing?.id ?? UUID())
        }
        for index in updated.runs.indices where !updated.runs[index].status.isTerminal && updated.runs[index].status != .paused {
            var execution = try AgentWorkflowExecution(validating: updated.runs[index])
            do {
                let isCrossHost = execution.run.isCrossHost
                let effectiveInstances = isCrossHost ? updated.allInstances : updated.instances
                if let saved = resumedInputs[execution.run.id] {
                    try validateAutomaticInputs(saved.inputs, in: execution.run, instances: effectiveInstances)
                }
                try execution.refreshBindings(
                    instances: effectiveInstances,
                    scopedHostIDs: isCrossHost ? [hostID] : nil,
                    hostHomeDirectory: cachedHostHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path,
                    homeDirectoriesByHostID: cachedRemoteHomeDirectoriesByHost
                )
                for call in execution.run.invocations where call.round == execution.run.round && call.status == .running {
                    guard
                        let background = updated.pendingReceipts?[call.id]?.backgroundTurn,
                        background.nativeTurnID == call.resultTurnID, background.transcriptPath == call.resultTranscriptPath,
                        let writer = execution.run.instance(for: call),
                        writer.hostID == hostID,
                        !updated.instances.contains(where: writer.matchesBinding) else { continue }
                    execution.waitForResult(
                        invocationID: call.id, turnID: call.resultTurnID,
                        reason: "\(writer.displayName)'s original background turn lost its Agent process or conversation. Verify the previous result and continue manually; this task will not be resent automatically."
                    )
                }
            } catch let error as AgentWorkflowError { execution.pause(reason: error.localizedDescription) }
            if execution.run != updated.runs[index] {
                updated.runs[index] = execution.run
            }
        }
        if updated != previous {
            try commit(updated)
        }
        return updated.instances
    }

    /// Tracks which remote `AgentID`s were last observed for each `(hostID, roomID)`
    /// partition so reconciling Room `P` on Host B never wipes Room `Q`'s instances (#9).
    private var remoteRoomAgentIDs: [UUID: [UUID: Set<AgentID>]] = [:]
    private var cachedHostHomeDirectory: String?
    private var cachedRemoteHomeDirectoriesByHost: [UUID: String] = [:]

    package func cachedHomeDirectories() -> (local: String?, remote: [UUID: String]) {
        (cachedHostHomeDirectory, cachedRemoteHomeDirectoriesByHost)
    }

    package func recordRemoteHomeDirectory(_ homeDirectory: String?, for remoteHostID: UUID) {
        guard
            remoteHostID != hostID,
            let trimmed = homeDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty else { return }
        cachedRemoteHomeDirectoriesByHost[remoteHostID] = trimmed
    }

    /// Reconciles fresh catalog instances received from a remote Participant Host
    /// for cross-Host Room workflows without affecting local Host instances or
    /// instances belonging to other remote Hosts (or other Rooms on the same Host).
    @discardableResult
    package func reconcileRemote(
        hostID remoteHostID: UUID,
        roomID: UUID? = nil,
        instances remoteInstances: [AgentWorkflowInstance],
        scopedAgentIDs: Set<AgentID>? = nil,
        homeDirectory: String? = nil
    ) throws -> [AgentWorkflowInstance] {
        guard remoteHostID != hostID else {
            throw AgentWorkflowError("Cannot reconcile local Host instances through remote reconciliation.")
        }
        recordRemoteHomeDirectory(homeDirectory, for: remoteHostID)
        let previous = try load()
        var updated = previous
        var seenAgentIDs: Set<AgentID> = []
        var validated: [AgentWorkflowInstance] = []
        for instance in remoteInstances {
            guard instance.hostID == remoteHostID else { continue }
            guard seenAgentIDs.insert(instance.agentID).inserted else { continue }
            validated.append(instance)
        }
        var remoteMap = updated.remoteInstancesByHost ?? [:]
        if let scopedAgentIDs {
            // #1/#9: Run-scoped refresh updates only the Agents belonging to that Run without
            // disturbing other Runs or Room catalogs on the same remote Host.
            let existing = remoteMap[remoteHostID] ?? []
            let preserved = existing.filter {
                !scopedAgentIDs.contains($0.agentID) && !seenAgentIDs.contains($0.agentID)
            }
            remoteMap[remoteHostID] = preserved + validated
        } else if let roomID {
            let activeRunAgentIDs = Set(
                updated.runs
                    .filter { !$0.status.isTerminal && $0.effectiveRoomID == roomID }
                    .flatMap { $0.instances.filter { $0.hostID == remoteHostID }.map(\.agentID) }
            )
            // Keep snapshotted Agents of already-started Runs intact when a Room-wide catalog
            // refresh runs after a member moved out of `roomID` (#1/#9).
            let knownForRoom = (remoteRoomAgentIDs[remoteHostID]?[roomID] ?? [])
                .subtracting(activeRunAgentIDs)
            let existing = remoteMap[remoteHostID] ?? []
            let preservedOtherRooms = existing.filter {
                !knownForRoom.contains($0.agentID) && !seenAgentIDs.contains($0.agentID)
            }
            remoteMap[remoteHostID] = preservedOtherRooms + validated
            remoteRoomAgentIDs[remoteHostID, default: [:]][roomID] = seenAgentIDs
        } else {
            remoteMap[remoteHostID] = validated
        }
        updated.remoteInstancesByHost = remoteMap

        let affectedAgentIDs = scopedAgentIDs?.union(seenAgentIDs)
        for index in updated.runs.indices where
            updated.runs[index].effectiveRoomID != nil
            && (roomID == nil || updated.runs[index].effectiveRoomID == roomID)
            && !updated.runs[index].status.isTerminal
            && updated.runs[index].status != .paused {
            if let affectedAgentIDs {
                let runRemoteIDs = Set(updated.runs[index].instances.filter { $0.hostID == remoteHostID }.map(\.agentID))
                guard !runRemoteIDs.isDisjoint(with: affectedAgentIDs) else { continue }
            }
            var execution = try AgentWorkflowExecution(validating: updated.runs[index])
            do {
                try execution.refreshBindings(
                    instances: updated.allInstances,
                    scopedHostIDs: [remoteHostID],
                    hostHomeDirectory: cachedHostHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path,
                    homeDirectoriesByHostID: cachedRemoteHomeDirectoriesByHost
                )
            } catch let error as AgentWorkflowError {
                execution.pause(reason: error.localizedDescription)
            }
            if execution.run != updated.runs[index] {
                updated.runs[index] = execution.run
            }
        }
        if updated != previous {
            try commit(updated)
        }
        return validated
    }

    private static func hasSameDurableArchive(_ lhs: AgentWorkflowArchive, _ rhs: AgentWorkflowArchive) -> Bool {
        var normalizedLHS = lhs
        var normalizedRHS = rhs
        // `load()` unconditionally resets `instances[].readiness` to `.unavailable`
        // and `inputIssue` to `nil` on startup, so pure live-readiness transitions
        // do not alter durable on-disk state.
        for index in normalizedLHS.instances.indices {
            normalizedLHS.instances[index].readiness = .unavailable
            normalizedLHS.instances[index].inputIssue = nil
        }
        for index in normalizedRHS.instances.indices {
            normalizedRHS.instances[index].readiness = .unavailable
            normalizedRHS.instances[index].inputIssue = nil
        }
        if var remote = normalizedLHS.remoteInstancesByHost {
            for (key, var list) in remote {
                for idx in list.indices {
                    list[idx].readiness = .unavailable
                    list[idx].inputIssue = nil
                }
                remote[key] = list
            }
            normalizedLHS.remoteInstancesByHost = remote
        }
        if var remote = normalizedRHS.remoteInstancesByHost {
            for (key, var list) in remote {
                for idx in list.indices {
                    list[idx].readiness = .unavailable
                    list[idx].inputIssue = nil
                }
                remote[key] = list
            }
            normalizedRHS.remoteInstancesByHost = remote
        }
        return normalizedLHS == normalizedRHS
    }

    @discardableResult
    package func saveDefinition(
        _ definition: AgentWorkflowDefinition,
        expectedRevision: Int?,
        clearWorkingDirectory: Bool? = nil
    ) throws -> AgentWorkflowDefinition {
        guard !AgentWorkflowScenario.isBuiltInDefinitionID(definition.id), definition.isBuiltIn != true else {
            throw AgentWorkflowError("Built-in workflow configurations are read-only. Duplicate this workflow to customize it.")
        }
        var updated = try load()
        guard definition.hostID == hostID else { throw AgentWorkflowError("This workflow belongs to a different Host.") }
        let (normalizedDefinition, clearedByBlank) = definition.normalizingWorkingDirectoryForSave()
        let effectiveClear = clearWorkingDirectory == true || clearedByBlank
        guard !(clearWorkingDirectory == true && normalizedDefinition.workingDirectory != nil) else {
            throw AgentWorkflowError("Cannot both set and clear a workflow target working folder.")
        }
        try validateAttachments(normalizedDefinition.attachmentIDs, in: updated)
        let previousAttachments = updated.definitions.first { $0.id == normalizedDefinition.id }?.attachmentIDs ?? []
        var saved = normalizedDefinition
        saved.legacyRoomID = nil
        let referenceInstances = updated.instances
        saved.rememberTargets(from: referenceInstances)
        saved.migrateToRoles(from: updated.instancesForNames)
        if let index = updated.definitions.firstIndex(where: { $0.id == normalizedDefinition.id }) {
            guard expectedRevision == updated.definitions[index].revision else {
                throw AgentWorkflowError("Another Viewer changed this workflow. Reload before saving.")
            }
            // Preserve an existing target directory when an older client omits the field
            // rather than explicitly requesting a clear (D1).
            if saved.workingDirectory == nil, !effectiveClear {
                saved.workingDirectory = updated.definitions[index].workingDirectory
            }
            saved.revision = updated.definitions[index].revision + 1
            try AgentWorkflowWire.validate(saved)
            updated.definitions[index] = saved
        } else {
            guard expectedRevision == nil else { throw AgentWorkflowError("The workflow was deleted. Reload before saving.") }
            saved.revision = 1
            try AgentWorkflowWire.validate(saved)
            updated.definitions.append(saved)
        }
        try commit(updated)
        cleanUnreferencedAttachments(previousAttachments.subtracting(saved.attachmentIDs))
        return saved
    }

    package func deleteDefinition(id: UUID, expectedRevision: Int) throws {
        guard !AgentWorkflowScenario.isBuiltInDefinitionID(id) else {
            throw AgentWorkflowError("Built-in workflow configurations cannot be deleted.")
        }
        var updated = try load()
        guard
            let index = updated.definitions.firstIndex(where: { $0.id == id }),
            updated.definitions[index].revision == expectedRevision else {
            throw AgentWorkflowError("The workflow changed. Reload before deleting.")
        }
        let removed = updated.definitions.remove(at: index)
        try commit(updated)
        cleanUnreferencedAttachments(removed.attachmentIDs)
    }

    package static func normalizedAttachmentIDs(_ ids: [UUID]?) -> [UUID]? {
        guard let ids, !ids.isEmpty else { return nil }
        var result: [UUID] = []
        for id in ids where !result.contains(id) {
            result.append(id)
        }
        return result
    }

    package static func applyingAdditionalAttachments(
        _ additional: [UUID]?,
        to definition: inout AgentWorkflowDefinition
    ) {
        guard let additional = normalizedAttachmentIDs(additional) else { return }
        var merged = definition.initialInput.attachmentIDs
        for id in additional where !merged.contains(id) {
            merged.append(id)
        }
        definition.initialInput.attachmentIDs = merged
    }

    package static func normalizedDirectoryFingerprint(_ value: String?) throws -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !trimmed.isEmpty,
            trimmed.utf8.count <= 128,
            !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentWorkflowError("Invalid folder confirmation fingerprint.")
        }
        return trimmed
    }

    @discardableResult
    package func start(
        definitionID: UUID, expectedRevision: Int, requestID: UUID, now: Date, authorizationExpiresAt: Date,
        initialInput: AgentWorkflowInput? = nil, roleBindings: [UUID: AgentWorkflowTarget]? = nil,
        roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]? = nil,
        expectedInstances: [UUID: AgentWorkflowInstance]? = nil,
        autoCreateCapabilities: [UUID: AgentWorkflowCapabilities] = [:],
        retain: Bool = false, notifyOnAgentCompletion: Bool? = nil, additionalAttachmentIDs: [UUID]? = nil,
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:],
        livePaneDirectories: [AgentWorkflowLivePaneSnapshot.PaneKey: String]? = nil,
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:],
        allowDirectoryMismatch: Bool? = nil,
        confirmedDirectoryFingerprint: String? = nil,
        forbiddenAutoCreateDirectory: String? = nil,
        presetOptions: AgentWorkflowPresetOptions? = nil,
        startRoomID: UUID? = nil,
        startRoomName: String? = nil
    ) throws -> AgentWorkflowRun {
        var updated = try load()
        if let localHome = hostHomeDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !localHome.isEmpty {
            cachedHostHomeDirectory = localHome
        }
        for (remoteID, home) in homeDirectoriesByHostID {
            recordRemoteHomeDirectory(home, for: remoteID)
        }
        let normalizedAdditional = Self.normalizedAttachmentIDs(additionalAttachmentIDs)
        let normalizedLaunchSpecs = roleLaunchSpecs?.isEmpty == true ? nil : roleLaunchSpecs
        let normalizedFingerprint = try Self.normalizedDirectoryFingerprint(confirmedDirectoryFingerprint)
        if
            let existing = try updated.existingStart(
                requestID, definitionID: definitionID, revision: expectedRevision,
                initialInput: initialInput, roleBindings: roleBindings, roleLaunchSpecs: normalizedLaunchSpecs,
                expectedInstances: expectedInstances,
                notifyOnAgentCompletion: notifyOnAgentCompletion,
                additionalAttachmentIDs: normalizedAdditional,
                allowDirectoryMismatch: allowDirectoryMismatch,
                confirmedDirectoryFingerprint: normalizedFingerprint,
                presetOptions: presetOptions,
                startRoomID: startRoomID
            ) {
            return existing
        }
        var (definition, normalizedPresetOptions, normalizedStartRoomID) = try updated.resolvedStartDefinition(
            id: definitionID,
            expectedRevision: expectedRevision,
            presetOptions: presetOptions,
            startRoomID: startRoomID
        )
        if let normalizedPresetOptions, !normalizedPresetOptions.isEmpty {
            if updated.startPresetOptions == nil {
                updated.startPresetOptions = [:]
            }
            updated.startPresetOptions?[requestID] = normalizedPresetOptions
        }
        if updated.startRoomIDs == nil {
            updated.startRoomIDs = [:]
        }
        updated.startRoomIDs?[requestID] = normalizedStartRoomID
        if let initialInput {
            guard normalizedAdditional == nil else {
                throw AgentWorkflowError("Pass either an explicit initial input or additional attachments, not both.")
            }
            definition.initialInput = initialInput
        } else if let normalizedAdditional {
            Self.applyingAdditionalAttachments(normalizedAdditional, to: &definition)
            if updated.startAppendedAttachmentIDs == nil {
                updated.startAppendedAttachmentIDs = [:]
            }
            updated.startAppendedAttachmentIDs?[requestID] = normalizedAdditional
        }
        if let notifyOnAgentCompletion {
            definition.notifyOnAgentCompletion = notifyOnAgentCompletion
        }
        definition = try definition.applyingRoleOverrides(
            bindings: roleBindings,
            launchSpecs: normalizedLaunchSpecs,
            allowsCrossHost: true
        )
        if let normalizedLaunchSpecs {
            if updated.startLaunchSpecs == nil {
                updated.startLaunchSpecs = [:]
            }
            updated.startLaunchSpecs?[requestID] = normalizedLaunchSpecs
        }
        try definition.validate(allowsCrossHost: true)
        guard try JSONEncoder().encode(definition).count <= AgentWorkflowWire.maximumDefinitionBytes else {
            throw AgentWorkflowError("The workflow configuration is too large.")
        }
        try validateAttachments(definition.attachmentIDs, in: updated)
        let catalogInstances = definition.hasCrossHostBindings ? updated.allInstances : updated.instances
        definition = definition.resolvingAgents(in: catalogInstances)
        let instanceIDs = definition.agentInstanceIDs
        let boundRoleIDs = Set(instanceIDs.filter { definition.agentLaunchSpecs?[$0] == nil })
        let conflicts = updated.runs.compactMap { run -> AgentWorkflowStartRejection.Conflict? in
            guard !run.status.isTerminal else { return nil }
            let conflictingIDs = Set(boundRoleIDs.compactMap { definition.instance(for: $0, in: run.instances)?.id })
            let agents = run.instances.filter { conflictingIDs.contains($0.id) }
            guard !agents.isEmpty else { return nil }
            return .init(run: .init(run, includingAgents: false, includingInitialTask: false), agentNames: agents.map(\.displayName))
        }
        guard conflicts.isEmpty else {
            throw AgentWorkflowStartRejection("These Agents already belong to an unfinished workflow.", conflicts: conflicts)
        }
        var instances = definition.agents.compactMap { participant in
            boundRoleIDs.contains(participant.id) ? definition.instance(for: participant.id, in: catalogInstances) : nil
        }
        var instancesForDirectoryCheck = catalogInstances
        if let livePaneDirectories {
            for index in instances.indices where instances[index].hostID == hostID {
                let key = AgentWorkflowLivePaneSnapshot.PaneKey(instances[index])
                guard let liveDirectory = livePaneDirectories[key] else {
                    throw AgentWorkflowStartRejection("The Agent pane changed before starting. Refresh Agents and try again.")
                }
                if instances[index].workingDirectory != liveDirectory {
                    instances[index].workingDirectory = liveDirectory
                    if let updatedIndex = instancesForDirectoryCheck.firstIndex(where: { $0.id == instances[index].id }) {
                        instancesForDirectoryCheck[updatedIndex].workingDirectory = liveDirectory
                    }
                }
            }
        }
        if let expectedInstances {
            guard
                Set(expectedInstances.keys) == boundRoleIDs,
                expectedInstances.allSatisfy({ role, expected in
                    guard let live = definition.instance(for: role, in: instances) else { return false }
                    return expected.agentID == live.agentID && expected.matchesBinding(live) && expected.workingDirectory == live.workingDirectory
                }) else {
                throw AgentWorkflowStartRejection("The Agent process, conversation or project changed before submission. Nothing was sent.")
            }
            if updated.startSelections == nil {
                updated.startSelections = [:]
            }
            updated.startSelections?[requestID] = expectedInstances
        }
        let directoryCheck = AgentWorkflowDirectoryCheck.evaluate(
            definition: definition,
            instances: instancesForDirectoryCheck,
            sessionDirectories: sessionDirectories,
            homeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        var pinnedAutoCreateDirectories: [UUID: String] = [:]
        var pinnedForkSources: [UUID: AgentWorkflowPinnedForkSource] = [:]
        for role in definition.agents where instanceIDs.contains(role.id) && definition.agentLaunchSpecs?[role.id] != nil {
            let spec = definition.agentLaunchSpecs?[role.id]
            let specHostID = spec?.hostID ?? hostID
            if let spec, spec.effectiveMode == .fork, case let .agent(target) = spec.forkSource {
                guard target.hostID == specHostID else {
                    throw AgentWorkflowStartRejection("\(role.name): Fork source Agent must belong to the same Host as this auto-created role.")
                }
                guard
                    let liveSource = instancesForDirectoryCheck.first(where: {
                        $0.agentID == target.agentID && $0.pluginID == spec.pluginID
                    }) else {
                    throw AgentWorkflowStartRejection("\(role.name): The selected Fork source Agent is no longer available. Refresh Agents and try again.")
                }
                guard
                    liveSource.processID > 1,
                    !liveSource.processRuntimeID.isEmpty,
                    AgentForkSource.isValidSessionID(liveSource.conversationID, pluginID: liveSource.pluginID) else {
                    throw AgentWorkflowStartRejection("\(role.name): Fork source '\(liveSource.displayName)' does not have a verified native conversation yet.")
                }
                pinnedForkSources[role.id] = AgentWorkflowPinnedForkSource(liveSource)
            }
            let roleHome = homeDirectoriesByHostID[specHostID] ?? (specHostID == hostID ? hostHomeDirectory : nil)
            guard
                let rawDir = definition.resolvedWorkingDirectory(for: role.id, in: instancesForDirectoryCheck, sessionDirectories: sessionDirectories),
                case let normalized = AgentWorkflowDirectoryPath.normalize(rawDir, homeDirectory: roleHome),
                !normalized.isEmpty else {
                throw AgentWorkflowStartRejection("\(role.name): Could not determine the starting working folder for this auto-created role. Verify the target folder and try again.")
            }
            if
                specHostID == hostID,
                let forbiddenAutoCreateDirectory,
                OrbieDirectoryGuard.isOrbieRoleDirectory(
                    normalized,
                    orbieDirectory: forbiddenAutoCreateDirectory,
                    homeDirectory: hostHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
                ) {
                throw AgentWorkflowStartRejection("\(role.name): \(OrbieDirectoryGuard.rejectionMessage)")
            }
            pinnedAutoCreateDirectories[role.id] = normalized
        }
        let execution = try AgentWorkflowExecution(
            definition: definition,
            instances: instances,
            id: requestID,
            now: now,
            authorizationExpiresAt: authorizationExpiresAt,
            roomID: normalizedStartRoomID,
            roomName: startRoomName,
            pinnedAutoCreateDirectories: pinnedAutoCreateDirectories.isEmpty ? nil : pinnedAutoCreateDirectories,
            pinnedForkSources: pinnedForkSources.isEmpty ? nil : pinnedForkSources,
            presetOptions: normalizedPresetOptions
        )
        // Check Agent support after readiness so a missing capability is not
        // misreported as an unsupported image. No run has been committed yet.
        try validateStartAttachments(definition, instances: instances, autoCreateCapabilities: autoCreateCapabilities)
        // D2: Hard-enforce same working directory per owning Host (and matching explicit target
        // directory) across ALL workflow scenarios with NO confirmation/flag bypass.
        if directoryCheck.requiresUnresolvedDirectoryVerification, directoryCheck.hasUnresolvedRoles {
            let unresolvedNames = directoryCheck.roles
                .filter { $0.source == .unresolved }
                .map(\.roleName)
                .joined(separator: ", ")
            let suffix = unresolvedNames.isEmpty ? "" : " (\(unresolvedNames))"
            throw AgentWorkflowStartRejection(
                "Could not verify the working folder for all participating Agents\(suffix). Refresh Agents or verify their panes before starting.",
                directoryMismatch: directoryCheck.boundedForWire()
            )
        }
        if directoryCheck.deviatesFromTargetDirectory || directoryCheck.hasCrossRoleMismatch {
            let bounded = directoryCheck.boundedForWire()
            throw AgentWorkflowStartRejection(bounded.rejectionMessage(), directoryMismatch: bounded)
        }
        if let normalizedFingerprint, normalizedFingerprint != directoryCheck.fingerprint {
            throw AgentWorkflowStartRejection(
                "Role working folders changed before starting. Review the updated folders and try again.",
                directoryMismatch: directoryCheck.boundedForWire()
            )
        }
        if allowDirectoryMismatch == true {
            if updated.startAllowDirectoryMismatch == nil {
                updated.startAllowDirectoryMismatch = [:]
            }
            updated.startAllowDirectoryMismatch?[requestID] = true
        }
        if let normalizedFingerprint {
            if updated.startConfirmedDirectoryFingerprints == nil {
                updated.startConfirmedDirectoryFingerprints = [:]
            }
            updated.startConfirmedDirectoryFingerprints?[requestID] = normalizedFingerprint
        }
        let localClaimAgentIDs = Set(instances.filter { $0.hostID == hostID }.map(\.agentID))
        let claimID = UUID()
        guard inputGate?.tryClaimLocalWorkflowAgents(localClaimAgentIDs, claimID: claimID) ?? true else {
            throw AgentWorkflowStartRejection("One or more local Agents are currently reserved by an active cross-Host Room workflow.")
        }
        defer { inputGate?.releaseLocalWorkflowClaim(claimID: claimID) }

        updated.runs.append(execution.run)
        // #8a/#8b: Clear any stale rollback release queued by an earlier failed start attempt
        // for the exact same `requestID` so later release drains cannot cancel this active Run.
        if var pending = updated.pendingRemoteReleases, pending.removeValue(forKey: requestID) != nil {
            updated.pendingRemoteReleases = pending.isEmpty ? nil : pending
        }
        if retain {
            updated.retainedRunIDs = (updated.retainedRunIDs ?? []) + [requestID]
        }
        try commit(updated)
        return execution.run
    }

    @discardableResult
    package func bindProvisionedRole(
        runID: UUID,
        roleID: UUID,
        instance: AgentWorkflowInstance,
        launchedModelSelection: AgentModelSelection? = nil
    ) throws -> AgentWorkflowRun {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        let reservedByOther = updated.runs.contains { other in
            other.id != runID && !other.status.isTerminal && other.instances.contains { $0.agentID == instance.agentID }
        }
        guard !reservedByOther else {
            throw AgentWorkflowError("\(instance.displayName) is already reserved by another unfinished workflow.")
        }
        let claimID = UUID()
        if instance.hostID == hostID {
            guard inputGate?.tryClaimLocalWorkflowAgents([instance.agentID], claimID: claimID) ?? true else {
                throw AgentWorkflowError("\(instance.displayName) is currently reserved by an active cross-Host Room workflow.")
            }
        }
        defer {
            if instance.hostID == hostID {
                inputGate?.releaseLocalWorkflowClaim(claimID: claimID)
            }
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        try execution.bindProvisionedRole(roleID: roleID, instance: instance, launchedModelSelection: launchedModelSelection)
        updated.runs[index] = execution.run
        try commit(updated)
        return execution.run
    }

    /// Binds a provisioned role only if the run still exists, is running, and owns `expectedCreationID`.
    /// Returns `nil` when the run was deleted, ended, paused, or superseded while provisioning.
    @discardableResult
    package func bindProvisionedRoleIfRunning(
        runID: UUID,
        roleID: UUID,
        expectedCreationID: UUID,
        instance: AgentWorkflowInstance,
        launchedModelSelection: AgentModelSelection? = nil
    ) throws -> AgentWorkflowRun? {
        var updated = try load()
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            updated.runs[index].status == .running,
            updated.runs[index].provisionedRoles?[roleID]?.creationID == expectedCreationID else {
            return nil
        }
        let reservedByOther = updated.runs.contains { other in
            other.id != runID && !other.status.isTerminal && other.instances.contains { $0.agentID == instance.agentID }
        }
        guard !reservedByOther else {
            throw AgentWorkflowError("\(instance.displayName) is already reserved by another unfinished workflow.")
        }
        let claimID = UUID()
        if instance.hostID == hostID {
            guard inputGate?.tryClaimLocalWorkflowAgents([instance.agentID], claimID: claimID) ?? true else {
                throw AgentWorkflowError("\(instance.displayName) is currently reserved by an active cross-Host Room workflow.")
            }
        }
        defer {
            if instance.hostID == hostID {
                inputGate?.releaseLocalWorkflowClaim(claimID: claimID)
            }
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        try execution.bindProvisionedRole(roleID: roleID, instance: instance, launchedModelSelection: launchedModelSelection)
        updated.runs[index] = execution.run
        try commit(updated)
        return execution.run
    }

    /// Persists pane metadata for an in-flight provisioning record.
    /// - When the run is still non-terminal, saves pane metadata on `run.provisionedRoles[roleID]`
    ///   and returns `true`.
    /// - When the run already ended or was deleted concurrently while the pane was launching (D2),
    ///   records the newly created pane onto any matching `pendingAutoRecycles` queue entry (and
    ///   the terminal run if still present) so auto-recycle can still close it safely, then returns
    ///   `false` so provisioning stops waiting for readiness.
    @discardableResult
    package func recordProvisionedRolePaneIfActive(
        runID: UUID,
        roleID: UUID,
        expectedCreationID: UUID,
        paneID: String,
        serverID: String,
        workingDirectory: String?
    ) throws -> Bool {
        var updated = try load()
        var mutatedPendingRecycle = false
        if var queue = updated.pendingAutoRecycles {
            for idx in queue.indices where
                queue[idx].runID == runID
                && queue[idx].roleID == roleID
                && queue[idx].creationID == expectedCreationID {
                queue[idx].paneID = paneID
                queue[idx].serverID = serverID
                mutatedPendingRecycle = true
            }
            if mutatedPendingRecycle {
                updated.pendingAutoRecycles = queue
            }
        }
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            updated.runs[index].provisionedRoles?[roleID]?.creationID == expectedCreationID else {
            if mutatedPendingRecycle {
                try commit(updated)
            }
            return false
        }
        let isTerminal = updated.runs[index].status.isTerminal
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        try execution.recordProvisionedRolePane(
            roleID: roleID,
            paneID: paneID,
            serverID: serverID,
            workingDirectory: workingDirectory
        )
        updated.runs[index] = execution.run
        try commit(updated)
        return !isTerminal
    }

    package func recordObservedProvisionedProcessIfLaunching(
        runID: UUID,
        roleID: UUID,
        expectedCreationID: UUID,
        processRuntimeID: String
    ) throws {
        guard !processRuntimeID.isEmpty else { return }
        var updated = try load()
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            !updated.runs[index].status.isTerminal,
            updated.runs[index].provisionedRoles?[roleID]?.creationID == expectedCreationID,
            updated.runs[index].provisionedRoles?[roleID]?.observedProcessRuntimeID == nil else {
            return
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        execution.recordObservedProvisionedProcess(roleID: roleID, processRuntimeID: processRuntimeID)
        updated.runs[index] = execution.run
        try commit(updated)
    }

    package func markProvisionedRoleProcessChanged(
        runID: UUID,
        roleID: UUID,
        expectedCreationID: UUID
    ) throws {
        var updated = try load()
        var changed = false
        let reason = "Kept open because the Agent process changed during startup."
        if var queue = updated.pendingAutoRecycles {
            let before = queue.count
            queue.removeAll { $0.runID == runID && $0.roleID == roleID && $0.creationID == expectedCreationID }
            if queue.count != before {
                updated.pendingAutoRecycles = queue.isEmpty ? nil : queue
                changed = true
            }
        }
        if
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            updated.runs[index].provisionedRoles?[roleID]?.creationID == expectedCreationID,
            updated.runs[index].provisionedRoles?[roleID]?.recycleStatus == nil {
            var execution = try AgentWorkflowExecution(validating: updated.runs[index])
            execution.recordRecycleOutcome(roleID: roleID, status: .skipped, detail: reason)
            updated.runs[index] = execution.run
            changed = true
        }
        if changed {
            try commit(updated)
        }
    }

    package func recordForkRecoverySession(
        runID: UUID,
        roleID: UUID,
        expectedCreationID: UUID,
        session: AgentWorkflowForkRecoverySession
    ) throws {
        var updated = try load()
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            !updated.runs[index].status.isTerminal,
            updated.runs[index].provisionedRoles?[roleID]?.creationID == expectedCreationID else {
            return
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        try execution.recordForkRecoverySession(roleID: roleID, session: session)
        updated.runs[index] = execution.run
        try commit(updated)
    }

    package enum ProvisionedForkGuard: Sendable, Equatable {
        case recoverySession(AgentWorkflowForkRecoverySession)
        case copyBlocked(String)
    }

    /// Atomically persists an anti-duplicate Fork guard (`forkRecoverySession` or
    /// `forkCopyBlockedReason`) AND pauses the Run when still active at `expectedControlRevision`
    /// in a single ledger commit so a transient persistence failure never produces a paused
    /// Run missing its anti-duplicate Fork evidence (R7).
    @discardableResult
    package func pauseWithForkGuard(
        runID: UUID,
        roleID: UUID,
        expectedCreationID: UUID,
        expectedControlRevision: Int,
        guard forkGuard: ProvisionedForkGuard,
        pauseReason: String
    ) throws -> Bool {
        var updated = try load()
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            !updated.runs[index].status.isTerminal,
            updated.runs[index].provisionedRoles?[roleID]?.creationID == expectedCreationID else {
            return false
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        switch forkGuard {
        case let .recoverySession(session):
            try execution.recordForkRecoverySession(roleID: roleID, session: session)
        case let .copyBlocked(reason):
            try execution.recordForkCopyBlocked(roleID: roleID, reason: reason)
        }
        if updated.runs[index].status == .running, (updated.runs[index].controlRevision ?? 0) == expectedControlRevision {
            execution.pause(reason: pauseReason)
        }
        updated.runs[index] = execution.run
        try commit(updated)
        return true
    }

    /// Atomically verifies the Run is still `.running` at `expectedControlRevision` with
    /// unexpired authorization and a matching `.launching` record before persisting the
    /// write-ahead anti-duplicate Fork guard (R5/R7).
    package func recordForkCopyStartingIfActive(
        runID: UUID,
        roleID: UUID,
        expectedCreationID: UUID,
        expectedControlRevision: Int,
        now: Date = Date(),
        reason: String
    ) throws {
        var updated = try load()
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            updated.runs[index].status == .running,
            (updated.runs[index].controlRevision ?? 0) == expectedControlRevision,
            updated.runs[index].authorizationExpiresAt > now,
            let record = updated.runs[index].provisionedRoles?[roleID],
            record.creationID == expectedCreationID,
            record.status == .launching else {
            throw AgentWorkflowError("The workflow is no longer authorized to start native Fork.")
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        try execution.recordForkCopyBlocked(roleID: roleID, reason: reason)
        updated.runs[index] = execution.run
        try commit(updated)
    }

    package func recordForkCopyBlocked(
        runID: UUID,
        roleID: UUID,
        expectedCreationID: UUID,
        reason: String
    ) throws {
        var updated = try load()
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            !updated.runs[index].status.isTerminal,
            updated.runs[index].provisionedRoles?[roleID]?.creationID == expectedCreationID else {
            return
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        try execution.recordForkCopyBlocked(roleID: roleID, reason: reason)
        updated.runs[index] = execution.run
        try commit(updated)
    }

    package func clearForkCopyBlocked(
        runID: UUID,
        roleID: UUID,
        expectedCreationID: UUID
    ) throws {
        var updated = try load()
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            !updated.runs[index].status.isTerminal,
            updated.runs[index].provisionedRoles?[roleID]?.creationID == expectedCreationID else {
            return
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        execution.clearForkCopyBlocked(roleID: roleID)
        updated.runs[index] = execution.run
        try commit(updated)
    }

    /// Durably latches human takeover for any local auto-recyclable provisioned pane matching
    /// `paneID` (and optional `serverID`) across both active runs and pending recycle tasks (D3/#5).
    package func markProvisionedPaneHumanTakenOver(paneID: String, serverID: String? = nil) throws {
        var updated = try load()
        var changed = false
        for runIdx in updated.runs.indices {
            guard var roles = updated.runs[runIdx].provisionedRoles else { continue }
            var runChanged = false
            for (roleID, var record) in roles
                where (record.hostID ?? updated.hostID) == updated.hostID
                && record.autoRecycle == true
                && record.humanTakenOver != true {
                let matchesPane = record.paneID == paneID && (serverID == nil || record.serverID == nil || record.serverID == serverID)
                if matchesPane {
                    record.humanTakenOver = true
                    roles[roleID] = record
                    runChanged = true
                }
            }
            if runChanged {
                updated.runs[runIdx].provisionedRoles = roles
                updated.runs[runIdx].revision += 1
                changed = true
            }
        }
        if var queue = updated.pendingAutoRecycles {
            for idx in queue.indices where queue[idx].hostID == updated.hostID && queue[idx].humanTakenOver != true {
                let matchesPane = queue[idx].paneID == paneID && (serverID == nil || queue[idx].serverID == nil || queue[idx].serverID == serverID)
                if matchesPane {
                    queue[idx].humanTakenOver = true
                    changed = true
                }
            }
            if changed {
                updated.pendingAutoRecycles = queue
            }
        }
        if changed {
            try commit(updated)
        }
    }

    package func pendingAutoRecycles() throws -> [AgentWorkflowPendingRecycle] {
        try load().pendingAutoRecycles ?? []
    }

    package func resolvePendingAutoRecycle(
        runID: UUID,
        roleID: UUID,
        creationID: UUID,
        status: AgentWorkflowProvisionedRole.RecycleStatus,
        detail: String?,
        removeFromQueue: Bool
    ) throws {
        var updated = try load()
        var changed = false
        if var queue = updated.pendingAutoRecycles {
            if removeFromQueue {
                let before = queue.count
                queue.removeAll { $0.runID == runID && $0.roleID == roleID && $0.creationID == creationID }
                if queue.count != before {
                    updated.pendingAutoRecycles = queue.isEmpty ? nil : queue
                    changed = true
                }
            } else if let idx = queue.firstIndex(where: { $0.runID == runID && $0.roleID == roleID && $0.creationID == creationID }) {
                queue[idx].retryCount = (queue[idx].retryCount ?? 0) + 1
                updated.pendingAutoRecycles = queue
                changed = true
            }
        }
        if
            let runIdx = updated.runs.firstIndex(where: { $0.id == runID }),
            let existingRecord = updated.runs[runIdx].provisionedRoles?[roleID],
            existingRecord.creationID == creationID {
            let isAlreadyTerminal = existingRecord.recycleStatus == .recycled || existingRecord.recycleStatus == .skipped
            if !isAlreadyTerminal {
                var execution = try AgentWorkflowExecution(validating: updated.runs[runIdx])
                execution.recordRecycleOutcome(roleID: roleID, status: status, detail: detail)
                updated.runs[runIdx] = execution.run
                changed = true
            }
        }
        if changed {
            try commit(updated)
        }
    }

    /// Pauses a run only if it still exists, is currently running, and still matches
    /// `expectedControlRevision` (treating an unset initial `controlRevision` as `0`).
    /// Safely ignores deleted, terminal, already-paused, or superseded runs.
    @discardableResult
    package func pauseIfRunning(
        runID: UUID,
        expectedControlRevision: Int,
        requiringPendingInvocationID: UUID? = nil,
        reason: String
    ) throws -> Bool {
        var updated = try load()
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            updated.runs[index].status == .running,
            (updated.runs[index].controlRevision ?? 0) == expectedControlRevision,
            requiringPendingInvocationID.map({ id in
                guard
                    let invocation = updated.runs[index].invocations.first(where: { $0.id == id }),
                    invocation.status == .pending else {
                    return false
                }
                if
                    let bound = updated.runs[index].instance(for: invocation),
                    updated.runs[index].instances.first(where: { $0.agentID == bound.agentID })?.readiness == .busy {
                    return false
                }
                return true
            }) ?? true else {
            return false
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        execution.pause(reason: reason)
        updated.runs[index] = execution.run
        try commit(updated)
        return true
    }

    @discardableResult
    package func update(
        runID: UUID,
        expectedRevision: Int? = nil,
        busyAutoRecycleRoleIDs: Set<UUID> = [],
        readyAutoRecycleRoleIDs: Set<UUID> = [],
        _ transition: @Sendable (inout AgentWorkflowExecution) throws -> Void
    ) throws -> AgentWorkflowRun {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        guard expectedRevision == nil || expectedRevision == updated.runs[index].revision else {
            throw AgentWorkflowError("The workflow run changed. Reload before applying this action.")
        }
        let previousStatus = updated.runs[index].status
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        try transition(&execution)
        let knownAttachments = Set((updated.attachments ?? []).map(\.id))
        guard execution.run.attachmentIDs.isSubset(of: knownAttachments) else {
            throw AgentWorkflowError("The workflow result references an attachment that was not imported.")
        }
        updated.runs[index] = execution.run
        try commit(
            updated,
            busyAutoRecycleRoleIDs: busyAutoRecycleRoleIDs,
            readyAutoRecycleRoleIDs: readyAutoRecycleRoleIDs
        )
        let committed = archive?.runs.first(where: { $0.id == runID }) ?? execution.run
        if previousStatus != .completed, committed.status == .completed {
            onCompleted(committed)
        }
        return committed
    }

    package func authorizeWrite(_ invocation: AgentWorkflowInvocation, numberOfWrites: Int = 1) throws -> AgentWorkflowWriteAuthorization {
        let archive = try load()
        guard
            let run = archive.runs.first(where: { $0.id == invocation.delivery.runID }),
            run.status == .running, run.authorizationExpiresAt > Date(),
            archive.pendingFailure(in: run) == nil,
            let stored = run.invocations.first(where: { $0.id == invocation.id && $0.status == .writing }),
            stored.delivery == invocation.delivery,
            writeAuthorizations[invocation.id] == nil,
            (1...(AgentWorkflowWire.maximumAttachments + 1)).contains(numberOfWrites) else {
            throw AgentWorkflowError("The workflow is no longer authorized to submit this input.")
        }
        if
            let saved = resumedInputs[run.id], stored.round == saved.round,
            let input = saved.inputs[stored.nodeID], let failedTurn = input.failedTurn,
            let latest = latestConversationTurn(for: input.instance), latest != failedTurn {
            let isPriorTurn = run.invocations.contains { prior in
                prior.id != stored.id && run.instance(for: prior)?.conversationID == input.instance.conversationID
                    && ((prior.nativeTurnID == latest.nativeTurnID && prior.nativeTranscriptPath == latest.transcriptPath)
                        || (prior.resultTurnID == latest.nativeTurnID && prior.resultTranscriptPath == latest.transcriptPath))
            }
            if !isPriorTurn || latest.transcriptPath != failedTurn.transcriptPath {
                throw AgentWorkflowAutomaticRetrySuppressedError(
                    reason: "Automatic retry stopped because a newer turn started in \(input.instance.displayName)'s conversation. Continue manually after checking the Agent."
                )
            }
        }
        let request = run.approvalRequest(for: stored.nodeID)
        var validateBeforeSubmit: (@Sendable () async throws -> Void)?
        if run.definition.requiresApproval(stored.nodeID) {
            guard let request, let live = archive.instances.first(where: { request.approval?.matches($0) == true }), numberOfWrites == 1 else {
                throw AgentWorkflowError("The approved target is no longer available.")
            }
            try run.validateApprovedAction(stored, instance: live, now: Date())
            validateBeforeSubmit = { try await run.verifyCandidate(for: request) }
        } else {
            let execution = try AgentWorkflowExecution(validating: run)
            try execution.validateCurrentPublisherDirectory(for: stored)
            if execution.hasPublisherDirectoryDependency(for: stored.nodeID) {
                let runID = run.id
                let invocationID = stored.id
                validateBeforeSubmit = { [self] in
                    try await self.verifyPublisherDirectoryBeforeSubmit(runID: runID, invocationID: invocationID)
                }
            }
        }
        let authorization = AgentWorkflowWriteAuthorization(
            expiresAt: run.authorizationExpiresAt, numberOfWrites: numberOfWrites,
            approval: request?.approval, validateBeforeSubmit: validateBeforeSubmit
        )
        writeAuthorizations[invocation.id] = authorization
        return authorization
    }

    private func verifyPublisherDirectoryBeforeSubmit(runID: UUID, invocationID: UUID) throws {
        let archive = try load()
        guard
            let run = archive.runs.first(where: { $0.id == runID }),
            run.status == .running,
            let stored = run.invocations.first(where: { $0.id == invocationID && $0.status == .writing }) else {
            throw AgentWorkflowError("The workflow is no longer authorized to submit this input.")
        }
        try AgentWorkflowExecution(validating: run).validateCurrentPublisherDirectory(for: stored)
    }

    package func modelSelection(for invocation: AgentWorkflowInvocation) throws -> AgentModelSelection? {
        guard
            let run = try load().runs.first(where: { $0.id == invocation.delivery.runID }),
            let stored = run.invocations.first(where: { $0.id == invocation.id }), stored.delivery == invocation.delivery,
            let node = run.definition.nodes.first(where: { $0.id == stored.nodeID }) else {
            throw AgentWorkflowError("The workflow step no longer exists.")
        }
        guard let requested = node.modelSelection else { return nil }
        // Skip the redundant runtime /model switch only when this is the very first
        // delivery to the exact freshly auto-created Agent process (matching both pane
        // and processRuntimeID, still without an established conversation) confirmed to
        // have launched with the exact requested model and effort.
        if
            let roleID = node.agentInstanceID,
            let provisioned = run.provisionedRoles?[roleID],
            provisioned.status == .bound,
            provisioned.launchedModelSelection == requested,
            let boundAgentID = provisioned.boundAgentID,
            let boundProcessRuntimeID = provisioned.boundProcessRuntimeID,
            !boundProcessRuntimeID.isEmpty,
            let target = run.instance(for: stored),
            target.agentID == boundAgentID,
            target.processRuntimeID == boundProcessRuntimeID,
            target.conversationID.isEmpty {
            let hasPriorDelivery = run.invocations.contains { other in
                other.id != stored.id
                    && run.instance(for: other)?.agentID == boundAgentID
                    && other.status != .pending
            }
            if !hasPriorDelivery {
                return nil
            }
        }
        return requested
    }

    package func authorizeContinuation(_ invocation: AgentWorkflowInvocation, instance: AgentWorkflowInstance) throws -> AgentWorkflowWriteAuthorization? {
        let archive = try load()
        guard let currentRun = archive.runs.first(where: { $0.id == invocation.delivery.runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        if
            let current = currentRun.invocations.first(where: { $0.id == invocation.id }),
            let turnID = invocation.stepTurn?.id, current.continuationTurnID == turnID {
            return nil
        }
        guard archive.instances.contains(where: { $0.matchesBinding(instance) && $0.readiness == .ready }) else {
            throw AgentWorkflowError("The Agent is no longer ready for a continuation.")
        }
        guard let turn = invocation.stepTurn, continuationAuthorizations[invocation.id] == nil else {
            throw AgentWorkflowError("This step already has a continuation in flight.")
        }
        if let failure = archive.pendingFailure(in: currentRun) {
            throw AgentWorkflowError(failure.text)
        }
        let localHome = cachedHostHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let remoteHomes = cachedRemoteHomeDirectoriesByHost
        let run = try update(runID: invocation.delivery.runID) {
            try $0.beginContinuation(
                invocation,
                instance: instance,
                now: Date(),
                hostHomeDirectory: localHome,
                homeDirectoriesByHostID: remoteHomes
            )
        }
        let authorization = AgentWorkflowWriteAuthorization(expiresAt: run.authorizationExpiresAt)
        continuationAuthorizations[invocation.id] = (turn.id, instance, authorization)
        return authorization
    }

    package func waitForResultIfReceiptUnchanged(
        runID: UUID,
        expectedStatus: AgentWorkflowRunStatus,
        expectedControlRevision: Int?,
        invocationID: UUID,
        turnID: String?,
        bound: AgentWorkflowInstance,
        expectedReceipt: AgentWorkflowPendingReceipt?,
        expectedBackgroundTurn: PluginWorkflowTurn?,
        reason: String
    ) throws -> Bool {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            return false
        }
        let current = updated.runs[index]
        guard
            current.status == expectedStatus,
            current.controlRevision == expectedControlRevision,
            !current.hasAskedQuestion(for: bound),
            let call = current.invocations.first(where: { $0.id == invocationID && $0.resultTurnID == turnID }),
            call.status == .running,
            updated.pendingReceipts?[invocationID] == expectedReceipt,
            updated.unresolvedBackgroundTurn(for: call) == expectedBackgroundTurn else {
            return false
        }
        var execution = try AgentWorkflowExecution(validating: current)
        execution.waitForResult(invocationID: invocationID, turnID: turnID, reason: reason)
        guard execution.run != current else { return false }
        updated.runs[index] = execution.run
        try commit(updated)
        return true
    }

    package struct ResumedBackgroundMonitoring: Sendable {
        package let turn: PluginWorkflowTurn
        package let bound: AgentWorkflowInstance
        package let writer: AgentWorkflowInstance
        package let expectedReceipt: AgentWorkflowPendingReceipt
        package let transcriptSnapshot: AgentWorkflowTranscriptFile.VerifiedTranscriptSnapshot
        package var verifyAtCommit: @Sendable () -> Bool = { true }
    }

    package struct ResumedLiveTurnMonitoring: Sendable {
        package let turn: PluginWorkflowTurn
        package let bound: AgentWorkflowInstance
        package let writer: AgentWorkflowInstance
        package let expectedReceipt: AgentWorkflowPendingReceipt?
        package let transcriptSnapshot: AgentWorkflowTranscriptFile.VerifiedTranscriptSnapshot
        package let confirmedSubmission: AgentWorkflowExecution.ConfirmedRestartSubmission?
        package var verifyAtCommit: @Sendable () -> Bool = { true }
    }

    package struct ReconstructedPendingRetry: Sendable {
        package let nodeID: UUID
        package let failedInvocationID: UUID
        package let bound: AgentWorkflowInstance
        package let live: AgentWorkflowInstance
        package let transcriptSnapshot: AgentWorkflowTranscriptFile.VerifiedTranscriptSnapshot?
        package var verifyAtCommit: @Sendable () -> Bool = { true }
    }

    @discardableResult
    package func failRestartRecovery(
        runID: UUID,
        expectedRevision: Int,
        expectedControlRevision: Int?,
        reason: String,
        suppressAutomaticRetry: Bool = false
    ) throws -> AgentWorkflowRun? {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else { return nil }
        let current = updated.runs[index]
        guard
            current.status == .paused,
            current.restartRecoveryPending == true,
            current.revision == expectedRevision,
            current.controlRevision == expectedControlRevision else {
            return nil
        }
        var execution = try AgentWorkflowExecution(validating: current)
        execution.failRestartRecovery(reason: reason, suppressAutomaticRetry: suppressAutomaticRetry)
        updated.runs[index] = execution.run
        try commit(updated)
        return archive?.runs.first(where: { $0.id == runID }) ?? execution.run
    }

    package func completeRestartRecovery(
        runID: UUID,
        expectedRevision: Int,
        expectedControlRevision: Int?,
        now: Date,
        resumedBackgroundMonitoring: [UUID: ResumedBackgroundMonitoring] = [:],
        resumedLiveTurnMonitoring: [UUID: ResumedLiveTurnMonitoring] = [:],
        reconstructedPendingRetries: [UUID: ReconstructedPendingRetry] = [:],
        originalProcessHasExited: @Sendable (AgentWorkflowInstance) -> Bool = { _ in false },
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:],
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    ) throws -> AgentWorkflowRun {
        let archive = try load()
        if let localHome = hostHomeDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !localHome.isEmpty {
            cachedHostHomeDirectory = localHome
        }
        for (remoteID, home) in homeDirectoriesByHostID {
            recordRemoteHomeDirectory(home, for: remoteID)
        }
        guard let current = archive.runs.first(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        guard
            current.revision == expectedRevision,
            current.controlRevision == expectedControlRevision,
            current.status == .paused,
            current.restartRecoveryPending == true,
            current.pendingApproval == nil,
            current.authorizationExpiresAt > now,
            archive.pendingFailure(in: current) == nil else {
            throw AgentWorkflowError("The workflow changed before restart recovery completed.")
        }
        var resumedUncertainIDs: Set<UUID> = []
        for (id, proof) in resumedBackgroundMonitoring {
            guard
                let call = current.invocations.first(where: { $0.id == id }),
                call.round == current.round,
                [.uncertain, .running].contains(call.status),
                call.nativeTurnID != nil,
                call.resultTurnID == proof.turn.nativeTurnID,
                call.resultTranscriptPath == proof.turn.transcriptPath,
                let receipt = archive.pendingReceipts?[id],
                receipt == proof.expectedReceipt,
                !archive.hasPendingFinalCompletion(for: call),
                archive.unresolvedBackgroundTurn(for: call) == proof.turn,
                receipt.continuationFailure == nil,
                receipt.continuations?.contains(where: { $0.isRetired != true }) != true,
                !archive.hasActiveApproval(for: call, in: current),
                let bound = current.instance(for: call),
                bound.hostID == hostID,
                bound.matchesBinding(proof.bound),
                let resolved = receipt.resolvedCompletionEvidence(for: proof.turn),
                resolved.event.kind == .stopCandidate,
                resolved.event.hasPendingWork else {
                throw AgentWorkflowError("The workflow changed before restart recovery completed.")
            }
            let owner = resolved.writer ?? bound
            guard
                proof.writer.matchesBinding(owner),
                !originalProcessHasExited(bound),
                !originalProcessHasExited(owner),
                archive.instances.contains(where: { $0.matchesBinding(proof.writer) && $0.capabilityIssue == nil }),
                !isConversationSuperseded(for: proof.writer, expectedTurnID: proof.turn.nativeTurnID, expectedPath: proof.turn.transcriptPath),
                proof.transcriptSnapshot.isCurrent,
                proof.verifyAtCommit() else {
                throw AgentWorkflowError("The workflow changed before restart recovery completed.")
            }
            if call.status == .uncertain {
                resumedUncertainIDs.insert(id)
            }
        }
        var confirmedSubmissions: [AgentWorkflowExecution.ConfirmedRestartSubmission] = []
        for (id, proof) in resumedLiveTurnMonitoring {
            guard
                resumedBackgroundMonitoring[id] == nil,
                let call = current.invocations.first(where: { $0.id == id }),
                call.round == current.round,
                archive.pendingReceipts?[id] == proof.expectedReceipt,
                !(archive.hasPendingFinalCompletion(for: call) && !archive.isObservedExplicitTurnStop(for: call, in: current)),
                archive.unresolvedBackgroundTurn(for: call) == nil,
                proof.expectedReceipt?.continuationFailure == nil,
                proof.expectedReceipt?.continuations?.contains(where: { $0.isRetired != true }) != true,
                let bound = current.instance(for: call),
                bound.hostID == hostID else {
                throw AgentWorkflowError("The workflow changed before restart recovery completed.")
            }
            if let confirmed = proof.confirmedSubmission {
                guard
                    [.awaitingAcceptance, .uncertain].contains(call.status),
                    call.nativeTurnID == nil,
                    bound.agentID == proof.writer.agentID,
                    bound.pluginID == proof.writer.pluginID,
                    bound.workspacePane.isSamePane(as: proof.writer.workspacePane),
                    bound.conversationID.isEmpty || bound.conversationID == proof.writer.conversationID else {
                    throw AgentWorkflowError("The workflow changed before restart recovery completed.")
                }
                confirmedSubmissions.append(confirmed)
            } else {
                guard
                    call.nativeTurnID != nil,
                    call.resultTurnID == proof.turn.nativeTurnID,
                    call.resultTranscriptPath == proof.turn.transcriptPath,
                    [.uncertain, .running].contains(call.status),
                    bound.matchesBinding(proof.bound),
                    proof.writer.matchesBinding(bound) else {
                    throw AgentWorkflowError("The workflow changed before restart recovery completed.")
                }
                if call.status == .uncertain {
                    resumedUncertainIDs.insert(id)
                }
            }
            guard
                !originalProcessHasExited(proof.bound),
                !originalProcessHasExited(proof.writer),
                archive.instances.contains(where: { $0.matchesBinding(proof.writer) && $0.capabilityIssue == nil }),
                !isConversationSuperseded(for: proof.writer, expectedTurnID: proof.turn.nativeTurnID, expectedPath: proof.turn.transcriptPath),
                proof.transcriptSnapshot.isCurrent,
                proof.verifyAtCommit() else {
                throw AgentWorkflowError("The workflow changed before restart recovery completed.")
            }
        }
        // R4: Re-verify every remote `.running` invocation at the atomic commit boundary so a
        // concurrent Room catalog refresh (which updates `remoteInstancesByHost` without bumping
        // a paused run's revision) cannot sneak a switched remote process/conversation past recovery.
        for call in current.invocations where call.round == current.round && call.status == .running {
            guard let bound = current.instance(for: call), bound.hostID != hostID else { continue }
            let remoteCatalog = archive.remoteInstancesByHost?[bound.hostID] ?? []
            guard
                let liveRemote = remoteCatalog.first(where: { $0.agentID == bound.agentID }),
                liveRemote.matchesBinding(bound),
                liveRemote.capabilityIssue == nil else {
                throw AgentWorkflowError("\(bound.displayName): Remote Agent process or conversation changed before restart recovery completed.")
            }
        }
        let expectedPendingRetries = current.pendingAutomaticRetrySources ?? [:]
        var reconstructedInputs: [UUID: AutomaticInput] = [:]
        for (nodeID, failedID) in expectedPendingRetries {
            guard
                let latest = current.invocations.last(where: { $0.nodeID == nodeID && $0.round == current.round }),
                latest.status == .pending else {
                continue
            }
            reconstructedInputs[nodeID] = try buildReconstructedAutomaticInput(
                nodeID: nodeID,
                failedID: failedID,
                proof: reconstructedPendingRetries[nodeID],
                in: current,
                archive: archive
            )
        }
        if !reconstructedInputs.isEmpty {
            try validateAutomaticInputs(reconstructedInputs, in: current, instances: archive.instances)
            for input in reconstructedInputs.values {
                try inputGate?.validate(input.claim)
            }
        }
        let finalConfirmedSubmissions = confirmedSubmissions
        let finalResumedUncertainIDs = resumedUncertainIDs
        let effectiveLocalHome = hostHomeDirectory ?? cachedHostHomeDirectory
        let effectiveHomeDirectoriesByHostID = cachedRemoteHomeDirectoriesByHost.merging(homeDirectoriesByHostID) { _, explicit in explicit }
        let run = try update(runID: runID, expectedRevision: expectedRevision) { execution in
            try execution.completeRestartRecovery(
                instances: execution.run.isCrossHost ? archive.allInstances : archive.instances,
                now: now,
                confirmedSubmissions: finalConfirmedSubmissions,
                resumedLiveInvocationIDs: finalResumedUncertainIDs,
                hostHomeDirectory: effectiveLocalHome,
                homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID,
                sessionDirectories: sessionDirectories
            )
        }
        if run.status == .running, run.round == current.round, !reconstructedInputs.isEmpty {
            resumedInputs[run.id] = (run.controlRevision, run.round, reconstructedInputs)
        }
        return run
    }

    private func buildReconstructedAutomaticInput(
        nodeID: UUID,
        failedID: UUID,
        proof: ReconstructedPendingRetry?,
        in current: AgentWorkflowRun,
        archive: AgentWorkflowArchive
    ) throws -> AutomaticInput {
        guard
            let inputGate,
            current.automaticRetrySuppressed != true,
            let proof,
            proof.failedInvocationID == failedID,
            let failedCall = current.invocations.first(where: { $0.id == failedID }),
            failedCall.round == current.round,
            failedCall.nodeID == nodeID,
            failedCall.status == .failed,
            failedCall.automaticResumeAttempted != true,
            let storedBound = current.instance(for: failedCall),
            storedBound.matchesBinding(proof.bound),
            proof.bound.matchesBinding(proof.live),
            !current.hasAskedQuestion(for: storedBound),
            proof.live.readiness != .draft,
            proof.live.readiness != .awaitingHuman,
            archive.instances.contains(where: { $0.matchesBinding(proof.live) && $0.paneID == proof.live.paneID && $0.capabilityIssue == nil }),
            !isConversationSuperseded(for: proof.live, expectedTurnID: failedCall.resultTurnID, expectedPath: failedCall.resultTranscriptPath),
            proof.transcriptSnapshot?.isCurrent ?? true,
            proof.verifyAtCommit() else {
            throw AgentWorkflowError("Could not verify automatic retry authority after Host restart.")
        }
        let claim = bootInputClaim(for: proof.live.paneID)
        try inputGate.validate(claim)
        let failedTurn: PluginWorkflowTurn? = if
            let turnID = failedCall.resultTurnID, !turnID.isEmpty,
            let path = failedCall.resultTranscriptPath, !path.isEmpty {
            PluginWorkflowTurn(nativeTurnID: turnID, transcriptPath: path)
        } else {
            nil
        }
        let failedPrompt = failedCall.stepTurn?.prompt ?? failedCall.submissionText(pluginID: proof.live.pluginID)
        return AutomaticInput(
            instance: proof.live,
            claim: claim,
            failedTurn: failedTurn,
            failedPrompt: failedPrompt
        )
    }

    package func resume(
        runID: UUID,
        expectedRevision: Int,
        roundLimit: Int?,
        now: Date,
        automaticInputs: [UUID: AutomaticInput] = [:],
        retry: AgentWorkflowRetryPolicy.Candidate? = nil,
        reboundInterrupted: [UUID: AgentWorkflowInstance] = [:],
        resumedBackgroundMonitoring: [UUID: ResumedBackgroundMonitoring] = [:],
        reconstructedPendingRetries: [UUID: ReconstructedPendingRetry] = [:],
        originalProcessHasExited: (AgentWorkflowInstance) -> Bool = { _ in false },
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:],
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    ) throws -> AgentWorkflowRun {
        let archive = try load()
        if let localHome = hostHomeDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !localHome.isEmpty {
            cachedHostHomeDirectory = localHome
        }
        for (remoteID, home) in homeDirectoriesByHostID {
            recordRemoteHomeDirectory(home, for: remoteID)
        }
        guard let current = archive.runs.first(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        if !resumedBackgroundMonitoring.isEmpty {
            guard
                retry == nil,
                current.revision == expectedRevision,
                current.status == .paused,
                current.pendingApproval == nil else {
                throw AgentWorkflowError("The workflow changed. Reload before continuing.")
            }
            for (id, proof) in resumedBackgroundMonitoring {
                guard
                    let call = current.invocations.first(where: { $0.id == id }),
                    call.round == current.round,
                    [.uncertain, .running].contains(call.status),
                    call.nativeTurnID != nil,
                    call.resultTurnID == proof.turn.nativeTurnID,
                    call.resultTranscriptPath == proof.turn.transcriptPath,
                    let receipt = archive.pendingReceipts?[id],
                    receipt == proof.expectedReceipt,
                    !archive.hasPendingFinalCompletion(for: call),
                    archive.unresolvedBackgroundTurn(for: call) == proof.turn,
                    receipt.continuationFailure == nil,
                    receipt.continuations?.contains(where: { $0.isRetired != true }) != true,
                    !archive.hasActiveApproval(for: call, in: current),
                    let bound = current.instance(for: call),
                    bound.hostID == hostID,
                    bound.matchesBinding(proof.bound),
                    let resolved = receipt.resolvedCompletionEvidence(for: proof.turn),
                    resolved.event.kind == .stopCandidate,
                    resolved.event.hasPendingWork else {
                    throw AgentWorkflowError("The workflow changed. Reload before continuing.")
                }
                let owner = resolved.writer ?? bound
                guard
                    proof.writer.matchesBinding(owner),
                    !originalProcessHasExited(bound),
                    !originalProcessHasExited(owner),
                    archive.instances.contains(where: { $0.matchesBinding(proof.writer) && $0.capabilityIssue == nil }),
                    !isConversationSuperseded(for: proof.writer, expectedTurnID: proof.turn.nativeTurnID, expectedPath: proof.turn.transcriptPath),
                    proof.transcriptSnapshot.isCurrent,
                    proof.verifyAtCommit() else {
                    throw AgentWorkflowError("The workflow changed. Reload before continuing.")
                }
            }
        }
        var inputs = automaticInputs
        var automaticRetrySourceByNode: [UUID: UUID] = [:]
        if !automaticInputs.isEmpty {
            for nodeID in automaticInputs.keys {
                if let failedCall = current.invocations.last(where: {
                    $0.nodeID == nodeID && $0.round == current.round && $0.status == .failed
                }) {
                    automaticRetrySourceByNode[nodeID] = failedCall.id
                }
            }
        }
        if let retry {
            for id in retry.invocationIDs {
                guard
                    let claim = automaticResumeClaims[id],
                    let call = current.invocations.first(where: { $0.id == id }),
                    let instance = current.instance(for: call) else {
                    throw AgentWorkflowError("The original input claim is unavailable.")
                }
                automaticRetrySourceByNode[call.nodeID] = id
                let failedTurn: PluginWorkflowTurn? = if
                    let turnID = call.resultTurnID, !turnID.isEmpty,
                    let path = call.resultTranscriptPath, !path.isEmpty {
                    PluginWorkflowTurn(nativeTurnID: turnID, transcriptPath: path)
                } else {
                    nil
                }
                let failedPrompt = call.stepTurn?.prompt ?? call.submissionText(pluginID: instance.pluginID)
                inputs[call.nodeID] = AutomaticInput(
                    instance: instance,
                    claim: claim,
                    failedTurn: failedTurn,
                    failedPrompt: failedPrompt
                )
            }
        }
        if !inputs.isEmpty {
            // Another branch can fail while an earlier retry is still pending.
            // Carry its original authority across this automatic control revision,
            // and require verified cross-restart reconstruction for any persisted pending source.
            if let saved = resumedInputs[runID], saved.round == current.round {
                for call in current.invocations where call.round == current.round && call.status == .pending {
                    if let input = saved.inputs[call.nodeID] {
                        inputs[call.nodeID] = input
                    }
                }
            }
            if let pendingSources = current.pendingAutomaticRetrySources {
                for (nodeID, failedID) in pendingSources {
                    guard
                        let latest = current.invocations.last(where: { $0.nodeID == nodeID && $0.round == current.round }),
                        latest.status == .pending else { continue }
                    if inputs[nodeID] == nil {
                        inputs[nodeID] = try buildReconstructedAutomaticInput(
                            nodeID: nodeID,
                            failedID: failedID,
                            proof: reconstructedPendingRetries[nodeID],
                            in: current,
                            archive: archive
                        )
                    }
                }
            }
            try validateAutomaticInputs(inputs, in: current, instances: archive.instances)
            for input in inputs.values {
                try inputGate?.validate(input.claim)
            }
        }
        let effectiveLocalHome = hostHomeDirectory ?? cachedHostHomeDirectory
        let effectiveHomeDirectoriesByHostID = cachedRemoteHomeDirectoriesByHost.merging(homeDirectoriesByHostID) { _, explicit in explicit }
        let finalRetrySources = automaticRetrySourceByNode
        let run = try update(runID: runID, expectedRevision: expectedRevision) { execution in
            if let failure = archive.pendingFailure(in: execution.run) {
                execution.pause(reason: failure.text)
            } else {
                try execution.resume(
                    instances: execution.run.isCrossHost ? archive.allInstances : archive.instances,
                    roundLimit: roundLimit,
                    now: now,
                    reboundInterrupted: reboundInterrupted,
                    resumedBackgroundMonitoringIDs: Set(resumedBackgroundMonitoring.keys),
                    hostHomeDirectory: effectiveLocalHome,
                    homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID,
                    sessionDirectories: sessionDirectories,
                    automaticRetrySourceByNode: finalRetrySources
                )
            }
        }
        // No await: schedulers cannot observe the resumed run through this actor
        // until its original input claims are available to every preparation path.
        if run.status == .running, run.round == current.round, !inputs.isEmpty {
            resumedInputs[run.id] = (run.controlRevision, run.round, inputs)
        }
        return run
    }

    package func finishContinuation(_ invocation: AgentWorkflowInvocation, authorization: AgentWorkflowWriteAuthorization, written: Bool) throws {
        authorization.revoke()
        if continuationAuthorizations[invocation.id]?.authorization === authorization {
            continuationAuthorizations.removeValue(forKey: invocation.id)
        }
        if !written {
            try update(runID: invocation.delivery.runID) { try $0.continuationNotWritten(invocation) }
        }
    }

    package func authorizeCheckIn(
        _ invocation: AgentWorkflowInvocation,
        instance: AgentWorkflowInstance,
        prompt: String,
        isAutomatic: Bool,
        maxAutomaticCheckIns: Int?,
        hardMaxAutomaticCheckIns: Int? = nil,
        expectedTurn: AgentWorkflowTerminalTransport.ExpectedTurn? = nil,
        expectedLatestTurn: PluginWorkflowTurn? = nil,
        now: Date = Date()
    ) throws -> CheckInAuthorizationResult {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == invocation.delivery.runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        let currentRun = updated.runs[index]
        guard checkInAuthorizations[invocation.id] == nil, continuationAuthorizations[invocation.id] == nil else {
            throw AgentWorkflowError("A progress check-in or continuation is already in flight.")
        }
        if let failure = updated.pendingFailure(in: currentRun) {
            throw AgentWorkflowError(failure.text)
        }
        guard !updated.hasActiveApproval(for: invocation.id, agentID: instance.agentID, in: currentRun) else {
            throw AgentWorkflowError("An approval prompt is open for this Agent.")
        }
        guard let stored = currentRun.invocations.first(where: { $0.id == invocation.id }) else {
            throw AgentWorkflowError("This step is no longer eligible for a progress check-in.")
        }
        if updated.hasPendingFinalCompletion(for: stored) {
            return .stale
        }
        if let takeoverLatest = expectedLatestTurn {
            guard !isAutomatic else {
                return .superseded
            }
            guard !Self.hasOtherActiveRun(on: instance, excludingRunID: currentRun.id, in: updated) else {
                return .superseded
            }
            if
                !instance.conversationID.isEmpty,
                let latest = latestConversationTurns[instance.agentID],
                latest.conversationID == instance.conversationID {
                let matchesExpectedLatest = latest.turn == takeoverLatest
                let matchesOriginal = latest.turn.nativeTurnID == stored.resultTurnID && latest.turn.transcriptPath == stored.resultTranscriptPath
                guard matchesExpectedLatest || matchesOriginal else {
                    return .superseded
                }
            }
        } else if isConversationSuperseded(for: instance, expectedTurnID: stored.resultTurnID, expectedPath: stored.resultTranscriptPath) {
            return .superseded
        }
        let receipt = updated.pendingReceipts?[invocation.id]
        if let expectedTurn {
            guard expectedTurn.matches(invocation: stored, receipt: receipt, run: currentRun, paneID: instance.paneID, inputGate: inputGate) else {
                return .stale
            }
        } else {
            guard stored.resultTurnID == invocation.resultTurnID, stored.resultTranscriptPath == invocation.resultTranscriptPath else {
                return .stale
            }
        }
        var execution = try AgentWorkflowExecution(validating: currentRun)
        let localHome = cachedHostHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let remoteHomes = cachedRemoteHomeDirectoriesByHost
        let rollback = try execution.beginCheckIn(
            invocationID: invocation.id,
            instance: instance,
            prompt: prompt,
            isAutomatic: isAutomatic,
            maxAutomaticCheckIns: maxAutomaticCheckIns,
            hardMaxAutomaticCheckIns: hardMaxAutomaticCheckIns,
            now: now,
            hostHomeDirectory: localHome,
            homeDirectoriesByHostID: remoteHomes
        )
        updated.runs[index] = execution.run
        try commit(updated)
        let authorization = AgentWorkflowWriteAuthorization(expiresAt: execution.run.authorizationExpiresAt)
        checkInAuthorizations[invocation.id] = .init(
            instance: instance,
            rollback: rollback,
            authorization: authorization,
            resultTurnID: stored.resultTurnID,
            transcriptPath: stored.resultTranscriptPath,
            expectedLatestTurn: expectedLatestTurn,
            expectedCompletion: receipt?.completion,
            expectedBackgroundTurn: receipt?.backgroundTurn
        )
        return .authorized(authorization)
    }

    /// Atomically verifies the sampled turn/receipt/count state and records a remote manual check-in.
    package func beginRemoteCheckIn(
        runID: UUID,
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        prompt: String,
        expectedTurn: AgentWorkflowTerminalTransport.ExpectedTurn,
        now: Date = Date(),
        hostHomeDirectory: String? = nil,
        homeDirectoriesByHostID: [UUID: String] = [:]
    ) throws -> AgentWorkflowExecution.CheckInRollback {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        let currentRun = updated.runs[index]
        if let failure = updated.pendingFailure(in: currentRun) {
            throw AgentWorkflowError(failure.text)
        }
        guard !updated.hasActiveApproval(for: invocationID, agentID: instance.agentID, in: currentRun) else {
            throw AgentWorkflowError("An approval prompt is open for this Agent.")
        }
        guard let stored = currentRun.invocations.first(where: { $0.id == invocationID }) else {
            throw AgentWorkflowError("This step is no longer eligible for a progress check-in.")
        }
        guard
            !updated.hasPendingFinalCompletion(for: stored),
            expectedTurn.matches(invocation: stored, receipt: updated.pendingReceipts?[invocationID], run: currentRun) else {
            throw AgentWorkflowError("This step already progressed to a newer turn. Reload before checking progress.")
        }
        var execution = try AgentWorkflowExecution(validating: currentRun)
        let localHome = hostHomeDirectory ?? cachedHostHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let remoteHomes = cachedRemoteHomeDirectoriesByHost.merging(homeDirectoriesByHostID) { _, fresh in fresh }
        let rollback = try execution.beginCheckIn(
            invocationID: invocationID,
            instance: instance,
            prompt: prompt,
            isAutomatic: false,
            maxAutomaticCheckIns: nil,
            now: now,
            hostHomeDirectory: localHome,
            homeDirectoriesByHostID: remoteHomes
        )
        updated.runs[index] = execution.run
        try commit(updated)
        return rollback
    }

    package func finishCheckIn(
        _ invocation: AgentWorkflowInvocation,
        authorization: AgentWorkflowWriteAuthorization,
        written: Bool,
        confirmedWritten: Bool? = nil
    ) throws {
        authorization.revoke()
        var rollback: AgentWorkflowExecution.CheckInRollback?
        if checkInAuthorizations[invocation.id]?.authorization === authorization {
            rollback = checkInAuthorizations.removeValue(forKey: invocation.id)?.rollback
        }
        guard let rollback else { return }
        let isConfirmedWritten = confirmedWritten ?? written
        if !written {
            guard try load().runs.contains(where: { $0.id == invocation.delivery.runID }) else { return }
            try update(runID: invocation.delivery.runID) {
                try $0.checkInNotWritten(invocationID: invocation.id, rollback: rollback)
            }
        } else if isConfirmedWritten, !rollback.wasAutomatic {
            guard try load().runs.contains(where: { $0.id == invocation.delivery.runID }) else { return }
            try update(runID: invocation.delivery.runID) {
                try $0.confirmManualCheckInWritten(invocationID: invocation.id, rollback: rollback)
            }
        }
    }

    @discardableResult
    package func markStalled(
        runID: UUID,
        invocationID: UUID,
        reason: String,
        since: Date,
        expectedTurn: AgentWorkflowTerminalTransport.ExpectedTurn? = nil
    ) throws -> Bool {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        let currentRun = updated.runs[index]
        guard
            [.running, .finishing].contains(currentRun.status),
            currentRun.authorizationExpiresAt > since,
            updated.pendingFailure(in: currentRun) == nil,
            let stored = currentRun.invocations.first(where: { $0.id == invocationID }),
            stored.round == currentRun.round,
            stored.status == .running,
            !updated.hasPendingFinalCompletion(for: stored) else {
            return false
        }
        if let bound = currentRun.instance(for: stored) {
            guard
                !currentRun.hasAskedQuestion(for: bound),
                !updated.hasActiveApproval(for: invocationID, agentID: bound.agentID, in: currentRun),
                updated.instances.first(where: { bound.matchesBinding($0) })?.readiness != .awaitingHuman else {
                return false
            }
        }
        if let expectedTurn {
            let paneID = currentRun.instance(for: stored)?.paneID
            guard expectedTurn.matches(invocation: stored, receipt: updated.pendingReceipts?[invocationID], run: currentRun, paneID: paneID, inputGate: inputGate) else {
                return false
            }
        }
        var execution = try AgentWorkflowExecution(validating: currentRun)
        let changed = execution.markStalled(invocationID: invocationID, reason: reason, since: since)
        if changed {
            updated.runs[index] = execution.run
            try commit(updated)
        }
        return changed
    }

    @discardableResult
    package func clearStalled(runID: UUID, invocationID: UUID) throws -> Bool {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        let changed = execution.clearStalled(invocationID: invocationID)
        if changed {
            updated.runs[index] = execution.run
            try commit(updated)
        }
        return changed
    }

    @discardableResult
    package func resetConsecutiveAutomaticCheckIns(
        runID: UUID,
        invocationID: UUID,
        expectedCheckInCount: Int?,
        expectedLastCheckInAt: Date?,
        expectedTurnID: String?
    ) throws -> Bool {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            return false
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        let changed = execution.resetConsecutiveAutomaticCheckIns(
            invocationID: invocationID,
            expectedCheckInCount: expectedCheckInCount,
            expectedLastCheckInAt: expectedLastCheckInAt,
            expectedTurnID: expectedTurnID
        )
        if changed {
            updated.runs[index] = execution.run
            try commit(updated)
        }
        return changed
    }

    package func isStagingInput(for instance: AgentWorkflowInstance) throws -> Bool {
        try load().runs.contains { run in
            guard run.status == .running else { return false }
            let execution = try AgentWorkflowExecution(validating: run)
            return run.instances.contains { $0.matchesBinding(instance) || execution.canBindFirstConversation(instance) }
                && run.invocations.contains { $0.delivery.toAgentID == instance.id && $0.status == .writing && writeAuthorizations[$0.id]?.isStaging == true }
        }
    }

    package func deleteRun(id: UUID, expectedRevision: Int) throws {
        var updated = try load()
        guard updated.retainedRunIDs?.contains(id) != true else {
            throw AgentWorkflowError("This execution is referenced by an Orbie task. Archive the task to hide it; its execution history is retained.")
        }
        guard let index = updated.runs.firstIndex(where: { $0.id == id }), updated.runs[index].revision == expectedRevision else {
            throw AgentWorkflowError("The workflow run changed. Reload before deleting.")
        }
        guard updated.runs[index].status.isTerminal else { throw AgentWorkflowError("End the workflow before deleting its history.") }
        let removed = updated.runs.remove(at: index)
        // #8b: Durably persist any remote Participant Hosts before removing the Run record so
        // restarting the Coordinator while offline still retries `releaseReservation` on reconnect.
        var remoteHosts = Set(removed.instances.map(\.hostID).filter { $0 != hostID })
        if let provisionedRoles = removed.provisionedRoles {
            for provisioned in provisionedRoles.values {
                if let remoteHostID = provisioned.hostID, remoteHostID != hostID {
                    remoteHosts.insert(remoteHostID)
                }
            }
        }
        if let launchSpecs = removed.definition.agentLaunchSpecs {
            for spec in launchSpecs.values {
                if let remoteHostID = spec.hostID, remoteHostID != hostID {
                    remoteHosts.insert(remoteHostID)
                }
            }
        }
        if !remoteHosts.isEmpty {
            var pending = updated.pendingRemoteReleases ?? [:]
            let merged = Set(pending[id] ?? []).union(remoteHosts)
            pending[id] = merged.sorted { $0.uuidString < $1.uuidString }
            updated.pendingRemoteReleases = pending
        }
        updated.startSelections?[id] = nil
        updated.startLaunchSpecs?[id] = nil
        updated.startAppendedAttachmentIDs?[id] = nil
        updated.startAllowDirectoryMismatch?[id] = nil
        updated.startConfirmedDirectoryFingerprints?[id] = nil
        updated.startPresetOptions?[id] = nil
        updated.startRoomIDs?[id] = nil
        try commit(updated)
        cleanUnreferencedAttachments(removed.attachmentIDs)
    }

    package func enqueuePendingRemoteReleases(runID: UUID, hostIDs: Set<UUID>) throws {
        let filtered = hostIDs.filter { $0 != hostID }
        guard !filtered.isEmpty else { return }
        var updated = try load()
        var pending = updated.pendingRemoteReleases ?? [:]
        let existing = Set(pending[runID] ?? [])
        let merged = existing.union(filtered)
        guard merged != existing else { return }
        pending[runID] = merged.sorted { $0.uuidString < $1.uuidString }
        updated.pendingRemoteReleases = pending
        try commit(updated)
    }

    package func clearPendingRemoteRelease(runID: UUID, hostID remoteHostID: UUID) throws {
        var updated = try load()
        guard var pending = updated.pendingRemoteReleases, var hosts = pending[runID] else { return }
        let before = hosts.count
        hosts.removeAll { $0 == remoteHostID }
        guard hosts.count != before else { return }
        if hosts.isEmpty {
            pending.removeValue(forKey: runID)
        } else {
            pending[runID] = hosts
        }
        updated.pendingRemoteReleases = pending.isEmpty ? nil : pending
        try commit(updated)
    }

    package func pendingRemoteReleases() throws -> [UUID: Set<UUID>] {
        guard let pending = try load().pendingRemoteReleases else { return [:] }
        return pending.mapValues { Set($0) }
    }

    package func allowsInitialConversationBinding(for instance: AgentWorkflowInstance) throws -> Bool {
        try !load().runs.contains { run in
            !run.status.isTerminal && run.instances.contains(where: { $0.matchesProcess(instance) })
                && run.invocations.contains { $0.delivery.toAgentID == instance.id && $0.nativeTurnID != nil }
        }
    }

    /// Commit the verified first receipt and its catalog join key together.
    package func accept(
        runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String,
        transcriptPath: String?, bindFirstConversation: Bool, confirmsSelectedResult: Bool = false
    ) throws {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow run does not exist.")
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        try execution.accept(
            invocationID: invocationID, instance: instance, nativeTurnID: nativeTurnID, transcriptPath: transcriptPath,
            bindFirstConversation: bindFirstConversation, confirmsSelectedResult: confirmsSelectedResult
        )
        if
            updated.runs[index].status == .paused,
            updated.runs[index].invocations.first(where: { $0.id == invocationID })?.status == .uncertain,
            let transcriptPath {
            var receipts = updated.pendingReceipts ?? [:]
            var receipt = receipts[invocationID] ?? .init(
                conversationID: instance.conversationID, turn: .init(nativeTurnID: nativeTurnID, transcriptPath: transcriptPath)
            )
            receipt.needsResultRecovery = true
            receipts[invocationID] = receipt
            updated.pendingReceipts = receipts
        }
        updated.runs[index] = execution.run
        if
            updated.pendingReceipts?[invocationID]?.selectedSubmission == nil,
            let call = execution.run.invocations.first(where: { $0.id == invocationID }), call.resultTurnID == nativeTurnID,
            let path = transcriptPath {
            let submittedAt = updated.pendingReceipts?[invocationID]?.submittedHookStartedAt
            updated.pendingReceipts?[invocationID]?.selectedSubmission = .init(
                writer: instance,
                submission: .init(kind: .submitted, nativeTurnID: nativeTurnID, transcriptPath: path, text: call.stepTurn?.prompt ?? call.submissionText(pluginID: instance.pluginID)),
                submittedAt: submittedAt
            )
        }
        if
            bindFirstConversation, !execution.run.status.isTerminal,
            let catalog = updated.instances.firstIndex(where: { $0.matchesProcess(instance) }) {
            updated.instances[catalog].conversationID = instance.conversationID
        }
        if let transcriptPath, !instance.conversationID.isEmpty {
            recordLatestConversationTurn(.init(nativeTurnID: nativeTurnID, transcriptPath: transcriptPath), for: instance)
        }
        try commit(updated)
    }

    @discardableResult
    package func observeStepTurn(
        runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance, turn: AgentWorkflowStepTurn,
        reopening: AgentWorkflowTranscriptFile.VerifiedSubmission? = nil, expectedReceipt: AgentWorkflowPendingReceipt? = nil,
        hookStartedAt: Date? = nil, verifiedSubmission: AgentWorkflowTranscriptFile.VerifiedSubmission? = nil
    ) throws -> Bool {
        var updated = try load()
        if let verifiedSubmission, !verifiedSubmission.isCurrent {
            return false
        }
        guard
            let index = updated.runs.firstIndex(where: { $0.id == runID }),
            let catalog = updated.instances.firstIndex(where: { $0.matchesProcess(instance) }) else {
            throw AgentWorkflowError("The Agent changed before its continuation could be recorded.")
        }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        guard let invocation = execution.run.invocations.first(where: { $0.id == invocationID }) else { return true }
        if let failure = updated.pendingReceipts?[invocationID]?.continuationFailure {
            guard
                AgentReplyEvidence.turn(failure.submission, id: turn.id, path: turn.transcriptPath),
                failure.submission.text == turn.prompt, failure.submittedAt == hookStartedAt,
                failure.writer.matchesBinding(instance) else { return false }
        }
        if let failure = updated.pendingFailure(for: invocation) {
            guard
                invocation.resultTurnID == failure.nativeTurnID,
                execution.run.instance(for: invocation)?.matchesBinding(instance) == true else { return true }
            let superseded = isConversationSuperseded(
                for: instance,
                expectedTurnID: failure.nativeTurnID,
                expectedPath: failure.transcriptPath
            )
            try execution.fail(
                invocationID: invocationID,
                instance: instance,
                nativeTurnID: failure.nativeTurnID,
                reason: failure.text,
                suppressAutomaticRetry: superseded
            )
            updated.runs[index] = execution.run
            try commit(updated)
            return true
        }
        let previous = invocation.stepTurn
        let awaitingContinuation = invocation.continuationTurnID == turn.id && invocation.continuationInstance != nil
        if reopening != nil || (previous?.id == turn.id && (previous?.stopped == true || awaitingContinuation)) {
            guard previous?.id == turn.id, previous?.stopped == true || awaitingContinuation else { return true }
            guard
                let reopening, reopening.isCurrent,
                reopening.turn == PluginWorkflowTurn(nativeTurnID: turn.id, transcriptPath: turn.transcriptPath),
                reopening.afterStop != nil, updated.pendingReceipts?[invocationID] == expectedReceipt else { return false }
            if let stoppedAt = expectedReceipt?.completionHookStartedAt {
                guard let hookStartedAt else { return false }
                if hookStartedAt <= stoppedAt {
                    guard
                        expectedReceipt?.continuations?.contains(where: {
                            $0.writer.matchesBinding(instance) && $0.submission.nativeTurnID == turn.id
                                && $0.submission.text == turn.prompt && $0.submittedAt == hookStartedAt
                                && $0.completedAt == stoppedAt && $0.completion == expectedReceipt?.completion
                        }) == true else { return false }
                }
            }
        }
        let accepted = try execution.observeStepTurn(
            invocationID: invocationID,
            instance: instance,
            turn: turn,
            confirmsContinuation: reopening != nil,
            allowingTerminal: updated.pendingReceipts?[invocationID]?.continuations?.contains(where: {
                $0.submission.nativeTurnID == turn.id && $0.completion?.kind == .failed
            }) == true || updated.pendingReceipts?[invocationID]?.continuationFailure != nil,
            hasUnresolvedBackgroundTurn: updated.hasUnresolvedBackgroundCompletion(for: invocation)
        )
        guard accepted else {
            recordLatestConversationTurn(.init(nativeTurnID: turn.id, transcriptPath: turn.transcriptPath), for: instance)
            return true
        }
        if let selected = execution.run.invocations.first(where: { $0.id == invocationID })?.stepTurn, selected != previous || reopening != nil || invocation.checkInPending == true {
            var receipts = updated.pendingReceipts ?? [:]
            if let boundary = reopening?.afterStop, !selected.stopped {
                let initial = PluginWorkflowTurn(
                    nativeTurnID: invocation.nativeTurnID ?? turn.id, transcriptPath: invocation.nativeTranscriptPath ?? turn.transcriptPath
                )
                var receipt = receipts[invocationID] ?? .init(conversationID: instance.conversationID, turn: initial)
                receipt.completion = nil
                receipt.stopBoundary = boundary
                receipt.resumedHookStartedAt = hookStartedAt
                receipt.completionHookStartedAt = nil
                receipt.backgroundTurn = nil
                receipts[invocationID] = receipt
            } else if selected.id != previous?.id || invocation.checkInPending == true {
                if selected.id != previous?.id || receipts[invocationID]?.backgroundTurn != nil {
                    receipts[invocationID]?.completion = nil
                    receipts[invocationID]?.completionHookStartedAt = nil
                }
                receipts[invocationID]?.stopBoundary = nil
                receipts[invocationID]?.resumedHookStartedAt = nil
                receipts[invocationID]?.backgroundTurn = nil
            }
            updated.pendingReceipts = receipts
        }
        updated.runs[index] = execution.run
        if
            let call = execution.run.invocations.first(where: { $0.id == invocationID }),
            invocation.stepTurn?.completionRequested != true,
            call.resultTurnID == turn.id, execution.run.instance(for: call)?.matchesBinding(instance) == true {
            let selected = AgentWorkflowContinuationReceipt(
                writer: instance,
                submission: .init(kind: .submitted, nativeTurnID: turn.id, transcriptPath: turn.transcriptPath, text: turn.prompt),
                submittedAt: hookStartedAt,
                nativeStart: verifiedSubmission?.nativeStart ?? reopening?.nativeStart
            )
            updated.pendingReceipts?[invocationID]?.selectedSubmission = selected
            if let queued = updated.pendingReceipts?[invocationID]?.continuations?.firstIndex(where: { $0.identifies(selected) }) {
                updated.pendingReceipts?[invocationID]?.continuations?[queued].nativeStart = selected.nativeStart
            }
        }
        updated.instances[catalog].conversationID = instance.conversationID
        recordLatestConversationTurn(.init(nativeTurnID: turn.id, transcriptPath: turn.transcriptPath), for: instance)
        try commit(updated)
        return true
    }

    package enum DelayedCheckInAdoptionResult: Sendable {
        case adopted(AgentWorkflowInvocation)
        case transcriptChanged
        case rejected
    }

    @discardableResult
    package func adoptDelayedCheckInAfterFailure(
        runID: UUID,
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        turn: AgentWorkflowStepTurn,
        hookStartedAt: Date? = nil,
        verifiedSubmission: AgentWorkflowTranscriptFile.VerifiedSubmission,
        transcriptSnapshot: AgentWorkflowTranscriptFile.VerifiedTranscriptSnapshot? = nil
    ) throws -> DelayedCheckInAdoptionResult {
        var updated = try load()
        guard let index = updated.runs.firstIndex(where: { $0.id == runID }) else { return .rejected }
        var execution = try AgentWorkflowExecution(validating: updated.runs[index])
        guard let previous = execution.run.invocations.first(where: { $0.id == invocationID }) else { return .rejected }
        let adoptedTurn = PluginWorkflowTurn(nativeTurnID: turn.id, transcriptPath: turn.transcriptPath)
        if let latestRecorded = latestConversationTurn(for: instance) {
            let matchesKnown = latestRecorded == adoptedTurn
                || (latestRecorded.nativeTurnID == previous.nativeTurnID && latestRecorded.transcriptPath == previous.nativeTranscriptPath)
                || (latestRecorded.nativeTurnID == previous.resultTurnID && latestRecorded.transcriptPath == previous.resultTranscriptPath)
            if !matchesKnown {
                return .rejected
            }
        }
        if let transcriptSnapshot, !transcriptSnapshot.isCurrent {
            return .transcriptChanged
        }
        guard
            try execution.adoptDelayedCheckInAfterFailure(invocationID: invocationID, instance: instance, turn: turn),
            let adopted = execution.run.invocations.first(where: { $0.id == invocationID }) else {
            return .rejected
        }
        var receipts = updated.pendingReceipts ?? [:]
        let initialTurn = PluginWorkflowTurn(
            nativeTurnID: previous.nativeTurnID ?? turn.id,
            transcriptPath: previous.nativeTranscriptPath ?? turn.transcriptPath
        )
        var receipt = receipts[invocationID] ?? .init(conversationID: instance.conversationID, turn: initialTurn)
        receipt.completion = nil
        receipt.completionHookStartedAt = nil
        receipt.stopBoundary = nil
        receipt.resumedHookStartedAt = nil
        receipt.backgroundTurn = nil
        receipt.continuationFailure = nil
        receipt.continuations = nil
        receipt.selectedSubmission = AgentWorkflowContinuationReceipt(
            writer: instance,
            submission: .init(kind: .submitted, nativeTurnID: turn.id, transcriptPath: turn.transcriptPath, text: turn.prompt),
            submittedAt: hookStartedAt,
            nativeStart: verifiedSubmission.nativeStart
        )
        receipts[invocationID] = receipt
        updated.pendingReceipts = receipts
        updated.runs[index] = execution.run
        if let catalog = updated.instances.firstIndex(where: { $0.matchesProcess(instance) }) {
            updated.instances[catalog].conversationID = instance.conversationID
        }
        if var history = submittedTurns[instance.id], history.runID == runID {
            history.conversationID = instance.conversationID
            history.latest = adoptedTurn
            history.paths[turn.id] = turn.transcriptPath
            submittedTurns[instance.id] = history
        }
        recordLatestConversationTurn(adoptedTurn, for: instance)
        try commit(updated)
        return .adopted(adopted)
    }

    package func load() throws -> AgentWorkflowArchive {
        if let archive {
            return archive
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            let empty = AgentWorkflowArchive(hostID: hostID)
            archive = empty
            inputGate?.reserveWorkflowAgents([])
            return empty
        }
        let rawData = try Data(contentsOf: fileURL)
        let decodeData = try Self.sanitizingRetiredTrialProjectLedger(rawData, expectedHostID: hostID)
        var loaded = try JSONDecoder().decode(AgentWorkflowArchive.self, from: decodeData)
        guard
            (1...AgentWorkflowArchive.currentSchemaVersion).contains(loaded.schemaVersion), loaded.hostID == hostID,
            Set(loaded.definitions.map(\.id)).count == loaded.definitions.count,
            Set(loaded.runs.map(\.id)).count == loaded.runs.count,
            Set(loaded.instances.map(\.id)).count == loaded.instances.count else {
            throw AgentWorkflowError("The saved workflows belong to another Host or use an unsupported format.")
        }
        let attachments = loaded.attachments ?? []
        guard Set(attachments.map(\.id)).count == attachments.count else {
            throw AgentWorkflowError("The saved workflow attachments contain duplicate identities.")
        }
        try validateConversions(in: loaded)
        if loaded.schemaVersion < 7 {
            let known = loaded.instances + loaded.runs.flatMap(\.instances)
            for index in loaded.definitions.indices {
                loaded.definitions[index].rememberTargets(from: known)
            }
        }
        // Strip any forged or accidental built-in preset definitions from persisted storage (D5).
        loaded.definitions.removeAll {
            AgentWorkflowScenario.isBuiltInDefinitionID($0.id) || $0.isBuiltIn == true
        }
        // D1 (v18 -> v19 migration): Strip legacy Room ownership and remote-Host bindings from
        // saved configurations BEFORE validating definitions, and hoist run.definition.legacyRoomID
        // into authoritative run.roomID while preserving historical runs intact.
        for index in loaded.definitions.indices {
            let migrated = loaded.definitions[index].strippingLegacyRoomOwnership()
            if migrated != loaded.definitions[index] {
                loaded.definitions[index] = migrated
            }
        }
        for index in loaded.runs.indices {
            if loaded.runs[index].roomID == nil, let legacyRoomID = loaded.runs[index].definition.legacyRoomID {
                loaded.runs[index].roomID = legacyRoomID
            }
            loaded.runs[index].definition.legacyRoomID = nil
        }
        for definition in loaded.definitions {
            try definition.validate()
            guard definition.hostID == hostID else { throw AgentWorkflowError("A saved workflow belongs to another Host.") }
        }
        for index in loaded.instances.indices {
            guard loaded.instances[index].hostID == hostID else { throw AgentWorkflowError("A saved Agent belongs to another Host.") }
            loaded.instances[index].readiness = .unavailable
            loaded.instances[index].inputIssue = nil
        }
        if var remote = loaded.remoteInstancesByHost {
            for (remoteHostID, var list) in remote {
                for idx in list.indices {
                    guard list[idx].hostID == remoteHostID else {
                        throw AgentWorkflowError("A saved remote Agent belongs to a mismatched Host.")
                    }
                    list[idx].readiness = .unavailable
                    list[idx].inputIssue = nil
                }
                remote[remoteHostID] = list
            }
            loaded.remoteInstancesByHost = remote
        }
        for index in loaded.runs.indices {
            guard loaded.runs[index].definition.hostID == hostID else { throw AgentWorkflowError("A saved run belongs to another Host.") }
            if loaded.schemaVersion < 4 {
                // Agent output sharing was removed. Discard its old references,
                // preserving input images, content outputs and native turn evidence.
                for invocationIndex in loaded.runs[index].invocations.indices {
                    let invocation = loaded.runs[index].invocations[invocationIndex]
                    guard
                        loaded.runs[index].definition.nodes.first(where: { $0.id == invocation.nodeID })?.kind == .agent,
                        let result = invocation.result, !result.attachmentIDs.isEmpty else { continue }
                    loaded.runs[index].invocations[invocationIndex].result = .init(
                        id: result.id, invocationID: result.invocationID, nativeTurnID: result.nativeTurnID,
                        text: result.text, completedAt: result.completedAt
                    )
                }
            }
            var execution = try AgentWorkflowExecution(restoring: loaded.runs[index])
            for invocation in execution.run.invocations {
                let isMultiTurnStep = execution.run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit
                    || invocation.interruptedTurnID != nil
                guard
                    isMultiTurnStep,
                    [.running, .uncertain].contains(invocation.status),
                    let turn = invocation.stepTurn, !turn.stopped,
                    let receipt = loaded.pendingReceipts?[invocation.id], receipt.stopBoundary?.nativeRecord != true,
                    let stop = receipt.completion(for: .init(nativeTurnID: turn.id, transcriptPath: turn.transcriptPath)),
                    stop.kind == .stopCandidate, !stop.hasPendingWork else { continue }
                // Older Hosts saved the Stop before marking its explicit turn stopped.
                try execution.stopStepTurn(invocationID: invocation.id, turnID: turn.id)
            }
            loaded.runs[index] = execution.run
        }
        if migrateRolesOnLoad {
            try loaded.migrateRoles(using: loaded.instancesForNames)
        }
        loaded.migrateLegacyApprovalNotifications()
        if loaded.schemaVersion < AgentWorkflowArchive.currentSchemaVersion {
            let backup = fileURL.appendingPathExtension("schema-\(loaded.schemaVersion).backup")
            if !FileManager.default.fileExists(atPath: backup.path) {
                try FileManager.default.copyItem(at: fileURL, to: backup)
            }
        }
        loaded.schemaVersion = AgentWorkflowArchive.currentSchemaVersion
        restoredPendingReceiptIDs = loaded.pendingReceipts.map { Set($0.keys) } ?? []
        try commit(loaded)
        return archive ?? loaded
    }

    /// Safely upgrades schema <= 17 workflow ledgers to schema 18 (unified Room workflows).
    /// Official released single-Host workflows and run history (which have no `projectID`)
    /// are preserved verbatim, while any retired trial Project definitions/runs carrying
    /// a non-null `projectID` are pruned instead of silently losing `projectID` and
    /// downgrading into single-Host execution.
    private static func sanitizingRetiredTrialProjectLedger(_ rawData: Data, expectedHostID: UUID) throws -> Data {
        guard
            var root = try JSONSerialization.jsonObject(with: rawData) as? [String: Any],
            let rawSchema = root["schemaVersion"] as? Int,
            rawSchema < AgentWorkflowArchive.currentSchemaVersion,
            let rawHost = root["hostID"] as? String,
            UUID(uuidString: rawHost) == expectedHostID else {
            return rawData
        }

        func hasLegacyProjectID(_ dict: [String: Any]) -> Bool {
            guard let raw = dict["projectID"] else { return false }
            return !(raw is NSNull)
        }

        var prunedAny = false
        var retiredRunIDs: Set<String> = []
        var retiredInvocationIDs: Set<String> = []

        if let rawDefs = root["definitions"] as? [[String: Any]] {
            let keptDefs = rawDefs.filter { !hasLegacyProjectID($0) }
            if keptDefs.count != rawDefs.count {
                root["definitions"] = keptDefs
                prunedAny = true
            }
        }

        if let rawRuns = root["runs"] as? [[String: Any]] {
            var keptRuns: [[String: Any]] = []
            for run in rawRuns {
                if let def = run["definition"] as? [String: Any], hasLegacyProjectID(def) {
                    prunedAny = true
                    if let runID = run["id"] as? String {
                        retiredRunIDs.insert(runID.uppercased())
                        retiredRunIDs.insert(runID.lowercased())
                    }
                    if let calls = run["invocations"] as? [[String: Any]] {
                        for call in calls {
                            if let callID = call["id"] as? String {
                                retiredInvocationIDs.insert(callID.uppercased())
                                retiredInvocationIDs.insert(callID.lowercased())
                            }
                        }
                    }
                    continue
                }
                keptRuns.append(run)
            }
            if !retiredRunIDs.isEmpty {
                root["runs"] = keptRuns
            }
        }

        guard prunedAny else {
            return rawData
        }

        func filterUUIDKeyedDict(_ key: String, removing retired: Set<String>) {
            guard let dict = root[key] as? [String: Any] else { return }
            let filtered = dict.filter { !retired.contains($0.key) && !retired.contains($0.key.uppercased()) && !retired.contains($0.key.lowercased()) }
            root[key] = filtered.isEmpty ? nil : filtered
        }

        func filterUUIDArray(_ key: String, removing retired: Set<String>) {
            guard let arr = root[key] as? [String] else { return }
            let filtered = arr.filter { !retired.contains($0) && !retired.contains($0.uppercased()) && !retired.contains($0.lowercased()) }
            root[key] = filtered.isEmpty ? nil : filtered
        }

        if !retiredRunIDs.isEmpty {
            filterUUIDArray("retainedRunIDs", removing: retiredRunIDs)
            filterUUIDKeyedDict("startSelections", removing: retiredRunIDs)
            filterUUIDKeyedDict("startLaunchSpecs", removing: retiredRunIDs)
            filterUUIDKeyedDict("startAppendedAttachmentIDs", removing: retiredRunIDs)
            filterUUIDKeyedDict("startAllowDirectoryMismatch", removing: retiredRunIDs)
            filterUUIDKeyedDict("startConfirmedDirectoryFingerprints", removing: retiredRunIDs)
            filterUUIDKeyedDict("pendingRemoteReleases", removing: retiredRunIDs)
            filterUUIDKeyedDict("notifications", removing: retiredRunIDs)
            filterUUIDKeyedDict("approvalNotifications", removing: retiredRunIDs)
            filterUUIDArray("suppressedApprovalRunIDs", removing: retiredRunIDs)
        }
        if !retiredInvocationIDs.isEmpty {
            filterUUIDKeyedDict("pendingReceipts", removing: retiredInvocationIDs)
            filterUUIDKeyedDict("earlyCompletions", removing: retiredInvocationIDs)
        }
        // Clear cached remote instances from retired trial Project runs; fresh Room workflows
        // repopulate remoteInstancesByHost on demand.
        root["remoteInstancesByHost"] = nil

        return try JSONSerialization.data(withJSONObject: root)
    }

    package func commit(
        _ updated: AgentWorkflowArchive,
        busyAutoRecycleRoleIDs: Set<UUID> = [],
        readyAutoRecycleRoleIDs: Set<UUID> = []
    ) throws {
        var updated = updated
        updated.schemaVersion = AgentWorkflowArchive.currentSchemaVersion
        var addedNotification = false
        if let previous = archive {
            for runIndex in updated.runs.indices {
                let run = updated.runs[runIndex]
                guard let old = previous.runs.first(where: { $0.id == run.id }) else { continue }
                // D2: When a run first enters a terminal state (.completed or .ended),
                // atomically enqueue auto-recycle tasks for all provisioned roles with
                // autoRecycle == true (including in-flight .launching roles).
                // User ruling (R2): if an Agent is already busy or human-taken-over at
                // terminal transition time, permanently skip recycle without queueing.
                if run.status.isTerminal, !old.status.isTerminal, var roles = run.provisionedRoles {
                    var changedRoles = false
                    var queue = updated.pendingAutoRecycles ?? []
                    let nowTimestamp = Date()
                    for (roleID, var record) in roles where record.autoRecycle == true && record.recycleStatus == nil {
                        let roleName = run.definition.agents.first(where: { $0.id == roleID })?.name ?? record.pluginID
                        let targetHostID = record.hostID ?? updated.hostID
                        let boundInstance = record.boundAgentID.flatMap { agentID in
                            run.instances.first(where: { $0.agentID == agentID })
                        }
                        let effectivePaneID = record.paneID ?? boundInstance?.paneID
                        let effectiveServerID = record.serverID ?? boundInstance?.workspacePane.serverID
                        let effectiveAgentID = record.boundAgentID ?? boundInstance?.agentID
                        let gateHumanEdit = targetHostID == updated.hostID
                            && effectivePaneID.map { inputGate?.hasHumanEdit(paneID: $0, since: record.startedAt) == true } == true
                        if record.humanTakenOver == true || gateHumanEdit {
                            record.humanTakenOver = true
                            record.recycleStatus = .skipped
                            record.recycleDetail = "Kept open because you interacted with this Agent tab."
                            roles[roleID] = record
                            changedRoles = true
                            continue
                        }
                        let liveInstance = updated.allInstances.first { candidate in
                            if let effectiveAgentID, candidate.agentID == effectiveAgentID {
                                return true
                            }
                            if
                                let effectivePaneID,
                                let effectiveServerID,
                                candidate.hostID == targetHostID,
                                candidate.paneID == effectivePaneID,
                                candidate.workspacePane.serverID == effectiveServerID {
                                return true
                            }
                            return false
                        } ?? boundInstance
                        let roleInvocationsInOld = old.invocations.filter { call in
                            old.definition.nodes.first(where: { $0.id == call.nodeID })?.agentInstanceID == roleID
                                || (effectiveAgentID != nil && old.instance(for: call)?.agentID == effectiveAgentID)
                        }
                        let hadActiveWorkAtEnd = roleInvocationsInOld.contains { call in
                            let newStatus = run.invocations.first(where: { $0.id == call.id })?.status
                            // R2: An invocation settling to .succeeded/.failed in this same commit
                            // (e.g. a normal .replyEnded final step completing the workflow) is NOT
                            // still busy at end time.
                            if newStatus == .succeeded || newStatus == .failed {
                                return false
                            }
                            if previous.unresolvedBackgroundTurn(for: call) != nil {
                                return true
                            }
                            guard old.status != .paused else { return false }
                            switch call.status {
                            case .writing,
                                 .awaitingAcceptance:
                                return true
                            case .running:
                                return call.stepTurn?.stopped != true
                            case .pending,
                                 .uncertain,
                                 .succeeded,
                                 .failed,
                                 .cancelled:
                                return false
                            }
                        }
                        let roleInvocationsInRun = run.invocations.filter { call in
                            run.definition.nodes.first(where: { $0.id == call.nodeID })?.agentInstanceID == roleID
                                || (effectiveAgentID != nil && run.instance(for: call)?.agentID == effectiveAgentID)
                        }
                        // R2: When the workflow completes cleanly and all of this role's invocations
                        // have already settled to terminal states (including earlier parallel branches
                        // whose Stop arrived before the catalog refreshed), do not permanently skip
                        // auto-recycle solely from a stale `.busy` cache; defer live `.busy` checks to
                        // `recycleLocalProvisionedPane` (which refreshes live readiness before closing).
                        let completedCleanly = run.status == .completed
                            && !hadActiveWorkAtEnd
                            && roleInvocationsInRun.contains(where: { $0.status == .succeeded })
                            && roleInvocationsInRun.allSatisfy {
                                $0.status == .succeeded || $0.status == .failed || $0.status == .cancelled
                            }
                        let confirmedReadyByLiveScan = readyAutoRecycleRoleIDs.contains(roleID)
                            && !busyAutoRecycleRoleIDs.contains(roleID)
                        let liveBusyReadiness: Bool = if confirmedReadyByLiveScan {
                            // R2: Fresh live scan immediately before manual End / rejection confirmed
                            // this role is `.ready`; do not permanently skip from stale cached `.busy`.
                            false
                        } else if let liveInstance {
                            if completedCleanly {
                                liveInstance.readiness == .awaitingHuman || liveInstance.readiness == .draft
                            } else {
                                liveInstance.readiness == .busy
                                    || liveInstance.readiness == .awaitingHuman
                                    || liveInstance.readiness == .draft
                            }
                        } else {
                            false
                        }
                        if busyAutoRecycleRoleIDs.contains(roleID) || liveBusyReadiness || hadActiveWorkAtEnd {
                            record.recycleStatus = .skipped
                            record.recycleDetail = "Kept open because the Agent was still busy when the workflow ended. Close it manually when done."
                            roles[roleID] = record
                            changedRoles = true
                            continue
                        }
                        let alreadyQueued = queue.contains {
                            $0.runID == run.id && $0.roleID == roleID && $0.creationID == record.creationID
                        }
                        if !alreadyQueued {
                            queue.append(AgentWorkflowPendingRecycle(
                                runID: run.id,
                                roleID: roleID,
                                roleName: roleName,
                                creationID: record.creationID,
                                hostID: targetHostID,
                                roomID: run.effectiveRoomID,
                                pluginID: record.pluginID,
                                paneID: effectivePaneID,
                                serverID: effectiveServerID,
                                boundAgentID: effectiveAgentID,
                                boundProcessRuntimeID: record.boundProcessRuntimeID ?? boundInstance?.processRuntimeID ?? record.observedProcessRuntimeID,
                                boundConversationID: boundInstance?.conversationID,
                                humanTakenOver: record.humanTakenOver,
                                startedAt: record.startedAt,
                                enqueuedAt: nowTimestamp,
                                retryCount: nil
                            ))
                        }
                        record.recycleStatus = .pending
                        roles[roleID] = record
                        changedRoles = true
                    }
                    if changedRoles {
                        updated.runs[runIndex].provisionedRoles = roles
                        updated.pendingAutoRecycles = queue.isEmpty ? nil : queue
                    }
                }
            }
            for run in updated.runs {
                guard let old = previous.runs.first(where: { $0.id == run.id }) else { continue }
                let kind: AgentWorkflowNotification.Kind?
                var awaitingInvocation: AgentWorkflowInvocation?
                var stalledInvocation: AgentWorkflowInvocation?
                if run.status == .completed, old.status != .completed {
                    kind = .completed
                } else if
                    run.status == .paused,
                    run.restartRecoveryPending != true,
                    old.status != .paused || old.restartRecoveryPending == true || run.issue != old.issue,
                    (run.controlRevision ?? 0) == (old.controlRevision ?? 0) {
                    kind = .attention
                } else if
                    [.running, .finishing].contains(run.status),
                    (run.controlRevision ?? 0) == (old.controlRevision ?? 0) {
                    let oldAwaiting = old.awaitingStepCompletionCalls
                    let newAwaiting = run.awaitingStepCompletionCalls
                    let addedAwaiting = newAwaiting.filter { call in
                        !oldAwaiting.contains { $0.id == call.id && $0.stepTurn?.id == call.stepTurn?.id }
                    }
                    let oldStalled = old.stalledCalls
                    let newStalled = run.stalledCalls
                    let addedStalled = newStalled.filter { call in
                        !oldStalled.contains { $0.id == call.id && $0.stalledSince == call.stalledSince }
                    }
                    let existing = updated.notifications?[run.id]
                    let existingStillWaiting = existing?.awaitingStepReply == true && existing.map { event in
                        if let id = event.invocationID {
                            return newAwaiting.contains { $0.id == id && $0.stepTurn?.id == event.stepTurnID }
                        }
                        return !newAwaiting.isEmpty
                    } == true
                    let existingStillStalled = existing?.stalledStep == true && existing.map { event in
                        if let id = event.invocationID {
                            return newStalled.contains { $0.id == id }
                        }
                        return !newStalled.isEmpty
                    } == true
                    if let target = addedAwaiting.last {
                        kind = .attention
                        awaitingInvocation = target
                    } else if existing?.awaitingStepReply == true, !existingStillWaiting, let remaining = newAwaiting.last {
                        kind = .attention
                        awaitingInvocation = remaining
                    } else if let target = addedStalled.last, !existingStillWaiting || existing?.viewedAt != nil {
                        kind = .attention
                        stalledInvocation = target
                    } else if existingStillWaiting {
                        if oldAwaiting.count != newAwaiting.count, var current = existing {
                            let targetCall = current.invocationID.flatMap { id in newAwaiting.first { $0.id == id } }
                            current.subtitle = AgentWorkflowNotification.subtitle(
                                run: run,
                                kind: current.kind,
                                hostName: notificationHostName,
                                call: targetCall,
                                awaitingStepReply: true
                            )
                            updated.notifications?[run.id] = current
                        }
                        kind = nil
                    } else if existing?.awaitingStepReply == true || existing?.stalledStep == true, !existingStillStalled, let remaining = newStalled.last {
                        kind = .attention
                        stalledInvocation = remaining
                    } else {
                        if existingStillStalled, oldStalled.count != newStalled.count, var current = existing {
                            let targetCall = current.invocationID.flatMap { id in newStalled.first { $0.id == id } }
                            current.subtitle = AgentWorkflowNotification.subtitle(
                                run: run,
                                kind: current.kind,
                                hostName: notificationHostName,
                                call: targetCall,
                                awaitingStepReply: false,
                                stalledStep: true
                            )
                            updated.notifications?[run.id] = current
                        }
                        kind = nil
                    }
                } else {
                    kind = nil
                }
                if let kind {
                    if updated.notifications == nil {
                        updated.notifications = [:]
                    }
                    let detail: String? = if let awaitingInvocation {
                        updated.pendingReceipts?[awaitingInvocation.id]?.completion?.text
                    } else if let stalledInvocation {
                        stalledInvocation.stallReason
                    } else {
                        nil
                    }
                    var notification = AgentWorkflowNotification(
                        run: run,
                        hostID: updated.hostID,
                        kind: kind,
                        hostName: notificationHostName,
                        invocationID: awaitingInvocation?.id ?? stalledInvocation?.id,
                        awaitingStepReply: awaitingInvocation != nil,
                        stalledStep: awaitingInvocation == nil && stalledInvocation != nil,
                        detail: detail
                    )
                    if kind == .completed {
                        let currentMax = max(
                            updated.completedNotificationSequence ?? 0,
                            updated.notifications?.values.compactMap(\.completionSequence).max() ?? 0
                        )
                        let nextSequence = currentMax == UInt64.max ? currentMax : currentMax + 1
                        updated.completedNotificationSequence = nextSequence
                        notification.completionSequence = nextSequence
                    }
                    updated.notifications?[run.id] = notification
                    addedNotification = true
                }
                let isAuthorizationRenewalOnly = old.status == .paused && run.status == .paused
                    && old.authorizationExpiresAt != run.authorizationExpiresAt
                    && old.issue == run.issue
                    && old.automaticRetrySuppressed == run.automaticRetrySuppressed
                if run.status == .paused, (run.controlRevision ?? 0) != (old.controlRevision ?? 0), !isAuthorizationRenewalOnly {
                    var suppressed = updated.suppressedApprovalRunIDs ?? []
                    suppressed.insert(run.id)
                    updated.suppressedApprovalRunIDs = suppressed
                }
            }
        }
        updated.notifications = updated.notifications?.filter { id, event in
            updated.runs.contains { run in
                guard run.id == id else { return false }
                if event.approvalRequestID != nil {
                    guard !run.status.isTerminal else { return false }
                    if let invocationID = event.invocationID {
                        return run.invocations.contains {
                            $0.id == invocationID && $0.round == run.round
                                && [.running, .uncertain, .awaitingAcceptance].contains($0.status)
                        }
                    }
                    return true
                }
                if event.kind == .completed || run.status == .paused {
                    return true
                }
                if event.awaitingStepReply == true {
                    if let invocationID = event.invocationID {
                        return run.awaitingStepCompletionCalls.contains { $0.id == invocationID && $0.stepTurn?.id == event.stepTurnID }
                    }
                    return run.hasAwaitingStepCompletion
                }
                if event.stalledStep == true {
                    if let invocationID = event.invocationID {
                        return run.stalledCalls.contains { $0.id == invocationID }
                    }
                    return run.hasStalledStep
                }
                return false
            }
        }
        if let approvals = updated.approvalNotifications {
            var retained: [UUID: [AgentWorkflowNotification]] = [:]
            for (id, events) in approvals {
                guard let run = updated.runs.first(where: { $0.id == id }), !run.status.isTerminal else { continue }
                let valid = events.filter { event in
                    guard event.approvalRequestID != nil else { return false }
                    if let invocationID = event.invocationID {
                        return run.invocations.contains {
                            $0.id == invocationID && $0.round == run.round
                                && [.running, .uncertain, .awaitingAcceptance].contains($0.status)
                        }
                    }
                    return true
                }
                if !valid.isEmpty {
                    retained[id] = valid
                }
            }
            updated.approvalNotifications = retained.isEmpty ? nil : retained
        }
        if let suppressed = updated.suppressedApprovalRunIDs {
            let retained = suppressed.filter { id in
                updated.runs.contains { $0.id == id && $0.status == .paused }
            }
            updated.suppressedApprovalRunIDs = retained.isEmpty ? nil : retained
        }
        let previousActiveApprovalIDs = Set(archive?.runs.flatMap { archive?.activeApprovalNotifications(for: $0).map(\.id) ?? [] } ?? [])
        let updatedActiveApprovalIDs = Set(updated.runs.flatMap { updated.activeApprovalNotifications(for: $0).map(\.id) })
        if !updatedActiveApprovalIDs.subtracting(previousActiveApprovalIDs).isEmpty {
            addedNotification = true
        }
        if let receipts = updated.pendingReceipts {
            let waiting = Set(updated.runs.flatMap { run in
                run.invocations.filter {
                    [.writing, .awaitingAcceptance, .uncertain, .running].contains($0.status)
                }.map(\.id)
            })
            let retained = receipts.filter { waiting.contains($0.key) }
            updated.pendingReceipts = retained.isEmpty ? nil : retained
        }
        if let early = updated.earlyCompletions {
            let waiting = Set(updated.runs.flatMap(\.invocations).filter {
                [.writing, .awaitingAcceptance, .uncertain, .running].contains($0.status)
            }.map(\.id))
            let retained = early.filter { waiting.contains($0.key) }
            updated.earlyCompletions = retained.isEmpty ? nil : retained
        }
        guard updated != archive else { return }
        var claims = automaticResumeClaims
        var pendingClaims = pendingFailureClaims
        var failedIDs: Set<UUID> = []
        let activeWaitingIDs = Set(updated.runs.filter { !$0.status.isTerminal }.flatMap(\.invocations).filter {
            [.writing, .awaitingAcceptance, .uncertain, .running].contains($0.status)
        }.map(\.id))
        for run in updated.runs where !run.status.isTerminal {
            for call in run.invocations where call.status == .failed && call.automaticResumeAttempted != true {
                failedIDs.insert(call.id)
                guard
                    claims[call.id] == nil, let inputGate, let previous = archive?.runs.first(where: { $0.id == run.id }),
                    previous.invocations.first(where: { $0.id == call.id })?.status != .failed,
                    let instance = run.instance(for: call) else { continue }
                // Capture before persisting the failure, not at the later recovery poll.
                // When settling a failure that originated before Host restart (persisted receipt or
                // restart-recovery settlement without an in-process pendingFailureClaim), bind to the
                // boot baseline generation so any post-restart human edit still invalidates auto-retry.
                let settledAcrossRestart = previous.restartRecoveryPending == true
                    || restoredPendingReceiptIDs.contains(call.id)
                let fallbackClaim = settledAcrossRestart
                    ? bootInputClaim(for: instance.paneID)
                    : inputGate.claim(paneID: instance.paneID)
                claims[call.id] = pendingClaims.removeValue(forKey: call.id) ?? fallbackClaim
            }
        }
        let needsDiskWrite = !hasPersistedArchive || archive.map { !Self.hasSameDurableArchive(updated, $0) } ?? true
        if needsDiskWrite {
            let data = try JSONEncoder().encode(updated)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: fileURL, options: .atomic)
            hasPersistedArchive = true
        }
        // Automatic recovery already runs while paused. An operator pause changes
        // the control revision even though the run's status stays the same.
        for (id, pending) in folderTrustWrites {
            let valid = updated.runs.contains { run in
                AgentWorkflowAutoResume.owns(pending.candidate, in: run) && updated.pendingFailure(in: run) == nil
            }
            if !valid {
                pending.authorization.revoke()
                folderTrustWrites.removeValue(forKey: id)
            }
        }
        for (id, pending) in resumeFeedbackWrites {
            let valid = updated.runs.contains { run in
                run.id == pending.runID
                    && run.status == .paused
                    && run.pendingApproval == nil
                    && !run.hasUnresolvedApprovedAction
                    && run.automaticRetrySuppressed != true
                    && run.controlRevision == pending.controlRevision
                    && updated.pendingFailure(in: run) == nil
                    && run.invocations.contains { $0.id == id && $0.status == .failed && $0.automaticResumeAttempted == true }
            }
            if !valid {
                pending.authorization.revoke()
                resumeFeedbackWrites.removeValue(forKey: id)
            }
        }
        for (creationID, pending) in provisioningFolderTrustWrites {
            let valid = updated.runs.contains { run in
                run.id == pending.runID
                    && run.status == .running
                    && (run.controlRevision ?? 0) == pending.expectedControlRevision
                    && run.provisionedRoles?[pending.roleID]?.creationID == creationID
                    && run.provisionedRoles?[pending.roleID]?.status == .launching
            }
            if !valid {
                pending.authorization.revoke()
                provisioningFolderTrustWrites.removeValue(forKey: creationID)
            }
        }
        archive = updated
        inputGate?.reserveWorkflowAgents(Set(updated.runs.filter { !$0.status.isTerminal }.flatMap(\.instances).map(\.agentID)))
        automaticResumeClaims = claims.filter { failedIDs.contains($0.key) }
        pendingFailureClaims = pendingClaims.filter { activeWaitingIDs.contains($0.key) }
        restoredPendingReceiptIDs.formIntersection(activeWaitingIDs)
        resumedInputs = resumedInputs.filter { id, saved in
            updated.runs.contains {
                $0.id == id && !$0.status.isTerminal && $0.automaticRetrySuppressed != true
                    && $0.controlRevision == saved.controlRevision && $0.round == saved.round
            }
        }
        if addedNotification {
            onNotificationPending()
        }
        let activeInstances = Set(updated.instances.map(\.id))
        let activeRuns = Set(updated.runs.filter { !$0.status.isTerminal }.map(\.id))
        let activeAgents = Set(updated.runs.filter { !$0.status.isTerminal }.flatMap(\.instances).map(\.agentID))
        submittedTurns = submittedTurns.filter { activeInstances.contains($0.key) && activeRuns.contains($0.value.runID) }
        latestConversationTurns = latestConversationTurns.filter { activeAgents.contains($0.key) }
        for observer in observers.values {
            observer.yield(())
        }
        let writable = Set(updated.runs.filter { $0.status == .running }.flatMap { run in
            let execution = try? AgentWorkflowExecution(validating: run)
            return run.invocations.compactMap { invocation -> UUID? in
                guard invocation.status == .writing else { return nil }
                if let execution, execution.hasPublisherDirectoryDependency(for: invocation.nodeID) {
                    do {
                        try execution.validateCurrentPublisherDirectory(for: invocation)
                    } catch {
                        return nil
                    }
                }
                return invocation.id
            }
        })
        for (id, authorization) in writeAuthorizations where !writable.contains(id) {
            authorization.revoke()
            writeAuthorizations.removeValue(forKey: id)
        }
        for (id, pending) in feedbackWrites {
            // A slow redraw must not authorize another Skip on the next poll.
            // Transient input feedback and labels do not revoke an unspent Skip.
            let valid = updated.runs.contains { run in
                run.status == .paused && run.revision == pending.revision && updated.pendingFailure(in: run) == nil
                    && run.invocations.contains { $0.id == id && $0.status == .failed }
                    && updated.instances.contains {
                        $0.matchesBinding(pending.instance) && $0.paneID == pending.instance.paneID
                            && $0.workingDirectory.utf8.elementsEqual(pending.instance.workingDirectory.utf8)
                            && $0.capabilities == pending.instance.capabilities
                            && $0.readiness == .unavailable && $0.capabilityIssue == nil
                    }
            }
            if !valid {
                pending.authorization.revoke()
            }
            if !failedIDs.contains(id) {
                feedbackWrites.removeValue(forKey: id)
            }
        }
        for (id, pending) in continuationAuthorizations {
            let valid = updated.runs.contains { run in
                run.status == .running && run.instances.contains { $0.matchesBinding(pending.instance) }
                    && updated.instances.contains { $0.matchesBinding(pending.instance) && $0.readiness == .ready }
                    && run.invocations.contains {
                        $0.id == id && $0.status == .running && $0.stepTurn?.id == pending.turnID
                            && $0.stepTurn?.completionRequested == false && $0.continuationTurnID == pending.turnID
                            && $0.continuationInstance?.matchesBinding(pending.instance) == true
                    }
            }
            if !valid {
                pending.authorization.revoke()
                continuationAuthorizations.removeValue(forKey: id)
            }
        }
        for (id, var pending) in checkInAuthorizations where !pending.revoked {
            let allowedTurnID = pending.expectedLatestTurn?.nativeTurnID ?? pending.resultTurnID
            let allowedPath = pending.expectedLatestTurn?.transcriptPath ?? pending.transcriptPath
            let valid = updated.runs.contains { run in
                run.status == .running && updated.pendingFailure(in: run) == nil
                    && run.finishRequest?.invocationID != id
                    && run.loopExitRequest?.invocationID != id
                    && !updated.hasActiveApproval(for: id, agentID: pending.instance.agentID, in: run)
                    && !isConversationSuperseded(for: pending.instance, expectedTurnID: allowedTurnID, expectedPath: allowedPath)
                    && (pending.expectedLatestTurn == nil || !Self.hasOtherActiveRun(on: pending.instance, excludingRunID: run.id, in: updated))
                    && run.instances.contains { $0.matchesBinding(pending.instance) }
                    && updated.instances.contains {
                        $0.matchesBinding(pending.instance)
                            && (pending.expectedLatestTurn != nil
                                ? $0.readiness == .ready
                                : ($0.readiness != .unavailable && $0.readiness != .awaitingHuman && $0.readiness != .draft))
                    }
                    && run.invocations.contains { call in
                        call.id == id && call.status == .running
                            && call.resultTurnID == pending.resultTurnID
                            && call.resultTranscriptPath == pending.transcriptPath
                            && call.stepTurn?.stopped != true
                            && call.stepTurn?.completionRequested != true
                            && call.hasAskedQuestion != true
                            && call.checkInPending == true
                            && !updated.hasPendingFinalCompletion(for: call)
                            && updated.pendingReceipts?[id]?.completion == pending.expectedCompletion
                            && updated.pendingReceipts?[id]?.backgroundTurn == pending.expectedBackgroundTurn
                    }
            }
            if !valid {
                pending.authorization.revoke()
                pending.revoked = true
                checkInAuthorizations[id] = pending
            }
        }
    }
}

package extension AgentWorkflowRun {
    func hasAskedQuestion(for instance: AgentWorkflowInstance) -> Bool {
        !status.isTerminal && instances.contains { $0.matchesBinding(instance) }
            && invocations.contains {
                $0.delivery.toAgentID == instance.id && $0.hasAskedQuestion == true
                    && [.writing, .awaitingAcceptance, .running].contains($0.status)
            }
    }
}
