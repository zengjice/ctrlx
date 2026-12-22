import Foundation

/// Structured release candidate manifest verified at completion, approval and
/// submission. Shared with Mac/iOS UI for readable human review.
public struct AgentWorkflowCandidate: Codable, Equatable, Sendable {
    public struct Artifact: Codable, Equatable, Sendable {
        public let path: String
        public let sha256: String

        public init(path: String, sha256: String) {
            self.path = path
            self.sha256 = sha256
        }
    }

    public let target: String
    public let commit: String
    public let evidence: String
    public let risk: String
    public let rollback: String
    public let artifacts: [Artifact]

    public init(target: String, commit: String, evidence: String, risk: String, rollback: String, artifacts: [Artifact]) {
        self.target = target
        self.commit = commit
        self.evidence = evidence
        self.risk = risk
        self.rollback = rollback
        self.artifacts = artifacts
    }

    /// Accepts either raw JSON or a single complete fenced code block (``` or ```json).
    /// Rejects arbitrary surrounding prose or multiple objects so unverified text cannot piggyback.
    public static func parse(from raw: String) throws -> Self {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AgentWorkflowError("A verified JSON release manifest is required. Reject this proposal and prepare a new candidate.")
        }
        let payload = unwrapSingleCodeFence(trimmed) ?? trimmed
        let candidate: Self
        do {
            candidate = try JSONDecoder().decode(Self.self, from: Data(payload.utf8))
        } catch {
            throw AgentWorkflowError("A verified JSON release manifest is required. Return only one JSON object matching the manifest schema.")
        }
        try candidate.validateStructure()
        return candidate
    }

    public struct ProposalSections: Equatable, Sendable {
        public let action: String
        public let candidate: AgentWorkflowCandidate
        public let initialTask: String?
    }

    /// Extracts the action summary and structured candidate from a composed approval
    /// proposal so UI always shows the exact authorized action alongside the manifest.
    public static func extractProposal(from proposal: String) -> ProposalSections? {
        guard
            let marker = proposal.range(of: "\nOutput from ", options: .backwards),
            let newline = proposal[marker.upperBound...].firstIndex(of: "\n") else { return nil }
        let action = String(proposal[..<marker.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        var body = String(proposal[proposal.index(after: newline)...])
        var initialTask: String?
        if let trailingTask = body.range(of: "\n\nInitial task:\n") {
            let taskText = String(body[trailingTask.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            initialTask = taskText.isEmpty ? nil : taskText
            body = String(body[..<trailingTask.lowerBound])
        }
        guard !action.isEmpty, let candidate = try? parse(from: body) else { return nil }
        return .init(action: action, candidate: candidate, initialTask: initialTask)
    }

    /// Best-effort extraction from a composed approval proposal for structured UI display.
    public static func extract(fromProposal proposal: String) -> Self? {
        if let direct = try? parse(from: proposal) {
            return direct
        }
        return extractProposal(from: proposal)?.candidate
    }

    public func validateStructure() throws {
        guard
            [target, evidence, risk, rollback].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
            [40, 64].contains(commit.utf8.count), commit.allSatisfy(\.isHexDigit),
            (1...32).contains(artifacts.count), Set(artifacts.map(\.path)).count == artifacts.count else {
            throw AgentWorkflowError("Incomplete release manifest. Check the target, commit, artifacts, evidence, risk and rollback.")
        }
        for artifact in artifacts {
            guard
                !artifact.path.isEmpty, !artifact.path.hasPrefix("/"),
                !artifact.path.split(separator: "/").contains(".."),
                artifact.path.rangeOfCharacter(from: .controlCharacters) == nil,
                artifact.sha256.utf8.count == 64, artifact.sha256.allSatisfy(\.isHexDigit) else {
                throw AgentWorkflowError("Expected 1–32 relative artifact paths with 64-character SHA-256 hex digests.")
            }
        }
    }

    private static func unwrapSingleCodeFence(_ text: String) -> String? {
        guard text.hasPrefix("```"), text.hasSuffix("```") else { return nil }
        guard let firstNewline = text.firstIndex(of: "\n") else { return nil }
        let header = text[text.index(text.startIndex, offsetBy: 3)..<firstNewline].trimmingCharacters(in: .whitespaces)
        guard header.isEmpty || header.caseInsensitiveCompare("json") == .orderedSame else { return nil }
        let bodyStart = text.index(after: firstNewline)
        let bodyEnd = text.index(text.endIndex, offsetBy: -3)
        guard bodyStart <= bodyEnd else { return nil }
        let body = String(text[bodyStart..<bodyEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.contains("```") else { return nil }
        return body
    }
}

/// The invocation ID is the one-shot request ID. The exact evidence and proposed
/// action are stored as its immutable input, available through paginated reads.
public struct AgentWorkflowApproval: Codable, Sendable, Equatable {
    public let actionID: UUID
    public let target: AgentWorkflowInstance
    public let expiresAt: Date
    public var approved: Bool?
    public var decidedAt: Date?
    public var decidedBy: String?
    /// True only when Host verified upstream candidate artifacts against Git HEAD and SHA-256.
    public var artifactsVerified: Bool?

    public init(actionID: UUID, target: AgentWorkflowInstance, expiresAt: Date, artifactsVerified: Bool? = nil) {
        self.actionID = actionID
        self.target = target
        self.expiresAt = expiresAt
        self.artifactsVerified = artifactsVerified
    }

    public func matches(_ instance: AgentWorkflowInstance) -> Bool {
        target.matchesBinding(instance) && target.agentID == instance.agentID &&
            target.paneID == instance.paneID && target.workingDirectory == instance.workingDirectory
    }
}

public extension AgentWorkflowDefinition {
    func approvalAction(for id: UUID) -> AgentWorkflowNode? {
        guard let target = edges.first(where: { $0.source == id })?.target else { return nil }
        return nodes.first { $0.id == target }
    }

    func requiresApproval(_ id: UUID) -> Bool {
        nodes.first { $0.id == id }?.approvalID != nil
    }

    /// Returns the downstream artifact-verified approval node fed by this node, if any.
    func approvalRequiringArtifacts(fedBy nodeID: UUID) -> AgentWorkflowNode? {
        let targets = edges.filter { $0.source == nodeID && $0.includesResult }.map(\.target)
        return nodes.first { $0.kind == .approval && $0.requiresArtifacts == true && targets.contains($0.id) }
    }

    /// Updates an approval gate's local artifact verification setting and keeps
    /// unmodified built-in Release template prompts aligned without overwriting user edits.
    mutating func setRequiresArtifacts(_ enabled: Bool, for approvalID: UUID) {
        guard let approvalIndex = nodes.firstIndex(where: { $0.id == approvalID && $0.kind == .approval }) else { return }
        nodes[approvalIndex].requiresArtifacts = enabled
        if nodes[approvalIndex].input.text == AgentWorkflowScenario.releaseApprovalPrompt(requiresArtifacts: !enabled) {
            nodes[approvalIndex].input.text = AgentWorkflowScenario.releaseApprovalPrompt(requiresArtifacts: enabled)
        }
        let sources = upstream(of: approvalID)
        if
            sources.count == 1, sources[0].kind == .agent,
            let sourceIndex = nodes.firstIndex(where: { $0.id == sources[0].id }),
            nodes[sourceIndex].input.text == AgentWorkflowScenario.releaseVerifyPrompt(requiresArtifacts: !enabled) {
            nodes[sourceIndex].input.text = AgentWorkflowScenario.releaseVerifyPrompt(requiresArtifacts: enabled)
        }
        if
            let action = approvalAction(for: approvalID),
            let actionIndex = nodes.firstIndex(where: { $0.id == action.id }),
            nodes[actionIndex].input.text == AgentWorkflowScenario.releasePublishPrompt(requiresArtifacts: !enabled) {
            nodes[actionIndex].input.text = AgentWorkflowScenario.releasePublishPrompt(requiresArtifacts: enabled)
        }
    }

    /// True only when the step still carries the complete built-in artifact-verified template.
    /// Custom prompts always receive the Host manifest contract at delivery so required fields
    /// cannot be silently omitted.
    static func hasCompleteArtifactManifestPrompt(_ text: String) -> Bool {
        text == AgentWorkflowScenario.releaseVerifyPrompt(requiresArtifacts: true)
    }

    /// Describes a mismatch between an approval node's artifact setting and a customized upstream step's prompt.
    func approvalArtifactPromptNotice(for approvalID: UUID) -> (message: String, isWarning: Bool)? {
        guard let gate = nodes.first(where: { $0.id == approvalID && $0.kind == .approval }) else { return nil }
        let sources = upstream(of: approvalID)
        guard sources.count == 1, let source = sources.first, source.kind == .agent else { return nil }
        let text = source.input.text
        if gate.requiresArtifacts == true {
            guard !Self.hasCompleteArtifactManifestPrompt(text) else { return nil }
            return ("Host artifact verification is enabled. The Host will append the required Git HEAD and JSON manifest schema at delivery.", false)
        }
        guard text.contains("\"artifacts\"") || text.localizedCaseInsensitiveContains("sha256") else { return nil }
        return ("Upstream instructions still ask for a JSON/SHA-256 manifest even though Host artifact verification is off.", true)
    }

    /// Returns nil when inserting a human approval gate before this step is valid, or an explanation.
    func approvalInsertionIssue(before id: UUID) -> String? {
        guard let node = nodes.first(where: { $0.id == id && $0.kind == .agent }) else {
            return "Only Agent steps can require human approval."
        }
        guard !requiresApproval(id) else {
            return "This step already requires human approval."
        }
        if loop != nil, !afterLoopNodeIDs.contains(id) {
            return "Human approval can only be placed outside a loop."
        }
        if node.completion != .replyEnded {
            return "Set completion to 'When the reply ends' before adding approval."
        }
        if node.allowsFinish {
            return "Disable 'Allow this step to end the workflow' before adding approval."
        }
        if node.input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Add step instructions before requiring approval."
        }
        if !node.input.attachmentIDs.isEmpty {
            return "Remove step attachments before requiring approval."
        }
        var copy = self
        do {
            try copy.insertApproval(before: id)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    mutating func insertApproval(before id: UUID) throws {
        guard let index = nodes.firstIndex(where: { $0.id == id && $0.kind == .agent }), !requiresApproval(id) else {
            throw AgentWorkflowError("Choose an Agent action without an existing approval.")
        }
        var copy = self
        let gate = AgentWorkflowNode(name: "Approve \(nodes[index].name)", approval: "Review the action, target, risks and recovery plan before authorizing this step.")
        copy.nodes[index].approvalID = gate.id
        copy.nodes[index].initialTask = initialTask(for: nodes[index]) == .omit ? .omit : .text
        copy.nodes.insert(gate, at: index)
        for i in copy.edges.indices where copy.edges[i].target == id {
            copy.edges[i].target = gate.id
        }
        if entryNodeID == id {
            copy.entryNodeID = gate.id
        }
        if loop?.exitNodeID == id {
            copy.loop?.exitNodeID = gate.id
        }
        copy.edges.append(.init(source: gate.id, target: id))
        try copy.validateApprovals()
        self = copy
    }

    /// A decision has a single downstream recipient. No parallel branch may
    /// race ahead, add unreviewed input or repeat the action in a later round.
    internal func validateApprovals() throws {
        guard !nodes.contains(where: { $0.requiresArtifacts == true && $0.kind != .approval }) else {
            throw AgentWorkflowError("Only an approval can require a candidate manifest.")
        }
        for action in nodes where action.approvalID != nil {
            guard action.kind == .agent, upstream(of: action.id).contains(where: { $0.kind == .approval && $0.id == action.approvalID }) else {
                throw AgentWorkflowError("Keep the approval directly connected to its protected action.")
            }
        }
        for node in nodes where node.kind == .approval {
            let following = descendants(of: node.id)
            let beforeExit = loopExit.map { descendants(of: $0.source) } ?? []
            guard
                loop == nil || afterLoopNodeIDs.contains(node.id),
                nodes.allSatisfy({ following.contains($0.id) || descendants(of: $0.id).contains(node.id) || beforeExit.contains($0.id) && !afterLoopNodeIDs.contains($0.id) }),
                edges.filter({ $0.source == node.id }).count == 1,
                let action = approvalAction(for: node.id), action.kind == .agent, action.approvalID == node.id,
                upstream(of: action.id).count == 1,
                edges.contains(.init(source: node.id, target: action.id)),
                !node.input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                node.input.attachmentIDs.isEmpty, action.input.attachmentIDs.isEmpty,
                initialTask(for: node) != .textAndAttachments, initialTask(for: action) != .textAndAttachments,
                action.completion == .replyEnded, !action.allowsFinish,
                !action.input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentWorkflowError("Place approval on a serial path outside the loop, directly before one text-only Agent action with instructions and reply-end completion. Forward the approval result.")
            }
            if node.requiresArtifacts == true {
                guard
                    upstream(of: node.id).count == 1, let source = upstream(of: node.id).first, source.kind == .agent,
                    edges.contains(.init(source: source.id, target: node.id)) else {
                    throw AgentWorkflowError("Artifact approval requires one upstream Agent supplying the candidate manifest.")
                }
            }
        }
    }
}

public extension AgentWorkflowRun {
    var pendingApproval: AgentWorkflowInvocation? {
        invocations.first { $0.status == .pending && $0.approval != nil }
    }

    func approvalRequest(for actionID: UUID) -> AgentWorkflowInvocation? {
        invocations.last { $0.approval?.actionID == actionID && $0.round == round }
    }

    /// A missing receipt can still be verified on Continue. A failed or
    /// interrupted action cannot be submitted again, even by an operator.
    var hasBlockedApprovedAction: Bool {
        invocations.contains { call in
            (call.status == .failed || call.interruptedTurnID != nil && call.status != .succeeded)
                && definition.requiresApproval(call.nodeID)
        }
    }

    var hasUnresolvedApprovedAction: Bool {
        hasBlockedApprovedAction || invocations.contains { $0.status == .uncertain && definition.requiresApproval($0.nodeID) }
    }
}
