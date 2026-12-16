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
        case .feature: "Report each acceptance check, test evidence, usage and remaining gaps."
        case .bugfix: "Report trigger, root cause, the same failing and passing case, a normal path and any unverified environment."
        case .hotfix: "Report patch scope, verification, rollback triggers, monitoring and follow-up integration. Distinguish patch readiness from deployment and recovery."
        case .refactor: "Compare interfaces, saved data, errors and normal behavior with the baseline. Explain the maintenance benefit."
        case .performance: "Compare matched samples, latency, timeouts including the denominator, quality and resource costs. Distinguish local metrics from end-to-end results."
        case .release: "Report the candidate commit, artifact paths and hashes, channel, checks, blockers, risks and rollback plan."
        case .investigation: "Separate facts, hypotheses and unknowns. Report impact, evidence, the smallest next check and recommended action."
        case .codeReview: "Report findings by severity with location, trigger, impact and evidence. Separate existing failures, new regressions and untested areas."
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
            if group == .development, !review {
                node.input.text += " Keep changes local and uncommitted. Do not merge, push, install, publish or deploy."
            }
            append(node)
            return node.id
        }
        let inspect = "Check the working directory, version and scope. Preserve existing changes and record the original baseline."
        let readOnly = "Read only. Do not modify project files, send input to live tasks, change services or perform fixes. Use isolated checks where appropriate."
        switch self {
        case .investigation:
            step("Collect evidence", "\(readOnly) Establish the scope and timeline. Collect available evidence and identify missing access or facts. Ask before affecting a live environment.", discuss: true)
            step("Test hypotheses", "\(readOnly) Compare plausible causes and counterexamples. \(deliverable)")
        case .codeReview:
            step("Inspect changes", "\(readOnly) Identify the precise change range and intended behavior. Clarify ambiguous scope before reviewing. Review the implementation and tests independently.")
            step("Verify findings", "\(readOnly) Verify suspected issues against the baseline when possible and merge duplicate findings. \(deliverable) Report even severe issues without repairing them.")
        case .release:
            step("Confirm scope", "Confirm source range, version, selected components and channel. Summarize changes and risks. Only prepare a candidate. Do not publish. Clarify missing decisions before proceeding.", discuss: true)
            step("Prepare candidate", "Check release notes and version. Confirm scope before version edits, committing or signing. Pin the exact candidate commit after changes. Build only selected components and serialize work sharing caches or signing resources. Run relevant tests, build and record artifact paths and SHA-256 hashes. Do not publish or deploy.", discuss: true)
            let manifest = """
            Before requesting approval, verify every artifact and require the publisher's working directory to be at the candidate Git HEAD. If blocked, explain why and wait. Complete the step only with a verified candidate. Return ONLY one JSON object with these fields in the final reply:
            {"target":"channel, version and components","commit":"full Git HEAD hash","artifacts":[{"path":"relative/path","sha256":"64 hex digits"}],"evidence":"checks and release notes","risk":"impact","rollback":"recovery steps"}
            Paths must be regular files relative to the publisher's working directory. Never include credentials.
            """
            step("Verify candidate", "Independently verify the commit, requested scope, channel, signatures where applicable, artifact hashes, tests, risks and rollback plan. Do not publish. \(publish ? manifest : deliverable)", review: true, discuss: publish, task: .text)
            if publish {
                append(.init(name: "Approve publication", approval: "Authorize one publication of only the verified artifacts to the specified target.", requiresArtifacts: true))
                step("Publish once", "Only publish the approved candidate to the exact approved target. Immediately recheck commit and file hashes before use. If anything changed, stop. Use the established release process. Never retry an uncertain publication. Report the approved target, commit and artifact hashes together with receipts and observed outcome.")
                step("Verify publication", "Read only. Check the actual target against the approved candidate and receipts. If a receipt is missing, inspect the target first and report uncertainty. Do not publish again. Report confirmed outcomes, unverified items and any recovery needed.", review: true)
            }
        case .feature:
            step("Define acceptance", "\(inspect) List observable acceptance criteria, exclusions and a minimal design. Reuse an existing design. Resolve consequential open choices with the user.", discuss: true)
            step("Review design", "\(readOnly) Check interactions, compatibility, failures and testability. Return concrete recommendations.", review: true, task: .textAndAttachments)
            step("Implement and verify", "Resolve any open decisions with the user. Implement the agreed behavior and relevant tests. \(deliverable)", discuss: true)
        case .bugfix:
            step("Reproduce", "\(inspect) Capture the failing version, trigger and expected behavior. Isolate the root cause with evidence. If inconclusive, ask for missing context before proceeding.", discuss: true)
            step("Fix and retest", "Establish a failing regression case before editing where possible. For intermittent failures use isolated evidence or fault injection. Fix the cause, replay that case and a previously working path. \(deliverable)", discuss: true)
        case .hotfix:
            step("Check affected release", "\(inspect) Verify the affected production version and compare rollback with patching. Never merge unrelated changes. Stop for clarification on an ambiguous or mixed baseline.", discuss: true)
            step("Prepare minimal patch", "Only address the confirmed incident on the affected baseline. Record the release target, monitoring and the follow-up merge destination. Reproduce, patch and run focused checks. Do not publish or deploy. \(deliverable)", discuss: true)
        case .refactor:
            step("Capture contract", "\(inspect) Identify interfaces, saved formats, error paths and invariants. Establish representative before-change checks.", discuss: true)
            step("Refactor and compare", "Simplify in small verifiable steps. Compare identical inputs and legacy data. Stop for a decision if behavior must change. \(deliverable)", discuss: true)
        case .performance:
            step("Measure baseline", "\(inspect) Define metrics, environment, sample size, workload and constraints. Record baseline samples including failures. Isolate the bottleneck.", discuss: true)
            step("Optimize and measure", "Address the measured cause. Repeat the same workload and check side effects, variability and timeouts. Include median and tail latency for sufficient samples. State when changes fall within measurement noise. Avoid claims beyond the evidence. \(deliverable)", discuss: true)
        }
        if group == .development {
            let review = step("Review", "\(readOnly) Independently check implementation and tests against the goal. \(deliverable) Approve loop exit only when no blocking defects remain and acceptance evidence is sufficient. Otherwise report concrete findings with severity, location, trigger and evidence.", review: true, task: .text)
            step("Judge findings", "Judge each finding as accepted or rejected with reasons. Do not modify files in this step.")
            let repair = step("Repair", "Fix accepted findings only and repeat the affected checks against the original baseline. If all findings were rejected, return the supporting evidence without editing. \(deliverable)", discuss: true)
            let final = AgentWorkflowNode(name: commit ? "Commit" : "Delivery", agentInstanceID: lead, input: .init(text: (commit ? "Stop and request re-review if the reviewed diff changed. Otherwise commit only those changes locally and report the commit. Do not push, install, publish or deploy." : "Summarize the goal, reviewed changes, checks, gaps and next actions. Do not commit, push, install, publish or deploy.") + " \(deliverable)"), initialTask: .omit)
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
