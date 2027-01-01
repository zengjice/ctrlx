import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// Authentication recovery is separate from transient-error retries. Only a
/// verified failed turn authorizes restarting its original native conversation.
package actor AgentWorkflowAutoResume {
    package typealias AuthorizeTrust = @Sendable () async throws -> AgentWorkflowWriteAuthorization
    package typealias Restart = @Sendable (
        AgentWorkflowInvocation, AgentWorkflowInstance, AgentWorkflowInputGate.Claim,
        @escaping AuthorizeTrust, @escaping @Sendable () async throws -> Void
    ) async throws -> AgentWorkflowInstance

    package struct Candidate: Equatable, Sendable {
        package let calls: [AgentWorkflowInvocation]
        package let controlRevision: Int?

        package var invocationIDs: Set<UUID> {
            Set(calls.map(\.id))
        }
    }

    private let store: AgentWorkflowStore
    private let gate: AgentWorkflowInputGate
    private let restart: Restart
    private let refresh: @Sendable () async throws -> [AgentWorkflowInstance]
    private let prepareResumeContext: (@Sendable (AgentWorkflowRun) async throws -> AgentWorkflowService.DirectoryRefreshContext)?
    private let schedule: @Sendable (AgentWorkflowRun) async -> Void
    private let now: @Sendable () -> Date
    private var busy: Set<UUID> = []

    package init(
        store: AgentWorkflowStore, gate: AgentWorkflowInputGate,
        restart: @escaping Restart,
        refresh: @escaping @Sendable () async throws -> [AgentWorkflowInstance],
        prepareResumeContext: (@Sendable (AgentWorkflowRun) async throws -> AgentWorkflowService.DirectoryRefreshContext)? = nil,
        schedule: @escaping @Sendable (AgentWorkflowRun) async -> Void,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.gate = gate
        self.restart = restart
        self.refresh = refresh
        self.prepareResumeContext = prepareResumeContext
        self.schedule = schedule
        self.now = now
    }

    private nonisolated static func authenticationFailed(_ call: AgentWorkflowInvocation, on instance: AgentWorkflowInstance) -> Bool {
        guard
            call.status == .failed, let turn = call.resultTurnID, !turn.isEmpty, let reason = call.issue,
            !instance.conversationID.isEmpty else { return false }
        return AgentAuthenticationFailure.matches(pluginID: instance.pluginID, text: reason)
    }

    /// Pin the project before exit. Only the live attempt that passed the workflow's
    /// ownership checks can use it, even if the same path is later reused.
    package nonisolated static func folderAuthorization(
        for call: AgentWorkflowInvocation, original: AgentWorkflowInstance, source: AgentForkSource
    ) async -> AgentPromptAction.AuthorizeFolder? {
        @Dependency(RoomDirectoryClient.self) var directories
        let identify = directories.folderTrustIdentity
        guard
            OrbieResumeFolderTrust.supportedPluginIDs.contains(original.pluginID), authenticationFailed(call, on: original),
            source.pluginID == original.pluginID, source.sessionID == original.conversationID,
            source.paneID == original.paneID, original.workspacePane.isSamePane(as: source.workspaceIdentity),
            AgentFolderTrustPath.matches(source.workingDirectory, original.workingDirectory),
            let folder = await identify(original.workingDirectory) else { return nil }
        return { process in
            guard
                process.pluginID == original.pluginID, process.paneID == original.paneID,
                process.workspacePane.isSamePane(as: original.workspacePane),
                process.runtimeID != original.processRuntimeID else { return false }
            return await identify(original.workingDirectory) == folder
        }
    }

    private nonisolated static func failures(in run: AgentWorkflowRun) -> [AgentWorkflowInvocation]? {
        guard run.status == .paused, run.restartRecoveryPending != true, run.pendingApproval == nil, !run.hasUnresolvedApprovedAction, run.automaticRetrySuppressed != true else { return nil }
        var latest: [UUID: UUID] = [:]
        for call in run.invocations where call.round == run.round && run.activeNodeIDs.contains(call.nodeID) {
            latest[call.nodeID] = call.id
        }
        let calls = run.invocations.filter { latest[$0.nodeID] == $0.id }
        guard
            !calls.contains(where: {
                [.writing, .awaitingAcceptance, .uncertain].contains($0.status)
                    || ($0.status == .running && ($0.interruptedTurnID != nil || $0.hasAskedQuestion == true))
            }) else { return nil }
        let failures = calls.filter { $0.status == .failed }
        guard
            !failures.isEmpty, failures.allSatisfy({ call in
                guard let instance = run.instance(for: call) else { return false }
                return authenticationFailed(call, on: instance)
            }) else { return nil }
        return failures
    }

    package nonisolated static func candidate(in run: AgentWorkflowRun) -> Candidate? {
        guard
            let calls = failures(in: run), calls.contains(where: { $0.issue == run.issue }),
            !calls.contains(where: { call in
                run.invocations.contains { $0.nodeID == call.nodeID && $0.round == call.round && $0.automaticResumeAttempted == true }
            }) else { return nil }
        return .init(calls: calls, controlRevision: run.controlRevision)
    }

    package nonisolated static func owns(_ candidate: Candidate, in run: AgentWorkflowRun) -> Bool {
        let expected = candidate.calls.map { call in
            var call = call
            call.automaticResumeAttempted = true
            return call
        }
        return run.controlRevision == candidate.controlRevision && failures(in: run) == expected
    }

    package func check() async throws {
        let archive = try await store.snapshot()
        for run in archive.runs {
            guard
                run.authorizationExpiresAt > now(), archive.pendingFailure(in: run) == nil,
                let candidate = Self.candidate(in: run), busy.insert(run.id).inserted else { continue }
            defer { busy.remove(run.id) }
            var captured: [UUID: AgentWorkflowInputGate.Claim] = [:]
            for call in candidate.calls {
                captured[call.nodeID] = await store.automaticResumeClaim(for: call.id)
            }
            guard captured.count == candidate.calls.count else { continue }
            let claims = captured
            let saved = try await store.update(runID: run.id, expectedRevision: run.revision) { try $0.beginAutomaticResume(candidate) }
            do {
                let validate: @Sendable () async throws -> Void = { [self] in
                    try Task.checkCancellation()
                    for claim in claims.values {
                        try gate.validate(claim)
                    }
                    let archive = try await store.snapshot()
                    guard
                        let current = archive.runs.first(where: { $0.id == run.id }), Self.owns(candidate, in: current),
                        current.authorizationExpiresAt > now(), archive.pendingFailure(in: current) == nil else {
                        throw AgentWorkflowError("The workflow changed or its authorization expired. Automatic Exit and Resume stopped.")
                    }
                }
                var resumed: [UUID: AgentWorkflowStore.AutomaticInput] = [:]
                for call in candidate.calls {
                    try await validate()
                    guard let original = saved.instance(for: call), let claim = claims[call.nodeID] else {
                        throw AgentWorkflowError("The failed Agent has no saved terminal identity.")
                    }
                    let live = try await restart(call, original, claim, { [store, now] in
                        try await store.authorizeResumeFolderTrust(call, candidate: candidate, now: now())
                    }, validate)
                    guard
                        live.matchesConversation(original), live.workingDirectory == original.workingDirectory,
                        live.workspacePane.isSamePane(as: original.workspacePane), live.paneID == original.paneID,
                        live.processRuntimeID != original.processRuntimeID, live.readiness == .ready, live.capabilityIssue == nil else {
                        throw AgentWorkflowError("The original Agent conversation was not restored. Nothing was retried.")
                    }
                    resumed[call.nodeID] = .init(instance: live, claim: claim)
                }
                let instances = try await refresh()
                try await validate()
                guard resumed.values.allSatisfy({ input in instances.contains { $0.matchesBinding(input.instance) && $0.readiness == .ready && $0.capabilityIssue == nil } }) else {
                    throw AgentWorkflowError("The recovered Agent changed before retrying the workflow.")
                }
                let directoryContext: AgentWorkflowService.DirectoryRefreshContext?
                if let prepareResumeContext {
                    directoryContext = try await prepareResumeContext(saved)
                } else if saved.isCrossHost {
                    throw AgentWorkflowError("Cross-Host Room workflow directory refresh is unavailable for automatic resume.")
                } else {
                    directoryContext = nil
                }
                try await validate()
                let latest = try await store.snapshot()
                guard
                    let current = latest.runs.first(where: { $0.id == run.id }), Self.owns(candidate, in: current),
                    current.authorizationExpiresAt > now(), latest.pendingFailure(in: current) == nil else {
                    throw AgentWorkflowError("The workflow changed before retrying its failed step.")
                }
                for claim in claims.values {
                    try gate.validate(claim)
                }
                let continued = try await store.resume(
                    runID: run.id,
                    expectedRevision: current.revision,
                    roundLimit: nil,
                    now: now(),
                    automaticInputs: resumed,
                    hostHomeDirectory: directoryContext?.hostHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path,
                    homeDirectoriesByHostID: directoryContext?.homeDirectoriesByHostID ?? [:],
                    sessionDirectories: directoryContext?.sessionDirectories ?? [:]
                )
                if continued.status == .running {
                    await schedule(continued)
                }
            } catch {
                try await store.update(runID: run.id) {
                    guard Self.owns(candidate, in: $0.run) else { return }
                    $0.pause(reason: "Automatic Exit and Resume stopped. Check the Agent and continue manually: \(error.localizedDescription)")
                }
                try Task.checkCancellation()
            }
        }
    }
}
