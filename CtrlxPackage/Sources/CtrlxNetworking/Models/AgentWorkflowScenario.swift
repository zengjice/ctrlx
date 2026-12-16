import Foundation

/// These presets expand into ordinary, editable workflows. No scenario identifier
/// or installation-specific Agent binding is needed by the scheduler.
public enum AgentWorkflowScenario: String, CaseIterable, Codable, Identifiable, Sendable {
    case feature
    case bugfix
    case hotfix
    case refactor
    case performance
    case release
    case investigation
    case codeReview = "code-review"

    public enum Group: String, CaseIterable, Sendable {
        case development = "Development & maintenance"
        case delivery = "Delivery"
        case analysis = "Analysis & review"
    }

    public var id: String {
        rawValue
    }

    public var group: Group {
        switch self {
        case .release: .delivery
        case .investigation,
             .codeReview: .analysis
        default: .development
        }
    }

    public var title: String {
        switch self {
        case .codeReview: "Code Review"
        default: rawValue.capitalized
        }
    }

    public var goal: String {
        switch self {
        case .feature: "Deliver a new capability with acceptance checks."
        case .bugfix: "Reproduce a defect, fix its cause and verify the original case."
        case .hotfix: "Prepare a minimal patch against the affected release."
        case .refactor: "Simplify implementation while preserving observable behavior."
        case .performance: "Measure the bottleneck and compare before and after."
        case .release: "Prepare a traceable release candidate and verify its artifacts."
        case .investigation: "Explain symptoms with evidence and identify what remains unknown."
        case .codeReview: "Inspect a change independently and report risks by severity."
        }
    }

    public var taskHint: String {
        switch self {
        case .feature: "Describe the user goal, expected interactions and constraints. Add designs if available."
        case .bugfix: "Describe expected and actual behavior, reproduction steps and environment."
        case .hotfix: "Identify the affected version or commit, impact, recovery target and allowed changes."
        case .refactor: "Identify the area to simplify and the behavior that must stay the same."
        case .performance: "Describe the workload, environment, target metrics and acceptable trade-offs."
        case .release: "Specify the version, commit range, components, channel and authorized actions."
        case .investigation: "Describe the symptom, time window, available evidence and allowed environments."
        case .codeReview: "Specify the diff, commit range or files, original requirements and risks to check."
        }
    }

    public var impact: String {
        switch group {
        case .development: "Edits code"
        case .delivery: "Prepares artifacts"
        case .analysis: "Read-only instructions"
        }
    }

    public var deliverable: String {
        switch self {
        case .feature: "Report delivered behavior, usage, acceptance results and gaps."
        case .bugfix: "Report trigger, root cause, fix, before/after results, normal behavior and remaining risks."
        case .hotfix: "Report patch scope, checks, monitoring, rollback triggers and merge target. Distinguish readiness, deployment and recovery."
        case .refactor: "Report behavior comparisons, compatibility gaps and maintenance benefits."
        case .performance: "Compare matched results, sample sizes, failures, costs and measurement limits."
        case .release: "Report readiness, verified candidate details, supporting evidence, blockers and rollback plan."
        case .investigation: "Separate facts, hypotheses and unknowns. Report evidence, impact and next checks."
        case .codeReview: "Rank findings by severity with location, trigger, impact and evidence. Separate regressions, existing issues and coverage gaps."
        }
    }

    public func definition(hostID: UUID, commit: Bool = false, publish: Bool = false) throws -> AgentWorkflowDefinition {
        guard !commit || group == .development, !publish || self == .release else {
            throw AgentWorkflowError("Choose Commit for development or approved publication for Release.")
        }
        let lead = UUID(), reviewer = UUID()
        var definition = AgentWorkflowDefinition(id: UUID(), name: title, hostID: hostID, nodes: [], edges: [], entryNodeID: UUID())
        definition.participants = [.init(agentInstanceID: lead, name: leadName)]
        definition.usesRoles = true
        if group != .analysis {
            definition.participants?.append(.init(agentInstanceID: reviewer, name: self == .release ? "Verifier" : "Reviewer"))
        }
        func append(_ node: AgentWorkflowNode) {
            if let last = definition.nodes.last {
                definition.edges.append(.init(source: last.id, target: node.id))
            } else {
                definition.entryNodeID = node.id
            }
            definition.nodes.append(node)
        }
        @discardableResult
        func step(_ name: String, _ instructions: String, review: Bool = false, discuss: Bool = false, task: AgentWorkflowNode.InitialTask = .omit) -> UUID {
            var node = AgentWorkflowNode(
                name: name, agentInstanceID: review ? reviewer : lead, input: .init(text: instructions),
                initialTask: definition.nodes.isEmpty ? .textAndAttachments : task, completion: discuss ? .explicit : .replyEnded
            )
            if definition.nodes.last?.kind == .approval {
                node.approvalID = definition.nodes.last?.id
            }
            append(node)
            return node.id
        }
        let readOnly = "Read only. Leave files, services and live tasks untouched."
        let localOnly = "Do not commit, merge, push, install, publish or deploy."
        let baseline = "Preserve existing changes. Record the baseline."
        switch self {
        case .investigation:
            step("Collect evidence", "\(readOnly) Establish scope and timeline. Gather evidence and identify gaps.", discuss: true)
            step("Test hypotheses", "\(readOnly) Test competing explanations. \(deliverable)")
        case .codeReview:
            step("Inspect changes", "\(readOnly) Confirm scope and intent. Independently inspect the changes and tests.")
            step("Verify findings", "\(readOnly) Verify findings against the baseline and merge duplicates. \(deliverable)")
        case .release:
            let candidateOnly = "Do not publish or deploy."
            step("Confirm scope", "Confirm version, source range, components, channel and authorization. Summarize changes and risks. \(candidateOnly)", discuss: true)
            step("Prepare candidate", "Confirm authorization before version edits, commits or signing. Check release notes. Pin the final commit. Test and build only selected components. Record paths and SHA-256 hashes. \(candidateOnly)", discuss: true)
            let manifest = """
            Confirm the publisher's Git HEAD matches the candidate. If blocked, explain and wait.
            List 1–32 regular files relative to the publisher's working directory. After verification return only one JSON object without credentials.
            {"target":"channel, version and components","commit":"full Git HEAD hash","artifacts":[{"path":"relative/path","sha256":"64 hex digits"}],"evidence":"checks and release notes","risk":"impact","rollback":"recovery steps"}
            """
            step("Verify candidate", "Independently verify scope, commit, channel, applicable signatures, artifact paths and hashes, tests, risks and rollback. \(candidateOnly) \(publish ? manifest : deliverable)", review: true, discuss: publish, task: .text)
            if publish {
                append(.init(name: "Approve publication", approval: "Authorize one publication of only the verified artifacts to the specified target.", requiresArtifacts: true))
                step("Publish once", "Recheck the commit and hashes immediately before publication. Stop on mismatch. Publish only approved artifacts once to the approved target. Never retry an uncertain publication. Report target, commit, hashes, receipts and outcome.")
                step("Verify publication", "Read only. Check the actual target against approved artifacts and receipts. Report verified results, uncertainty and recovery needs. Never republish.", review: true)
            }
        case .feature:
            step("Define acceptance", "\(baseline) Define acceptance criteria, exclusions and design. Clarify key decisions with the user. \(localOnly)", discuss: true)
            step("Review design", "\(readOnly) Check interactions, compatibility, failure handling and testability. Suggest improvements.", review: true, task: .textAndAttachments)
            step("Implement and verify", "Implement the agreed design. Test each acceptance criterion and report results. \(localOnly)", discuss: true)
        case .bugfix:
            step("Reproduce", "\(baseline) Reproduce the failure and establish its root cause. Ask for missing evidence if inconclusive. \(localOnly)", discuss: true)
            step("Fix and retest", "Capture a failing case. Fix the cause. Retest that case and a working path. Report results. \(localOnly)", discuss: true)
        case .hotfix:
            step("Check affected release", "\(baseline) Verify the affected release. Stop on a mixed or unclear baseline. Compare rollback with patching. \(localOnly)", discuss: true)
            step("Prepare minimal patch", "Reproduce the incident on that release. Patch only the affected path and report focused test results. \(localOnly)", discuss: true)
        case .refactor:
            step("Capture contract", "\(baseline) Identify observable behavior and establish compatibility checks. \(localOnly)", discuss: true)
            step("Refactor and compare", "Simplify without changing behavior. Compare results for identical inputs, including legacy data. Ask before changing the contract. \(localOnly)", discuss: true)
        case .performance:
            step("Measure baseline", "\(baseline) Measure representative workloads, including failures. Identify the bottleneck with evidence. \(localOnly)", discuss: true)
            step("Optimize and measure", "Optimize the measured bottleneck. Retest under identical conditions. Report variability, failures and trade-offs. \(localOnly)", discuss: true)
        }
        if group == .development {
            let review = step("Review", "\(readOnly) Independently verify changes and tests. Approve only with sufficient acceptance evidence and no blockers. Otherwise report severity, location, trigger and evidence.", review: true, task: .text)
            step("Judge findings", "Read only. Accept or reject each finding with reasons.")
            let repair = step("Repair", "Fix accepted findings only. Rerun affected checks against the baseline. If all were rejected, return evidence without edits. \(localOnly)", discuss: true)
            let instructions = commit
                ? "If the diff changed, stop for re-review. Otherwise commit only reviewed changes locally and report the hash. Do not merge, push, install, publish or deploy."
                : localOnly
            let final = AgentWorkflowNode(name: commit ? "Commit" : "Delivery", agentInstanceID: lead, input: .init(text: "\(instructions) \(deliverable)"), initialTask: .omit)
            definition.nodes.append(final)
            definition.edges.append(.init(source: review, target: final.id))
            definition.loop = .init(finalNodeID: repair, maximumRounds: self == .hotfix ? 2 : 5, entryNodeID: review, exitNodeID: final.id)
        }
        try AgentWorkflowWire.validate(definition)
        return definition
    }

    private var leadName: String {
        switch self {
        case .investigation: "Investigator"
        case .codeReview: "Reviewer"
        case .release: "Release Manager"
        default: "Developer"
        }
    }
}
