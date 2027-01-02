import CtrlxNetworking
import CtrlxServerCore
import Foundation

/// Pure transitions. The Host runner persists a changed value before performing
/// its terminal side effect; plugin adapters supply verified native turn events.
package struct AgentWorkflowExecution: Sendable {
    package private(set) var run: AgentWorkflowRun

    package init(
        definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        id: UUID = UUID(),
        now: Date,
        authorizationExpiresAt: Date,
        roomID: UUID? = nil,
        roomName: String? = nil,
        pinnedAutoCreateDirectories: [UUID: String]? = nil,
        pinnedForkSources: [UUID: AgentWorkflowPinnedForkSource]? = nil,
        presetOptions: AgentWorkflowPresetOptions? = nil
    ) throws {
        let allowsCrossHost = roomID != nil
        try definition.validate(allowsCrossHost: allowsCrossHost)
        var definition = definition.resolvingAgents(in: instances)
        definition.rememberTargets(from: instances)
        try definition.validate(allowsCrossHost: allowsCrossHost)
        guard authorizationExpiresAt > now else { throw AgentWorkflowError("The workflow authorization has expired.") }
        let requiredRoleIDs = definition.agentInstanceIDs
        let autoCreateRoleIDs = Set(requiredRoleIDs.filter { definition.agentLaunchSpecs?[$0] != nil })
        let boundRoleIDs = requiredRoleIDs.subtracting(autoCreateRoleIDs)
        guard
            instances.count == boundRoleIDs.count,
            Set(instances.map(\.agentID)).count == instances.count,
            boundRoleIDs.allSatisfy({ definition.instance(for: $0, in: instances) != nil }) else {
            let guidance = definition.isReadOnlyBuiltIn
                ? "Select or auto-create a live Agent for each active role before starting."
                : "Edit the workflow and select a live Agent."
            throw AgentWorkflowStartRejection("A participating Agent is no longer available. \(guidance)")
        }
        for instance in instances {
            guard
                instance.hostID == definition.hostID || allowsCrossHost,
                instance.processID > 1,
                !instance.processRuntimeID.isEmpty, !instance.conversationID.isEmpty || AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: instance.pluginID) else {
                throw AgentWorkflowStartRejection("\(instance.displayName): The Agent's process or conversation could not be verified. Edit the workflow and select a live Agent.")
            }
            if let issue = instance.capabilityIssue {
                throw AgentWorkflowStartRejection("\(instance.displayName): \(issue)")
            }
            guard let capabilities = instance.capabilities, capabilities.maximumInputBytes > 0 else {
                throw AgentWorkflowStartRejection("\(instance.displayName): Workflow support could not be confirmed. Check the Agent's CtrlX plugin and CLI version, then try again.")
            }
            let issue: String? = switch instance.readiness {
            case .ready: nil
            case .busy: "The Agent is working or preparing input. Wait for it to finish, then try again."
            case .draft: "The terminal has unsent input or an open editor. Send or clear it in the Agent tab, then try again."
            case .awaitingHuman: "The Agent has a pending question, approval, or queued input. Resolve it in the Agent tab, then try again."
            case .unavailable: "The terminal input could not be verified as ready. Open the Agent tab and wait for its input prompt, then try again."
            }
            if let issue {
                throw AgentWorkflowStartRejection("\(instance.displayName): \(issue)")
            }
        }
        var newRun = AgentWorkflowRun(
            id: id,
            definition: definition,
            instances: instances,
            createdAt: now,
            authorizationExpiresAt: authorizationExpiresAt,
            roomID: roomID,
            roomName: roomName
        )
        newRun.pinnedAutoCreateDirectories = pinnedAutoCreateDirectories?.isEmpty == false ? pinnedAutoCreateDirectories : nil
        newRun.pinnedForkSources = pinnedForkSources?.isEmpty == false ? pinnedForkSources : nil
        newRun.presetOptions = presetOptions?.isEmpty == false ? presetOptions : nil
        self.run = newRun
    }

    package init(validating run: AgentWorkflowRun) throws {
        var run = run
        run.definition.rememberTargets(from: run.instances)
        for index in run.invocations.indices where run.invocations[index].instance == nil {
            run.invocations[index].instance = run.instances.first { $0.id == run.invocations[index].delivery.toAgentID }
        }
        let allowsCrossHost = run.effectiveRoomID != nil || run.isCrossHost
        try run.definition.validate(allowsCrossHost: allowsCrossHost)
        let boundRoles = run.definition.agentInstanceIDs.filter { run.definition.agentLaunchSpecs?[$0] == nil }
        guard
            run.round > 0, run.roundLimit >= run.round,
            Set(run.instances.map(\.agentID)).count == run.instances.count,
            boundRoles.allSatisfy({ run.definition.instance(for: $0, in: run.instances) != nil }),
            run.instances.count == boundRoles.count,
            Set(run.invocations.map(\.id)).count == run.invocations.count else {
            throw AgentWorkflowError("The saved workflow has inconsistent instance or invocation records.")
        }
        var slots: [String: AgentWorkflowInvocationStatus] = [:]
        let afterLoop = run.hasExitedLoop ? run.definition.afterLoopNodeIDs : []
        let reentrySourceID = run.definition.loopReentrySourceNodeID
        let loopExitSourceID = run.definition.loopExit?.source
        let reenteredRounds: Set<Int> = if let reentrySourceID {
            Set(run.invocations.compactMap { call in
                (call.nodeID == reentrySourceID
                    && call.status == .succeeded
                    && call.acceptanceDecision?.outcome == .returnToLoop) ? call.round : nil
            })
        } else {
            []
        }
        for invocation in run.invocations {
            let node = run.definition.nodes.first { $0.id == invocation.nodeID }
            let attachments = invocation.result?.attachmentIDs ?? []
            let isHistoricalReentrySource = node.map {
                reentrySourceID == $0.id
                    && reenteredRounds.contains(invocation.round)
                    && run.invocations.contains(where: {
                        $0.nodeID == loopExitSourceID && $0.round == invocation.round && $0.status == .succeeded
                    })
            } ?? false
            guard
                let node, invocation.round > 0, invocation.round <= run.round,
                run.definition.activeNodeIDs(round: invocation.round).contains(node.id)
                || (invocation.round == run.round && afterLoop.contains(node.id))
                || isHistoricalReentrySource,
                slots["\(invocation.round):\(invocation.nodeID)"].map({ $0 == .failed }) ?? true,
                invocation.delivery.invocationID == invocation.id,
                invocation.delivery.runID == run.id,
                invocation.delivery.round == invocation.round,
                node.kind != .agent ? invocation.delivery.toAgentID == nil && invocation.instance == nil
                : invocation.instance.map({ $0.id == invocation.delivery.toAgentID
                        && $0.agentID == run.definition.instance(for: node.agentInstanceID, in: run.instances)?.agentID }) == true,
                attachments.count <= AgentWorkflowWire.maximumAttachments,
                Set(attachments).count == attachments.count,
                (invocation.status == .succeeded) == (invocation.result != nil),
                invocation.result.map({ $0.invocationID == invocation.id && $0.nativeTurnID == invocation.resultTurnID }) ?? true else {
                throw AgentWorkflowError("The saved workflow contains an invalid invocation.")
            }
            if let decision = invocation.acceptanceDecision {
                guard reentrySourceID == node.id else {
                    throw AgentWorkflowError("Unexpected acceptance decision on a non-acceptance step.")
                }
                if decision.outcome == .returnToLoop {
                    guard let reason = decision.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty else {
                        throw AgentWorkflowError("A return-to-loop acceptance decision requires a non-empty reason.")
                    }
                }
            }
            if reentrySourceID == node.id, invocation.status == .succeeded {
                guard let decision = invocation.acceptanceDecision else {
                    throw AgentWorkflowError("A completed acceptance verification step must record an explicit acceptance decision.")
                }
                switch decision.outcome {
                case .passed:
                    guard invocation.round == run.round, run.hasExitedLoop else {
                        throw AgentWorkflowError("A passed acceptance verification step cannot return to the loop or advance rounds.")
                    }
                case .returnToLoop:
                    if let exit = run.loopExitRequest,
                       let exitCall = run.invocations.first(where: { $0.id == exit.invocationID }),
                       exitCall.round == invocation.round {
                        throw AgentWorkflowError("A returned acceptance verification step must clear that round's loop exit.")
                    }
                }
            }
            if run.definition.requiresApproval(node.id) {
                guard
                    run.approvalRequest(for: node.id)?.approval?.approved == true,
                    slots["\(invocation.round):\(invocation.nodeID)"] == nil else {
                    throw AgentWorkflowError("A protected action requires a unique approved request.")
                }
            }
            slots["\(invocation.round):\(invocation.nodeID)"] = invocation.status
            if let turn = invocation.stepTurn {
                guard
                    run.allowsStepTurn(for: invocation), invocation.nativeTurnID != nil,
                    !turn.id.isEmpty, !turn.transcriptPath.isEmpty,
                    invocation.result == nil || node.completion != .explicit || turn.completionRequested else {
                    throw AgentWorkflowError("The saved step completion has no matching native turn.")
                }
            }
            guard (node.kind == .approval) == (invocation.approval != nil) else {
                throw AgentWorkflowError("Missing or unexpected approval record.")
            }
            if let approval = invocation.approval {
                guard
                    let action = run.definition.approvalAction(for: node.id), action.id == approval.actionID,
                    approval.target.hostID == run.definition.hostID || allowsCrossHost,
                    invocation.nativeTurnID == nil, invocation.stepTurn == nil, invocation.delivery.input.attachmentIDs.isEmpty,
                    (approval.approved == nil) == (approval.decidedAt == nil),
                    (approval.approved == nil) == (approval.decidedBy == nil),
                    approval.approved != true || (approval.decidedAt ?? approval.expiresAt) < approval.expiresAt,
                    (approval.approved == true) == (invocation.status == .succeeded),
                    invocation.status == .succeeded || (invocation.status == .pending && run.status == .paused && approval.approved == nil)
                    || (invocation.status == .cancelled && run.status == .ended),
                    invocation.result.map({ $0.text == invocation.delivery.input.text && $0.attachmentIDs.isEmpty }) ?? true else {
                    throw AgentWorkflowError("Inconsistent saved approval decision.")
                }
            } else if node.kind == .content {
                guard
                    invocation.status == .succeeded, invocation.nativeTurnID == nil, invocation.nativeTranscriptPath == nil,
                    invocation.result?.text == invocation.delivery.input.text,
                    attachments == invocation.delivery.input.attachmentIDs else {
                    throw AgentWorkflowError("The saved content output is inconsistent.")
                }
            } else if invocation.status == .succeeded {
                guard invocation.result?.nativeTurnID?.isEmpty == false, attachments.isEmpty else {
                    throw AgentWorkflowError("A saved Agent result must contain text and a verified native turn.")
                }
            }
        }
        if let finish = run.finishRequest {
            guard
                let invocation = run.invocations.first(where: { $0.id == finish.invocationID }),
                invocation.nodeID != run.definition.loopExit?.source,
                run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.allowsFinish == true else {
                throw AgentWorkflowError("The saved finish request has no authorized invocation.")
            }
        }
        if let exit = run.loopExitRequest {
            guard
                let invocation = run.invocations.first(where: { $0.id == exit.invocationID }),
                invocation.round == run.round, invocation.nodeID == run.definition.loopExit?.source,
                run.finishRequest == nil || run.hasExitedLoop else {
                throw AgentWorkflowError("The saved loop exit has no authorized invocation.")
            }
        }
        self.run = run
    }

    package init(restoring run: AgentWorkflowRun) throws {
        try self.init(validating: run)
        if !run.status.isTerminal {
            let wasActiveOrRecovering = run.status == .running || run.status == .finishing || run.restartRecoveryPending == true
            var mutated = false
            for index in self.run.invocations.indices {
                let invocation = self.run.invocations[index]
                let isMultiTurnStep = self.run.isMultiTurnStep(for: invocation)
                if isMultiTurnStep, invocation.status == .running, let turn = invocation.stepTurn, !turn.completionRequested {
                    continue // Accepted multi-reply work is waiting, not an uncertain delivery.
                }
                switch self.run.invocations[index].status {
                case .writing,
                     .awaitingAcceptance,
                     .running:
                    self.run.invocations[index].status = .uncertain
                    self.run.invocations[index].issue = "Host restarted. Verify the native turn before continuing; do not resend."
                    mutated = true
                default: break
                }
            }
            // R3 (AC5 legacy compatibility): Backfill `pendingAutomaticRetrySources` for any
            // restored non-terminal run whose latest invocation for a node in the current round
            // is `.pending` after an earlier `.failed` attempt in the same round, so legacy
            // ledgers cannot bypass cross-restart retry authority verification.
            var latestIndexByNode: [UUID: Int] = [:]
            var latestFailedByNode: [UUID: UUID] = [:]
            for (index, invocation) in self.run.invocations.enumerated() where invocation.round == self.run.round {
                if invocation.status == .failed {
                    latestFailedByNode[invocation.nodeID] = invocation.id
                }
                latestIndexByNode[invocation.nodeID] = index
            }
            for (nodeID, latestIndex) in latestIndexByNode {
                guard
                    self.run.invocations[latestIndex].status == .pending,
                    let priorFailedID = latestFailedByNode[nodeID],
                    self.run.pendingAutomaticRetrySources?[nodeID] == nil else {
                    continue
                }
                var sources = self.run.pendingAutomaticRetrySources ?? [:]
                sources[nodeID] = priorFailedID
                self.run.pendingAutomaticRetrySources = sources
                mutated = true
            }
            if wasActiveOrRecovering {
                self.run.status = .paused
                self.run.restartRecoveryPending = true
                self.run.issue = self.run.pendingApproval == nil
                    ? "Host restarted. Recovering workflow…"
                    : "Waiting for human approval."
                changed()
            } else {
                let hadInterruptedAutoResume = latestIndexByNode.values.contains { index in
                    let call = self.run.invocations[index]
                    return call.status == .failed && call.automaticResumeAttempted == true
                }
                if hadInterruptedAutoResume, self.run.automaticRetrySuppressed != true {
                    self.run.automaticRetrySuppressed = true
                    mutated = true
                }
                if mutated {
                    changed()
                }
            }
        }
    }

    package var readyNodeIDs: [UUID] {
        guard canSchedule else { return [] }
        let active = run.activeNodeIDs
        return run.definition.nodes.compactMap { node in
            if run.definition.requiresApproval(node.id), invocation(nodeID: node.id, round: run.round) != nil {
                return nil
            }
            guard active.contains(node.id), invocation(nodeID: node.id, round: run.round).map({ $0.status == .failed }) ?? true else { return nil }
            if node.id == run.definition.entryNodeID(round: run.round) {
                if run.round == 1 {
                    return node.id
                }
                guard
                    let finalID = run.definition.loop?.finalNodeID,
                    invocation(nodeID: finalID, round: run.round - 1)?.result != nil else { return nil }
                return node.id
            }
            return run.definition.upstream(of: node.id).allSatisfy {
                invocation(nodeID: $0.id, round: run.round)?.status == .succeeded
            } ? node.id : nil
        }
    }

    package mutating func prepareInvocation(nodeID: UUID, now: Date) throws -> AgentWorkflowInvocation {
        try requireScheduling(now: now)
        if let existing = invocation(nodeID: nodeID, round: run.round), existing.status != .failed {
            return existing
        }
        guard
            readyNodeIDs.contains(nodeID), let node = run.definition.nodes.first(where: { $0.id == nodeID }) else {
            throw AgentWorkflowError("This node is still waiting for its upstream results.")
        }
        let invocationID = UUID()
        let plannedSources = run.definition.expectedContextSources(
            for: nodeID,
            round: run.round,
            hasCompletedAcceptanceBeforeRound: run.hasCompletedAcceptanceVerification(beforeRound: run.round),
            acceptanceReentryRounds: run.acceptanceReentryRounds(beforeRound: run.round),
            currentRoundReenteredFromAcceptance: run.loopReentryInvocation(inRound: run.round) != nil
        )
        var upstream: [AgentWorkflowInvocation] = []
        var sources: [AgentWorkflowSource] = []
        for plan in plannedSources {
            guard
                let source = invocation(nodeID: plan.nodeID, round: plan.round),
                let result = source.result,
                let sourceNode = run.definition.nodes.first(where: { $0.id == source.nodeID }) else {
                throw AgentWorkflowError("An upstream result is missing.")
            }
            upstream.append(source)
            sources.append(.init(nodeID: sourceNode.id, agentInstanceID: source.delivery.toAgentID, resultID: result.id))
        }
        let workingDirectory: String? = node.kind == .agent
            ? run.definition.instance(for: node.agentInstanceID, in: run.instances)?.workingDirectory
            : nil
        let input = try composeInput(
            node: node,
            invocationID: invocationID,
            round: run.round,
            sources: sources,
            workingDirectory: workingDirectory
        )
        guard input.attachmentIDs.count <= AgentWorkflowWire.maximumAttachments else {
            throw AgentWorkflowError("The combined input exceeds 32 attachments. Nothing was sent.")
        }
        let limit: Int
        if node.kind != .agent {
            limit = AgentWorkflowWire.maximumContentBytes
        } else {
            guard let capabilities = run.definition.instance(for: node.agentInstanceID, in: run.instances)?.capabilities else {
                throw AgentWorkflowError("The Agent's input capabilities are unavailable.")
            }
            limit = capabilities.maximumInputBytes
        }
        guard input.text.utf8.count <= limit else {
            throw AgentWorkflowError("The complete input exceeds \(node.name)'s input limit. Nothing was sent.")
        }
        let delivery = AgentWorkflowDelivery(
            runID: run.id,
            round: run.round,
            invocationID: invocationID,
            toAgentID: run.definition.instance(for: node.agentInstanceID, in: run.instances)?.id,
            sources: sources,
            input: input
        )
        var created = AgentWorkflowInvocation(
            id: invocationID,
            nodeID: nodeID,
            round: run.round,
            delivery: delivery,
            createdAt: now
        )
        created.instance = run.definition.instance(for: node.agentInstanceID, in: run.instances)
        if node.kind == .approval {
            guard
                let action = run.definition.approvalAction(for: node.id),
                let target = run.definition.instance(for: action.agentInstanceID, in: run.instances),
                input.attachmentIDs.isEmpty else {
                throw AgentWorkflowError("Approval needs a bound Agent and a text-only proposal. Exclude images from the action.")
            }
            let artifactsVerified = node.requiresArtifacts == true && upstream.count == 1 && upstream[0].result?.candidateVerified == true
            created.approval = .init(
                actionID: action.id,
                target: target,
                expiresAt: run.authorizationExpiresAt,
                artifactsVerified: artifactsVerified ? true : nil
            )
            run.status = .paused
            run.automaticRetrySuppressed = true
            run.issue = "Waiting for human approval: \(node.name)"
        } else if node.kind == .content {
            created.status = .succeeded
            created.result = .init(invocationID: invocationID, nativeTurnID: nil, text: input.text, attachmentIDs: input.attachmentIDs, completedAt: now)
        }
        run.invocations.append(created)
        if node.kind == .content {
            settle(now: now)
        }
        changed()
        return created
    }

    package mutating func decideApproval(
        id: UUID,
        approve: Bool,
        live: AgentWorkflowInstance?,
        now: Date,
        operatorName: String = "Host",
        instances: [AgentWorkflowInstance]? = nil,
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:],
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    ) throws {
        let index = try index(of: id)
        let call = run.invocations[index]
        guard
            run.status == .paused, run.pendingApproval?.id == id, var approval = call.approval,
            approval.approved == nil, call.round == run.round else {
            throw AgentWorkflowError("This approval is no longer pending. Reload the workflow.")
        }
        if approve {
            guard now < approval.expiresAt, now < run.authorizationExpiresAt else {
                throw AgentWorkflowError("This approval expired. Review a fresh proposal in a new run.")
            }
            guard let live, approval.matches(live), live.readiness == .ready else {
                throw AgentWorkflowError("The target Agent, folder or conversation changed or is not ready. Nothing was authorized.")
            }
            var checkedInstances = run.instances
            if let instances {
                for idx in checkedInstances.indices {
                    if let matched = instances.first(where: { $0.agentID == checkedInstances[idx].agentID }) {
                        checkedInstances[idx] = matched
                    }
                }
            }
            if let liveIdx = checkedInstances.firstIndex(where: { $0.agentID == live.agentID }) {
                checkedInstances[liveIdx] = live
            } else {
                checkedInstances.append(live)
            }
            try validateDirectoryAlignment(
                instances: checkedInstances,
                sessionDirectories: sessionDirectories,
                hostHomeDirectory: hostHomeDirectory,
                homeDirectoriesByHostID: homeDirectoriesByHostID,
                requireUnresolvedVerification: true
            )
            run.invocations[index].status = .succeeded
            run.invocations[index].result = .init(invocationID: id, nativeTurnID: nil, text: call.delivery.input.text, completedAt: now)
            run.status = .running
            run.restartRecoveryPending = nil
            run.issue = nil
            run.automaticRetrySuppressed = nil
            run.controlRevision = (run.controlRevision ?? 0) + 1
            changed()
        } else {
            end()
            run.issue = "The operator rejected this action."
            run.invocations[index].issue = run.issue
        }
        approval.approved = approve
        approval.decidedAt = now
        approval.decidedBy = operatorName
        run.invocations[index].approval = approval
    }

    package mutating func beginWriting(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        now: Date,
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:]
    ) throws {
        try requireScheduling(now: now)
        let index = try index(of: invocationID)
        try validate(instance, for: run.invocations[index])
        guard run.invocations[index].status == .pending, instance.readiness == .ready else {
            throw AgentWorkflowError("The Agent is not ready, or this input has already been written.")
        }
        guard
            !run.invocations.contains(where: {
                $0.id != invocationID && run.instance(for: $0)?.agentID == instance.agentID
                    && [.writing, .awaitingAcceptance, .running, .uncertain].contains($0.status)
            }) else { throw AgentWorkflowError("Another step is still using this Agent. Resolve it before sending more input.") }
        if run.definition.requiresApproval(run.invocations[index].nodeID) {
            try run.validateApprovedAction(run.invocations[index], instance: instance, now: now)
        } else if
            let node = run.definition.nodes.first(where: { $0.id == run.invocations[index].nodeID }),
            node.kind == .agent {
            if let preparedDir = run.invocations[index].instance?.workingDirectory, preparedDir != instance.workingDirectory {
                throw AgentWorkflowError("\(instance.displayName)'s working folder changed before submission. Pause and continue to refresh its task input.")
            }
            try validateCurrentPublisherDirectory(for: run.invocations[index], workingDirectory: instance.workingDirectory)
        }
        if
            let node = run.definition.nodes.first(where: { $0.id == run.invocations[index].nodeID }),
            node.kind == .agent {
            try validateRecipientAndPeerDirectories(
                liveRecipient: instance,
                hostHomeDirectory: hostHomeDirectory,
                homeDirectoriesByHostID: homeDirectoriesByHostID
            )
        }
        run.invocations[index].status = .writing
        run.invocations[index].hasAskedQuestion = nil
        changed()
    }

    package mutating func recordImageInput(invocationID: UUID, numbers: [Int], now: Date) throws {
        try requireScheduling(now: now)
        let index = try index(of: invocationID)
        guard
            run.invocations[index].status == .writing,
            !numbers.isEmpty, numbers.allSatisfy({ $0 > 0 }), Set(numbers).count == numbers.count,
            numbers.count == run.invocations[index].delivery.input.attachmentIDs.count else {
            throw AgentWorkflowError("The Agent did not confirm this task's native images.")
        }
        run.invocations[index].nativeImageNumbers = numbers
        changed()
    }

    package mutating func didWrite(invocationID: UUID) throws {
        let index = try index(of: invocationID)
        // A native submit/finish can arrive before the terminal write returns.
        guard run.invocations[index].status == .writing else { return }
        run.invocations[index].status = .awaitingAcceptance
        clearPendingAutomaticRetrySource(for: run.invocations[index].nodeID)
        changed()
    }

    package mutating func invalidateProtectedAction(invocationID: UUID, reason: String) throws {
        let index = try index(of: invocationID)
        guard
            !run.status.isTerminal, run.definition.requiresApproval(run.invocations[index].nodeID),
            [.pending, .writing].contains(run.invocations[index].status) else { return }
        run.invocations[index].status = .failed
        run.invocations[index].issue = reason
        run.status = .paused
        run.issue = reason
        run.automaticRetrySuppressed = true
        changed()
    }

    package mutating func didNotWrite(
        invocationID: UUID,
        reason: String,
        suppressAutomaticRetry: Bool = false,
        pauseRun: Bool = true,
        waitingReadiness: AgentWorkflowReadiness = .unavailable
    ) throws {
        let index = try index(of: invocationID)
        guard run.invocations[index].status == .writing else { return }
        if !run.status.isTerminal, run.definition.requiresApproval(run.invocations[index].nodeID) {
            try invalidateProtectedAction(invocationID: invocationID, reason: reason)
            return
        }
        run.invocations[index].status = run.status.isTerminal ? .cancelled : .pending
        run.invocations[index].issue = reason
        if !run.status.isTerminal {
            if pauseRun {
                run.status = .paused
                run.issue = reason
                if suppressAutomaticRetry {
                    run.automaticRetrySuppressed = true
                }
            } else if let bound = run.instance(for: run.invocations[index]) {
                waitForAgent(bound, reason: reason, readiness: waitingReadiness)
            } else {
                run.issue = reason
            }
        }
        changed()
    }

    package mutating func writeUncertain(invocationID: UUID, reason: String) throws {
        let index = try index(of: invocationID)
        guard [.writing, .awaitingAcceptance].contains(run.invocations[index].status) else { return }
        run.invocations[index].status = .uncertain
        run.invocations[index].issue = reason
        clearPendingAutomaticRetrySource(for: run.invocations[index].nodeID)
        if !run.status.isTerminal {
            run.status = .paused
            run.restartRecoveryPending = nil
            run.issue = reason
        }
        changed()
    }

    package func canBindFirstConversation(_ instance: AgentWorkflowInstance, invocationID: UUID? = nil) -> Bool {
        guard
            let bound = run.instances.first(where: { $0.id == instance.id }),
            bound.matchesProcess(instance), !bound.matchesBinding(instance) else { return false }
        return canBindFirstConversation(to: instance, replacing: bound, invocationID: invocationID)
    }

    private func canBindFirstConversation(
        to instance: AgentWorkflowInstance, replacing bound: AgentWorkflowInstance, invocationID: UUID? = nil
    ) -> Bool {
        guard
            AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: instance.pluginID),
            AgentForkSource.isValidSessionID(instance.conversationID, pluginID: instance.pluginID),
            bound.agentID == instance.agentID, bound.pluginID == instance.pluginID,
            bound.workspacePane.isSamePane(as: instance.workspacePane),
            bound.conversationID != instance.conversationID else { return false }
        let calls = run.invocations.filter { $0.delivery.toAgentID == bound.id }
        let written = calls.filter { [.writing, .awaitingAcceptance, .uncertain].contains($0.status) }
        return written.count == 1 && (invocationID == nil || written[0].id == invocationID)
            && calls.allSatisfy { $0.nativeTurnID == nil && $0.result == nil }
    }

    /// Used only after the original input was found in this target's verified native transcript.
    package mutating func recoverAcceptance(
        invocationID: UUID, instance: AgentWorkflowInstance, turn: PluginWorkflowTurn,
        allowFirstConversationBinding: Bool = false
    ) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        guard
            [.awaitingAcceptance, .uncertain].contains(invocation.status), invocation.nativeTurnID == nil,
            let bound = run.instance(for: invocation), bound.agentID == instance.agentID, bound.pluginID == instance.pluginID,
            bound.workspacePane.isSamePane(as: instance.workspacePane), !instance.conversationID.isEmpty,
            bound.conversationID.isEmpty || bound.conversationID == instance.conversationID
            || (allowFirstConversationBinding && canBindFirstConversation(to: instance, replacing: bound, invocationID: invocationID)),
            let participant = run.instances.firstIndex(where: { $0.agentID == instance.agentID }) else {
            throw AgentWorkflowError("Restore the original task's Agent tab and conversation before recovering it.")
        }
        run.instances[participant] = instance
        run.invocations[index].instance = instance
        run.invocations[index].delivery.toAgentID = instance.id
        try accept(invocationID: invocationID, instance: instance, nativeTurnID: turn.nativeTurnID, transcriptPath: turn.transcriptPath)
    }

    package mutating func accept(
        invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String, transcriptPath: String? = nil,
        bindFirstConversation: Bool = false, confirmsSelectedResult: Bool = false
    ) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        let bindsConversation = bindFirstConversation && canBindFirstConversation(instance, invocationID: invocationID)
        if !bindsConversation {
            try validate(instance, for: invocation)
        }
        let matchesTurn = if confirmsSelectedResult {
            [.running, .uncertain].contains(invocation.status) && invocation.nativeTurnID != nil
                && invocation.resultTurnID == nativeTurnID && transcriptPath != nil && invocation.resultTranscriptPath == transcriptPath
        } else {
            (invocation.nativeTurnID == nil || invocation.nativeTurnID == nativeTurnID)
                && (invocation.nativeTranscriptPath == nil || transcriptPath == nil || invocation.nativeTranscriptPath == transcriptPath)
        }
        guard !nativeTurnID.isEmpty, matchesTurn else {
            throw AgentWorkflowError("The native turn does not match this workflow invocation.")
        }
        if
            [.running, .uncertain].contains(invocation.status), invocation.resultTurnID == nativeTurnID,
            let transcriptPath, invocation.resultTranscriptPath == transcriptPath,
            run.instance(for: invocation)?.matchesBinding(instance) != true {
            // A verified replay of the selected turn confirms its resumed writer.
            run.invocations[index].instance = instance
            run.invocations[index].delivery.toAgentID = instance.id
            if invocation.status == .running {
                changed()
            }
        }
        if [.running, .succeeded, .failed].contains(invocation.status) {
            return
        }
        guard [.writing, .awaitingAcceptance, .uncertain].contains(invocation.status) else {
            throw AgentWorkflowError("No written workflow task is awaiting this acceptance.")
        }
        if bindsConversation, let participant = run.instances.firstIndex(where: { $0.id == instance.id }) {
            run.instances[participant].conversationID = instance.conversationID
            // A live pane may have moved; keep the destination captured at delivery.
            run.invocations[index].instance?.conversationID = instance.conversationID
        }
        if !confirmsSelectedResult {
            run.invocations[index].nativeTurnID = nativeTurnID
            run.invocations[index].nativeTranscriptPath = transcriptPath ?? invocation.nativeTranscriptPath
        }
        run.invocations[index].status = .running
        clearPendingAutomaticRetrySource(for: run.invocations[index].nodeID)
        if
            invocation.stepTurn == nil,
            run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit,
            let transcriptPath {
            run.invocations[index].stepTurn = .init(id: nativeTurnID, transcriptPath: transcriptPath, prompt: invocation.submissionText(pluginID: instance.pluginID))
        }
        run.invocations[index].issue = nil
        changed()
    }

    @discardableResult
    package mutating func succeed(_ result: AgentWorkflowResult, instance: AgentWorkflowInstance, now: Date) throws -> Bool {
        let index = try index(of: result.invocationID)
        let invocation = run.invocations[index]
        try validate(instance, for: invocation)
        guard let nativeTurnID = result.nativeTurnID, !nativeTurnID.isEmpty, invocation.resultTurnID == nativeTurnID else {
            throw AgentWorkflowError("The result has no matching accepted native turn.")
        }
        if [.running, .uncertain].contains(invocation.status), AgentAuthenticationFailure.matches(pluginID: instance.pluginID, text: result.text) {
            try fail(invocationID: invocation.id, instance: instance, nativeTurnID: nativeTurnID, reason: result.text)
            return true
        }
        if run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit {
            guard invocation.stepTurn?.completionRequested == true else { return false }
        }
        if run.definition.isLoopReentrySource(invocation.nodeID) {
            guard invocation.acceptanceDecision != nil else {
                throw AgentWorkflowError("Acceptance verification requires an explicit pass (complete-step) or failure (return-to-loop) decision before it can complete.")
            }
        }
        if invocation.status == .succeeded {
            return false
        }
        // A restart makes delivery uncertain, but a persisted receipt plus a
        // verified native result can settle that same call without resending it.
        guard [.running, .uncertain].contains(invocation.status) else {
            throw AgentWorkflowError("Verify the Agent's accepted task before recording a result.")
        }
        guard result.attachmentIDs.isEmpty else {
            throw AgentWorkflowError("Agent results contain text only. Reference files by their workspace paths.")
        }
        run.invocations[index].status = .succeeded
        run.invocations[index].result = result
        run.invocations[index].issue = nil
        run.invocations[index].checkInPending = nil
        run.invocations[index].pendingCheckInPrompt = nil
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        clearPendingAutomaticRetrySource(for: run.invocations[index].nodeID)
        if
            run.definition.isLoopReentrySource(invocation.nodeID),
            run.invocations[index].acceptanceDecision?.outcome == .returnToLoop {
            // Atomically clear this round's loop exit while preserving both Review and Verify
            // invocations so existing `readyNodeIDs` schedules same-round Judge findings (D1).
            run.loopExitRequest = nil
        }
        settle(now: now)
        changed()
        return true
    }

    package mutating func fail(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        nativeTurnID: String,
        reason: String,
        suppressAutomaticRetry: Bool = false
    ) throws {
        let index = try index(of: invocationID)
        try validate(instance, for: run.invocations[index])
        guard run.invocations[index].resultTurnID == nativeTurnID, !nativeTurnID.isEmpty else {
            throw AgentWorkflowError("The failure has no matching accepted native turn.")
        }
        if [.failed, .succeeded].contains(run.invocations[index].status) {
            if suppressAutomaticRetry, !run.status.isTerminal, run.automaticRetrySuppressed != true {
                run.automaticRetrySuppressed = true
                changed()
            }
            return
        }
        guard [.running, .uncertain].contains(run.invocations[index].status) else {
            throw AgentWorkflowError("The failed task has not been verified.")
        }
        run.invocations[index].status = .failed
        run.invocations[index].issue = reason
        run.invocations[index].retryFeedbackSkipState = .notAttempted
        run.invocations[index].checkInPending = nil
        if suppressAutomaticRetry {
            run.invocations[index].pendingCheckInPrompt = nil
        }
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        clearPendingAutomaticRetrySource(for: run.invocations[index].nodeID)
        if !run.status.isTerminal {
            run.status = .paused
            run.restartRecoveryPending = nil
            run.issue = reason
            if suppressAutomaticRetry {
                run.automaticRetrySuppressed = true
            }
        }
        changed()
    }

    /// Adopts an already-written Host progress check-in whose transcript flushed after
    /// Turn 1's delayed failure paused the step, restoring the invocation to `.running`
    /// on the verified check-in turn without resending the task.
    @discardableResult
    package mutating func adoptDelayedCheckInAfterFailure(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        turn: AgentWorkflowStepTurn
    ) throws -> Bool {
        guard !run.status.isTerminal, run.status == .paused, run.automaticRetrySuppressed != true else {
            return false
        }
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        guard
            invocation.round == run.round,
            invocation.status == .failed,
            self.invocation(nodeID: invocation.nodeID, round: run.round)?.id == invocationID,
            invocation.nativeTurnID != nil,
            invocation.stepTurn?.completionRequested != true,
            !run.definition.requiresApproval(invocation.nodeID),
            let expectedPrompt = invocation.pendingCheckInPrompt, !expectedPrompt.isEmpty,
            turn.prompt == expectedPrompt,
            let bound = run.instance(for: invocation), bound.matchesBinding(instance),
            invocation.resultTurnID != turn.id || invocation.resultTranscriptPath != turn.transcriptPath else {
            return false
        }
        let previousIssue = invocation.issue
        run.invocations[index].status = .running
        run.invocations[index].issue = nil
        run.invocations[index].stepTurn = turn
        run.invocations[index].checkInPending = nil
        run.invocations[index].pendingCheckInPrompt = nil
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        run.invocations[index].interruptedTurnID = nil
        run.invocations[index].interruptionResumeRequested = nil
        run.invocations[index].interruptionContinued = nil
        run.invocations[index].continuationTurnID = nil
        run.invocations[index].continuationInstance = nil
        let remainingBlocking = run.activeNodeIDs.compactMap { nodeID -> AgentWorkflowInvocation? in
            guard let latest = self.invocation(nodeID: nodeID, round: run.round) else { return nil }
            guard
                latest.status == .failed
                || latest.status == .uncertain
                || (latest.status == .running && latest.interruptedTurnID != nil) else { return nil }
            return latest
        }
        if remainingBlocking.isEmpty, run.pendingApproval == nil {
            run.status = run.finishRequest == nil ? .running : .finishing
            run.issue = nil
        } else if !remainingBlocking.isEmpty {
            let matchesRemaining = run.issue.map { issue in
                remainingBlocking.contains { $0.issue == issue }
            } ?? false
            if !matchesRemaining {
                run.issue = remainingBlocking.first(where: { $0.status == .failed && $0.issue != nil })?.issue
                    ?? remainingBlocking.first(where: { $0.issue != nil })?.issue
                    ?? run.issue
            }
        } else if run.pendingApproval != nil, run.issue == previousIssue {
            run.issue = "Waiting for human approval."
        }
        changed()
        return true
    }

    package mutating func clearPendingCheckInAfterFailure(invocationID: UUID) {
        guard
            !run.status.isTerminal,
            let index = run.invocations.firstIndex(where: { $0.id == invocationID }),
            run.invocations[index].status == .failed,
            run.invocations[index].pendingCheckInPrompt != nil else { return }
        run.invocations[index].pendingCheckInPrompt = nil
        changed()
    }

    package mutating func suppressAutomaticRetry(reason: String? = nil) {
        guard !run.status.isTerminal else { return }
        let nextIssue = reason ?? run.issue
        var clearedPendingCheckIn = false
        for index in run.invocations.indices where run.invocations[index].round == run.round && run.invocations[index].status == .failed {
            if run.invocations[index].pendingCheckInPrompt != nil {
                run.invocations[index].pendingCheckInPrompt = nil
                clearedPendingCheckIn = true
            }
        }
        guard run.automaticRetrySuppressed != true || run.issue != nextIssue || run.status != .paused || clearedPendingCheckIn else { return }
        run.status = .paused
        run.automaticRetrySuppressed = true
        run.issue = nextIssue
        changed()
    }

    package mutating func beginAutomaticResume(_ candidate: AgentWorkflowAutoResume.Candidate) throws {
        guard AgentWorkflowAutoResume.candidate(in: run) == candidate else {
            throw AgentWorkflowError("The workflow changed before automatic Exit and Resume.")
        }
        for index in run.invocations.indices where candidate.invocationIDs.contains(run.invocations[index].id) {
            run.invocations[index].automaticResumeAttempted = true
        }
        run.issue = "Automatically recovering the Agent login with Exit and Resume…"
        changed()
    }

    package mutating func interrupt(invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String, reason: String) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        try validate(instance, for: invocation)
        guard invocation.resultTurnID == nativeTurnID, [.running, .uncertain].contains(invocation.status) else { return }
        guard invocation.interruptedTurnID != nativeTurnID || invocation.interruptionContinued == true else { return }
        if invocation.stepTurn == nil, let path = invocation.nativeTranscriptPath {
            run.invocations[index].stepTurn = .init(id: nativeTurnID, transcriptPath: path, prompt: invocation.submissionText(pluginID: instance.pluginID))
        }
        run.invocations[index].stepTurn?.stopped = true
        run.invocations[index].stepTurn?.completionRequested = false
        run.invocations[index].acceptanceDecision = nil
        run.invocations[index].status = .running
        run.invocations[index].interruptedTurnID = nativeTurnID
        run.invocations[index].interruptionResumeRequested = nil
        run.invocations[index].interruptionContinued = nil
        run.invocations[index].continuationTurnID = nil
        run.invocations[index].continuationInstance = nil
        run.invocations[index].checkInPending = nil
        run.invocations[index].pendingCheckInPrompt = nil
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        run.invocations[index].issue = reason
        if run.finishRequest?.invocationID == invocationID {
            run.finishRequest = nil
        }
        if run.loopExitRequest?.invocationID == invocationID {
            run.loopExitRequest = nil
        }
        if !run.status.isTerminal {
            run.status = .paused
            run.restartRecoveryPending = nil
            run.issue = reason
        }
        changed()
    }

    /// A verified failure remains authoritative after a later turn requests completion.
    package mutating func failContinuation(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        turn: AgentWorkflowStepTurn,
        reason: String,
        interrupted: Bool = false,
        hasUnresolvedBackgroundTurn: Bool = false,
        suppressAutomaticRetry: Bool = false
    ) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        guard
            let bound = run.instance(for: invocation), bound.agentID == instance.agentID,
            bound.pluginID == instance.pluginID, bound.workspacePane.isSamePane(as: instance.workspacePane),
            invocation.nativeTurnID != nil, [.running, .uncertain].contains(invocation.status),
            run.acceptsStepContinuation(
                for: invocation,
                submittedText: turn.prompt,
                hasUnresolvedBackgroundTurn: hasUnresolvedBackgroundTurn
            ) else {
            throw AgentWorkflowError("The failed continuation does not belong to this workflow task.")
        }
        var failedTurn = turn
        failedTurn.stopped = true
        run.invocations[index].stepTurn = failedTurn
        run.invocations[index].instance = instance
        run.invocations[index].delivery.toAgentID = instance.id
        if interrupted {
            try interrupt(invocationID: invocationID, instance: instance, nativeTurnID: turn.id, reason: reason)
        } else {
            try fail(
                invocationID: invocationID,
                instance: instance,
                nativeTurnID: turn.id,
                reason: reason,
                suppressAutomaticRetry: suppressAutomaticRetry
            )
        }
    }

    /// Human turns are observed, not treated as new workflow deliveries.
    /// Returns `true` when the turn was accepted and updated the step; `false` when ignored.
    @discardableResult
    package mutating func observeStepTurn(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        turn: AgentWorkflowStepTurn,
        confirmsContinuation: Bool = false,
        allowingTerminal: Bool = false,
        hasUnresolvedBackgroundTurn: Bool = false
    ) throws -> Bool {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        guard
            let bound = run.instance(for: invocation),
            bound.matchesProcess(instance) || (run.isMultiTurnStep(for: invocation) && bound.agentID == instance.agentID && bound.pluginID == instance.pluginID) else {
            throw AgentWorkflowError("The Agent tab changed.")
        }
        guard
            !run.status.isTerminal || allowingTerminal, [.running, .uncertain].contains(invocation.status),
            run.acceptsStepContinuation(
                for: invocation,
                submittedText: turn.prompt,
                hasUnresolvedBackgroundTurn: hasUnresolvedBackgroundTurn
            ),
            run.isMultiTurnStep(for: invocation) || bound.matchesBinding(instance),
            invocation.nativeTurnID != nil, invocation.stepTurn?.completionRequested != true else { return false }
        let isPendingCheckInTurn = invocation.checkInPending == true
            && invocation.pendingCheckInPrompt?.isEmpty == false
            && turn.prompt == invocation.pendingCheckInPrompt
        let isSameUnstoppedTurn = invocation.resultTurnID == turn.id
            && invocation.stepTurn?.stopped != true
            && !confirmsContinuation
        let isIndependentTurn = !isPendingCheckInTurn && !isSameUnstoppedTurn
        if invocation.stepTurn?.id == turn.id {
            guard invocation.stepTurn?.transcriptPath == turn.transcriptPath else {
                throw AgentWorkflowError("The native turn changed its transcript path.")
            }
            // An answer to an asynchronous question may continue the same turn.
            // Keep that turn's original prompt for transcript verification.
            if confirmsContinuation || invocation.stepTurn?.stopped == true, invocation.continuationTurnID == turn.id {
                run.invocations[index].continuationInstance = nil
            }
            run.invocations[index].stepTurn?.stopped = false
        } else {
            run.invocations[index].stepTurn = turn
        }
        // A verified human continuation can resume this step in the same tab.
        // Keep the original receipt, but bind the selected result turn to its writer.
        if bound.id == instance.id, bound.matchesProcess(instance) {
            // Moving the live pane must not rewrite the saved delivery target.
            run.invocations[index].instance?.conversationID = instance.conversationID
        } else {
            var writer = instance
            if bound.matchesProcess(writer) {
                writer.workspacePane = bound.workspacePane
            }
            run.invocations[index].instance = writer
        }
        run.invocations[index].delivery.toAgentID = instance.id
        run.invocations[index].status = .running
        run.invocations[index].issue = nil
        run.invocations[index].checkInPending = nil
        run.invocations[index].pendingCheckInPrompt = nil
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        if isIndependentTurn, invocation.effectiveConsecutiveAutomaticCheckInCount > 0 {
            run.invocations[index].consecutiveAutomaticCheckInCount = 0
        }
        if invocation.interruptedTurnID != nil {
            run.invocations[index].interruptionContinued = true
        }
        changed()
        return true
    }

    private func validateRecipientAndPeerDirectories(
        liveRecipient: AgentWorkflowInstance,
        hostHomeDirectory: String?,
        homeDirectoriesByHostID: [UUID: String]
    ) throws {
        var liveInstances = run.instances
        if let idx = liveInstances.firstIndex(where: { $0.agentID == liveRecipient.agentID }) {
            liveInstances[idx] = liveRecipient
        } else {
            liveInstances.append(liveRecipient)
        }
        try validateDirectoryAlignment(
            instances: liveInstances,
            hostHomeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID,
            requireUnresolvedVerification: false
        )
    }

    private func validateRecipientDirectoryUnchanged(
        expected: AgentWorkflowInstance,
        live: AgentWorkflowInstance,
        actionDescription: String,
        hostHomeDirectory: String?,
        homeDirectoriesByHostID: [UUID: String]
    ) throws {
        let effectiveHome = homeDirectoriesByHostID[live.hostID]
            ?? (live.hostID == run.definition.hostID ? hostHomeDirectory : nil)
        let expectedNorm = AgentWorkflowDirectoryPath.normalize(expected.workingDirectory, homeDirectory: effectiveHome)
        let liveNorm = AgentWorkflowDirectoryPath.normalize(live.workingDirectory, homeDirectory: effectiveHome)
        if !expectedNorm.isEmpty, liveNorm != expectedNorm {
            throw AgentWorkflowError("\(live.displayName)'s working directory changed before \(actionDescription). Pause and resolve working directories before continuing.")
        }
    }

    package mutating func beginContinuation(
        _ expected: AgentWorkflowInvocation,
        instance: AgentWorkflowInstance,
        now: Date,
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:]
    ) throws {
        try requireScheduling(now: now)
        let index = try index(of: expected.id)
        let invocation = run.invocations[index]
        guard
            invocation.status == .running, invocation.round == run.round,
            let turn = invocation.stepTurn, turn.id == expected.stepTurn?.id,
            turn.transcriptPath == expected.stepTurn?.transcriptPath, !turn.completionRequested,
            invocation.interruptionContinued != true || turn.stopped,
            invocation.continuationTurnID != turn.id,
            let node = run.definition.nodes.first(where: { $0.id == invocation.nodeID }),
            !run.definition.requiresApproval(node.id),
            node.completion == .explicit || invocation.interruptedTurnID != nil,
            let current = run.definition.instance(for: node.agentInstanceID, in: run.instances),
            current.matchesBinding(instance), instance.readiness == .ready else {
            throw AgentWorkflowError("The step changed or a continuation was already sent. Check the Agent tab before continuing again.")
        }
        try validateRecipientDirectoryUnchanged(
            expected: current,
            live: instance,
            actionDescription: "continuing",
            hostHomeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        try validateRecipientAndPeerDirectories(
            liveRecipient: instance,
            hostHomeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        run.invocations[index].continuationTurnID = turn.id
        run.invocations[index].continuationInstance = instance
        run.invocations[index].issue = "Continuation requested. Waiting for the Agent to accept it; the original task will not be resent."
        changed()
    }

    package mutating func continuationNotWritten(_ expected: AgentWorkflowInvocation) throws {
        let index = try index(of: expected.id)
        guard
            run.invocations[index].continuationTurnID == expected.stepTurn?.id,
            run.invocations[index].continuationInstance != nil else { return }
        run.invocations[index].continuationTurnID = nil
        run.invocations[index].continuationInstance = nil
        if run.invocations[index].status == .running {
            run.invocations[index].issue = nil
        }
        changed()
    }

    package mutating func stopStepTurn(
        invocationID: UUID,
        turnID: String,
        preservingPendingCheckIn: Bool = false
    ) throws {
        let index = try index(of: invocationID)
        guard run.invocations[index].stepTurn?.id == turnID else { return }
        let alreadyStopped = run.invocations[index].stepTurn?.stopped == true
        let clearsPendingCheckIn = !preservingPendingCheckIn
            && (run.invocations[index].checkInPending != nil || run.invocations[index].pendingCheckInPrompt != nil)
        let clearsStall = run.invocations[index].stalledSince != nil || run.invocations[index].stallReason != nil
        guard !alreadyStopped || clearsPendingCheckIn || clearsStall else { return }
        run.invocations[index].stepTurn?.stopped = true
        if !preservingPendingCheckIn {
            run.invocations[index].checkInPending = nil
            run.invocations[index].pendingCheckInPrompt = nil
        }
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        changed()
    }

    package struct CheckInRollback: Sendable {
        package let wasAutomatic: Bool
        package let previousCount: Int?
        package let previousAutomaticCount: Int?
        package let previousConsecutiveAutomaticCount: Int?
        package let expectedConsecutiveAutomaticCount: Int?
        package let previousLastCheckInAt: Date?
        package let previousCheckInPending: Bool?
        package let previousPendingCheckInPrompt: String?
        package let previousStalledSince: Date?
        package let previousStallReason: String?
        package let initializedStepTurn: Bool
        package let expectedLastCheckInAt: Date
        package let expectedPrompt: String
        package let expectedResultTurnID: String?
    }

    /// Authorizes a non-destructive progress check-in for a running step (both explicit
    /// and reply-end steps). Protected approval actions are never eligible. On reply-end
    /// steps, initializes `stepTurn` and stores `pendingCheckInPrompt` so only the matching
    /// Host-delivered check-in prompt can take over the turn once.
    package mutating func beginCheckIn(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        prompt: String,
        isAutomatic: Bool,
        maxAutomaticCheckIns: Int?,
        hardMaxAutomaticCheckIns: Int? = nil,
        now: Date,
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:]
    ) throws -> CheckInRollback {
        try requireScheduling(now: now)
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        guard !run.definition.requiresApproval(invocation.nodeID) else {
            throw AgentWorkflowError("Protected approval actions cannot receive progress check-ins. Check the Agent tab directly.")
        }
        guard
            run.finishRequest?.invocationID != invocationID,
            run.loopExitRequest?.invocationID != invocationID,
            invocation.acceptanceDecision == nil else {
            throw AgentWorkflowError("This step already requested workflow completion, loop exit, or loop return. Pause the workflow to review its saved reply instead.")
        }
        guard !prompt.isEmpty else {
            throw AgentWorkflowError("The progress check-in prompt cannot be empty.")
        }
        let node = run.definition.nodes.first { $0.id == invocation.nodeID }
        guard
            invocation.status == .running, invocation.round == run.round,
            let nativeTurnID = invocation.nativeTurnID, !nativeTurnID.isEmpty,
            invocation.stepTurn?.stopped != true, invocation.stepTurn?.completionRequested != true,
            invocation.hasAskedQuestion != true,
            let invocationBound = run.instance(for: invocation),
            invocationBound.matchesBinding(instance) else {
            throw AgentWorkflowError("This step is no longer eligible for a progress check-in.")
        }
        let directoryReference = node.flatMap { run.definition.instance(for: $0.agentInstanceID, in: run.instances) }
            ?? invocationBound
        try validateRecipientDirectoryUnchanged(
            expected: directoryReference,
            live: instance,
            actionDescription: "checking progress",
            hostHomeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        try validateRecipientAndPeerDirectories(
            liveRecipient: instance,
            hostHomeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        if isAutomatic {
            guard invocation.checkInPending != true else {
                throw AgentWorkflowError("A progress check-in is already awaiting an Agent turn.")
            }
            if let limit = maxAutomaticCheckIns {
                guard limit > 0 else {
                    throw AgentWorkflowError("Automatic progress check-ins are disabled.")
                }
                guard invocation.effectiveConsecutiveAutomaticCheckInCount < limit else {
                    throw AgentWorkflowError("Automatic progress check-in limit reached for this step.")
                }
                let hardLimit = hardMaxAutomaticCheckIns
                    ?? AgentWorkflowStallConfiguration(maxCheckIns: limit).effectiveHardMaxCheckIns
                let stepAutoCount = run.automaticCheckInCount(forNodeID: invocation.nodeID, round: invocation.round)
                guard stepAutoCount < hardLimit else {
                    throw AgentWorkflowError("Step automatic progress check-in safety limit reached.")
                }
            } else if let hardLimit = hardMaxAutomaticCheckIns {
                let stepAutoCount = run.automaticCheckInCount(forNodeID: invocation.nodeID, round: invocation.round)
                guard hardLimit > 0, stepAutoCount < hardLimit else {
                    throw AgentWorkflowError("Step automatic progress check-in safety limit reached.")
                }
            }
        } else if invocation.checkInPending == true, let last = invocation.lastCheckInAt, now.timeIntervalSince(last) < 30 {
            throw AgentWorkflowError("A progress check-in was just sent. Wait a moment before checking again.")
        }
        let nextCount = (invocation.checkInCount ?? 0) + 1
        let nextConsecutive: Int? = isAutomatic
            ? invocation.effectiveConsecutiveAutomaticCheckInCount + 1
            : nil
        let initializedStepTurn = invocation.stepTurn == nil && invocation.nativeTranscriptPath?.isEmpty == false
        if initializedStepTurn, let path = invocation.nativeTranscriptPath {
            run.invocations[index].stepTurn = .init(
                id: nativeTurnID,
                transcriptPath: path,
                prompt: invocation.submissionText(pluginID: instance.pluginID)
            )
        }
        let rollback = CheckInRollback(
            wasAutomatic: isAutomatic,
            previousCount: invocation.checkInCount,
            previousAutomaticCount: invocation.automaticCheckInCount,
            previousConsecutiveAutomaticCount: invocation.consecutiveAutomaticCheckInCount,
            expectedConsecutiveAutomaticCount: nextConsecutive,
            previousLastCheckInAt: invocation.lastCheckInAt,
            previousCheckInPending: invocation.checkInPending,
            previousPendingCheckInPrompt: invocation.pendingCheckInPrompt,
            previousStalledSince: invocation.stalledSince,
            previousStallReason: invocation.stallReason,
            initializedStepTurn: initializedStepTurn,
            expectedLastCheckInAt: now,
            expectedPrompt: prompt,
            expectedResultTurnID: run.invocations[index].resultTurnID
        )
        run.invocations[index].checkInCount = nextCount
        if isAutomatic {
            run.invocations[index].automaticCheckInCount = (invocation.automaticCheckInCount ?? 0) + 1
            run.invocations[index].consecutiveAutomaticCheckInCount = nextConsecutive
        }
        run.invocations[index].lastCheckInAt = now
        run.invocations[index].checkInPending = true
        run.invocations[index].pendingCheckInPrompt = prompt
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        changed()
        return rollback
    }

    /// Resets consecutive automatic check-ins only after a manual check-in is confirmed
    /// written to the terminal, never clobbering a later automatic check-in.
    /// Also allows resetting an invocation that received a delayed failure while preserving
    /// this manual check-in's `pendingCheckInPrompt` for `adoptDelayedCheckInAfterFailure`.
    package mutating func confirmManualCheckInWritten(invocationID: UUID, rollback: CheckInRollback) throws {
        guard !rollback.wasAutomatic else { return }
        let index = try index(of: invocationID)
        let current = run.invocations[index]
        let isAdoptableFailure = current.status == .failed
            && current.pendingCheckInPrompt == rollback.expectedPrompt
        guard
            current.status == .running || isAdoptableFailure,
            current.lastCheckInAt == rollback.expectedLastCheckInAt,
            (current.automaticCheckInCount ?? 0) == (rollback.previousAutomaticCount ?? 0),
            current.effectiveConsecutiveAutomaticCheckInCount > 0 else {
            return
        }
        run.invocations[index].consecutiveAutomaticCheckInCount = 0
        changed()
    }

    package mutating func checkInNotWritten(invocationID: UUID, rollback: CheckInRollback) throws {
        let index = try index(of: invocationID)
        let current = run.invocations[index]
        // Confirmed non-write always refunds this attempt's pre-deducted counts,
        // even if a concurrent new turn or Stop already advanced the step state.
        let currentTotal = current.checkInCount ?? 0
        run.invocations[index].checkInCount = currentTotal > 1 ? currentTotal - 1 : nil
        if rollback.wasAutomatic {
            let currentAuto = current.automaticCheckInCount ?? 0
            run.invocations[index].automaticCheckInCount = currentAuto > 1 ? currentAuto - 1 : nil
            // Restore consecutive count only if no concurrent real progress, new turn,
            // or newer check-in already superseded this attempt.
            if
                current.lastCheckInAt == rollback.expectedLastCheckInAt,
                current.resultTurnID == rollback.expectedResultTurnID,
                current.consecutiveAutomaticCheckInCount == rollback.expectedConsecutiveAutomaticCount {
                run.invocations[index].consecutiveAutomaticCheckInCount = rollback.previousConsecutiveAutomaticCount
            }
        }
        if current.lastCheckInAt == rollback.expectedLastCheckInAt {
            run.invocations[index].lastCheckInAt = rollback.previousLastCheckInAt
        }
        // Restore pending/turn/stall state only if this exact attempt was not superseded
        // by a newer native turn, Stop, or later check-in.
        if
            current.checkInPending == true,
            current.lastCheckInAt == rollback.expectedLastCheckInAt,
            current.pendingCheckInPrompt == rollback.expectedPrompt,
            current.resultTurnID == rollback.expectedResultTurnID {
            run.invocations[index].checkInPending = rollback.previousCheckInPending
            run.invocations[index].pendingCheckInPrompt = rollback.previousPendingCheckInPrompt
            if current.status == .running, current.hasAskedQuestion != true, current.stepTurn?.stopped != true {
                run.invocations[index].stalledSince = rollback.previousStalledSince
                run.invocations[index].stallReason = rollback.previousStallReason
            }
            if rollback.initializedStepTurn {
                run.invocations[index].stepTurn = nil
            }
        }
        changed()
    }

    @discardableResult
    package mutating func resetConsecutiveAutomaticCheckIns(
        invocationID: UUID,
        expectedCheckInCount: Int?,
        expectedLastCheckInAt: Date?,
        expectedTurnID: String?
    ) -> Bool {
        guard
            [.running, .finishing].contains(run.status),
            let index = run.invocations.firstIndex(where: { $0.id == invocationID }),
            run.invocations[index].round == run.round,
            run.invocations[index].status == .running,
            run.invocations[index].checkInPending != true,
            run.invocations[index].checkInCount == expectedCheckInCount,
            run.invocations[index].lastCheckInAt == expectedLastCheckInAt,
            run.invocations[index].resultTurnID == expectedTurnID else {
            return false
        }
        let clearsStall = run.invocations[index].stalledSince != nil || run.invocations[index].stallReason != nil
        let resetsConsecutive = run.invocations[index].effectiveConsecutiveAutomaticCheckInCount > 0
        guard resetsConsecutive || clearsStall else { return false }
        if resetsConsecutive {
            run.invocations[index].consecutiveAutomaticCheckInCount = 0
        }
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        changed()
        return true
    }

    @discardableResult
    package mutating func markStalled(invocationID: UUID, reason: String, since: Date) -> Bool {
        guard
            [.running, .finishing].contains(run.status),
            let index = run.invocations.firstIndex(where: { $0.id == invocationID }),
            run.invocations[index].round == run.round,
            run.invocations[index].status == .running,
            run.invocations[index].stepTurn?.stopped != true,
            run.invocations[index].hasAskedQuestion != true else { return false }
        let targetSince = run.invocations[index].stalledSince ?? since
        guard run.invocations[index].stalledSince != targetSince || run.invocations[index].stallReason != reason else {
            return false
        }
        run.invocations[index].stalledSince = targetSince
        run.invocations[index].stallReason = reason
        changed()
        return true
    }

    @discardableResult
    package mutating func clearStalled(invocationID: UUID) -> Bool {
        guard
            let index = run.invocations.firstIndex(where: { $0.id == invocationID }),
            run.invocations[index].stalledSince != nil || run.invocations[index].stallReason != nil else { return false }
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        changed()
        return true
    }

    package mutating func requestStepCompletion(invocationID: UUID, instance: AgentWorkflowInstance, turnID: String?, now: Date) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        try validate(instance, for: invocation)
        guard
            !run.status.isTerminal, now < run.authorizationExpiresAt,
            invocation.round == run.round, invocation.status == .running,
            run.instance(for: invocation)?.matchesBinding(instance) == true,
            run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit,
            let turn = invocation.stepTurn, turn.id == turnID,
            invocation.continuationTurnID != turn.id || invocation.continuationInstance == nil,
            !turn.stopped || turn.completionRequested else {
            throw AgentWorkflowError("This step needs a current accepted Agent turn before it can be completed.")
        }
        if run.definition.isLoopReentrySource(invocation.nodeID) {
            if invocation.acceptanceDecision?.outcome == .returnToLoop {
                throw AgentWorkflowError("This acceptance verification step already requested return-to-loop. Finish the turn to hand off its failure report instead of marking it passed.")
            }
            if invocation.acceptanceDecision?.outcome == .passed, turn.completionRequested {
                return
            }
            run.invocations[index].acceptanceDecision = .init(outcome: .passed, reason: nil, decidedAt: now)
            run.invocations[index].stepTurn?.completionRequested = true
            changed()
            return
        }
        guard !turn.completionRequested else { return }
        run.invocations[index].stepTurn?.completionRequested = true
        changed()
    }

    package mutating func requestLoopReentry(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        turnID: String?,
        reason: String,
        now: Date
    ) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        try validate(instance, for: invocation)
        guard run.definition.isLoopReentrySource(invocation.nodeID) else {
            throw AgentWorkflowError("This step is not authorized to return to the workflow loop.")
        }
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !run.status.isTerminal, now < run.authorizationExpiresAt,
            invocation.round == run.round, invocation.status == .running,
            run.hasExitedLoop, run.finishRequest == nil,
            run.instance(for: invocation)?.matchesBinding(instance) == true,
            !trimmedReason.isEmpty,
            let turn = invocation.stepTurn, turn.id == turnID,
            invocation.continuationTurnID != turn.id || invocation.continuationInstance == nil,
            !turn.stopped || turn.completionRequested else {
            throw AgentWorkflowError("This step needs a current accepted Agent turn before it can return to the workflow loop.")
        }
        if invocation.acceptanceDecision?.outcome == .passed
            || (turn.completionRequested && invocation.acceptanceDecision == nil) {
            throw AgentWorkflowError("This acceptance verification step already requested completion to advance. It cannot also return to the workflow loop.")
        }
        if invocation.acceptanceDecision?.outcome == .returnToLoop, turn.completionRequested {
            return
        }
        run.invocations[index].acceptanceDecision = .init(outcome: .returnToLoop, reason: trimmedReason, decidedAt: now)
        run.invocations[index].stepTurn?.completionRequested = true
        changed()
    }

    package mutating func recordQuestion(instance: AgentWorkflowInstance) {
        guard
            !run.status.isTerminal,
            run.instances.contains(where: { $0.matchesBinding(instance) }) || canBindFirstConversation(instance),
            let index = run.invocations.firstIndex(where: {
                $0.delivery.toAgentID == instance.id && [.writing, .awaitingAcceptance, .running].contains($0.status)
            }), run.invocations[index].hasAskedQuestion != true else { return }
        run.invocations[index].hasAskedQuestion = true
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        changed()
    }

    package mutating func clearResolvedQuestion(instance: AgentWorkflowInstance) {
        guard
            !run.status.isTerminal,
            run.instances.contains(where: { $0.matchesBinding(instance) }) else { return }
        var cleared = false
        for index in run.invocations.indices where
            run.invocations[index].delivery.toAgentID == instance.id
            && [.writing, .awaitingAcceptance, .running].contains(run.invocations[index].status)
            && run.invocations[index].hasAskedQuestion == true {
            run.invocations[index].hasAskedQuestion = nil
            cleared = true
        }
        if cleared {
            changed()
        }
    }

    /// Revokes a stale remote turn's completion/decision flags only when the authoritative
    /// Participant Host proves the turn was interrupted (`.uncertain` without completion/decision)
    /// or advanced to a distinct follow-up turn. Never used for local background `waitForResult`.
    package mutating func revokeRemoteStepCompletion(invocationID: UUID) {
        guard
            !run.status.isTerminal,
            let index = run.invocations.firstIndex(where: { $0.id == invocationID }),
            [.running, .uncertain].contains(run.invocations[index].status) else { return }
        var didMutate = false
        if run.invocations[index].stepTurn?.completionRequested == true {
            run.invocations[index].stepTurn?.completionRequested = false
            didMutate = true
        }
        if run.invocations[index].acceptanceDecision != nil {
            run.invocations[index].acceptanceDecision = nil
            didMutate = true
        }
        if run.loopExitRequest?.invocationID == invocationID {
            run.loopExitRequest = nil
            didMutate = true
        }
        if run.finishRequest?.invocationID == invocationID {
            run.finishRequest = nil
            if run.status == .finishing {
                run.status = .running
            }
            didMutate = true
        }
        if didMutate {
            changed()
        }
    }

    package mutating func waitForResult(invocationID: UUID, turnID: String?, reason: String) {
        guard
            !run.status.isTerminal,
            let index = run.invocations.firstIndex(where: { $0.id == invocationID && $0.resultTurnID == turnID }),
            run.invocations[index].status == .running else { return }
        run.invocations[index].status = .uncertain
        run.invocations[index].issue = reason
        run.invocations[index].checkInPending = nil
        run.invocations[index].pendingCheckInPrompt = nil
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        run.status = .paused
        run.issue = reason
        changed()
    }

    package mutating func pause(reason: String, operatorInitiated: Bool = false) {
        guard !run.status.isTerminal else { return }
        guard run.status != .paused || run.issue != reason || operatorInitiated || run.restartRecoveryPending == true else { return }
        run.status = .paused
        run.restartRecoveryPending = nil
        run.issue = reason
        if operatorInitiated {
            run.automaticRetrySuppressed = true
            run.pendingAutomaticRetrySources = nil
            run.controlRevision = (run.controlRevision ?? 0) + 1
            for index in run.invocations.indices where run.invocations[index].round == run.round && run.invocations[index].status == .failed {
                run.invocations[index].pendingCheckInPrompt = nil
            }
        }
        changed()
    }

    package mutating func failRestartRecovery(reason: String, suppressAutomaticRetry: Bool = false) {
        guard !run.status.isTerminal, run.status == .paused, run.restartRecoveryPending == true else { return }
        run.restartRecoveryPending = nil
        run.issue = reason
        if suppressAutomaticRetry {
            run.automaticRetrySuppressed = true
            run.pendingAutomaticRetrySources = nil
        }
        changed()
    }

    package mutating func waitForAgent(
        _ instance: AgentWorkflowInstance,
        reason: String,
        readiness: AgentWorkflowReadiness = .unavailable
    ) {
        guard
            !run.status.isTerminal,
            let index = run.instances.firstIndex(where: { $0.matchesBinding(instance) }) else { return }
        let issue = run.status == .paused ? run.issue : "Waiting for Agent: \(instance.displayName). \(reason)"
        guard run.instances[index].readiness != readiness || run.issue != issue else { return }
        run.instances[index].readiness = readiness
        run.issue = issue
        changed()
    }

    @discardableResult
    package mutating func refreshBindings(
        instances: [AgentWorkflowInstance],
        scopedHostIDs: Set<UUID>? = nil,
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:],
        validateDirectories: Bool = true
    ) throws -> String? {
        var replacements: [AgentWorkflowInstance] = []
        var waiting: [String] = []
        var busyWaiting: [String] = []
        let currentRun = run
        let pendingAgentIDs = Set(
            currentRun.invocations
                .filter { $0.status == .pending }
                .compactMap { currentRun.instance(for: $0)?.agentID }
        )
        for id in run.definition.agentInstanceIDs {
            if run.definition.agentLaunchSpecs?[id] != nil, run.definition.instance(for: id, in: run.instances) == nil {
                continue
            }
            let saved = run.definition.instance(for: id, in: run.instances)
            let matchedLive = run.definition.instance(for: id, in: instances)
            guard var live = matchedLive ?? saved else {
                throw AgentWorkflowError("The workflow has no saved Agent tab.")
            }
            let isInScope = scopedHostIDs.map { $0.contains(live.hostID) } ?? true
            let isPresent = matchedLive != nil
            if isInScope, !isPresent {
                live.readiness = .unavailable
            } else if !isInScope, let saved {
                live = saved
            }
            if isInScope, isPresent, let issue = live.capabilityIssue {
                throw AgentWorkflowError("\(live.displayName): \(issue)")
            }
            if isInScope, isPresent, (live.capabilities?.maximumInputBytes ?? 0) <= 0 {
                throw AgentWorkflowError("\(live.displayName): Workflow support is unavailable. Check the Agent's CtrlX plugin.")
            }
            if live.readiness == .unavailable {
                waiting.append(live.displayName)
            } else if live.readiness == .busy, pendingAgentIDs.contains(live.agentID) {
                busyWaiting.append(live.displayName)
            }
            replacements.append(live)
        }
        var updated = false
        for index in run.instances.indices {
            guard let live = replacements.first(where: { $0.agentID == run.instances[index].agentID }) else { continue }
            // First-conversation confirmation is committed with its receipt.
            if
                run.instances[index] != live,
                !canBindFirstConversation(live) {
                run.instances[index] = live
                updated = true
            }
        }
        let issue: String? = if !waiting.isEmpty {
            "Waiting for Agent: \(waiting.joined(separator: "; ")). Resume the Agent in its existing tab; the workflow will continue automatically."
        } else if !busyWaiting.isEmpty {
            "Waiting for Agent: \(busyWaiting.joined(separator: "; ")). The Agent is still working."
        } else {
            nil
        }
        if run.status != .paused {
            if run.issue != issue {
                run.issue = issue
                updated = true
            }
        }
        // D2 (#1): Reject mid-run per-Host directory drift before refreshing pending
        // invocation inputs so a peer that `cd`d into another worktree pauses the run
        // instead of receiving the next step.
        if validateDirectories {
            try validateDirectoryAlignment(
                instances: run.instances,
                hostHomeDirectory: hostHomeDirectory,
                homeDirectoriesByHostID: homeDirectoriesByHostID,
                requireUnresolvedVerification: false
            )
        }
        for index in run.invocations.indices where run.invocations[index].status == .pending {
            let invocation = run.invocations[index]
            guard
                let node = run.definition.nodes.first(where: { $0.id == invocation.nodeID }),
                let live = run.definition.instance(for: node.agentInstanceID, in: run.instances) else { continue }
            let previous = run.instance(for: invocation)
            let instanceUnchanged = previous.map {
                $0.matchesBinding(live) && $0.paneID == live.paneID && $0.workingDirectory == live.workingDirectory
            } == true
            let canRefreshInput = node.kind == .agent && !run.definition.requiresApproval(node.id)
            let hasPublisherDependency = canRefreshInput && publisherWorkingDirectory(for: node) != nil
            if instanceUnchanged, !hasPublisherDependency {
                continue
            }
            if canRefreshInput, previous?.workingDirectory != live.workingDirectory || hasPublisherDependency {
                let refreshed = try composeInput(
                    node: node,
                    invocationID: invocation.id,
                    round: invocation.round,
                    sources: invocation.delivery.sources,
                    workingDirectory: live.workingDirectory
                )
                if refreshed != invocation.delivery.input {
                    guard refreshed.attachmentIDs.count <= AgentWorkflowWire.maximumAttachments else {
                        throw AgentWorkflowError("The combined input exceeds 32 attachments. Nothing was sent.")
                    }
                    guard let capabilities = live.capabilities else {
                        throw AgentWorkflowError("The Agent's input capabilities are unavailable.")
                    }
                    guard refreshed.text.utf8.count <= capabilities.maximumInputBytes else {
                        throw AgentWorkflowError("The complete input exceeds \(node.name)'s input limit. Nothing was sent.")
                    }
                    run.invocations[index].delivery = AgentWorkflowDelivery(
                        runID: invocation.delivery.runID,
                        round: invocation.delivery.round,
                        invocationID: invocation.delivery.invocationID,
                        toAgentID: live.id,
                        sources: invocation.delivery.sources,
                        input: refreshed
                    )
                    run.invocations[index].instance = live
                    updated = true
                    continue
                }
                if instanceUnchanged {
                    continue
                }
            }
            run.invocations[index].delivery.toAgentID = live.id
            run.invocations[index].instance = live
            updated = true
        }
        if updated {
            changed()
        }
        return issue
    }

    package func hasPublisherDirectoryDependency(for nodeID: UUID) -> Bool {
        guard
            !run.definition.requiresApproval(nodeID),
            let node = run.definition.nodes.first(where: { $0.id == nodeID }),
            node.kind == .agent else { return false }
        return publisherWorkingDirectory(for: node) != nil
    }

    package func validateCurrentPublisherDirectory(
        for invocation: AgentWorkflowInvocation,
        workingDirectory: String? = nil
    ) throws {
        guard
            !run.definition.requiresApproval(invocation.nodeID),
            let node = run.definition.nodes.first(where: { $0.id == invocation.nodeID }),
            node.kind == .agent,
            publisherWorkingDirectory(for: node) != nil else { return }
        let effectiveWorkingDirectory = workingDirectory
            ?? invocation.instance?.workingDirectory
            ?? run.definition.instance(for: node.agentInstanceID, in: run.instances)?.workingDirectory
        let expected = try composeInput(
            node: node,
            invocationID: invocation.id,
            round: invocation.round,
            sources: invocation.delivery.sources,
            workingDirectory: effectiveWorkingDirectory
        )
        if expected != invocation.delivery.input {
            throw AgentWorkflowError("The publisher's working folder changed before submission. Pause and continue to refresh \(node.name)'s task input.")
        }
    }

    private func publisherWorkingDirectory(for node: AgentWorkflowNode) -> String? {
        let artifactProducerID = node.kind == .approval ? run.definition.approvalAction(for: node.id)?.id : node.id
        return artifactProducerID
            .flatMap { run.definition.approvalRequiringArtifacts(fedBy: $0) }
            .flatMap { run.definition.approvalAction(for: $0.id) }
            .flatMap { run.definition.resolvedWorkingDirectory(for: $0.agentInstanceID, in: run.instances) }
    }

    private func composeInput(
        node: AgentWorkflowNode,
        invocationID: UUID,
        round: Int,
        sources: [AgentWorkflowSource],
        workingDirectory: String?
    ) throws -> AgentWorkflowInput {
        var answers: [AgentWorkflowPrompt.Answer] = []
        for source in sources {
            guard
                let upstreamCall = run.invocations.first(where: { $0.nodeID == source.nodeID && $0.result?.id == source.resultID }),
                let result = upstreamCall.result,
                let sourceNode = run.definition.nodes.first(where: { $0.id == source.nodeID }) else {
                throw AgentWorkflowError("An upstream result is missing.")
            }
            let includesResult = run.definition.includesContextSource(
                sourceNode.id,
                sourceRound: upstreamCall.round,
                for: node.id,
                targetRound: round
            )
            if includesResult {
                answers.append(.init(role: sourceNode.name, round: upstreamCall.round, text: result.text, attachmentIDs: result.attachmentIDs, kind: sourceNode.kind))
            }
        }
        // Public correlation marker, not a credential. The adapter verifies the
        // submitted prompt and native conversation before trusting an event.
        return AgentWorkflowPrompt.compose(
            definition: run.definition,
            node: node,
            answers: answers,
            invocationReference: invocationID.uuidString,
            round: round,
            workingDirectory: workingDirectory,
            publisherWorkingDirectory: publisherWorkingDirectory(for: node),
            isFirstAcceptanceVerification: !run.hasCompletedAcceptanceVerification(beforeRound: round)
        )
    }

    package func unprovisionedRoleID(for nodeID: UUID) -> UUID? {
        guard let node = run.definition.nodes.first(where: { $0.id == nodeID }) else { return nil }
        let directRoleID: UUID? = switch node.kind {
        case .agent: node.agentInstanceID
        case .approval: run.definition.approvalAction(for: node.id)?.agentInstanceID
        case .content: nil
        }
        if
            let directRoleID,
            run.definition.instance(for: directRoleID, in: run.instances) == nil,
            run.definition.agentLaunchSpecs?[directRoleID] != nil {
            return directRoleID
        }
        // When a ready step feeds an artifact-verified approval gate, provision that gate's
        // publisher role beforehand so both the prompt's publisher directory and pre-success
        // candidate verification operate on the real spawned publisher instance.
        let artifactProducerID = node.kind == .approval ? run.definition.approvalAction(for: node.id)?.id : node.id
        if
            let artifactProducerID,
            let artifactGate = run.definition.approvalRequiringArtifacts(fedBy: artifactProducerID),
            let publisherRoleID = run.definition.approvalAction(for: artifactGate.id)?.agentInstanceID,
            run.definition.instance(for: publisherRoleID, in: run.instances) == nil,
            run.definition.agentLaunchSpecs?[publisherRoleID] != nil {
            return publisherRoleID
        }
        return nil
    }

    /// Resolves the initial model/effort to pass when launching an auto-created role:
    /// prefers the explicit modelSelection of the first ready step targeting that role so
    /// fresh Agents without a native conversation yet launch directly on the right model.
    package func initialLaunchModelSelection(for roleID: UUID) -> AgentModelSelection? {
        guard let spec = run.definition.agentLaunchSpecs?[roleID] else { return nil }
        if spec.effectiveMode == .fork {
            return spec.forkModelPolicy == .custom ? spec.modelSelection : nil
        }
        let fallback = spec.modelSelection
        for nodeID in readyNodeIDs {
            guard let node = run.definition.nodes.first(where: { $0.id == nodeID }) else { continue }
            if node.kind == .agent, node.agentInstanceID == roleID {
                return node.modelSelection ?? fallback
            }
            if node.kind == .approval, let action = run.definition.approvalAction(for: node.id), action.agentInstanceID == roleID {
                return action.modelSelection ?? fallback
            }
            let producerID = node.kind == .approval ? run.definition.approvalAction(for: node.id)?.id : node.id
            if
                let producerID,
                let gate = run.definition.approvalRequiringArtifacts(fedBy: producerID),
                let action = run.definition.approvalAction(for: gate.id),
                action.agentInstanceID == roleID {
                return action.modelSelection ?? fallback
            }
        }
        return fallback
    }

    @discardableResult
    package mutating func beginProvisioningRole(
        roleID: UUID, creationID: UUID, pluginID: String, workingDirectory: String, now: Date
    ) throws -> AgentWorkflowProvisionedRole {
        try requireScheduling(now: now)
        guard let spec = run.definition.agentLaunchSpecs?[roleID], run.definition.instance(for: roleID, in: run.instances) == nil else {
            throw AgentWorkflowError("This role is not awaiting auto-creation.")
        }
        if let existing = run.provisionedRoles?[roleID] {
            return existing
        }
        let record = AgentWorkflowProvisionedRole(
            roleID: roleID,
            creationID: creationID,
            pluginID: pluginID,
            workingDirectory: workingDirectory,
            status: .launching,
            startedAt: now,
            hostID: spec.hostID,
            autoRecycle: spec.shouldAutoRecycle ? true : nil
        )
        var provisioned = run.provisionedRoles ?? [:]
        provisioned[roleID] = record
        run.provisionedRoles = provisioned
        let roleName = run.definition.agents.first { $0.id == roleID }?.name ?? "Role"
        run.issue = "Launching \(roleName) (\(pluginID))…"
        changed()
        return record
    }

    package mutating func recordProvisionedRolePane(
        roleID: UUID,
        paneID: String,
        serverID: String,
        workingDirectory: String? = nil
    ) throws {
        guard var record = run.provisionedRoles?[roleID] else {
            throw AgentWorkflowError("This role has no active launch record.")
        }
        let changedPane = (record.paneID != nil && record.paneID != paneID)
            || (record.serverID != nil && record.serverID != serverID)
        record.paneID = paneID
        record.serverID = serverID
        if changedPane {
            // R1: Controlled Fresh pane recreation after the previous pane disappeared
            // starts fresh process provenance for the newly created pane.
            record.observedProcessRuntimeID = nil
            if record.boundAgentID == nil {
                record.recycleStatus = nil
                record.recycleDetail = nil
            }
        }
        if let workingDirectory, !workingDirectory.isEmpty {
            record.workingDirectory = workingDirectory
        }
        run.provisionedRoles?[roleID] = record
        changed()
    }

    package mutating func recordObservedProvisionedProcess(
        roleID: UUID,
        processRuntimeID: String
    ) {
        guard
            !processRuntimeID.isEmpty,
            var record = run.provisionedRoles?[roleID],
            record.observedProcessRuntimeID == nil else {
            return
        }
        record.observedProcessRuntimeID = processRuntimeID
        run.provisionedRoles?[roleID] = record
        changed()
    }

    package mutating func recordForkRecoverySession(
        roleID: UUID,
        session: AgentWorkflowForkRecoverySession
    ) throws {
        guard var record = run.provisionedRoles?[roleID] else {
            throw AgentWorkflowError("This role has no active launch record.")
        }
        record.forkRecoverySession = session
        record.forkCopyBlockedReason = nil
        run.provisionedRoles?[roleID] = record
        changed()
    }

    package mutating func recordForkCopyBlocked(
        roleID: UUID,
        reason: String
    ) throws {
        guard var record = run.provisionedRoles?[roleID] else {
            throw AgentWorkflowError("This role has no active launch record.")
        }
        record.forkCopyBlockedReason = reason
        run.provisionedRoles?[roleID] = record
        changed()
    }

    /// Clears a write-ahead `forkCopyBlockedReason` ONLY when a plugin confirmed a
    /// zero-copy pre-flight rollback and neither a pane nor a recovery session exists (R7).
    package mutating func clearForkCopyBlocked(roleID: UUID) {
        guard
            var record = run.provisionedRoles?[roleID],
            record.forkCopyBlockedReason != nil,
            record.forkRecoverySession == nil,
            record.paneID == nil else {
            return
        }
        record.forkCopyBlockedReason = nil
        run.provisionedRoles?[roleID] = record
        changed()
    }

    package mutating func recordRecycleOutcome(
        roleID: UUID,
        status: AgentWorkflowProvisionedRole.RecycleStatus,
        detail: String?
    ) {
        guard var record = run.provisionedRoles?[roleID] else { return }
        record.recycleStatus = status
        record.recycleDetail = detail
        run.provisionedRoles?[roleID] = record
        changed()
    }

    package func validateDirectoryAlignment(
        instances candidateInstances: [AgentWorkflowInstance]? = nil,
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:],
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:],
        requireUnresolvedVerification: Bool = true
    ) throws {
        let evaluatedInstances = candidateInstances ?? run.instances
        let directoryCheck = AgentWorkflowDirectoryCheck.evaluate(
            definition: run.definition,
            instances: evaluatedInstances,
            sessionDirectories: sessionDirectories,
            pinnedAutoCreateDirectories: run.pinnedAutoCreateDirectories ?? [:],
            homeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        if directoryCheck.deviatesFromTargetDirectory || directoryCheck.hasCrossRoleMismatch {
            throw AgentWorkflowError(directoryCheck.rejectionMessage())
        }
        let hasUnresolvedBoundRole = directoryCheck.roles.contains { role in
            role.normalizedDirectory == nil && run.definition.instance(for: role.roleID, in: evaluatedInstances) != nil
        }
        if
            directoryCheck.requiresUnresolvedDirectoryVerification,
            (requireUnresolvedVerification && directoryCheck.hasUnresolvedRoles) || hasUnresolvedBoundRole {
            throw AgentWorkflowError(directoryCheck.rejectionMessage())
        }
        if let pinned = run.pinnedAutoCreateDirectories, !pinned.isEmpty {
            for (roleID, expectedDir) in pinned {
                guard let bound = run.definition.instance(for: roleID, in: evaluatedInstances) else { continue }
                let roleName = run.definition.agents.first { $0.id == roleID }?.name ?? bound.displayName
                let roleHome = homeDirectoriesByHostID[bound.hostID]
                    ?? (bound.hostID == run.definition.hostID ? hostHomeDirectory : nil)
                try Self.verifyPinnedDirectory(
                    roleName: roleName,
                    actualDirectory: bound.workingDirectory,
                    pinnedDirectory: expectedDir,
                    homeDirectory: roleHome
                )
            }
        }
    }

    package static func verifyPinnedDirectory(
        roleName: String,
        actualDirectory: String?,
        pinnedDirectory: String?,
        homeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path
    ) throws {
        guard let pinned = pinnedDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !pinned.isEmpty else {
            return
        }
        let expectedNorm = AgentWorkflowDirectoryPath.normalize(pinned, homeDirectory: homeDirectory)
        guard
            let actual = actualDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
            !actual.isEmpty else {
            throw AgentWorkflowError("\(roleName): Could not verify the auto-created Agent's working folder against the pinned start folder '\(pinned)'.")
        }
        let actualNorm = AgentWorkflowDirectoryPath.normalize(actual, homeDirectory: homeDirectory)
        guard actualNorm == expectedNorm else {
            throw AgentWorkflowError("\(roleName): The auto-created Agent is in '\(actual)' instead of the pinned start folder '\(pinned)'. Adjust its folder or start a new run.")
        }
    }

    package mutating func bindProvisionedRole(
        roleID: UUID,
        instance: AgentWorkflowInstance,
        launchedModelSelection: AgentModelSelection? = nil,
        homeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path
    ) throws {
        guard run.status == .running else {
            throw AgentWorkflowError("Only a running workflow can bind an auto-created Agent.")
        }
        if let existing = run.definition.instance(for: roleID, in: run.instances), existing.agentID == instance.agentID {
            return
        }
        guard run.definition.agentLaunchSpecs?[roleID] != nil else {
            throw AgentWorkflowError("This role is not configured for runtime auto-creation.")
        }
        let roleName = run.definition.agents.first { $0.id == roleID }?.name ?? instance.displayName
        try Self.verifyPinnedDirectory(
            roleName: roleName,
            actualDirectory: instance.workingDirectory,
            pinnedDirectory: run.pinnedAutoCreateDirectories?[roleID],
            homeDirectory: homeDirectory
        )
        guard
            instance.hostID == run.definition.hostID || run.effectiveRoomID != nil,
            !run.instances.contains(where: { $0.agentID == instance.agentID }),
            instance.processID > 1, !instance.processRuntimeID.isEmpty,
            !instance.conversationID.isEmpty || AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: instance.pluginID) else {
            throw AgentWorkflowError("\(instance.displayName): The auto-created Agent's identity could not be verified.")
        }
        if let issue = instance.capabilityIssue {
            throw AgentWorkflowError("\(instance.displayName): \(issue)")
        }
        guard let capabilities = instance.capabilities, capabilities.maximumInputBytes > 0 else {
            throw AgentWorkflowError("\(instance.displayName): Workflow support could not be confirmed for the auto-created Agent.")
        }
        guard instance.readiness == .ready else {
            throw AgentWorkflowError("\(instance.displayName): The auto-created Agent is not ready yet.")
        }
        run.instances.append(instance)
        var targets = run.definition.agentTargets ?? [:]
        targets[roleID] = instance.target
        run.definition.agentTargets = targets
        run.definition.agentLaunchSpecs?[roleID] = nil
        if run.definition.agentLaunchSpecs?.isEmpty == true {
            run.definition.agentLaunchSpecs = nil
        }
        if var record = run.provisionedRoles?[roleID] {
            record.paneID = instance.paneID
            record.serverID = instance.workspacePane.serverID
            record.workingDirectory = instance.workingDirectory
            record.status = .bound
            record.boundAgentID = instance.agentID
            record.boundProcessRuntimeID = instance.processRuntimeID
            record.observedProcessRuntimeID = record.observedProcessRuntimeID ?? instance.processRuntimeID
            // Always overwrite with the process-verified launch model (clearing any
            // stale value if a replacement process could not be verified).
            record.launchedModelSelection = launchedModelSelection
            // Child session is now bound to a live ready pane; clear recovery notice (R7).
            record.forkRecoverySession = nil
            record.forkCopyBlockedReason = nil
            run.provisionedRoles?[roleID] = record
        }
        if run.issue?.hasPrefix("Launching ") == true {
            run.issue = nil
        }
        changed()
    }

    package mutating func renewAuthorization(until expiresAt: Date, now: Date) throws {
        guard run.status == .paused, expiresAt > now, expiresAt > run.authorizationExpiresAt else {
            throw AgentWorkflowError("Renew authorization for a paused workflow using a later, future expiry.")
        }
        run.authorizationExpiresAt = expiresAt
        run.controlRevision = (run.controlRevision ?? 0) + 1
        changed()
    }

    package struct ConfirmedRestartSubmission: Sendable {
        package let invocationID: UUID
        package let instance: AgentWorkflowInstance
        package let turn: PluginWorkflowTurn
        package let allowFirstConversationBinding: Bool

        package init(
            invocationID: UUID,
            instance: AgentWorkflowInstance,
            turn: PluginWorkflowTurn,
            allowFirstConversationBinding: Bool
        ) {
            self.invocationID = invocationID
            self.instance = instance
            self.turn = turn
            self.allowFirstConversationBinding = allowFirstConversationBinding
        }
    }

    package mutating func completeRestartRecovery(
        instances: [AgentWorkflowInstance],
        now: Date,
        confirmedSubmissions: [ConfirmedRestartSubmission] = [],
        resumedLiveInvocationIDs: Set<UUID> = [],
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:],
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    ) throws {
        try run.checkApprovalBeforeResume()
        guard run.status == .paused, run.restartRecoveryPending == true, now < run.authorizationExpiresAt else {
            throw AgentWorkflowError("The workflow is no longer awaiting restart recovery.")
        }
        for submission in confirmedSubmissions {
            try recoverAcceptance(
                invocationID: submission.invocationID,
                instance: submission.instance,
                turn: submission.turn,
                allowFirstConversationBinding: submission.allowFirstConversationBinding
            )
        }
        for id in resumedLiveInvocationIDs {
            guard
                let call = run.invocations.first(where: { $0.id == id }),
                call.round == run.round,
                call.status == .uncertain,
                call.nativeTurnID != nil,
                run.definition.nodes.first(where: { $0.id == call.nodeID })?.kind == .agent else {
                throw AgentWorkflowError("The workflow changed before restart recovery completed.")
            }
        }
        guard !run.invocations.contains(where: {
            $0.round == run.round && $0.status == .uncertain && !resumedLiveInvocationIDs.contains($0.id)
        }) else {
            throw AgentWorkflowError("Unverified tasks remain after Host restart.")
        }
        guard !run.invocations.contains(where: {
            $0.round == run.round && $0.status == .running && $0.interruptedTurnID != nil && $0.interruptionContinued != true
        }) else {
            throw AgentWorkflowError("An interrupted step requires human review before continuing.")
        }
        let latestByNode: [UUID: AgentWorkflowInvocation] = run.invocations.reduce(into: [:]) { result, call in
            guard call.round == run.round else { return }
            result[call.nodeID] = call
        }
        guard !latestByNode.values.contains(where: { $0.status == .failed }) else {
            throw AgentWorkflowError("A failed step in the current round cannot be resumed directly by restart recovery.")
        }
        let issue = try refreshBindings(
            instances: instances,
            hostHomeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID,
            validateDirectories: false
        )
        try validateDirectoryAlignment(
            instances: run.instances,
            sessionDirectories: sessionDirectories,
            hostHomeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID,
            requireUnresolvedVerification: true
        )
        for index in run.invocations.indices where resumedLiveInvocationIDs.contains(run.invocations[index].id) {
            run.invocations[index].status = .running
            run.invocations[index].issue = nil
        }
        run.restartRecoveryPending = nil
        run.status = run.finishRequest == nil ? .running : .finishing
        run.automaticRetrySuppressed = nil
        run.issue = issue
        settle(now: now)
        if run.status != .paused {
            run.controlRevision = (run.controlRevision ?? 0) + 1
        }
        changed()
    }

    package mutating func resume(
        instances: [AgentWorkflowInstance],
        roundLimit: Int? = nil,
        now: Date,
        reboundInterrupted: [UUID: AgentWorkflowInstance] = [:],
        resumedBackgroundMonitoringIDs: Set<UUID> = [],
        hostHomeDirectory: String? = FileManager.default.homeDirectoryForCurrentUser.path,
        homeDirectoriesByHostID: [UUID: String] = [:],
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:],
        automaticRetrySourceByNode: [UUID: UUID] = [:]
    ) throws {
        try run.checkApprovalBeforeResume()
        guard run.status == .paused, now < run.authorizationExpiresAt else {
            throw AgentWorkflowError("Only a paused workflow with valid authorization can continue.")
        }
        for id in resumedBackgroundMonitoringIDs {
            guard
                let call = run.invocations.first(where: { $0.id == id }),
                call.round == run.round,
                call.status == .uncertain,
                call.nativeTurnID != nil,
                run.definition.nodes.first(where: { $0.id == call.nodeID })?.kind == .agent else {
                throw AgentWorkflowError("The workflow changed. Reload before continuing.")
            }
        }
        guard !run.invocations.contains(where: { $0.status == .uncertain && !resumedBackgroundMonitoringIDs.contains($0.id) }) else {
            throw AgentWorkflowError("Verify uncertain tasks before continuing. They will not be resent.")
        }
        let limit = roundLimit ?? run.roundLimit
        guard
            limit >= run.roundLimit,
            run.definition.loop != nil || limit == 1 else {
            throw AgentWorkflowError("The new round limit must preserve the configured loop.")
        }
        if run.finishRequest == nil, run.definition.loop != nil, !run.hasExitedLoop, roundSucceeded, limit <= run.round {
            throw AgentWorkflowError("Increase the round limit to continue this workflow.")
        }
        let issue = try refreshBindings(
            instances: instances,
            hostHomeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID,
            validateDirectories: false
        )
        // D2 (#2): Enforce strict per-Host working-directory consistency (including unresolved
        // roles when multiple roles or an explicit target directory exist, and pinned auto-create
        // directories) on resume so a paused run cannot silently continue after drift or an empty
        // working directory. Single-role workflows without a fixed target or pinned directory
        // continue to rebuild and resume cleanly.
        try validateDirectoryAlignment(
            instances: run.instances,
            sessionDirectories: sessionDirectories,
            hostHomeDirectory: hostHomeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID,
            requireUnresolvedVerification: true
        )
        if let finish = run.finishRequest, run.invocations.first(where: { $0.id == finish.invocationID })?.status == .failed {
            run.finishRequest = nil
        }
        if let exit = run.loopExitRequest, run.invocations.first(where: { $0.id == exit.invocationID })?.status == .failed {
            run.loopExitRequest = nil
        }
        run.roundLimit = limit
        for index in run.invocations.indices where run.invocations[index].round == run.round && run.invocations[index].status == .failed {
            run.invocations[index].pendingCheckInPrompt = nil
        }
        for index in run.invocations.indices where run.invocations[index].round == run.round && run.invocations[index].interruptedTurnID != nil {
            run.invocations[index].interruptionResumeRequested = true
            let call = run.invocations[index]
            if let verified = reboundInterrupted[call.id] {
                guard
                    !run.definition.requiresApproval(call.nodeID),
                    let bound = run.instance(for: call),
                    let node = run.definition.nodes.first(where: { $0.id == call.nodeID }),
                    let current = run.definition.instance(for: node.agentInstanceID, in: run.instances),
                    current.matchesBinding(verified),
                    current.readiness == .ready,
                    bound.matchesConversation(current) else {
                    throw AgentWorkflowError("The restarted Agent changed before continuing. Refresh and try again.")
                }
                run.invocations[index].instance = current
                run.invocations[index].delivery.toAgentID = current.id
            }
        }
        for index in run.invocations.indices where resumedBackgroundMonitoringIDs.contains(run.invocations[index].id) {
            run.invocations[index].status = .running
            run.invocations[index].issue = nil
        }
        run.status = run.finishRequest == nil ? .running : .finishing
        run.restartRecoveryPending = nil
        run.automaticRetrySuppressed = nil
        if automaticRetrySourceByNode.isEmpty {
            run.pendingAutomaticRetrySources = nil
        } else {
            var merged: [UUID: UUID] = [:]
            if let existing = run.pendingAutomaticRetrySources {
                for (nodeID, sourceID) in existing where invocation(nodeID: nodeID, round: run.round)?.status == .pending {
                    merged[nodeID] = sourceID
                }
            }
            for (nodeID, sourceID) in automaticRetrySourceByNode {
                merged[nodeID] = sourceID
            }
            run.pendingAutomaticRetrySources = merged.isEmpty ? nil : merged
        }
        run.issue = issue
        settle(now: now)
        run.controlRevision = (run.controlRevision ?? 0) + 1
        changed()
    }

    package mutating func clearSupersededBackgroundIssue(invocationID: UUID, reason: String) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        guard run.status == .paused, invocation.round == run.round, [.uncertain, .running].contains(invocation.status) else { return }
        run.invocations[index].issue = reason
        run.issue = reason
        changed()
    }

    /// Operator action marking an uncertain or interrupted Agent step as failed
    /// so a later Continue retries it while keeping historical records and v17 invariants intact.
    package mutating func operatorMarkStepFailedForRetry(invocationID: UUID, reason: String) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        guard run.status == .paused, !run.status.isTerminal else {
            throw AgentWorkflowError("Only a paused workflow can mark a step for retry.")
        }
        guard
            invocation.round == run.round,
            let node = run.definition.nodes.first(where: { $0.id == invocation.nodeID }),
            node.kind == .agent else {
            throw AgentWorkflowError("Only an Agent step in the current round can be marked for retry.")
        }
        guard !run.definition.requiresApproval(node.id) else {
            throw AgentWorkflowError("Protected approval actions cannot be marked for retry. Verify the original turn directly or start a new run.")
        }
        guard self.invocation(nodeID: invocation.nodeID, round: run.round)?.id == invocationID else {
            throw AgentWorkflowError("Only the latest attempt for this step can be marked for retry.")
        }
        guard invocation.status == .uncertain || (invocation.status == .running && invocation.interruptedTurnID != nil) else {
            throw AgentWorkflowError("This step is no longer awaiting verification or interruption recovery.")
        }
        run.invocations[index].status = .failed
        run.invocations[index].issue = reason
        run.invocations[index].stepTurn = nil
        run.invocations[index].acceptanceDecision = nil
        run.invocations[index].interruptedTurnID = nil
        run.invocations[index].interruptionResumeRequested = nil
        run.invocations[index].interruptionContinued = nil
        run.invocations[index].continuationTurnID = nil
        run.invocations[index].continuationInstance = nil
        run.invocations[index].checkInPending = nil
        run.invocations[index].pendingCheckInPrompt = nil
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        run.invocations[index].hasAskedQuestion = nil
        if run.finishRequest?.invocationID == invocationID {
            run.finishRequest = nil
        }
        if run.loopExitRequest?.invocationID == invocationID {
            run.loopExitRequest = nil
        }
        run.status = .paused
        run.restartRecoveryPending = nil
        run.automaticRetrySuppressed = true
        run.pendingAutomaticRetrySources = nil
        run.issue = "Step marked for retry by operator. Choose Continue when ready."
        run.controlRevision = (run.controlRevision ?? 0) + 1
        changed()
        _ = try AgentWorkflowExecution(validating: run)
    }

    /// Prepares a tentative execution copy with operator-confirmed background reply
    /// metadata so candidate artifact verification runs accurately before commit.
    package mutating func prepareOperatorBackgroundResultVerification(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        nativeTurnID: String,
        transcriptPath: String,
        allowUnrequestedExplicitCompletion: Bool
    ) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        try validate(instance, for: invocation)
        guard
            run.status == .paused, !run.status.isTerminal,
            run.pendingApproval == nil,
            invocation.round == run.round,
            let node = run.definition.nodes.first(where: { $0.id == invocation.nodeID }),
            node.kind == .agent,
            self.invocation(nodeID: invocation.nodeID, round: run.round)?.id == invocationID,
            [.uncertain, .running].contains(invocation.status),
            !nativeTurnID.isEmpty,
            invocation.resultTurnID == nativeTurnID else {
            throw AgentWorkflowError("This step cannot accept the saved reply.")
        }
        if run.definition.isLoopReentrySource(node.id) {
            guard invocation.acceptanceDecision != nil, invocation.stepTurn?.completionRequested == true else {
                throw AgentWorkflowError("Acceptance verification requires an explicit pass (complete-step) or failure (return-to-loop) decision from the QA Agent before a saved background reply can be adopted.")
            }
        }
        if node.completion == .explicit, invocation.stepTurn?.completionRequested != true {
            guard !run.definition.requiresApproval(node.id) else {
                throw AgentWorkflowError("Protected approval actions require an explicit completion request from the Agent before their saved reply can be adopted.")
            }
            guard allowUnrequestedExplicitCompletion else {
                throw AgentWorkflowError("This step has not requested completion. Confirm explicit force-completion before adopting its saved reply.")
            }
            var adopted = invocation.stepTurn ?? AgentWorkflowStepTurn(
                id: nativeTurnID,
                transcriptPath: transcriptPath,
                prompt: invocation.submissionText(pluginID: instance.pluginID)
            )
            adopted.completionRequested = true
            run.invocations[index].stepTurn = adopted
        }
    }

    package mutating func operatorAcceptBackgroundResult(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        nativeTurnID: String,
        transcriptPath: String,
        text: String,
        now: Date,
        allowUnrequestedExplicitCompletion: Bool,
        candidateVerified: Bool = false,
        manifestFailure: String? = nil
    ) throws {
        try prepareOperatorBackgroundResultVerification(
            invocationID: invocationID,
            instance: instance,
            nativeTurnID: nativeTurnID,
            transcriptPath: transcriptPath,
            allowUnrequestedExplicitCompletion: allowUnrequestedExplicitCompletion
        )
        let index = try index(of: invocationID)
        if let manifestFailure {
            run.invocations[index].status = .failed
            run.invocations[index].issue = manifestFailure
            run.invocations[index].stepTurn = nil
            run.invocations[index].interruptedTurnID = nil
            run.invocations[index].interruptionResumeRequested = nil
            run.invocations[index].interruptionContinued = nil
            run.invocations[index].continuationTurnID = nil
            run.invocations[index].continuationInstance = nil
            run.invocations[index].checkInPending = nil
            run.invocations[index].pendingCheckInPrompt = nil
            run.invocations[index].stalledSince = nil
            run.invocations[index].stallReason = nil
            run.invocations[index].hasAskedQuestion = nil
            if run.finishRequest?.invocationID == invocationID {
                run.finishRequest = nil
            }
            if run.loopExitRequest?.invocationID == invocationID {
                run.loopExitRequest = nil
            }
            run.status = .paused
            run.automaticRetrySuppressed = true
            run.issue = manifestFailure
            run.controlRevision = (run.controlRevision ?? 0) + 1
            changed()
            _ = try AgentWorkflowExecution(validating: run)
            return
        }
        run.invocations[index].status = .succeeded
        run.invocations[index].result = .init(
            invocationID: invocationID,
            nativeTurnID: nativeTurnID,
            text: text,
            completedAt: now,
            operatorConfirmedAt: now,
            candidateVerified: candidateVerified ? true : nil
        )
        if
            run.definition.isLoopReentrySource(run.invocations[index].nodeID),
            run.invocations[index].acceptanceDecision?.outcome == .returnToLoop {
            run.loopExitRequest = nil
        }
        run.invocations[index].issue = nil
        run.invocations[index].interruptionResumeRequested = nil
        run.invocations[index].continuationTurnID = nil
        run.invocations[index].continuationInstance = nil
        run.invocations[index].checkInPending = nil
        run.invocations[index].pendingCheckInPrompt = nil
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        run.invocations[index].hasAskedQuestion = nil
        run.status = .paused
        run.restartRecoveryPending = nil
        run.automaticRetrySuppressed = true
        run.issue = "Saved background reply confirmed by operator. Continue when ready."
        run.controlRevision = (run.controlRevision ?? 0) + 1
        changed()
        _ = try AgentWorkflowExecution(validating: run)
    }

    /// Prepares a tentative execution copy with the adopted turn and explicit
    /// completion marker so candidate artifact verification runs accurately before commit.
    package mutating func prepareOperatorLatestReplyVerification(
        invocationID: UUID,
        turnID: String,
        transcriptPath: String,
        isFollowUpTurn: Bool
    ) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        guard
            run.status == .paused, !run.status.isTerminal,
            run.pendingApproval == nil,
            invocation.round == run.round,
            let node = run.definition.nodes.first(where: { $0.id == invocation.nodeID }),
            node.kind == .agent,
            self.invocation(nodeID: invocation.nodeID, round: run.round)?.id == invocationID,
            invocation.status == .uncertain || invocation.status == .running,
            let originalTurnID = invocation.nativeTurnID, !originalTurnID.isEmpty,
            !turnID.isEmpty, !transcriptPath.isEmpty else {
            throw AgentWorkflowError("This step is no longer eligible to adopt a latest reply.")
        }
        if run.definition.isLoopReentrySource(node.id) {
            if isFollowUpTurn {
                throw AgentWorkflowError("Acceptance verification cannot adopt a cross-turn reply without an explicit pass or return-to-loop decision on that turn.")
            }
            guard invocation.acceptanceDecision != nil, invocation.stepTurn?.completionRequested == true else {
                throw AgentWorkflowError("Acceptance verification requires an explicit pass (complete-step) or failure (return-to-loop) decision from the QA Agent before its latest reply can be adopted.")
            }
        }
        if run.definition.requiresApproval(node.id) {
            if isFollowUpTurn {
                throw AgentWorkflowError("Protected approval actions can only verify the original task's original turn. Cross-turn replies cannot be adopted.")
            }
            if node.completion == .explicit, invocation.stepTurn?.completionRequested != true {
                throw AgentWorkflowError("Protected approval actions require an explicit completion request from the Agent before their reply can be adopted.")
            }
        }
        guard let bound = run.instance(for: invocation) else {
            throw AgentWorkflowError("This step's Agent binding is unavailable.")
        }
        let anchorTurnID = invocation.resultTurnID ?? originalTurnID
        if isFollowUpTurn {
            if run.finishRequest?.invocationID == invocationID {
                run.finishRequest = nil
            }
            if run.loopExitRequest?.invocationID == invocationID {
                run.loopExitRequest = nil
            }
            run.invocations[index].interruptedTurnID = invocation.interruptedTurnID ?? anchorTurnID
            var adopted = AgentWorkflowStepTurn(
                id: turnID,
                transcriptPath: transcriptPath,
                prompt: invocation.stepTurn?.prompt ?? invocation.submissionText(pluginID: bound.pluginID)
            )
            adopted.stopped = true
            adopted.completionRequested = node.completion == .explicit
            run.invocations[index].stepTurn = adopted
        } else {
            guard turnID == anchorTurnID else {
                throw AgentWorkflowError("The selected reply does not match the active task turn.")
            }
            if node.completion == .explicit {
                var adopted = invocation.stepTurn ?? AgentWorkflowStepTurn(
                    id: turnID,
                    transcriptPath: transcriptPath,
                    prompt: invocation.submissionText(pluginID: bound.pluginID)
                )
                if adopted.id != turnID || adopted.transcriptPath != transcriptPath {
                    adopted = AgentWorkflowStepTurn(
                        id: turnID,
                        transcriptPath: transcriptPath,
                        prompt: invocation.submissionText(pluginID: bound.pluginID)
                    )
                }
                adopted.stopped = true
                adopted.completionRequested = true
                run.invocations[index].stepTurn = adopted
            } else {
                if invocation.resultTurnID == originalTurnID {
                    run.invocations[index].stepTurn = nil
                    run.invocations[index].interruptedTurnID = nil
                } else {
                    run.invocations[index].stepTurn?.stopped = true
                }
            }
        }
    }

    package mutating func operatorAcceptLatestReply(
        invocationID: UUID,
        turnID: String,
        transcriptPath: String,
        isFollowUpTurn: Bool,
        text: String,
        now: Date,
        candidateVerified: Bool = false,
        manifestFailure: String? = nil
    ) throws {
        try prepareOperatorLatestReplyVerification(
            invocationID: invocationID,
            turnID: turnID,
            transcriptPath: transcriptPath,
            isFollowUpTurn: isFollowUpTurn
        )
        let index = try index(of: invocationID)
        if let manifestFailure {
            run.invocations[index].status = .failed
            run.invocations[index].issue = manifestFailure
            run.invocations[index].stepTurn = nil
            run.invocations[index].interruptedTurnID = nil
            run.invocations[index].interruptionResumeRequested = nil
            run.invocations[index].interruptionContinued = nil
            run.invocations[index].continuationTurnID = nil
            run.invocations[index].continuationInstance = nil
            run.invocations[index].checkInPending = nil
            run.invocations[index].pendingCheckInPrompt = nil
            run.invocations[index].stalledSince = nil
            run.invocations[index].stallReason = nil
            run.invocations[index].hasAskedQuestion = nil
            if run.finishRequest?.invocationID == invocationID {
                run.finishRequest = nil
            }
            if run.loopExitRequest?.invocationID == invocationID {
                run.loopExitRequest = nil
            }
            run.status = .paused
            run.automaticRetrySuppressed = true
            run.issue = manifestFailure
            run.controlRevision = (run.controlRevision ?? 0) + 1
            changed()
            _ = try AgentWorkflowExecution(validating: run)
            return
        }
        run.invocations[index].status = .succeeded
        run.invocations[index].result = .init(
            invocationID: invocationID,
            nativeTurnID: turnID,
            text: text,
            completedAt: now,
            operatorConfirmedAt: now,
            candidateVerified: candidateVerified ? true : nil
        )
        if
            run.definition.isLoopReentrySource(run.invocations[index].nodeID),
            run.invocations[index].acceptanceDecision?.outcome == .returnToLoop {
            run.loopExitRequest = nil
        }
        run.invocations[index].issue = nil
        run.invocations[index].interruptionResumeRequested = nil
        run.invocations[index].continuationTurnID = nil
        run.invocations[index].continuationInstance = nil
        run.invocations[index].checkInPending = nil
        run.invocations[index].pendingCheckInPrompt = nil
        run.invocations[index].stalledSince = nil
        run.invocations[index].stallReason = nil
        run.invocations[index].hasAskedQuestion = nil
        run.status = .paused
        run.restartRecoveryPending = nil
        run.automaticRetrySuppressed = true
        run.issue = isFollowUpTurn
            ? "Latest follow-up reply confirmed by operator. Continue when ready."
            : "Latest reply confirmed by operator. Continue when ready."
        run.controlRevision = (run.controlRevision ?? 0) + 1
        changed()
        _ = try AgentWorkflowExecution(validating: run)
    }

    package mutating func requestFinish(invocationID: UUID, instance: AgentWorkflowInstance, reason: String, now: Date, exitsLoop: Bool = false) throws {
        let index = try index(of: invocationID)
        let invocation = run.invocations[index]
        try validate(instance, for: invocation)
        let isExitStep = invocation.nodeID == run.definition.loopExit?.source
        guard exitsLoop ? isExitStep : !isExitStep && run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.allowsFinish == true else {
            if exitsLoop {
                throw AgentWorkflowError("This step is not authorized to exit the loop.")
            }
            if isExitStep {
                throw AgentWorkflowError("This step exits the loop with 'ctrlx workflow exit-loop'.")
            }
            throw AgentWorkflowError("This Agent is not authorized to finish the workflow.")
        }
        guard
            !run.status.isTerminal,
            invocation.round == run.round, invocation.status == .running,
            run.instance(for: invocation)?.matchesBinding(instance) == true,
            now < run.authorizationExpiresAt, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentWorkflowError("This invocation cannot request workflow completion.")
        }
        let existing = exitsLoop ? run.loopExitRequest : run.finishRequest
        if existing?.invocationID == invocationID {
            return
        }
        guard run.finishRequest == nil, run.loopExitRequest == nil || (!exitsLoop && run.hasExitedLoop) else {
            throw AgentWorkflowError("Another invocation already requested completion or loop exit.")
        }
        if run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit {
            try requestStepCompletion(invocationID: invocationID, instance: instance, turnID: invocation.stepTurn?.id, now: now)
        }
        let request = AgentWorkflowFinishRequest(invocationID: invocationID, reason: reason, requestedAt: now)
        if exitsLoop {
            run.loopExitRequest = request
        } else {
            run.finishRequest = request
            if run.status != .paused {
                run.status = .finishing
                run.issue = nil
            }
        }
        changed()
    }

    package mutating func end() {
        guard !run.status.isTerminal else { return }
        run.status = .ended
        run.restartRecoveryPending = nil
        run.pendingAutomaticRetrySources = nil
        run.controlRevision = (run.controlRevision ?? 0) + 1
        run.issue = nil
        for index in run.invocations.indices where run.invocations[index].status == .pending {
            run.invocations[index].status = .cancelled
        }
        changed()
    }

    private mutating func clearPendingAutomaticRetrySource(for nodeID: UUID) {
        guard run.pendingAutomaticRetrySources?[nodeID] != nil else { return }
        run.pendingAutomaticRetrySources?[nodeID] = nil
        if run.pendingAutomaticRetrySources?.isEmpty == true {
            run.pendingAutomaticRetrySources = nil
        }
    }

    private func invocation(nodeID: UUID, round: Int) -> AgentWorkflowInvocation? {
        run.invocations.last { $0.nodeID == nodeID && $0.round == round }
    }

    private func index(of invocationID: UUID) throws -> Int {
        guard let index = run.invocations.firstIndex(where: { $0.id == invocationID }) else {
            throw AgentWorkflowError("The workflow invocation does not exist.")
        }
        return index
    }

    private func validate(_ instance: AgentWorkflowInstance, for invocation: AgentWorkflowInvocation) throws {
        guard
            let bound = run.instance(for: invocation),
            bound.matchesBinding(instance) || (invocation.nativeTurnID != nil && bound.matchesConversation(instance)) else {
            throw AgentWorkflowError("The Agent instance or its conversation changed.")
        }
    }

    private func requireScheduling(now: Date) throws {
        guard canSchedule, now < run.authorizationExpiresAt else {
            throw AgentWorkflowError("The workflow is paused, ended or its authorization has expired.")
        }
    }

    private var hasPendingLoopReentry: Bool {
        guard let reentrySourceID = run.definition.loopReentrySourceNodeID else { return false }
        return run.invocations.contains {
            $0.round == run.round
                && $0.nodeID == reentrySourceID
                && $0.acceptanceDecision?.outcome == .returnToLoop
                && !$0.status.isTerminal
        }
    }

    private var canSchedule: Bool {
        run.status == .running
            && run.finishRequest == nil
            && (run.loopExitRequest == nil || run.hasExitedLoop)
            && !hasPendingLoopReentry
    }

    private var roundSucceeded: Bool {
        run.activeNodeIDs.allSatisfy { invocation(nodeID: $0, round: run.round)?.status == .succeeded }
    }

    private mutating func settle(now: Date) {
        guard !run.status.isTerminal, run.status != .paused else { return }
        if let finish = run.finishRequest {
            if run.invocations.first(where: { $0.id == finish.invocationID })?.status == .succeeded {
                run.status = .completed
                run.pendingAutomaticRetrySources = nil
                run.issue = nil
            }
            return
        }
        guard run.status == .running else { return }
        if roundSucceeded, run.definition.loop == nil || run.hasExitedLoop {
            run.status = .completed
            run.pendingAutomaticRetrySources = nil
            run.issue = nil
        } else if now >= run.authorizationExpiresAt {
            run.status = .paused
            run.issue = "Workflow authorization expired. No further tasks will be sent."
        } else if roundSucceeded {
            if run.round < run.roundLimit {
                run.round += 1
                run.pendingAutomaticRetrySources = nil
            } else {
                run.status = .paused
                run.issue = "Round limit reached. Increase the limit to continue, or end this workflow."
            }
        }
    }

    private mutating func changed() {
        run.revision += 1
    }
}
