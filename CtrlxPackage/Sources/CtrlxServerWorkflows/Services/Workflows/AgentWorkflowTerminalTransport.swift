import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Snapshot identity captured during workflow `prepare` and revalidated during
/// `write` so model configuration never adopts a conversation switched in between.
package struct PreparedModelTarget: Sendable, Equatable {
    package let runtimeID: String
    package let conversationID: String
    package let expectedSelection: AgentModelSelection?

    package init(runtimeID: String, conversationID: String, expectedSelection: AgentModelSelection? = nil) {
        self.runtimeID = runtimeID
        self.conversationID = conversationID
        self.expectedSelection = expectedSelection
    }
}

/// Used only while the workflow transport owns the pane's input queue.
package struct AgentWorkflowModelInput: Sendable {
    package let claim: AgentWorkflowInputGate.Claim
    package let authorization: AgentWorkflowWriteAuthorization
    package let target: PreparedModelTarget?

    package init(
        claim: AgentWorkflowInputGate.Claim,
        authorization: AgentWorkflowWriteAuthorization,
        target: PreparedModelTarget? = nil
    ) {
        self.claim = claim
        self.authorization = authorization
        self.target = target
    }
}

/// Keeps preparation outside the input queue. The final identity/readiness
/// inspection and paste/submit share the same queue as human input.
@MainActor
final package class AgentWorkflowTerminalTransport {
    private struct Prepared {
        package let claim: AgentWorkflowInputGate.Claim
        package let automaticInput: AgentWorkflowStore.AutomaticInput?
        package let file: URL
        package let images: [URL]
        package let modelSelection: AgentModelSelection?
        package let modelTarget: PreparedModelTarget?
    }

    private let store: AgentWorkflowStore
    private let checkInputOwner: @Sendable (AgentID) async throws -> Void
    private let writer: AgentInputWriter
    private let gate: AgentWorkflowInputGate
    private let files: AgentInputFiles
    private let attachmentReader = AgentWorkflowAttachmentReader()
    private let inspect: @MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    private let inspectForFollowUp: @MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    private let provider: @Sendable (String) async -> (any AgentWorkflowProviding)?
    private let agentActivityAt: (@MainActor @Sendable (AgentWorkflowInstance) -> Date?)?
    private let submit: @MainActor @Sendable (AgentWorkflowInstance, URL, [URL], @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void, @escaping @MainActor @Sendable ([Int]) async throws -> Void) async throws -> Void
    private let onFailure: @Sendable (String) -> Void
    private let configureModel: @MainActor @Sendable (AgentWorkflowInstance, AgentModelSelection, AgentWorkflowModelInput) async throws -> Void
    private let loadModels: @MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentModelSnapshot
    private var prepared: [UUID: Prepared] = [:]

    package init(
        store: AgentWorkflowStore,
        gate: AgentWorkflowInputGate,
        temporaryDirectory: URL,
        inspect: @escaping @MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance,
        inspectForFollowUp: (@MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance)? = nil,
        provider: @escaping @Sendable (String) async -> (any AgentWorkflowProviding)? = { _ in nil },
        agentActivityAt: (@MainActor @Sendable (AgentWorkflowInstance) -> Date?)? = nil,
        checkInputOwner: @escaping @Sendable (AgentID) async throws -> Void = { _ in },
        loadModels: @escaping @MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentModelSnapshot = { instance in
            AgentModelSnapshot(
                runtimeID: instance.processRuntimeID,
                models: [],
                selection: nil,
                unavailableReason: nil,
                conversationID: instance.conversationID.isEmpty ? nil : instance.conversationID
            )
        },
        configureModel: @escaping @MainActor @Sendable (AgentWorkflowInstance, AgentModelSelection, AgentWorkflowModelInput) async throws -> Void = { _, _, _ in throw AgentWorkflowError("This Agent does not support step model selection.") },
        submit: @escaping @MainActor @Sendable (AgentWorkflowInstance, URL, [URL], @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void, @escaping @MainActor @Sendable ([Int]) async throws -> Void) async throws -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.checkInputOwner = checkInputOwner
        self.gate = gate
        self.writer = AgentInputWriter(
            gate: gate,
            inspect: { instance in
                do {
                    return try await inspect(instance)
                } catch let error as AgentWorkflowInspectionUnavailable {
                    throw AgentWorkflowRetryDeferredError(reason: error.localizedDescription)
                }
            },
            submit: submit
        )
        self.files = AgentInputFiles(directory: temporaryDirectory)
        self.inspect = inspect
        self.inspectForFollowUp = inspectForFollowUp ?? inspect
        self.provider = provider
        self.agentActivityAt = agentActivityAt
        self.configureModel = configureModel
        self.loadModels = loadModels
        self.submit = submit
        self.onFailure = onFailure
    }

    package var transport: AgentWorkflowTransport {
        .init(
            inspect: { try await self.inspect($0) },
            prepare: { try await self.prepare($0, instance: $1) },
            write: { try await self.write($0, instance: $1) },
            writeWithDeadlineCheck: { try await self.write($0, instance: $1, beforeSubmit: $2) },
            discard: { await self.discard($0) }
        )
    }

    package func resumeStep(_ invocation: AgentWorkflowInvocation, instance: AgentWorkflowInstance) async throws {
        guard let definition = try await store.snapshot().runs.first(where: { $0.id == invocation.delivery.runID })?.definition else {
            throw AgentWorkflowError("The workflow run no longer exists.")
        }
        let text = AgentWorkflowPrompt.continuation(definition: definition, nodeID: invocation.nodeID, invocationID: invocation.id)
        guard let limit = instance.capabilities?.maximumInputBytes, text.utf8.count <= limit else {
            throw AgentWorkflowError("The continuation exceeds this Agent's input limit. Nothing was sent.")
        }
        let claim = gate.claim(paneID: instance.paneID)
        let file = try await files.create(text)
        var authorization: AgentWorkflowWriteAuthorization?
        var written = false
        var failure: (any Error)?
        do {
            try await gate.workflow(claim) { @MainActor in
                let live = try await self.inspect(instance)
                guard live.matchesBinding(instance) else {
                    throw AgentWorkflowError("The Agent changed. No continuation was sent.")
                }
                guard live.readiness == .ready else { return }
                try await self.checkInputOwner(live.agentID)
                guard let permit = try await self.store.authorizeContinuation(invocation, instance: live) else { return }
                authorization = permit
                try await self.submit(live, file, [], { launch in
                    try Task.checkCancellation()
                    try self.gate.validate(claim)
                    try permit.perform {
                        written = true
                        try launch()
                    }
                }, { _ in })
            }
        } catch let error as AgentWorkflowRetryDeferredError {
            if !written {
                failure = AgentWorkflowInputNotWritten(reason: error.reason)
            } else {
                failure = AgentWorkflowError(error.reason)
            }
        } catch let error as AgentWorkflowInputNotWritten {
            written = false
            failure = error
        } catch {
            failure = error
        }
        if let authorization {
            do { try await store.finishContinuation(invocation, authorization: authorization, written: written) }
            catch {
                failure = error
                onFailure("Could not save the workflow continuation outcome: \(error.localizedDescription)")
            }
        }
        do {
            try await files.remove(file)
        } catch {
            onFailure("Could not remove a workflow continuation input: \(error.localizedDescription)")
        }
        if let failure {
            throw failure
        }
    }

    package struct ExpectedTurn: Equatable, Sendable {
        package let resultTurnID: String?
        package let transcriptPath: String?
        package let completionHookStartedAt: Date?
        package let resumedHookStartedAt: Date?
        package let completion: PluginWorkflowEvent?
        package let backgroundTurn: PluginWorkflowTurn?
        package let checkInCount: Int?
        package let consecutiveAutomaticCheckInCount: Int?
        package let stepAutomaticCheckInCount: Int?
        package let hasCheckInCounts: Bool
        package let transcriptByteCount: UInt64?
        package let transcriptModifiedAt: Date?
        package let transcriptFileID: AgentWorkflowActivitySample.TranscriptFileID?
        package let hasTranscriptStats: Bool
        package let paneInputGeneration: UInt64?
        package let lastAgentActivityAt: Date?
        package let hasAgentActivityExpectation: Bool

        package init(
            resultTurnID: String?,
            transcriptPath: String?,
            completionHookStartedAt: Date? = nil,
            resumedHookStartedAt: Date? = nil,
            completion: PluginWorkflowEvent? = nil,
            backgroundTurn: PluginWorkflowTurn? = nil,
            checkInCount: Int? = nil,
            consecutiveAutomaticCheckInCount: Int? = nil,
            stepAutomaticCheckInCount: Int? = nil,
            hasCheckInCounts: Bool = false,
            transcriptByteCount: UInt64? = nil,
            transcriptModifiedAt: Date? = nil,
            transcriptFileID: AgentWorkflowActivitySample.TranscriptFileID? = nil,
            hasTranscriptStats: Bool = false,
            paneInputGeneration: UInt64? = nil,
            lastAgentActivityAt: Date? = nil,
            hasAgentActivityExpectation: Bool = false
        ) {
            self.resultTurnID = resultTurnID
            self.transcriptPath = transcriptPath
            self.completionHookStartedAt = completionHookStartedAt
            self.resumedHookStartedAt = resumedHookStartedAt
            self.completion = completion
            self.backgroundTurn = backgroundTurn
            self.checkInCount = checkInCount
            self.consecutiveAutomaticCheckInCount = consecutiveAutomaticCheckInCount
            self.stepAutomaticCheckInCount = stepAutomaticCheckInCount
            self.hasCheckInCounts = hasCheckInCounts
            self.transcriptByteCount = transcriptByteCount
            self.transcriptModifiedAt = transcriptModifiedAt
            self.transcriptFileID = transcriptFileID
            self.hasTranscriptStats = hasTranscriptStats
            self.paneInputGeneration = paneInputGeneration
            self.lastAgentActivityAt = lastAgentActivityAt
            self.hasAgentActivityExpectation = hasAgentActivityExpectation
        }

        package var withoutActivitySignals: Self {
            Self(
                resultTurnID: resultTurnID,
                transcriptPath: transcriptPath,
                completionHookStartedAt: completionHookStartedAt,
                resumedHookStartedAt: resumedHookStartedAt,
                completion: completion,
                backgroundTurn: backgroundTurn,
                checkInCount: checkInCount,
                consecutiveAutomaticCheckInCount: consecutiveAutomaticCheckInCount,
                stepAutomaticCheckInCount: stepAutomaticCheckInCount,
                hasCheckInCounts: hasCheckInCounts
            )
        }

        package func matches(
            invocation: AgentWorkflowInvocation,
            receipt: AgentWorkflowPendingReceipt?,
            run: AgentWorkflowRun? = nil,
            paneID: String? = nil,
            inputGate: AgentWorkflowInputGate? = nil
        ) -> Bool {
            guard
                invocation.resultTurnID == resultTurnID,
                invocation.resultTranscriptPath == transcriptPath,
                receipt?.completionHookStartedAt == completionHookStartedAt,
                receipt?.resumedHookStartedAt == resumedHookStartedAt,
                receipt?.completion == completion,
                receipt?.backgroundTurn == backgroundTurn else {
                return false
            }
            if hasCheckInCounts {
                guard
                    (invocation.checkInCount ?? 0) == (checkInCount ?? 0),
                    invocation.effectiveConsecutiveAutomaticCheckInCount == (consecutiveAutomaticCheckInCount ?? 0) else {
                    return false
                }
                if let stepAutomaticCheckInCount, let run {
                    guard run.automaticCheckInCount(forNodeID: invocation.nodeID, round: invocation.round) == stepAutomaticCheckInCount else {
                        return false
                    }
                }
            }
            if let paneInputGeneration, let paneID, let inputGate {
                guard inputGate.claim(paneID: paneID).generation == paneInputGeneration else {
                    return false
                }
            }
            guard hasTranscriptStats, let path = invocation.resultTranscriptPath, !path.isEmpty else {
                return true
            }
            let currentStats = AgentWorkflowActivitySample.transcriptStats(atPath: path)
            if let transcriptFileID, currentStats.fileID != transcriptFileID {
                return false
            }
            return currentStats.byteCount == transcriptByteCount && currentStats.modifiedAt == transcriptModifiedAt
        }
    }

    package struct CheckInRequest: Equatable, Sendable {
        package let silenceMinutes: Int?
        package let isBackgroundWait: Bool
        package let isAutomatic: Bool
        package let maxAutomaticCheckIns: Int?
        package let hardMaxAutomaticCheckIns: Int?
        package let expectedTurn: ExpectedTurn?
        package let initialLatestConversationTurn: PluginWorkflowTurn?
        package let now: Date
        package let verifyPaneActivity: (@Sendable () async -> Bool)?

        package init(
            silenceMinutes: Int? = nil,
            isBackgroundWait: Bool = false,
            isAutomatic: Bool = true,
            maxAutomaticCheckIns: Int? = nil,
            hardMaxAutomaticCheckIns: Int? = nil,
            expectedTurn: ExpectedTurn? = nil,
            initialLatestConversationTurn: PluginWorkflowTurn? = nil,
            now: Date = Date(),
            verifyPaneActivity: (@Sendable () async -> Bool)? = nil
        ) {
            self.silenceMinutes = silenceMinutes
            self.isBackgroundWait = isBackgroundWait
            self.isAutomatic = isAutomatic
            self.maxAutomaticCheckIns = maxAutomaticCheckIns
            self.hardMaxAutomaticCheckIns = hardMaxAutomaticCheckIns
            self.expectedTurn = expectedTurn
            self.initialLatestConversationTurn = initialLatestConversationTurn
            self.now = now
            self.verifyPaneActivity = verifyPaneActivity
        }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.silenceMinutes == rhs.silenceMinutes
                && lhs.isBackgroundWait == rhs.isBackgroundWait
                && lhs.isAutomatic == rhs.isAutomatic
                && lhs.maxAutomaticCheckIns == rhs.maxAutomaticCheckIns
                && lhs.hardMaxAutomaticCheckIns == rhs.hardMaxAutomaticCheckIns
                && lhs.expectedTurn == rhs.expectedTurn
                && lhs.initialLatestConversationTurn == rhs.initialLatestConversationTurn
                && lhs.now == rhs.now
        }
    }

    package enum CheckInOutcome: Equatable, Sendable {
        case sent
        case stale
        case incompleteTranscript
        case superseded
        case notReady(AgentWorkflowReadiness, String?)
    }

    private struct CheckInStaleBeforeLaunch: Error { }

    private func hasExternalPaneActivityChanged(
        for instance: AgentWorkflowInstance,
        expected: ExpectedTurn?,
        fallbackGeneration: UInt64? = nil
    ) -> Bool {
        if let expectedGeneration = expected?.paneInputGeneration ?? fallbackGeneration {
            if gate.claim(paneID: instance.paneID).generation != expectedGeneration {
                return true
            }
        }
        if
            let expected, expected.hasAgentActivityExpectation,
            let agentActivityAt,
            agentActivityAt(instance) != expected.lastAgentActivityAt {
            return true
        }
        return false
    }

    private struct CheckInOwnershipContext: Sendable {
        package let plugin: any AgentWorkflowProviding
        package let conversationID: String
        package let turn: PluginWorkflowTurn
        package let prompt: String
        package let hookStartedAt: Date?
        package let nativeStart: AgentWorkflowTranscriptFile.SubmissionBoundary?

        package func checkOwnership() async throws -> AgentWorkflowTranscriptFile.SubmissionOwnership? {
            let parser = plugin.workflowTranscript(
                conversationID: conversationID,
                nativeTurnID: turn.nativeTurnID,
                prompt: prompt,
                candidate: ""
            )
            do {
                let transcript = try AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: parser)
                return try await transcript.submissionOwnership(
                    of: turn,
                    hookStartedAt: hookStartedAt,
                    nativeStart: nativeStart
                )
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return nativeStart == nil ? nil : .invalidated
            }
        }

        package func verifyOriginalDelivery(matching original: AgentWorkflowTranscriptFile.VerifiedSubmission, revisionOf latest: AgentWorkflowTranscriptFile.VerifiedSubmission) async throws -> Bool {
            let parser = plugin.workflowTranscript(
                conversationID: conversationID,
                nativeTurnID: turn.nativeTurnID,
                prompt: prompt,
                candidate: ""
            )
            guard !parser.startMarkers.isEmpty else { return true }
            let anchor = original.nativeStart.map {
                AgentWorkflowTranscriptFile.SubmissionAnchor(
                    turnID: turn.nativeTurnID,
                    boundary: $0,
                    hookStartedAt: hookStartedAt
                )
            }
            do {
                let transcript = try AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: parser, submissionAnchor: anchor)
                guard
                    let delivery = try await transcript.verifyDelivery(turn, input: prompt),
                    delivery.hasSameRevision(as: latest),
                    let deliveryStart = delivery.nativeStart,
                    let originalStart = original.nativeStart,
                    deliveryStart.identifies(originalStart) else {
                    return false
                }
                return true
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return false
            }
        }
    }

    /// Sends a structured progress check-in into a running step's open composer
    /// (bypassing `.working` state via `inspectForFollowUp` while still enforcing
    /// empty prompt, no draft, no open dialog/question, and `AgentWorkflowInputGate`).
    package func checkInStep(
        _ invocation: AgentWorkflowInvocation,
        instance: AgentWorkflowInstance,
        request: CheckInRequest
    ) async throws -> CheckInOutcome {
        guard let definition = try await store.snapshot().runs.first(where: { $0.id == invocation.delivery.runID })?.definition else {
            throw AgentWorkflowError("The workflow run no longer exists.")
        }
        guard !definition.requiresApproval(invocation.nodeID) else {
            throw AgentWorkflowError("Protected approval actions cannot receive progress check-ins. Check the Agent tab directly.")
        }
        let text = AgentWorkflowPrompt.progressCheckIn(
            definition: definition,
            nodeID: invocation.nodeID,
            invocationID: invocation.id,
            silenceMinutes: request.silenceMinutes,
            isBackgroundWait: request.isBackgroundWait
        )
        guard let limit = instance.capabilities?.maximumInputBytes, text.utf8.count <= limit else {
            throw AgentWorkflowError("The progress check-in exceeds this Agent's input limit. Nothing was sent.")
        }
        let claim = gate.claim(paneID: instance.paneID)
        if request.isAutomatic {
            if hasExternalPaneActivityChanged(for: instance, expected: request.expectedTurn) {
                return .stale
            }
            if let verifyPaneActivity = request.verifyPaneActivity, await !verifyPaneActivity() {
                return .stale
            }
        }
        let file = try await files.create(text)
        var authorization: AgentWorkflowWriteAuthorization?
        var written = false
        var outcome: CheckInOutcome = .sent
        var failure: (any Error)?
        var ownershipContext: CheckInOwnershipContext?
        var checkedInstance = instance
        var checkedTurnID = request.expectedTurn?.resultTurnID ?? invocation.resultTurnID
        var checkedPath = request.expectedTurn?.transcriptPath ?? invocation.resultTranscriptPath
        var expectedLatestTurn: PluginWorkflowTurn?
        do {
            try await gate.workflow(claim) { @MainActor in
                var live = try await self.inspectForFollowUp(instance)
                guard live.matchesBinding(instance) else {
                    throw AgentWorkflowError("The Agent changed. No progress check-in was sent.")
                }
                guard live.readiness == .ready else {
                    if request.isAutomatic {
                        if self.hasExternalPaneActivityChanged(for: live, expected: request.expectedTurn, fallbackGeneration: claim.generation) {
                            outcome = .stale
                            return
                        }
                        if let verifyPaneActivity = request.verifyPaneActivity, await !verifyPaneActivity() {
                            outcome = .stale
                            return
                        }
                    }
                    outcome = .notReady(live.readiness, live.inputIssue)
                    return
                }
                try await self.checkInputOwner(live.agentID)
                checkedInstance = live
                let archive = try await self.store.snapshot()
                let turnID = request.expectedTurn?.resultTurnID ?? invocation.resultTurnID
                let path = request.expectedTurn?.transcriptPath ?? invocation.resultTranscriptPath
                checkedTurnID = turnID
                checkedPath = path
                let storedCall = archive.runs.first(where: { $0.id == invocation.delivery.runID })?
                    .invocations.first(where: { $0.id == invocation.id })
                if
                    let storedCall,
                    archive.hasPendingFinalCompletion(for: storedCall)
                    || storedCall.resultTurnID != turnID
                    || storedCall.resultTranscriptPath != path {
                    outcome = .stale
                    return
                }
                var verifiedOwnership: AgentWorkflowTranscriptFile.VerifiedSubmission?
                if
                    let turnID, !turnID.isEmpty,
                    let path, !path.isEmpty,
                    let plugin = await self.provider(live.pluginID) {
                    let activeCall = storedCall ?? invocation
                    let prompt = activeCall.stepTurn?.prompt ?? activeCall.submissionText(pluginID: live.pluginID)
                    let reference = archive.pendingReceipts?[invocation.id]?.submissionReference(for: activeCall, pluginID: live.pluginID)
                    let context = CheckInOwnershipContext(
                        plugin: plugin,
                        conversationID: live.conversationID,
                        turn: .init(nativeTurnID: turnID, transcriptPath: path),
                        prompt: prompt,
                        hookStartedAt: reference?.hookStartedAt,
                        nativeStart: reference?.nativeStart
                    )
                    ownershipContext = context
                    switch try await context.checkOwnership() {
                    case let .current(verified):
                        verifiedOwnership = verified
                    case let .followedByLaterSubmission(original, latest):
                        guard !request.isAutomatic else {
                            outcome = .superseded
                            return
                        }
                        if let initialLatest = request.initialLatestConversationTurn, initialLatest != latest.turn {
                            outcome = .superseded
                            return
                        }
                        guard try await context.verifyOriginalDelivery(matching: original, revisionOf: latest) else {
                            outcome = .superseded
                            return
                        }
                        // Manual takeover after a later human turn requires genuine idle `.ready`
                        // readiness (not just open composer during active work).
                        let strictLive = try await self.inspect(instance)
                        guard strictLive.matchesBinding(live) else {
                            throw AgentWorkflowError("The Agent changed. No progress check-in was sent.")
                        }
                        guard strictLive.readiness == .ready else {
                            outcome = .superseded
                            return
                        }
                        try await self.checkInputOwner(strictLive.agentID)
                        live = strictLive
                        checkedInstance = strictLive
                        verifiedOwnership = latest
                        expectedLatestTurn = latest.turn
                    case .invalidated:
                        outcome = .superseded
                        return
                    case .unstable:
                        outcome = .incompleteTranscript
                        return
                    case nil:
                        break
                    }
                }
                if request.isAutomatic {
                    if self.hasExternalPaneActivityChanged(for: live, expected: request.expectedTurn, fallbackGeneration: claim.generation) {
                        outcome = .stale
                        return
                    }
                    if let verifyPaneActivity = request.verifyPaneActivity, await !verifyPaneActivity() {
                        outcome = .stale
                        return
                    }
                }
                let preAuthStats: (path: String, byteCount: UInt64?, modifiedAt: Date?, fileID: AgentWorkflowActivitySample.TranscriptFileID?)? = if
                    verifiedOwnership == nil,
                    let path, !path.isEmpty,
                    request.expectedTurn?.hasTranscriptStats != true {
                    {
                        let stats = AgentWorkflowActivitySample.transcriptStats(atPath: path)
                        return (path, stats.byteCount, stats.modifiedAt, stats.fileID)
                    }()
                } else {
                    nil
                }
                let authResult = try await self.store.authorizeCheckIn(
                    invocation,
                    instance: live,
                    prompt: text,
                    isAutomatic: request.isAutomatic,
                    maxAutomaticCheckIns: request.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: request.hardMaxAutomaticCheckIns,
                    expectedTurn: request.expectedTurn,
                    expectedLatestTurn: expectedLatestTurn,
                    now: request.now
                )
                let permit: AgentWorkflowWriteAuthorization
                switch authResult {
                case let .authorized(issued):
                    permit = issued
                case .stale:
                    outcome = .stale
                    return
                case .superseded:
                    outcome = .superseded
                    return
                }
                authorization = permit
                let expectedStats: (path: String, byteCount: UInt64?, modifiedAt: Date?, fileID: AgentWorkflowActivitySample.TranscriptFileID?)? = if
                    let expected = request.expectedTurn, expected.hasTranscriptStats,
                    let path = expected.transcriptPath ?? invocation.resultTranscriptPath, !path.isEmpty {
                    (path, expected.transcriptByteCount, expected.transcriptModifiedAt, expected.transcriptFileID)
                } else {
                    preAuthStats
                }
                try await self.submit(live, file, [], { launch in
                    try Task.checkCancellation()
                    if
                        request.isAutomatic,
                        self.hasExternalPaneActivityChanged(for: live, expected: request.expectedTurn, fallbackGeneration: claim.generation) {
                        throw CheckInStaleBeforeLaunch()
                    }
                    try self.gate.validate(claim)
                    if let verifiedOwnership, !verifiedOwnership.isCurrent {
                        throw CheckInStaleBeforeLaunch()
                    }
                    if let expectedStats {
                        let current = AgentWorkflowActivitySample.transcriptStats(atPath: expectedStats.path)
                        if
                            current.byteCount != expectedStats.byteCount
                            || current.modifiedAt != expectedStats.modifiedAt
                            || (expectedStats.fileID != nil && current.fileID != expectedStats.fileID) {
                            throw CheckInStaleBeforeLaunch()
                        }
                    }
                    try permit.perform {
                        written = true
                        try launch()
                    }
                }, { _ in })
            }
        } catch is CheckInStaleBeforeLaunch {
            written = false
            outcome = .stale
            let latestArchive = try? await store.snapshot()
            let latestCall = latestArchive?.runs.first(where: { $0.id == invocation.delivery.runID })?
                .invocations.first(where: { $0.id == invocation.id })
            let stillOnCheckedTurn = latestArchive.map { archive in
                guard let latestCall else { return false }
                return latestCall.status == .running
                    && !archive.hasPendingFinalCompletion(for: latestCall)
                    && latestCall.resultTurnID == checkedTurnID
                    && latestCall.resultTranscriptPath == checkedPath
            } ?? false
            if stillOnCheckedTurn {
                let allowedTurnID = expectedLatestTurn?.nativeTurnID ?? checkedTurnID
                let allowedPath = expectedLatestTurn?.transcriptPath ?? checkedPath
                if let ownershipContext, let rechecked = try? await ownershipContext.checkOwnership() {
                    switch rechecked {
                    case .invalidated:
                        outcome = .superseded
                    case let .followedByLaterSubmission(_, latest):
                        if request.isAutomatic || latest.turn != expectedLatestTurn {
                            outcome = .superseded
                        }
                    case .current,
                         .unstable:
                        break
                    }
                }
                if outcome != .superseded, await store.isConversationSuperseded(for: checkedInstance, expectedTurnID: allowedTurnID, expectedPath: allowedPath) {
                    outcome = .superseded
                }
            }
        } catch let error as AgentWorkflowRetryDeferredError {
            if !written {
                failure = AgentWorkflowInputNotWritten(reason: error.reason)
            } else {
                failure = AgentWorkflowError(error.reason)
            }
        } catch let error as AgentWorkflowInputNotWritten {
            written = false
            failure = error
        } catch {
            failure = error
        }
        if let authorization {
            do {
                try await store.finishCheckIn(
                    invocation,
                    authorization: authorization,
                    written: written,
                    confirmedWritten: written && failure == nil
                )
            } catch {
                failure = error
                onFailure("Could not save the workflow check-in outcome: \(error.localizedDescription)")
            }
        }
        do {
            try await files.remove(file)
        } catch {
            onFailure("Could not remove a workflow check-in input: \(error.localizedDescription)")
        }
        if let failure {
            throw failure
        }
        return outcome
    }

    @MainActor
    private final class ExpectedTranscriptSnapshotBox {
        package var value: AgentWorkflowTranscriptFile.VerifiedTranscriptSnapshot?
    }

    @MainActor
    private final class LaunchDeadlineCheckBox {
        package var hasChecked = false
    }

    @discardableResult
    private func validateNoManualContinuation(
        for invocation: AgentWorkflowInvocation,
        instance: AgentWorkflowInstance,
        automaticInput: AgentWorkflowStore.AutomaticInput
    ) async throws -> AgentWorkflowTranscriptFile.VerifiedTranscriptSnapshot? {
        guard let failedTurn = automaticInput.failedTurn else { return nil }
        let latestStoreTurn = await store.latestConversationTurn(for: instance)
        let plugin = await provider(instance.pluginID)
        let prompt = automaticInput.failedPrompt ?? invocation.submissionText(pluginID: instance.pluginID)
        switch await AgentWorkflowTranscriptFile.checkRetryContinuation(
            failedTurn: failedTurn,
            failedPrompt: prompt,
            instance: instance,
            latestStoreTurn: latestStoreTurn,
            provider: plugin
        ) {
        case let .clear(snapshot):
            return snapshot
        case .unstable:
            throw AgentWorkflowRetryDeferredError(
                reason: "\(instance.displayName)'s native transcript is still updating before automatic retry. Nothing was sent."
            )
        case .manualContinuation:
            throw AgentWorkflowAutomaticRetrySuppressedError(
                reason: "Automatic retry stopped because a newer turn started in \(instance.displayName)'s conversation. Continue manually after checking the Agent."
            )
        }
    }

    private func prepare(_ invocation: AgentWorkflowInvocation, instance: AgentWorkflowInstance) async throws {
        guard prepared[invocation.id] == nil else { throw AgentWorkflowError("This input is already prepared.") }
        var claim = gate.claim(paneID: instance.paneID)
        let automaticInput = try await store.automaticResumeInput(for: invocation, instance: instance)
        if let automaticInput {
            claim = automaticInput.claim
            do {
                try await validateNoManualContinuation(for: invocation, instance: instance, automaticInput: automaticInput)
            } catch let error as AgentWorkflowRetryDeferredError {
                try gate.validate(claim)
                throw error
            }
        } else if await store.hasPendingAutomaticRetrySource(for: invocation) {
            throw AgentWorkflowAutomaticRetrySuppressedError(
                reason: "Automatic retry authority for \(instance.displayName) is unavailable after Host restart. Continue manually after checking the Agent."
            )
        }
        try gate.validate(claim)
        let modelSelection = try await store.modelSelection(for: invocation)
        var modelTarget: PreparedModelTarget?
        if modelSelection != nil {
            let snapshot: AgentModelSnapshot
            do {
                snapshot = try await loadModels(instance)
            } catch let error as AgentWorkflowInspectionUnavailable {
                try gate.validate(claim)
                throw AgentWorkflowRetryDeferredError(reason: error.localizedDescription)
            }
            guard snapshot.runtimeID == instance.processRuntimeID else {
                throw AgentWorkflowError("The Agent restarted before configuring its model.")
            }
            guard let conversationID = snapshot.conversationID, !conversationID.isEmpty else {
                throw AgentWorkflowError("The active Agent conversation could not be verified before configuring its model. Send an initial message or set the model in the Agent tab, then click Continue.")
            }
            modelTarget = PreparedModelTarget(
                runtimeID: snapshot.runtimeID,
                conversationID: conversationID,
                expectedSelection: snapshot.selection
            )
            try gate.validate(claim)
        }
        let text = invocation.delivery.input.text
        try AgentInputWriter.validate(text, instance: instance)
        var imageFiles: [URL] = []
        if !invocation.delivery.input.attachmentIDs.isEmpty {
            let attachments = try await store.invocationAttachments(invocation, instance: instance, status: .pending, now: Date())
            try await attachmentReader.validate(attachments)
            guard
                ["codex", "claude-code", "traex", "antigravity"].contains(instance.pluginID),
                attachments.allSatisfy({ ["image/png", "image/jpeg"].contains($0.attachment.mediaType) }) else {
                throw AgentWorkflowError("This Agent cannot receive native workflow images.")
            }
            do {
                for attachment in attachments {
                    try imageFiles.append(await files.create(DroppedPathFormatter.escape(path: attachment.url.path)))
                }
            } catch {
                for file in imageFiles {
                    try await files.remove(file)
                }
                throw error
            }
        }
        let file: URL
        do { file = try await files.create(text) }
        catch {
            for file in imageFiles {
                try await files.remove(file)
            }
            throw error
        }
        prepared[invocation.id] = Prepared(
            claim: claim,
            automaticInput: automaticInput,
            file: file,
            images: imageFiles,
            modelSelection: modelSelection,
            modelTarget: modelTarget
        )
        try Task.checkCancellation()
        try gate.validate(claim)
    }

    private func write(
        _ invocation: AgentWorkflowInvocation,
        instance: AgentWorkflowInstance,
        beforeSubmit: AgentWorkflowTransport.DeadlineCheck? = nil
    ) async throws {
        guard let prepared = prepared[invocation.id] else { throw AgentWorkflowInputNotWritten(reason: "The workflow input was not prepared.") }
        let expectedSnapshot = ExpectedTranscriptSnapshotBox()
        let launchDeadlineCheck = LaunchDeadlineCheckBox()
        let validateManualContinuation: (@Sendable () async throws -> Void)?
        if let automaticInput = prepared.automaticInput {
            validateManualContinuation = { @MainActor @Sendable [self] in
                expectedSnapshot.value = try await self.validateNoManualContinuation(
                    for: invocation,
                    instance: instance,
                    automaticInput: automaticInput
                )
            }
        } else {
            validateManualContinuation = nil
        }
        let beforeLaunch: (@MainActor @Sendable () throws -> Void)?
        if prepared.automaticInput != nil || beforeSubmit != nil {
            beforeLaunch = {
                if !launchDeadlineCheck.hasChecked {
                    try beforeSubmit?()
                    launchDeadlineCheck.hasChecked = true
                }
                if let snapshot = expectedSnapshot.value, !snapshot.isCurrent {
                    throw AgentWorkflowTranscriptChangedBeforeLaunch()
                }
            }
        } else {
            beforeLaunch = nil
        }
        let configure: (@MainActor @Sendable (AgentWorkflowInstance, AgentWorkflowWriteAuthorization) async throws -> Void)?
        if let selection = prepared.modelSelection {
            configure = { live, authorization in
                try beforeSubmit?()
                authorization.setBeforeFirstConfigurationWrite(beforeSubmit)
                do {
                    try await self.configureModel(live, selection, .init(claim: prepared.claim, authorization: authorization, target: prepared.modelTarget))
                } catch let error as AgentWorkflowInspectionUnavailable {
                    throw AgentWorkflowRetryDeferredError(reason: error.localizedDescription)
                }
                try await validateManualContinuation?()
                try beforeSubmit?()
            }
        } else {
            configure = nil
        }
        do {
            try await writer.write(instance: instance, file: prepared.file, images: prepared.images, claim: prepared.claim, deferTransientReadiness: true, authorize: {
                try beforeSubmit?()
                try await self.checkInputOwner(instance.agentID)
                return try await self.store.authorizeWrite(invocation, numberOfWrites: prepared.images.count + 1)
            }, validate: validateManualContinuation, configure: configure, beforeLaunch: beforeLaunch, imagesReady: { numbers in
                _ = try await self.store.update(runID: invocation.delivery.runID) {
                    try $0.recordImageInput(invocationID: invocation.id, numbers: numbers, now: Date())
                }
            })
        } catch let error as AgentWorkflowRetryDeferredError {
            do {
                try gate.validate(prepared.claim)
            } catch {
                throw AgentWorkflowInputNotWritten(reason: error.localizedDescription)
            }
            throw error
        } catch is AgentWorkflowTranscriptChangedBeforeLaunch {
            do {
                try gate.validate(prepared.claim)
            } catch {
                throw AgentWorkflowInputNotWritten(reason: error.localizedDescription)
            }
            if let automaticInput = prepared.automaticInput {
                _ = try await validateNoManualContinuation(for: invocation, instance: instance, automaticInput: automaticInput)
            }
            throw AgentWorkflowRetryDeferredError(
                reason: "\(instance.displayName)'s native transcript changed before automatic retry. Nothing was sent."
            )
        }
    }

    private func discard(_ invocationID: UUID) async {
        guard let prepared = prepared.removeValue(forKey: invocationID) else { return }
        do {
            for file in prepared.images + [prepared.file] {
                try await files.remove(file)
            }
        } catch { onFailure("Could not remove a prepared workflow input: \(error.localizedDescription)") }
    }
}
