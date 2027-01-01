import Foundation

/// Used by delivery and preview. Answers arrive in configured node order;
/// provider output is kept verbatim rather than summarized or truncated.
public enum AgentWorkflowPrompt {
    public struct Answer: Sendable {
        public let role: String
        public let round: Int
        public let text: String
        public let attachmentIDs: [UUID]
        public let kind: AgentWorkflowNode.Kind

        public init(role: String, round: Int, text: String, attachmentIDs: [UUID] = [], kind: AgentWorkflowNode.Kind = .agent) {
            self.role = role
            self.round = round
            self.text = text
            self.attachmentIDs = attachmentIDs
            self.kind = kind
        }
    }

    public static func submittedText(_ input: AgentWorkflowInput, pluginID: String, imageNumbers: [Int]) -> String {
        guard !imageNumbers.isEmpty, pluginID != "antigravity" else { return input.text }
        let images = imageNumbers.map { "[Image #\($0)]" }.joined(separator: " ")
        return images + (pluginID == "claude-code" ? "" : " ") + input.text
    }

    public static func compose(
        definition: AgentWorkflowDefinition, node: AgentWorkflowNode,
        answers: [Answer], invocationReference: String,
        round: Int = 1, workingDirectory: String? = nil, publisherWorkingDirectory: String? = nil,
        isFirstAcceptanceVerification: Bool = true
    ) -> AgentWorkflowInput {
        if node.kind != .agent {
            var input = contentOutput(definition: definition, node: node, answers: answers, round: round)
            if node.kind == .approval, let action = definition.approvalAction(for: node.id) {
                let task = definition.initialTask(for: action, round: round)
                if task != .omit && definition.initialTask(for: node, round: round) == .omit {
                    input.text += "\n\nInitial task:\n\(definition.initialInput.text)"
                }
                let manifestLines = artifactManifestContext(
                    definition: definition,
                    producer: action,
                    publisherWorkingDirectory: publisherWorkingDirectory
                )
                let actionSection = (["Action: \(action.name)\n\(action.input.text)"] + manifestLines).joined(separator: "\n\n")
                input.text = "\(actionSection)\n\n\(input.text)"
            }
            return input
        }
        if let approved = answers.first, approved.kind == .approval {
            return .init(text: "Operator approved this action once:\n\(approved.text)\n\n[CtrlX workflow invocation: \(invocationReference)]")
        }
        let initial = definition.initialTask(for: node, round: round)
        var sections = [node.input.text]
        var attachments = node.input.attachmentIDs
        if initial != .omit {
            sections.append("Initial task:\n\(definition.initialInput.text)")
        }
        if initial == .textAndAttachments {
            attachments += definition.initialInput.attachmentIDs
        }
        for answer in answers {
            sections.append("\(answer.kind == .content ? "Content" : "Answer") from \(answer.role) (round \(answer.round)):\n\(answer.text)")
            attachments += answer.attachmentIDs
        }
        var context: [String] = []
        if let workingDirectory, !workingDirectory.isEmpty {
            context.append("Working directory (work within this workspace unless explicitly instructed otherwise): \(workingDirectory)")
        }
        context += artifactManifestContext(
            definition: definition,
            producer: node,
            publisherWorkingDirectory: publisherWorkingDirectory
        )
        context.append("[CtrlX workflow invocation: \(invocationReference)]")
        if definition.isLoopReentrySource(node.id) {
            context.append(
                acceptanceVerificationInstructions(
                    definition: definition,
                    node: node,
                    invocation: invocationReference,
                    isFirstAcceptanceVerification: isFirstAcceptanceVerification
                )
            )
        } else if node.completion == .explicit {
            context.append("This step may span multiple replies. When its task is complete, run: ctrlx workflow complete-step --invocation \(invocationReference). Then provide the final result. Discussion or a proposal alone does not hand off the step.")
        }
        if let exit = definition.loopExit, exit.source == node.id {
            context.append(loopExitInstructions(definition: definition, exit: exit, invocation: invocationReference))
        } else if node.allowsFinish {
            context.append("May end workflow: ctrlx workflow finish --invocation \(invocationReference) --reason \"<reason>\"")
        }
        sections.append(context.joined(separator: "\n"))
        var seen: Set<UUID> = []
        return .init(
            text: sections.filter { !$0.isEmpty }.joined(separator: "\n\n"),
            attachmentIDs: attachments.filter { seen.insert($0).inserted }
        )
    }

    public static func continuation(definition: AgentWorkflowDefinition, nodeID: UUID, invocationID: UUID) -> String {
        let invocation = invocationID.uuidString
        let completion: String
        if definition.isLoopReentrySource(nodeID) {
            completion = acceptanceVerificationShortInstructions(definition: definition, nodeID: nodeID, invocation: invocation)
        } else if let exit = definition.loopExit, exit.source == nodeID {
            let next = definition.nodes.first(where: { $0.id == nodeID })?.completion == .explicit
                ? "If the task is complete and the approval condition is not met, run ctrlx workflow complete-step --invocation \(invocation), then provide the final result."
                : "If the approval condition is not met, provide the findings to continue the round."
            completion = loopExitInstructions(definition: definition, exit: exit, invocation: invocation) + "\n" + next
        } else if definition.nodes.first(where: { $0.id == nodeID })?.completion == .explicit {
            completion = "If the task is already complete, do not repeat the work: run ctrlx workflow complete-step --invocation \(invocation), then provide the final result."
        } else {
            completion = "When the task is complete, provide its final result."
        }
        return """
        Continue the current workflow step using its existing task and instructions. \(completion) Otherwise continue the remaining work, respecting any outstanding questions or required approvals.

        [CtrlX workflow invocation: \(invocation)]
        """
    }

    public static func progressCheckIn(
        definition: AgentWorkflowDefinition,
        nodeID: UUID,
        invocationID: UUID,
        silenceMinutes: Int? = nil,
        isBackgroundWait: Bool = false
    ) -> String {
        let invocation = invocationID.uuidString
        let node = definition.nodes.first { $0.id == nodeID }
        let waitSummary: String = if let silenceMinutes, silenceMinutes > 0 {
            isBackgroundWait
                ? "No progress has been observed for \(silenceMinutes)m while waiting on background work."
                : "No progress has been observed for \(silenceMinutes)m."
        } else {
            "Checking on the current workflow step's progress."
        }
        let completion: String
        if definition.isLoopReentrySource(nodeID) {
            completion = acceptanceVerificationShortInstructions(definition: definition, nodeID: nodeID, invocation: invocation)
        } else if let exit = definition.loopExit, exit.source == nodeID {
            let next = node?.completion == .explicit
                ? "When the task is complete and the approval condition is not met, run ctrlx workflow complete-step --invocation \(invocation), then provide the final result."
                : "Do not end your reply with a bare status update while work remains unfinished; resolve or recover any stuck task first, then provide the findings once the step is complete (or report the blocking error)."
            completion = loopExitInstructions(definition: definition, exit: exit, invocation: invocation) + "\n" + next
        } else if node?.completion == .explicit {
            completion = "When the task is complete, do not repeat finished work: run ctrlx workflow complete-step --invocation \(invocation), then provide the final result. If blocked on user input, explain the blocker clearly and stop."
        } else {
            completion = "Do not end your reply with a bare 'still running' status if work remains unfinished; inspect and recover any stuck task first, then provide the final result once the step is complete (or report the blocking error)."
        }
        return """
        [Workflow progress check-in] \(waitSummary)
        Check any running background tasks, subagents, or blocked commands (inspect status/logs; cancel and retry or recover any hung task). Do not repeat already-completed work.
        \(completion)

        [CtrlX workflow invocation: \(invocation)]
        """
    }

    private static func loopExitInstructions(definition: AgentWorkflowDefinition, exit: AgentWorkflowEdge, invocation: String) -> String {
        let target = definition.nodes.first { $0.id == exit.target }?.name ?? "the after-loop step"
        return """
        When this step's approval condition is met, use ctrlx workflow exit-loop --invocation \(invocation) --reason "<reason>" to continue to \(target). Then provide the final result for that step. Use this route for any approval instructions above that say to end the workflow. If approval conditions are not met, complete this step normally to continue the round.
        """
    }

    private static func acceptanceVerificationInstructions(
        definition: AgentWorkflowDefinition,
        node: AgentWorkflowNode,
        invocation: String,
        isFirstAcceptanceVerification: Bool
    ) -> String {
        let nextTarget = definition.edges
            .first(where: { $0.source == node.id })
            .flatMap { edge in definition.nodes.first(where: { $0.id == edge.target })?.name }
            ?? "the next step"
        let reentryTarget = definition.loopReentryTargetNodeID
            .flatMap { id in definition.nodes.first(where: { $0.id == id })?.name }
            ?? "the loop triage step"
        let scopeNote = isFirstAcceptanceVerification
            ? "This is the first acceptance verification run for this workflow (even if code review took multiple rounds). Execute all mandatory test cases completely."
            : "This is a re-verification run after a prior acceptance pass. Retest all previously failed cases, all cases affected by the latest changes, and at least one preserved passing path; cite unchanged prior passing evidence explicitly."
        return """
        \(scopeNote)
        This step may span multiple replies. Discussion or a proposal alone does not hand off the step.
        - If all mandatory test cases pass (or have an explicit user waiver; Judge's Reject alone is not a waiver), run: ctrlx workflow complete-step --invocation \(invocation). Then provide the final report to continue to \(nextTarget).
        - If any mandatory test case fails (including P3), run: ctrlx workflow return-to-loop --invocation \(invocation) --reason "<reason>". Then provide the structured failure report to return to \(reentryTarget) in the same round.
        - If blocked on environment, login, unexecuted cases, or unclear expectations, do not run either command; explain the blocker clearly and ask the user to clarify.
        """
    }

    private static func acceptanceVerificationShortInstructions(
        definition: AgentWorkflowDefinition,
        nodeID: UUID,
        invocation: String
    ) -> String {
        let nextTarget = definition.edges
            .first(where: { $0.source == nodeID })
            .flatMap { edge in definition.nodes.first(where: { $0.id == edge.target })?.name }
            ?? "the next step"
        let reentryTarget = definition.loopReentryTargetNodeID
            .flatMap { id in definition.nodes.first(where: { $0.id == id })?.name }
            ?? "the loop triage step"
        return "If all mandatory test cases pass (or have an explicit user waiver; Judge's Reject alone is not a waiver), run ctrlx workflow complete-step --invocation \(invocation) and provide the final report to advance to \(nextTarget). If any mandatory test case fails (including P3), run ctrlx workflow return-to-loop --invocation \(invocation) --reason \"<reason>\" and provide the failure report to return to \(reentryTarget) in the same round. If blocked on environment, login, unexecuted cases, or unclear expectations, do not run either command—explain the blocker clearly and stop."
    }

    /// Content nodes forward task material only. Invocation helper commands
    /// are added when a later Agent task is composed.
    private static func contentOutput(
        definition: AgentWorkflowDefinition, node: AgentWorkflowNode, answers: [Answer], round: Int = 1
    ) -> AgentWorkflowInput {
        var sections = [node.input.text]
        var attachments = node.input.attachmentIDs
        let initial = definition.initialTask(for: node, round: round)
        if initial != .omit {
            if !definition.initialInput.text.isEmpty {
                sections.append("Initial task:\n\(definition.initialInput.text)")
            }
        }
        if initial == .textAndAttachments {
            attachments += definition.initialInput.attachmentIDs
        }
        for answer in answers {
            sections.append("Output from \(answer.role) (round \(answer.round)):\n\(answer.text)")
            if node.kind == .content {
                attachments += answer.attachmentIDs
            }
        }
        var seen: Set<UUID> = []
        return .init(text: sections.filter { !$0.isEmpty }.joined(separator: "\n\n"), attachmentIDs: attachments.filter { seen.insert($0).inserted })
    }

    /// Before execution, upstream answers and the correlation UUID do not yet
    /// exist. The UI labels these placeholders instead of claiming an exact task.
    public static func preview(definition: AgentWorkflowDefinition, node: AgentWorkflowNode, round: Int) -> AgentWorkflowInput {
        guard definition.activeNodeIDs(round: round).contains(node.id) || definition.afterLoopNodeIDs.contains(node.id) else { return .init() }
        let nodesByID = Dictionary(uniqueKeysWithValues: definition.nodes.map { ($0.id, $0) })
        let reentryRounds = (definition.isLoopReentrySource(node.id) && round > 1) ? [round - 1] : []
        let plannedSources = definition.expectedContextSources(
            for: node.id,
            round: round,
            hasCompletedAcceptanceBeforeRound: round > 1,
            acceptanceReentryRounds: reentryRounds
        ).filter(\.includesResult)
        let placeholder = node.kind == .approval || node.approvalID != nil
            ? "<The full text will be inserted here without attachments.>"
            : "<Full output and attachments will be inserted here after this node completes.>"
        let artifactProducerID = node.kind == .approval ? definition.approvalAction(for: node.id)?.id : node.id
        let publisherDirectory = artifactProducerID.flatMap { definition.approvalRequiringArtifacts(fedBy: $0) } != nil
            ? "<publisher Agent's working directory>"
            : nil
        let previewDirectory: String? = if node.kind == .agent, node.approvalID == nil {
            definition.resolvedWorkingDirectory(for: node.agentInstanceID, in: []) ?? "<Agent's working directory>"
        } else {
            nil
        }
        return compose(
            definition: definition, node: node,
            answers: plannedSources.compactMap { plan in
                guard let sourceNode = nodesByID[plan.nodeID] else { return nil }
                return .init(role: sourceNode.name, round: plan.round, text: placeholder, kind: sourceNode.kind)
            }, invocationReference: "<assigned when this task is created>",
            round: round, workingDirectory: previewDirectory, publisherWorkingDirectory: publisherDirectory,
            isFirstAcceptanceVerification: round == 1
        )
    }

    private static func artifactManifestContext(
        definition: AgentWorkflowDefinition,
        producer: AgentWorkflowNode,
        publisherWorkingDirectory: String?
    ) -> [String] {
        guard let publisherWorkingDirectory, !publisherWorkingDirectory.isEmpty else { return [] }
        var lines = ["Publisher working directory (for relative artifact paths and Git HEAD): \(publisherWorkingDirectory)"]
        if !AgentWorkflowDefinition.hasCompleteArtifactManifestPrompt(producer.input.text) {
            let requirement = definition.loopExit?.source == producer.id
                ? "when exiting the loop for approval, return only one JSON object without credentials:"
                : "return only one JSON object without credentials:"
            lines.append("""
            Host artifact verification is enabled. Confirm the publisher's Git HEAD matches the candidate with no uncommitted tracked changes, list 1–32 regular files relative to the publisher's working directory, and \(requirement)
            {"target":"channel, version and components","commit":"full Git HEAD hash","artifacts":[{"path":"relative/path","sha256":"64 hex digits"}],"evidence":"checks and release notes","risk":"impact","rollback":"recovery steps"}
            """)
        }
        return lines
    }
}
