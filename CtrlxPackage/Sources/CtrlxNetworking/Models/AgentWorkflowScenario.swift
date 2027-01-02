import Crypto
import Foundation

/// One-click runtime options supported by built-in preset configurations at Start time.
public struct AgentWorkflowPresetOptions: Codable, Equatable, Hashable, Sendable {
    public var commit: Bool?
    public var acceptance: Bool?
    public var publish: Bool?
    public var requiresArtifacts: Bool?
    public var maximumRounds: Int?

    public init(
        commit: Bool? = nil,
        acceptance: Bool? = nil,
        publish: Bool? = nil,
        requiresArtifacts: Bool? = nil,
        maximumRounds: Int? = nil
    ) {
        self.commit = commit
        self.acceptance = acceptance
        self.publish = publish
        self.requiresArtifacts = requiresArtifacts
        self.maximumRounds = maximumRounds
    }

    public var isEmpty: Bool {
        commit == nil && acceptance == nil && publish == nil && requiresArtifacts == nil && maximumRounds == nil
    }

    public func normalized(for scenario: AgentWorkflowScenario) throws -> Self {
        let effectiveCommit = commit == true
        let effectiveAcceptance = acceptance == true
        let effectivePublish = publish == true
        let effectiveRequiresArtifacts = requiresArtifacts ?? true
        if commit != nil, scenario.group != .development {
            throw AgentWorkflowError("Commit option is only supported for development presets.")
        }
        if acceptance != nil, scenario.group != .development {
            throw AgentWorkflowError("Acceptance testing option is only supported for development presets.")
        }
        if publish != nil, scenario != .release {
            throw AgentWorkflowError("Publication approval option is only supported for the Release preset.")
        }
        if requiresArtifacts != nil, scenario != .release {
            throw AgentWorkflowError("Artifact manifest verification option is only supported for the Release preset.")
        }
        if requiresArtifacts != nil, !(scenario == .release && effectivePublish) {
            throw AgentWorkflowError("Artifact manifest verification can only be configured when Release publication is enabled.")
        }
        let normalizedMaximumRounds: Int?
        if let maximumRounds {
            guard let defaultMax = scenario.defaultMaximumRounds(publish: effectivePublish) else {
                if scenario == .release {
                    throw AgentWorkflowError("Max rounds can only be configured when Release publication is enabled.")
                }
                throw AgentWorkflowError("Max rounds is only supported for looping built-in workflow presets.")
            }
            guard (1...AgentWorkflowLoop.maximumAllowedRounds).contains(maximumRounds) else {
                throw AgentWorkflowError("Max rounds must be between 1 and \(AgentWorkflowLoop.maximumAllowedRounds).")
            }
            normalizedMaximumRounds = maximumRounds == defaultMax ? nil : maximumRounds
        } else {
            normalizedMaximumRounds = nil
        }
        return Self(
            commit: effectiveCommit ? true : nil,
            acceptance: effectiveAcceptance ? true : nil,
            publish: effectivePublish ? true : nil,
            requiresArtifacts: (effectivePublish && !effectiveRequiresArtifacts) ? false : nil,
            maximumRounds: normalizedMaximumRounds
        )
    }

    public func normalizedOrNil(for scenario: AgentWorkflowScenario) throws -> Self? {
        let normalized = try normalized(for: scenario)
        return normalized.isEmpty ? nil : normalized
    }
}

/// Built-in read-only workflow presets served dynamically from code with deterministic IDs
/// and automatically upgraded with CtrlX releases.
public enum AgentWorkflowScenario: String, CaseIterable, Codable, Identifiable, Sendable {
    public static let currentVersion = 9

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

    public var supportedOptions: [String] {
        switch group {
        case .development: ["commit", "acceptance", "max-rounds"]
        case .delivery: ["publish", "no-artifacts", "max-rounds"]
        case .analysis: []
        }
    }

    public func defaultMaximumRounds(publish: Bool = false) -> Int? {
        switch self {
        case .feature: 30
        case .bugfix,
             .refactor,
             .performance: 20
        case .hotfix: 10
        case .release: publish ? 10 : nil
        case .investigation,
             .codeReview: nil
        }
    }

    public static func releaseVerifyPrompt(requiresArtifacts: Bool) -> String {
        let candidateOnly = "Do not publish or deploy."
        let manifest = """
        Confirm the publisher's Git HEAD matches the candidate. List 1–32 regular files relative to the publisher's working directory.
        If blocked, report blockers for the next round. When verified, exit the loop and return only one JSON object without credentials:
        {"target":"channel, version and components","commit":"full Git HEAD hash","artifacts":[{"path":"relative/path","sha256":"64 hex digits"}],"evidence":"checks and release notes","risk":"impact","rollback":"recovery steps"}
        """
        let nonArtifactVerify = "If blocked, report blockers for the next round. When verified, exit the loop and summarize target, commit, checks, risks and rollback."
        return "Independently verify scope, commit, channel, applicable signatures, artifact paths and hashes, tests, risks and rollback. \(candidateOnly) \(requiresArtifacts ? manifest : nonArtifactVerify)"
    }

    public static func releaseApprovalPrompt(requiresArtifacts: Bool) -> String {
        requiresArtifacts
            ? "Authorize one publication of only the verified artifacts to the specified target."
            : "Authorize one publication of the verified candidate to the specified target."
    }

    public static func releasePublishPrompt(requiresArtifacts: Bool) -> String {
        requiresArtifacts
            ? "Recheck the commit and hashes immediately before publication. Stop on mismatch. Publish only approved artifacts once to the approved target. Never retry an uncertain publication. Report target, commit, hashes, receipts and outcome."
            : "Recheck the target and commit immediately before publication. Stop on mismatch. Publish once to the approved target. Never retry an uncertain publication. Report target, commit, receipts and outcome."
    }

    public var presetID: UUID {
        Self.deterministicUUID("definition:\(id)")
    }

    public var leadRoleID: UUID {
        Self.deterministicUUID("role:\(id):lead")
    }

    public var reviewerRoleID: UUID {
        Self.deterministicUUID("role:\(id):reviewer")
    }

    public var qaRoleID: UUID {
        Self.deterministicUUID("role:\(id):qa")
    }

    public func nodeID(slug: String) -> UUID {
        Self.deterministicUUID("node:\(id):\(slug)")
    }

    public static func builtIn(id: UUID) -> Self? {
        allCases.first { $0.presetID == id }
    }

    public static func isBuiltInDefinitionID(_ id: UUID) -> Bool {
        builtIn(id: id) != nil
    }

    public static func builtInDefinitions(hostID: UUID) -> [AgentWorkflowDefinition] {
        allCases.compactMap { try? $0.builtInDefinition(hostID: hostID) }
    }

    public func builtInDefinition(
        hostID: UUID,
        options: AgentWorkflowPresetOptions? = nil
    ) throws -> AgentWorkflowDefinition {
        let normalized = try options?.normalized(for: self) ?? .init()
        return try buildDefinition(
            hostID: hostID,
            commit: normalized.commit == true,
            acceptance: normalized.acceptance == true,
            publish: normalized.publish == true,
            requiresArtifacts: normalized.requiresArtifacts ?? true,
            maximumRounds: normalized.maximumRounds,
            builtIn: true
        )
    }

    public func definition(
        hostID: UUID,
        commit: Bool = false,
        acceptance: Bool = false,
        publish: Bool = false,
        requiresArtifacts: Bool = true,
        maximumRounds: Int? = nil
    ) throws -> AgentWorkflowDefinition {
        try buildDefinition(
            hostID: hostID,
            commit: commit,
            acceptance: acceptance,
            publish: publish,
            requiresArtifacts: requiresArtifacts,
            maximumRounds: maximumRounds,
            builtIn: false
        )
    }

    private func buildDefinition(
        hostID: UUID,
        commit: Bool,
        acceptance: Bool,
        publish: Bool,
        requiresArtifacts: Bool,
        maximumRounds: Int?,
        builtIn: Bool
    ) throws -> AgentWorkflowDefinition {
        guard !commit || group == .development, !publish || self == .release else {
            throw AgentWorkflowError("Choose Commit for development or approved publication for Release.")
        }
        guard !acceptance || group == .development else {
            throw AgentWorkflowError("Choose Acceptance testing for development presets.")
        }
        guard requiresArtifacts || (self == .release && publish) else {
            throw AgentWorkflowError("Artifact manifest verification can only be disabled for Release publication.")
        }
        let validatedMaximumRounds: Int?
        if let maximumRounds {
            let normalized = try AgentWorkflowPresetOptions(
                commit: commit ? true : nil,
                publish: publish ? true : nil,
                requiresArtifacts: (self == .release && publish && !requiresArtifacts) ? false : nil,
                maximumRounds: maximumRounds
            ).normalized(for: self)
            validatedMaximumRounds = normalized.maximumRounds
        } else {
            validatedMaximumRounds = nil
        }
        let lead = builtIn ? leadRoleID : UUID()
        let reviewer = builtIn ? reviewerRoleID : UUID()
        let qa = builtIn ? qaRoleID : UUID()
        let definitionID = builtIn ? presetID : UUID()
        var definition = AgentWorkflowDefinition(
            id: definitionID,
            revision: builtIn ? Self.currentVersion : 1,
            name: title,
            hostID: hostID,
            nodes: [],
            edges: [],
            entryNodeID: definitionID,
            isBuiltIn: builtIn ? true : nil
        )
        definition.participants = [.init(agentInstanceID: lead, name: leadName)]
        definition.usesRoles = true
        definition.tags = [id]
        definition.template = .init(scenarioID: id, version: Self.currentVersion, taskHint: taskHint)
        if group != .analysis {
            definition.participants?.append(.init(agentInstanceID: reviewer, name: self == .release ? "Verifier" : "Reviewer"))
        }
        if acceptance && group == .development {
            definition.participants?.append(.init(agentInstanceID: qa, name: "QA"))
        }
        func append(_ node: AgentWorkflowNode, includesResult: Bool? = nil) {
            if let last = definition.nodes.last {
                let sameAgent = last.kind == .agent && node.kind == .agent && last.agentInstanceID == node.agentInstanceID
                definition.edges.append(.init(source: last.id, target: node.id, includesResult: includesResult ?? !sameAgent))
            } else {
                definition.entryNodeID = node.id
            }
            definition.nodes.append(node)
        }
        @discardableResult
        func step(
            _ slug: String,
            _ name: String,
            _ instructions: String,
            roleID: UUID? = nil,
            review: Bool = false,
            discuss: Bool = false,
            allowsFinish: Bool = false,
            task: AgentWorkflowNode.InitialTask = .omit,
            taskScope: AgentWorkflowNode.InitialTaskScope? = nil
        ) -> UUID {
            var node = AgentWorkflowNode(
                id: builtIn ? nodeID(slug: slug) : UUID(),
                name: name,
                agentInstanceID: roleID ?? (review ? reviewer : lead),
                input: .init(text: instructions),
                allowsFinish: allowsFinish,
                initialTask: definition.nodes.isEmpty ? .textAndAttachments : task,
                initialTaskScope: taskScope,
                completion: discuss ? .explicit : .replyEnded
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
        let designTestCasesFocus: String = switch self {
        case .feature:
            "Map every confirmed acceptance criterion and explicit exclusion from the design to core functional flows, edge/error paths, and non-regression checks."
        case .bugfix:
            "Pair before/after reproduction checks for the reported failure and root cause with preserved working-path regression cases."
        case .hotfix:
            "Pin the exact affected release/baseline, minimal patch trigger path, and blast-radius regression checks for adjacent production paths."
        case .refactor:
            "Establish behavioral-equivalence checks across matched and legacy inputs along with public contract and compatibility boundaries."
        case .performance:
            "Define identical-condition benchmark workloads against the measured baseline, acceptable variability and failure checks, and functional non-regression cases."
        case .release, .investigation, .codeReview:
            ""
        }
        let verifyTestCasesFocus: String = switch self {
        case .feature:
            "Verify every confirmed acceptance criterion against the agreed design and confirm excluded/out-of-scope behavior did not regress."
        case .bugfix:
            "Compare before/after behavior to verify the reported failure is resolved and unaffected working paths still succeed."
        case .hotfix:
            "Confirm execution targets the exact affected release baseline, the incident path is fixed, and adjacent paths show no regressions."
        case .refactor:
            "Confirm identical observable behavior across matched and legacy inputs with no contract drift or compatibility regressions."
        case .performance:
            "Measure under identical conditions against the recorded baseline, report variability, failures, and trade-offs, and confirm functional correctness did not regress."
        case .release, .investigation, .codeReview:
            ""
        }
        let designTestCasesPrompt = "Read only. Do not edit source code. \(designTestCasesFocus) Identify available verification tools, scripts, environments, and project skills (e.g., iOS Simulator, Browser, external scripts, project skills, or manual checks). Produce an executable test plan with stable case IDs (TC1, TC2, ...), mandatory scope, preconditions, execution method, expected results, and required evidence (logs, outputs, or screenshots). If environment, permissions/credentials, test data, tools/skills, or expected behavior are unclear, ask the user to clarify before completing this step."
        var baselineNodeID: UUID?
        switch self {
        case .investigation:
            step("collect-evidence", "Collect evidence", "\(readOnly) Establish scope and timeline. Gather evidence and identify gaps.", discuss: true, allowsFinish: true)
            step("test-hypotheses", "Test hypotheses", "\(readOnly) Test competing explanations. \(deliverable)")
        case .codeReview:
            step("review-changes", "Review changes", "\(readOnly) Scope to the requested diff or range. Reuse unchanged evidence; run only read-only targeted checks (give repro steps if writes are needed). Check the strongest reason it is right, reachable edge/concurrency/state/failure bugs and sibling/bypass paths (skip hypotheticals), and report numbered P1–P3 findings with evidence. \(deliverable)")
        case .release:
            let candidateOnly = "Do not publish or deploy."
            let scope = step("confirm-scope", "Confirm scope", "Confirm version, source range, components, channel and authorization. Summarize changes and risks. \(candidateOnly)", discuss: true, allowsFinish: true)
            let prepare = step("prepare-candidate", "Prepare candidate", "Confirm authorization before version edits, commits or signing. Check release notes. Pin the final commit. Test and build only selected components. Record paths and SHA-256 hashes. \(candidateOnly)")
            if publish {
                let verify = step(
                    "verify-candidate",
                    "Verify candidate",
                    Self.releaseVerifyPrompt(requiresArtifacts: requiresArtifacts),
                    review: true,
                    task: .textAndAttachments,
                    taskScope: .firstRoundOnly
                )
                let approve = AgentWorkflowNode(
                    id: builtIn ? nodeID(slug: "approve-publication") : UUID(),
                    name: "Approve publication",
                    approval: Self.releaseApprovalPrompt(requiresArtifacts: requiresArtifacts),
                    requiresArtifacts: requiresArtifacts
                )
                append(approve, includesResult: true)
                step("publish-once", "Publish once", Self.releasePublishPrompt(requiresArtifacts: requiresArtifacts))
                step("verify-publication", "Verify publication", "Read only. Check the actual target against approved artifacts and receipts. Report verified results, uncertainty and recovery needs. Never republish.", review: true)
                if let defaultMaximumRounds = defaultMaximumRounds(publish: true) {
                    definition.loop = .init(finalNodeID: verify, maximumRounds: validatedMaximumRounds ?? defaultMaximumRounds, entryNodeID: prepare, includesResult: true, exitNodeID: approve.id)
                }
            } else {
                let verify = step("verify-candidate", "Verify candidate", "Independently verify scope, commit, channel, applicable signatures, artifact paths and hashes, tests, risks and rollback. \(candidateOnly) \(deliverable)", review: true, task: .textAndAttachments)
                definition.edges.append(.init(source: scope, target: verify, includesResult: true))
            }
        case .feature:
            let define = step("define-acceptance", "Define acceptance", "\(baseline) Define acceptance criteria, exclusions and the simplest in-scope design solving the root problem. Clarify key decisions with the user. \(localOnly)", discuss: true, allowsFinish: true)
            let reviewDesign = step("review-design", "Review design", "\(readOnly) First question inertia: check whether a simpler, in-scope design eliminates the root problem without expanding scope. Then check interactions, compatibility, failure handling and testability. Discuss blocking trade-offs with the user before handoff.", review: true, discuss: true, task: .textAndAttachments)
            if acceptance {
                let designTests = step("design-test-cases", "Design test cases", designTestCasesPrompt, roleID: qa, discuss: true, task: .textAndAttachments)
                definition.edges.append(.init(source: define, target: designTests, includesResult: true))
            }
            let implement = step("implement-and-verify", "Implement and verify", "Implement the agreed design. Test each acceptance criterion and report results. \(localOnly)")
            if acceptance {
                definition.edges.append(.init(source: reviewDesign, target: implement, includesResult: true))
            }
        case .bugfix:
            baselineNodeID = step("reproduce", "Reproduce", "\(baseline) Reproduce the failure and establish its root cause. Ask for missing evidence if inconclusive. \(localOnly)", discuss: true, allowsFinish: true)
            if acceptance {
                step("design-test-cases", "Design test cases", designTestCasesPrompt, roleID: qa, discuss: true, task: .textAndAttachments)
            }
            step("fix-and-retest", "Fix and retest", "Capture a failing case. Fix the cause. Retest that case and a working path. Report results. \(localOnly)")
        case .hotfix:
            baselineNodeID = step("check-affected-release", "Check affected release", "\(baseline) Verify the affected release. Stop on a mixed or unclear baseline. Compare rollback with patching. \(localOnly)", discuss: true, allowsFinish: true)
            if acceptance {
                step("design-test-cases", "Design test cases", designTestCasesPrompt, roleID: qa, discuss: true, task: .textAndAttachments)
            }
            step("prepare-minimal-patch", "Prepare minimal patch", "Reproduce the incident on that release. Patch only the affected path and report focused test results. \(localOnly)")
        case .refactor:
            baselineNodeID = step("capture-contract", "Capture contract", "\(baseline) Identify observable behavior and establish compatibility checks. \(localOnly)", discuss: true, allowsFinish: true)
            if acceptance {
                step("design-test-cases", "Design test cases", designTestCasesPrompt, roleID: qa, discuss: true, task: .textAndAttachments)
            }
            step("refactor-and-compare", "Refactor and compare", "Simplify by subtraction first—remove dead code, duplicate paths and needless abstractions without sacrificing clarity or error handling. Keep behavior identical across matched and legacy inputs. Ask before changing the contract. \(localOnly)")
        case .performance:
            baselineNodeID = step("measure-baseline", "Measure baseline", "\(baseline) Measure representative workloads, including failures. Identify the bottleneck with evidence. \(localOnly)", discuss: true, allowsFinish: true)
            if acceptance {
                step("design-test-cases", "Design test cases", designTestCasesPrompt, roleID: qa, discuss: true, task: .textAndAttachments)
            }
            step("optimize-and-measure", "Optimize and measure", "Optimize the measured bottleneck: pursue order-of-magnitude gains first (algorithm, redundant I/O, repeated work) before micro-tuning, or show measured limits when bounded by lower layers. Retest under identical conditions. Report variability, failures and trade-offs. \(localOnly)")
        }
        if group == .development {
            let review = step(
                "review",
                "Review",
                "\(readOnly) Scope to this workflow's changes. \(reviewFocus) Reuse unchanged evidence; run read-only targeted checks (give repro steps if writes are needed). Verify context; check reachable edge/concurrency/state/failure bugs and sibling/bypass paths (skip hypotheticals), reporting numbered P1–P3 findings (location, trigger, evidence). Follow-ups: keep IDs, focus on open items/regressions, never re-block a Rejected item without new evidence, honor user rulings. Approve with no P1/P2 blockers.",
                review: true,
                task: self == .feature ? .omit : .textAndAttachments,
                taskScope: self == .feature ? nil : .firstRoundOnly
            )
            if let baselineNodeID {
                definition.edges.append(.init(source: baselineNodeID, target: review, includesResult: true))
            }
            let judgeAcceptanceNote = acceptance
                ? " For QA acceptance failures, Reject alone never waives a mandatory test case—if you disagree with a mandatory failure, do not complete; summarize both sides and ask the user for an explicit waiver or ruling."
                : ""
            let judge = step(
                "judge-findings",
                "Judge findings",
                "Read only; skip heavy runs unless evidence conflicts. Keep IDs, verify findings against evidence/contracts, and judge issue and fix separately. Mark Accept, Reject or Needs context with reasons, sibling paths to close together, minimal verification (only touched targets/checks; note reusable prior evidence) and a preserved path. If an item stays Reject or Needs context for 2 consecutive rounds or needs a user decision, do not complete—summarize both sides and ask the user to rule; else complete and hand off.\(judgeAcceptanceNote)",
                discuss: true
            )
            let repair = step(
                "repair",
                "Repair",
                "Fix accepted items only via minimal root-cause changes; combine shared causes and close sibling paths in one pass. Run only focused checks for touched targets/paths plus one preserved path for shared changes; reuse prior evidence for untouched suites, platforms and read-only checks. Report by ID with fixes, checks, reused evidence and concise reasons for any Reject, Needs context or user ruling (no edits if none accepted). \(localOnly)"
            )
            let instructions = commit
                ? "If the diff changed, do not commit or complete; report changes and wait. Else run final read-only hygiene/boundary checks without editing files; if any check fails, do not commit or complete—report the failure and wait. Otherwise commit reviewed changes locally, complete and report the hash. Do not merge, push, install, publish or deploy."
                : localOnly
            let final = AgentWorkflowNode(
                id: builtIn ? nodeID(slug: commit ? "commit" : "delivery") : UUID(),
                name: commit ? "Commit" : "Delivery",
                agentInstanceID: lead,
                input: .init(text: "\(instructions) \(deliverable)"),
                initialTask: .omit,
                completion: commit ? .explicit : .replyEnded
            )
            if acceptance {
                let verify = AgentWorkflowNode(
                    id: builtIn ? nodeID(slug: "verify-test-cases") : UUID(),
                    name: "Verify test cases",
                    agentInstanceID: qa,
                    input: .init(
                        text: "Do not edit repository source code or project files. Execute the confirmed test plan using the agreed tools, scripts, or project skills (e.g., iOS Simulator, Browser, external scripts, or manual checks) in the agreed isolated test environment or workspace output path without modifying production services or live tasks; in cross-Host setups, confirm the target under test matches this round's implementation. \(verifyTestCasesFocus) Never mark unexecuted cases as passed. Report every case by ID with Pass / Fail / Blocked status, actual vs expected results, repro steps for failures, and verifiable evidence paths (logs, outputs, or screenshots). If environment, permissions, data, tools, or expected behavior are unavailable or unclear, keep this step open and ask the user to clarify instead of completing or returning. Any mandatory case failure (including P3) must return to the loop; Judge's Reject alone is not a user waiver."
                    ),
                    allowsFinish: false,
                    initialTask: .omit,
                    completion: .explicit
                )
                definition.nodes.append(verify)
                definition.edges.append(.init(source: review, target: verify.id, includesResult: true))
                definition.nodes.append(final)
                definition.edges.append(.init(source: verify.id, target: final.id, includesResult: true))
                if let defaultMaximumRounds = defaultMaximumRounds() {
                    definition.loop = .init(
                        finalNodeID: repair,
                        maximumRounds: validatedMaximumRounds ?? defaultMaximumRounds,
                        entryNodeID: review,
                        exitNodeID: verify.id,
                        reentrySourceNodeID: verify.id,
                        reentryTargetNodeID: judge
                    )
                }
            } else {
                definition.nodes.append(final)
                definition.edges.append(.init(source: review, target: final.id))
                if let defaultMaximumRounds = defaultMaximumRounds() {
                    definition.loop = .init(
                        finalNodeID: repair,
                        maximumRounds: validatedMaximumRounds ?? defaultMaximumRounds,
                        entryNodeID: review,
                        exitNodeID: final.id
                    )
                }
            }
        }
        try AgentWorkflowWire.validate(definition)
        return definition
    }

    private static func deterministicUUID(_ key: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data("ctrlx.workflow.preset.v1:\(key)".utf8)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private var reviewFocus: String {
        switch self {
        case .feature: "Verify each acceptance criterion, test evidence and failure path."
        case .bugfix: "Verify root cause, failing-case before/after results and a normal path."
        case .hotfix: "Verify minimal scope, no unreleased changes, targeted checks and rollback."
        case .refactor: "Verify matched/legacy behavior equivalence, error handling and genuine simplification."
        case .performance: "Verify matched baseline/after conditions, sample sizes, failures and trade-offs."
        default: "Independently verify changes and tests."
        }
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
