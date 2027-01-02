@testable import CtrlxCore
import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
import CryptoKit
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

struct AgentWorkflowScenarioTests {
    private let now = Date()
    private let hostID = UUID()

    private func observations(directory: String = "/work") -> [AgentWorkflowObservation] {
        (0..<2).map { index in
            .init(
                pluginID: "codex",
                processID: Int32(index + 42),
                processRuntimeID: "runtime-\(index)",
                workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index)",
                conversationID: UUID().uuidString,
                displayName: "Agent \(index)",
                workingDirectory: directory,
                capabilities: .init(maximumInputBytes: 100_000, mediaTypes: ["image/png"]),
                readiness: .ready
            )
        }
    }

    private func mockGit(_ commit: String, dirty: String = "") -> @Sendable (String, [String], [String: String]?, TimeInterval?) async throws -> ProcessResult {
        { _, arguments, _, _ in
            if arguments.contains("status") {
                return ProcessResult(exitCode: 0, stdout: Data(dirty.utf8), stderr: Data())
            }
            return ProcessResult(exitCode: 0, stdout: Data(commit.utf8), stderr: Data())
        }
    }

    @Test(arguments: AgentWorkflowScenario.allCases)
    func defaultStepsKeepFullReportingAtDeliveryAndEliminateSameRoleSelfEcho(_ scenario: AgentWorkflowScenario) throws {
        let draft = try scenario.definition(hostID: hostID)
        let final = try #require(draft.nodes.last)
        let reportSteps = draft.nodes.filter { $0.input.text.contains(scenario.deliverable) }
        #expect(reportSteps.map(\.id) == [final.id])
        #expect(draft.template == .init(scenarioID: scenario.id, version: AgentWorkflowScenario.currentVersion, taskHint: scenario.taskHint))
        #expect(draft.tags == [scenario.id])
        for node in draft.nodes {
            #expect(node.input.text.split(whereSeparator: \.isWhitespace).count <= 80, "\(scenario.id)/\(node.name)")
            #expect(!node.input.text.localizedCaseInsensitiveContains("skill"), "\(scenario.id)/\(node.name) should not reference external skills")
        }
        // No same-role consecutive edge may echo the Agent's own previous reply back into itself.
        let nodesByID = Dictionary(uniqueKeysWithValues: draft.nodes.map { ($0.id, $0) })
        for edge in draft.edges {
            if
                let source = nodesByID[edge.source], let target = nodesByID[edge.target],
                source.kind == .agent, target.kind == .agent, source.agentInstanceID == target.agentInstanceID {
                #expect(!edge.includesResult, "\(scenario.id): \(source.name) -> \(target.name) should not self-echo")
            }
        }
        if scenario == .codeReview {
            #expect(draft.nodes.count == 1 && !draft.nodes[0].input.text.localizedCaseInsensitiveContains("duplicates"))
            #expect(draft.nodes[0].input.text.contains("Reuse unchanged evidence"))
            #expect(draft.nodes[0].input.text.contains("give repro steps if writes are needed"))
            #expect(draft.nodes[0].input.text.contains("reachable edge/concurrency/state/failure bugs"))
            #expect(draft.nodes[0].input.text.contains("skip hypotheticals"))
        } else {
            #expect(draft.nodes.first?.allowsFinish == true)
            #expect(draft.nodes.first?.completion == .explicit)
        }
        guard scenario.group == .development else { return }
        #expect(draft.nodes.allSatisfy { $0.input.text.contains("Read only") || $0.input.text.contains("Do not commit") })
        let review = try #require(draft.nodes.first { $0.name == "Review" })
        let judge = try #require(draft.nodes.first { $0.name == "Judge findings" })
        let repair = try #require(draft.nodes.first { $0.name == "Repair" })
        #expect(review.input.text.contains("this workflow's changes"))
        #expect(review.input.text.contains("Reuse unchanged evidence"))
        #expect(review.input.text.contains("give repro steps if writes are needed"))
        #expect(review.input.text.contains("Verify context"))
        #expect(review.input.text.contains("reachable edge/concurrency/state/failure bugs"))
        #expect(review.input.text.contains("skip hypotheticals"))
        #expect(review.input.text.contains("(location, trigger, evidence)"))
        #expect(review.input.text.contains("focus on open items/regressions"))
        #expect(review.input.text.contains("never re-block a Rejected item without new evidence"))
        #expect(review.input.text.contains("honor user rulings"))
        #expect(judge.completion == .explicit)
        #expect(judge.input.text.contains("skip heavy runs"))
        #expect(judge.input.text.contains("sibling paths to close together"))
        #expect(judge.input.text.contains("only touched targets/checks; note reusable prior evidence"))
        #expect(judge.input.text.contains("2 consecutive rounds"))
        #expect(judge.input.text.contains("do not complete—summarize both sides and ask the user to rule"))
        #expect(repair.completion == .replyEnded)
        #expect(repair.input.text.contains("close sibling paths in one pass"))
        #expect(repair.input.text.contains("focused checks for touched targets/paths"))
        #expect(repair.input.text.contains("reuse prior evidence for untouched suites, platforms and read-only checks"))
        #expect(repair.input.text.contains("Reject, Needs context or user ruling"))
        if scenario == .feature {
            let defineAcceptance = try #require(draft.nodes.first { $0.name == "Define acceptance" })
            #expect(defineAcceptance.input.text.contains("simplest in-scope design"))
            let designReview = try #require(draft.nodes.first { $0.name == "Review design" })
            #expect(designReview.completion == .explicit)
            #expect(designReview.input.text.contains("question inertia"))
            #expect(designReview.input.text.contains("without expanding scope"))
            #expect(review.initialTask == .omit)
        } else {
            if scenario == .refactor {
                let refactorStep = try #require(draft.nodes.first { $0.name == "Refactor and compare" })
                #expect(refactorStep.input.text.contains("Simplify by subtraction first"))
                #expect(refactorStep.input.text.contains("without sacrificing clarity or error handling"))
            } else if scenario == .performance {
                let perfStep = try #require(draft.nodes.first { $0.name == "Optimize and measure" })
                #expect(perfStep.input.text.contains("order-of-magnitude gains first"))
                #expect(perfStep.input.text.contains("bounded by lower layers"))
            }
            #expect(review.initialTask == .textAndAttachments && review.initialTaskScope == .firstRoundOnly)
            // First-round baseline feeds Review directly alongside the implementation step.
            #expect(draft.edges.contains(.init(source: draft.nodes[0].id, target: review.id, includesResult: true)))
        }
        let withCommit = try scenario.definition(hostID: hostID, commit: true)
        #expect(withCommit.nodes.dropLast().map(\.input.text) == draft.nodes.dropLast().map(\.input.text))
        let commit = try #require(withCommit.nodes.last)
        #expect(commit.input.text.split(whereSeparator: \.isWhitespace).count <= 80, "\(scenario.id)/Commit")
        #expect(
            commit.completion == .explicit
                && commit.input.text.contains("diff changed")
                && commit.input.text.contains("final read-only hygiene/boundary checks without editing files")
                && commit.input.text.contains("if any check fails, do not commit or complete—report the failure and wait")
                && commit.input.text.contains("Otherwise commit reviewed changes locally")
                && commit.input.text.contains(scenario.deliverable)
        )
    }

    @Test
    func developmentReviewGatesCarryDistinctScenarioCriteria() throws {
        let devScenarios = AgentWorkflowScenario.allCases.filter { $0.group == .development }
        let reviewPrompts = try devScenarios.map { scenario -> String in
            let draft = try scenario.definition(hostID: hostID)
            return try #require(draft.nodes.first { $0.name == "Review" }).input.text
        }
        #expect(Set(reviewPrompts).count == devScenarios.count)
    }

    @Test
    func publicationPromptKeepsTheManifestRequiredByTheApprovalGateAndLoopsOnBlockers() throws {
        let defaultRelease = try AgentWorkflowScenario.release.definition(hostID: hostID)
        #expect(defaultRelease.loop == nil)
        let draft = try AgentWorkflowScenario.release.definition(hostID: hostID, publish: true)
        let gate = try #require(draft.nodes.first { $0.requiresArtifacts == true })
        let verifier = try #require(draft.upstream(of: gate.id).first)
        #expect(verifier.completion == .replyEnded)
        #expect(verifier.initialTask == .textAndAttachments && verifier.initialTaskScope == .firstRoundOnly)
        #expect(draft.loop?.entryNodeID == draft.nodes[1].id && draft.loop?.finalNodeID == verifier.id && draft.loop?.exitNodeID == gate.id && draft.loop?.maximumRounds == 10)
        let example = try #require(verifier.input.text.split(separator: "\n").first { $0.hasPrefix("{") })
        let candidate = try JSONDecoder().decode(AgentWorkflowCandidate.self, from: Data(example.utf8))
        #expect(!candidate.artifacts.isEmpty)
        let action = try #require(draft.approvalAction(for: gate.id))
        #expect(action.input.text.contains("Never retry"))

        let remoteRelease = try AgentWorkflowScenario.release.definition(hostID: hostID, publish: true, requiresArtifacts: false)
        let remoteGate = try #require(remoteRelease.nodes.first { $0.kind == .approval })
        #expect(remoteGate.requiresArtifacts == false)
        #expect(remoteRelease.loop?.maximumRounds == 10)
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowScenario.release.definition(hostID: hostID, publish: false, requiresArtifacts: false) }
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowScenario.bugfix.definition(hostID: hostID, requiresArtifacts: false) }
    }

    @Test(arguments: AgentWorkflowScenario.allCases)
    func saveReloadBindAndStart(_ scenario: AgentWorkflowScenario) async throws {
        let expectedRounds: Int? = switch scenario {
        case .feature: 30
        case .bugfix,
             .refactor,
             .performance: 20
        case .hotfix: 10
        case .release,
             .investigation,
             .codeReview: nil
        }
        #expect(AgentWorkflowScenario.currentVersion == 9)
        #expect(scenario.defaultMaximumRounds() == expectedRounds)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AgentWorkflowStore(fileURL: file, hostID: hostID)
        let first = try scenario.definition(hostID: hostID)
        let second = try scenario.definition(hostID: hostID)
        #expect(first.id != second.id && first.agentInstanceIDs.isDisjoint(with: second.agentInstanceIDs))
        #expect(first.agentTargets == nil && first.initialInput == .init())
        #expect(first.agents.count == (scenario.group == .analysis ? 1 : 2))
        #expect(!first.nodes.contains { ["Commit", "Merge", "Publish once"].contains($0.name) })
        #expect(first.nodes.first?.initialTask == .textAndAttachments)
        #expect(first.loop?.maximumRounds == expectedRounds)
        if scenario.group == .analysis {
            #expect(first.nodes.allSatisfy { $0.input.text.contains("Read only") })
        }
        let saved = try await store.saveDefinition(first, expectedRevision: nil)
        let reopened = AgentWorkflowStore(fileURL: file, hostID: hostID)
        let agents = try await reopened.reconcile(observations())
        let roles = Dictionary(uniqueKeysWithValues: zip(saved.agents.map(\.id), agents.map(\.target)))
        let id = UUID()
        let input = AgentWorkflowInput(text: "Task \(scenario.id)")
        let service = AgentWorkflowService(store: reopened, scan: { _ in agents.map(AgentWorkflowObservation.init) }, schedule: { _ in }, now: { now })
        for _ in 0..<2 {
            let run = try await service.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: id, authorizationExpiresAt: now.addingTimeInterval(600), initialInput: input, roleBindings: roles, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            #expect(run.definition.initialInput == input && run.instances.count == roles.count)
            #expect(run.roundLimit == (expectedRounds ?? 1))
        }
        let snapshot = try await reopened.snapshot()
        #expect(snapshot.runs.count == 1 && snapshot.definitions == [saved])
        var execution = try AgentWorkflowExecution(validating: #require(snapshot.runs.first))
        for node in saved.nodes where execution.readyNodeIDs.contains(node.id) {
            try execute(node, in: &execution, exit: saved.loopExit?.source == node.id)
        }
        let firstCall = try #require(execution.run.invocations.first)
        #expect(firstCall.delivery.input.text.contains(input.text))
        #expect(execution.run.status == .completed && execution.run.round == 1)
        #expect(execution.run.invocations.last?.nodeID == saved.nodes.last?.id)
        #expect(!execution.run.invocations.contains { $0.nodeID == saved.loop?.finalNodeID })
    }

    private func execute(_ node: AgentWorkflowNode, in execution: inout AgentWorkflowExecution, result: String = "Verified.", exit: Bool = false, finish: Bool = false) throws {
        let call = try execution.prepareInvocation(nodeID: node.id, now: now)
        let agent = try #require(call.instance)
        let turn = call.id.uuidString
        try execution.beginWriting(invocationID: call.id, instance: agent, now: now)
        try execution.didWrite(invocationID: call.id)
        try execution.accept(invocationID: call.id, instance: agent, nativeTurnID: turn, transcriptPath: "/mock/session.jsonl")
        if node.completion == .explicit {
            try execution.requestStepCompletion(invocationID: call.id, instance: agent, turnID: turn, now: now)
        }
        if exit {
            try execution.requestFinish(invocationID: call.id, instance: agent, reason: "Verified", now: now, exitsLoop: true)
        } else if finish {
            try execution.requestFinish(invocationID: call.id, instance: agent, reason: "Resolved without code edits", now: now, exitsLoop: false)
        }
        try execution.succeed(.init(invocationID: call.id, nativeTurnID: turn, text: result, completedAt: now), instance: agent, now: now)
    }

    private func bound(_ scenario: AgentWorkflowScenario, commit: Bool = false, publish: Bool = false, requiresArtifacts: Bool = true, directory: String = "/work") throws -> AgentWorkflowExecution {
        let agents = observations(directory: directory).map { $0.instance(hostID: hostID, id: UUID()) }
        var draft = try scenario.definition(hostID: hostID, commit: commit, publish: publish, requiresArtifacts: requiresArtifacts)
        for (role, agent) in zip(draft.agents, agents) {
            draft.bind(agent.target, to: role.id)
        }
        draft.initialInput = .init(text: "New task", attachmentIDs: [UUID()])
        return try .init(definition: draft, instances: agents, now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
    }

    @Test(arguments: [false, true])
    func onlyReviewRepeatsReceivesBaselineAndAttachmentsOnceAndCommitIsOptional(_ commit: Bool) throws {
        var execution = try bound(.bugfix, commit: commit)
        let nodes = execution.run.definition.nodes
        try execute(nodes[0], in: &execution, result: "Baseline repro evidence")
        let fixCall = try execution.prepareInvocation(nodeID: nodes[1].id, now: now)
        #expect(!fixCall.delivery.input.text.contains("Baseline repro evidence"))
        let dev = try #require(fixCall.instance)
        try execution.beginWriting(invocationID: fixCall.id, instance: dev, now: now)
        try execution.didWrite(invocationID: fixCall.id)
        try execution.accept(invocationID: fixCall.id, instance: dev, nativeTurnID: fixCall.id.uuidString, transcriptPath: "/mock/session.jsonl")
        try execution.succeed(.init(invocationID: fixCall.id, nativeTurnID: fixCall.id.uuidString, text: "Fix and retest result", completedAt: now), instance: dev, now: now)

        let reviewRound1 = try execution.prepareInvocation(nodeID: nodes[2].id, now: now)
        #expect(reviewRound1.delivery.input.text.contains("Baseline repro evidence"))
        #expect(reviewRound1.delivery.input.text.contains("Fix and retest result"))
        #expect(reviewRound1.delivery.input.text.contains("Initial task:"))
        #expect(reviewRound1.delivery.input.attachmentIDs == execution.run.definition.initialInput.attachmentIDs)
        let reviewer = try #require(reviewRound1.instance)
        try execution.beginWriting(invocationID: reviewRound1.id, instance: reviewer, now: now)
        try execution.didWrite(invocationID: reviewRound1.id)
        try execution.accept(invocationID: reviewRound1.id, instance: reviewer, nativeTurnID: reviewRound1.id.uuidString, transcriptPath: "/mock/session.jsonl")
        try execution.succeed(.init(invocationID: reviewRound1.id, nativeTurnID: reviewRound1.id.uuidString, text: "P1 finding", completedAt: now), instance: reviewer, now: now)

        try execute(nodes[3], in: &execution, result: "Accepted P1")
        let repairCall = try execution.prepareInvocation(nodeID: nodes[4].id, now: now)
        #expect(!repairCall.delivery.input.text.contains("Accepted P1"))
        try execution.beginWriting(invocationID: repairCall.id, instance: dev, now: now)
        try execution.didWrite(invocationID: repairCall.id)
        try execution.accept(invocationID: repairCall.id, instance: dev, nativeTurnID: repairCall.id.uuidString, transcriptPath: "/mock/session.jsonl")
        try execution.succeed(.init(invocationID: repairCall.id, nativeTurnID: repairCall.id.uuidString, text: "Repaired P1", completedAt: now), instance: dev, now: now)

        #expect(execution.run.round == 2 && execution.readyNodeIDs == [nodes[2].id])
        let reviewRound2 = try execution.prepareInvocation(nodeID: nodes[2].id, now: now)
        #expect(!reviewRound2.delivery.input.text.contains("Initial task:"))
        #expect(reviewRound2.delivery.input.attachmentIDs.isEmpty)
        #expect(reviewRound2.delivery.input.text.contains("Repaired P1"))
        try execution.beginWriting(invocationID: reviewRound2.id, instance: reviewer, now: now)
        try execution.didWrite(invocationID: reviewRound2.id)
        try execution.accept(invocationID: reviewRound2.id, instance: reviewer, nativeTurnID: reviewRound2.id.uuidString, transcriptPath: "/mock/session.jsonl")
        try execution.requestFinish(invocationID: reviewRound2.id, instance: reviewer, reason: "Verified", now: now, exitsLoop: true)
        try execution.succeed(.init(invocationID: reviewRound2.id, nativeTurnID: reviewRound2.id.uuidString, text: "Approved", completedAt: now), instance: reviewer, now: now)

        #expect(execution.readyNodeIDs == [nodes[5].id] && nodes[5].name == (commit ? "Commit" : "Delivery"))
        try execute(nodes[5], in: &execution)
        #expect(execution.run.status == .completed)
    }

    @Test
    func hotfixFirstStepCanFinishEarlyWithRollbackDecision() throws {
        var execution = try bound(.hotfix)
        let first = execution.run.definition.nodes[0]
        try execute(first, in: &execution, result: "Rollback chosen over patch.", finish: true)
        #expect(execution.run.status == .completed && execution.run.invocations.count == 1)
    }

    @Test
    func roundLimitPausesAfterTenHotfixReviews() throws {
        var execution = try bound(.hotfix)
        let nodes = execution.run.definition.nodes
        #expect(execution.run.roundLimit == 10)
        // Round 1 runs the first-round prep + patch + review/judge/repair loop body; round 2 continues running.
        for node in nodes.prefix(5) + nodes[2...4] {
            try execute(node, in: &execution)
        }
        #expect(execution.run.round == 3 && execution.run.status == .running)
        // Complete rounds 3 through 10 -> pauses after round 10 while prep step still ran only once.
        for _ in 3...10 {
            for node in nodes[2...4] {
                try execute(node, in: &execution)
            }
        }
        #expect(execution.run.round == 10 && execution.run.status == .paused)
        #expect(execution.run.invocations.filter { $0.nodeID == nodes[0].id }.count == 1)
    }

    @Test(
        "Legacy v4 definitions preserve their saved round limits (5, 3, 2) across reload, edit, save, and start",
        arguments: [
            (AgentWorkflowScenario.feature, false, 5),
            (AgentWorkflowScenario.release, true, 3),
            (AgentWorkflowScenario.hotfix, false, 2),
        ]
    )
    func legacyV4SavedDefinitionsKeepOriginalRoundLimitsAcrossReloadEditAndStart(
        scenario: AgentWorkflowScenario,
        publish: Bool,
        legacyRounds: Int
    ) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ledger.json")
        let store = AgentWorkflowStore(fileURL: file, hostID: hostID)

        // Build a fixed v4 snapshot carrying the historical round limit (5, 3, or 2).
        var legacy = try scenario.definition(hostID: hostID, publish: publish)
        legacy.template = .init(scenarioID: scenario.id, version: 4, taskHint: scenario.taskHint)
        legacy.loop?.maximumRounds = legacyRounds
        let encoded = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: encoded)
        #expect(decoded.template?.version == 4 && decoded.loop?.maximumRounds == legacyRounds)

        let saved = try await store.saveDefinition(decoded, expectedRevision: nil)
        #expect(saved.template?.version == 4 && saved.loop?.maximumRounds == legacyRounds)

        // Reload from disk in a fresh store, edit unrelated fields, and re-save -> limit remains unchanged.
        let reopened = AgentWorkflowStore(fileURL: file, hostID: hostID)
        var reloaded = try #require(await reopened.snapshot().definitions.first { $0.id == saved.id })
        #expect(reloaded.template?.version == 4 && reloaded.loop?.maximumRounds == legacyRounds)
        reloaded.name = "Legacy \(scenario.title) Edited"
        let resaved = try await reopened.saveDefinition(reloaded, expectedRevision: reloaded.revision)
        #expect(resaved.template?.version == 4 && resaved.loop?.maximumRounds == legacyRounds)

        // Starting the reloaded legacy definition preserves its historical roundLimit instead of overwriting with v5 defaults.
        let agents = try await reopened.reconcile(observations())
        let roles = Dictionary(uniqueKeysWithValues: zip(resaved.agents.map(\.id), agents.map(\.target)))
        let service = AgentWorkflowService(store: reopened, scan: { _ in agents.map(AgentWorkflowObservation.init) }, schedule: { _ in }, now: { now })
        let run = try await service.start(
            definitionID: resaved.id,
            expectedRevision: resaved.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(600),
            initialInput: .init(text: "Run legacy \(scenario.id)"),
            roleBindings: roles,
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(run.roundLimit == legacyRounds)
        #expect(run.definition.loop?.maximumRounds == legacyRounds)
        #expect(run.definition.template?.version == 4)
    }

    @Test
    @MainActor
    func operatorCLIRemovesTemplateCommandsAndServesBuiltInPresetsViaListAndShow() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let service = AgentWorkflowService(store: store, scan: { _ in [] }, schedule: { _ in }, now: { now })
        let authorizer = CLICallerAuthorizer(
            isOperatorCLIEnabled: { true },
            managedAgents: { ManagedAgentProcessSnapshot(agents: []) },
            confirmOperator: { _, _, _ in .approved }
        )

        let operatorPeer = try #require(PluginIngressPeer.capture(peerPID: 999, userID: 501) { _ in
            .init(processID: 999, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0)
        })
        func call(_ method: String, _ params: [String: JSONValue] = [:]) async -> JSONRPCResponse {
            await WorkflowOperatorCLIService.handle(
                JSONRPCRequest(id: UUID().uuidString, method: method, params: params),
                peer: operatorPeer,
                authorizer: authorizer,
                hostLabel: nil,
                resolveHostID: { hostID },
                perform: { command, name in try await service.handle(command, operatorName: name) }
            )
        }

        #expect(!WorkflowOperatorCLIService.methods.contains("workflow.templates"))
        #expect(!WorkflowOperatorCLIService.methods.contains("workflow.template"))
        let removedList = await call("workflow.templates")
        #expect(!removedList.ok)
        let removedOne = await call("workflow.template", ["scenario": .string("feature")])
        #expect(!removedOne.ok)

        let expectedListRounds: [String: Int?] = [
            "feature": 30,
            "bugfix": 20,
            "refactor": 20,
            "performance": 20,
            "hotfix": 10,
            "release": nil,
            "investigation": nil,
            "code-review": nil,
        ]

        let list = await call("workflow.list")
        #expect(list.ok)
        let definitions = try #require(list.result?["definitions"]?.objectValue?["items"]?.arrayValue)
        #expect(definitions.count == 8)
        for item in definitions {
            let entry = try #require(item.objectValue)
            #expect(entry["isBuiltIn"] == .bool(true))
            #expect(entry["revision"] == .int(AgentWorkflowScenario.currentVersion))
        }

        for scenario in AgentWorkflowScenario.allCases {
            let presetID = scenario.presetID
            let response = await call("workflow.show", ["id": .string(presetID.uuidString)])
            #expect(response.ok)
            let rawDef = try #require(response.result?["definition"])
            let draft = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONEncoder().encode(rawDef))
            let expected = try #require(expectedListRounds[scenario.id])
            #expect(draft.id == presetID && draft.isBuiltIn == true && draft.template?.version == AgentWorkflowScenario.currentVersion)
            #expect(draft.loop?.maximumRounds == expected)
        }
    }

    @Test
    func explicitStepStoppingWithoutCompletionEmitsAndClearsAttentionNotificationAndSupportsReminder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, notificationHostName: "Mac")
        let obs = observations(directory: dir.path)
        let agents = try await store.reconcile(obs)
        var draft = try AgentWorkflowScenario.bugfix.definition(hostID: hostID)
        for (role, agent) in zip(draft.agents, agents) {
            draft.bind(agent.target, to: role.id)
        }
        let saved = try await store.saveDefinition(draft, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(600), initialInput: .init(text: "Fix bug"), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let dev = try #require(run.instances.first)
        let started = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: saved.nodes[0].id, now: now)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: "/mock/t.jsonl")
        }
        let callID = try #require(started.invocations.last?.id)
        let beforeStop = try await store.snapshot()
        #expect(beforeStop.notifications?[run.id] == nil)
        let call = try #require(beforeStop.runs.first?.invocations.first { $0.id == callID })
        let stopEvent = PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: "/mock/t.jsonl", text: "Need repro steps from user.")
        _ = try await store.recordCompletionEvidence(.init(runID: run.id, invocation: call, instance: dev, candidate: stopEvent))
        let afterStop = try await store.snapshot()
        let pausedRun = try #require(afterStop.runs.first)
        #expect(pausedRun.status == .running && pausedRun.hasAwaitingStepCompletion)
        let notice = try #require(afterStop.notifications?[run.id])
        #expect(notice.awaitingStepReply == true && notice.title == "Waiting for reply · Bugfix")
        #expect(notice.body.contains("Need repro steps"))
        #expect(notice.agentID == dev.agentID && notice.paneID == dev.paneID && notice.eventType == "agent.question")
        #expect(afterStop.attentionRunIDs.contains(run.id))
        #expect(!afterStop.runLevelAttentionRunIDs.contains(run.id))
        let presentations = AgentWorkflowPaneStatus.presentations(
            runs: afterStop.runs, hostID: hostID, attentionRunIDs: afterStop.runLevelAttentionRunIDs
        )
        let status = try #require(presentations[dev.workspacePane])
        #expect(status.awaitingStepCompletion == true && status.needsAttention && status.title == "Waiting for reply")
        let reviewer = try #require(run.instances.last)
        let siblingStatus = try #require(presentations[reviewer.workspacePane])
        #expect(siblingStatus.awaitingStepCompletion == nil && !siblingStatus.needsAttention && siblingStatus.title == "Running")
        let report = OrbieWorkflowReport(run: pausedRun)
        #expect(report.attention && report.text.contains("[Reproduce] stopped and is waiting"))

        // Round 5 #1: Reminder and progress check-in MUST enforce directory consistency across
        // both stale in-flight background scans (peer drift) AND final terminal `inspect` (recipient drift).
        let liveObsBox = LockIsolated(obs)
        let suspendNextScanBox = LockIsolated(false)
        let scanSuspendedBox = LockIsolated(false)
        let scanContBox = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        let submitWritesBox = LockIsolated(0)
        let inspectRecipientDirOverrideBox = LockIsolated<String?>(nil)
        let gate = AgentWorkflowInputGate()
        let tempTransportDir = dir.appendingPathComponent("transport-tmp")
        try FileManager.default.createDirectory(at: tempTransportDir, withIntermediateDirectories: true)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: tempTransportDir,
                inspect: { binding in
                    let currentObs = liveObsBox.value
                    var updated = binding
                    if let matched = currentObs.first(where: { $0.workspacePane.isSamePane(as: binding.workspacePane) }) {
                        updated.workingDirectory = matched.workingDirectory
                        updated.readiness = matched.readiness
                    }
                    if let override = inspectRecipientDirOverrideBox.value, updated.agentID == dev.agentID {
                        updated.workingDirectory = override
                    }
                    return updated
                },
                submit: { _, _, _, authorize, _ in
                    try authorize {
                        submitWritesBox.withValue { $0 += 1 }
                    }
                },
                onFailure: { Issue.record("\($0)") }
            )
        }
        let runtimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in
            let current = liveObsBox.value
            let shouldSuspend = suspendNextScanBox.withValue { flag -> Bool in
                if flag {
                    flag = false
                    return true
                }
                return false
            }
            if shouldSuspend {
                await withCheckedContinuation { cont in
                    scanContBox.setValue(cont)
                    scanSuspendedBox.setValue(true)
                }
            }
            return current
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { confirmed in
                await runtimeCatalog.seedConfirmedConversations(confirmed)
                return try await runtimeCatalog.snapshotEntries(refresh: true, forceFresh: true).map { entry in
                    var observation = AgentWorkflowObservation(entry.instance)
                    observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                    return observation
                }
            },
            schedule: { _ in },
            resumeStep: { invocation, instance in
                try await transport.resumeStep(invocation, instance: instance)
            },
            performCheckIn: { invocation, instance, request in
                try await transport.checkInStep(invocation, instance: instance, request: request)
            },
            now: { now }
        )

        // Subcase A: Background scan captures old aligned dir and suspends -> peer (`reviewer`) drifts ->
        // `remindStep` forces a fresh scan, pauses the Run, and executes 0 writes!
        let freshWaitState = LockIsolated<(signaled: Bool, cont: CheckedContinuation<Bool, Never>?)>((false, nil))
        await service.setOnWaitingForStaleRefresh {
            let contToResume = freshWaitState.withValue { state -> CheckedContinuation<Bool, Never>? in
                state.signaled = true
                let cont = state.cont
                state.cont = nil
                return cont
            }
            contToResume?.resume(returning: true)
        }
        suspendNextScanBox.setValue(true)
        let staleBgScan = Task { try await service.refreshInstancesCatalog() }
        for _ in 0..<100 where !scanSuspendedBox.value {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(scanSuspendedBox.value)
        liveObsBox.withValue { $0[1].workingDirectory = dir.path + "/drifted-peer" }
        let blockedRemindTask = Task {
            try await service.remindStep(runID: run.id, invocationID: callID, expectedRevision: pausedRun.revision)
        }
        let freshWaitTimeout = Task {
            try? await Task.sleep(for: .seconds(5))
            let contToResume = freshWaitState.withValue { state -> CheckedContinuation<Bool, Never>? in
                let cont = state.cont
                state.cont = nil
                return cont
            }
            contToResume?.resume(returning: false)
        }
        let didWaitForStaleScan = await withCheckedContinuation { cont in
            let resumeNow = freshWaitState.withValue { state -> Bool in
                if state.signaled {
                    return true
                }
                state.cont = cont
                return false
            }
            if resumeNow {
                cont.resume(returning: true)
            }
        }
        freshWaitTimeout.cancel()
        scanContBox.value?.resume()
        scanContBox.setValue(nil)
        _ = try await staleBgScan.value
        await service.setOnWaitingForStaleRefresh(nil)
        #expect(didWaitForStaleScan, "Expected remindStep to wait on the in-flight stale scan before re-scanning")
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await blockedRemindTask.value
        }
        #expect(submitWritesBox.value == 0)
        let pausedAfterPeerDrift = try #require(try await store.snapshot().runs.first { $0.id == run.id })
        #expect(pausedAfterPeerDrift.status == .paused)
        #expect(pausedAfterPeerDrift.issue?.contains("working directories") == true)

        // Restore peer alignment and resume run cleanly.
        liveObsBox.withValue { $0[1].workingDirectory = dir.path }
        let resumedRun = try await service.resume(runID: run.id, expectedRevision: pausedAfterPeerDrift.revision)
        // Note: `resume` sends continuation once directories are aligned; reset turn to test final `inspect` recipient drift.
        #expect(submitWritesBox.value == 1)

        // Observe a fresh stopped turn so we can test final `inspect` recipient directory drift on `remindStep`.
        _ = try await store.update(runID: run.id) { execution in
            try execution.observeStepTurn(
                invocationID: callID, instance: dev,
                turn: .init(id: "turn-1b", transcriptPath: "/mock/t.jsonl", prompt: "Follow-up")
            )
        }
        let call1b = try #require(try await store.snapshot().runs.first?.invocations.first { $0.id == callID })
        _ = try await store.recordCompletionEvidence(.init(
            runID: run.id, invocation: call1b, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1b", transcriptPath: "/mock/t.jsonl", text: "Waiting again.")
        ))
        let awaiting1b = try #require(try await store.snapshot().runs.first { $0.id == run.id })
        #expect(resumedRun.status == .running && awaiting1b.hasAwaitingStepCompletion)

        // Subcase B: Final `inspect` inside `AgentWorkflowTerminalTransport.resumeStep` reports recipient `dev`
        // switched directories right before write -> MUST fail in `beginContinuation` with 0 writes!
        inspectRecipientDirOverrideBox.setValue(dir.path + "/recipient-drifted-at-inspect")
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.remindStep(runID: run.id, invocationID: callID, expectedRevision: awaiting1b.revision)
        }
        #expect(submitWritesBox.value == 1)

        // Preserved path: once recipient's final `inspect` directory matches again, `remindStep` writes cleanly!
        inspectRecipientDirOverrideBox.setValue(nil)
        _ = try await service.remindStep(runID: run.id, invocationID: callID, expectedRevision: awaiting1b.revision)
        #expect(submitWritesBox.value == 2)

        // A follow-up turn (user reply or reminder) immediately clears the waiting notification,
        // and we also verify sibling `checkInStep` blocks final `inspect` recipient directory drift with 0 writes.
        _ = try await store.update(runID: run.id) { execution in
            try execution.observeStepTurn(
                invocationID: callID, instance: dev,
                turn: .init(id: "turn-2", transcriptPath: "/mock/t.jsonl", prompt: "Repro steps provided")
            )
        }
        #expect(try await store.snapshot().notifications?[run.id] == nil)
        let activeTurn2Run = try #require(try await store.snapshot().runs.first { $0.id == run.id })
        inspectRecipientDirOverrideBox.setValue(dir.path + "/recipient-drifted-at-checkin")
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.checkInStep(runID: run.id, invocationID: callID, expectedRevision: activeTurn2Run.revision)
        }
        #expect(submitWritesBox.value == 2)
        inspectRecipientDirOverrideBox.setValue(nil)

        _ = try await store.update(runID: run.id) { execution in
            try execution.requestStepCompletion(invocationID: callID, instance: dev, turnID: "turn-2", now: now)
        }
        #expect(try await store.snapshot().runs.first?.invocations.first?.stepTurn?.completionRequested == true)
    }

    @Test("R2: Closing the awaiting pane restores a workflow entry on the remaining sibling until recovered")
    func closedAwaitingPaneRestoresRunLevelAttentionOnRemainingSibling() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, notificationHostName: "Mac")
        let obs = observations(directory: dir.path)
        let agents = try await store.reconcile(obs)
        var draft = try AgentWorkflowScenario.bugfix.definition(hostID: hostID)
        for (role, agent) in zip(draft.agents, agents) {
            draft.bind(agent.target, to: role.id)
        }
        let saved = try await store.saveDefinition(draft, expectedRevision: nil)
        let run = try await store.start(
            definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(),
            now: now, authorizationExpiresAt: now.addingTimeInterval(600), initialInput: .init(text: "Fix bug"),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let dev = try #require(run.instances.first)
        let reviewer = try #require(run.instances.last)
        let started = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: saved.nodes[0].id, now: now)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: "/mock/t.jsonl")
        }
        let call = try #require(started.invocations.last)
        _ = try await store.recordCompletionEvidence(.init(
            runID: run.id, invocation: call, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: "/mock/t.jsonl", text: "Need repro steps.")
        ))

        let afterStop = try await store.snapshot()
        #expect(!afterStop.runLevelAttentionRunIDs.contains(run.id))
        #expect(afterStop.runLevelAttentionRunIDs(livePaneIDs: [reviewer.workspacePane.paneID]).contains(run.id))
        #expect(!afterStop.runLevelAttentionRunIDs(livePaneIDs: [dev.workspacePane.paneID, reviewer.workspacePane.paneID]).contains(run.id))

        // Closing the waiting Developer pane marks it unavailable while the run stays running.
        _ = try await store.reconcile([obs[1]])
        let afterClose = try await store.snapshot()
        #expect(afterClose.runs.first?.status == .running)
        #expect(afterClose.runLevelAttentionRunIDs.contains(run.id))
        let closedPresentations = AgentWorkflowPaneStatus.presentations(
            runs: afterClose.runs, hostID: hostID, attentionRunIDs: afterClose.runLevelAttentionRunIDs
        )
        let remainingStatus = try #require(closedPresentations[reviewer.workspacePane])
        #expect(remainingStatus.awaitingStepCompletion == nil && remainingStatus.needsAttention)
        var remainingPane = PaneState(
            paneId: reviewer.paneID, sessionName: "ctrlx", windowIndex: 1, windowName: "review",
            agentSession: .init(paneId: reviewer.paneID, state: .idle), workspaceIdentity: reviewer.workspacePane
        )
        remainingPane.workflow = remainingStatus
        #expect(remainingPane.showsWorkflowAttention && !remainingPane.isAwaitingWorkflowStepReply)
        let closedItems = PendingAttentionItem.items(pairID: "local", hostName: "This Mac", panes: [remainingPane]) { _ in reviewer.agentID }
        #expect(closedItems.count == 1 && closedItems.first?.status == .workflow && closedItems.first?.workflow?.runID == run.id)
        #expect(WorkflowEntrySummary(statuses: [remainingStatus]).attentionCount == 1)

        // Restoring the Developer pane switches back to a single direct reply entry and quiets the idle Reviewer.
        _ = try await store.reconcile(obs)
        let afterRestore = try await store.snapshot()
        #expect(!afterRestore.runLevelAttentionRunIDs.contains(run.id))
        let restoredPresentations = AgentWorkflowPaneStatus.presentations(
            runs: afterRestore.runs, hostID: hostID, attentionRunIDs: afterRestore.runLevelAttentionRunIDs
        )
        let restoredDevStatus = try #require(restoredPresentations[dev.workspacePane])
        let restoredReviewStatus = try #require(restoredPresentations[reviewer.workspacePane])
        #expect(restoredDevStatus.awaitingStepCompletion == true && restoredDevStatus.needsAttention)
        #expect(restoredReviewStatus.awaitingStepCompletion == nil && !restoredReviewStatus.needsAttention)
        var restoredDevPane = PaneState(
            paneId: dev.paneID, sessionName: "ctrlx", windowIndex: 0, windowName: "dev",
            agentSession: .init(paneId: dev.paneID, state: .idle), workspaceIdentity: dev.workspacePane
        )
        restoredDevPane.workflow = restoredDevStatus
        remainingPane.workflow = restoredReviewStatus
        let restoredItems = PendingAttentionItem.items(pairID: "local", hostName: "This Mac", panes: [restoredDevPane, remainingPane]) { pane in
            pane.paneId == dev.paneID ? dev.agentID : reviewer.agentID
        }
        #expect(restoredItems.count == 1 && restoredItems.first?.status == .reply && restoredItems.first?.workflow == nil && restoredItems.first?.agentID == dev.agentID)
    }

    @Test
    func judgeFindingsEscalatesTwoRoundDisputeToUserAndResumesAfterRuling() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, notificationHostName: "Mac")
        let obs = observations(directory: dir.path)
        let agents = try await store.reconcile(obs)
        var draft = try AgentWorkflowScenario.bugfix.definition(hostID: hostID)
        for (role, agent) in zip(draft.agents, agents) {
            draft.bind(agent.target, to: role.id)
        }
        let saved = try await store.saveDefinition(draft, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(600), initialInput: .init(text: "Fix crash"), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let nodes = saved.nodes
        let dev = try #require(run.instances.first)

        // Advance to Round 2 Judge findings; Developer escalates a 2-round Reject dispute by stopping without complete-step.
        let atJudgeR2 = try await store.update(runID: run.id) { execution in
            try execute(nodes[0], in: &execution, result: "Reproduced")
            try execute(nodes[1], in: &execution, result: "Fixed")
            try execute(nodes[2], in: &execution, result: "P2-01: edge case")
            try execute(nodes[3], in: &execution, result: "P2-01: Reject (unreachable)")
            try execute(nodes[4], in: &execution, result: "No edits. P2-01 Rejected (unreachable).")
            try execute(nodes[2], in: &execution, result: "P2-01 still open with new trace")
            let call = try execution.prepareInvocation(nodeID: nodes[3].id, now: now)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "judge-r2-1", transcriptPath: "/mock/j.jsonl")
        }
        let judgeCall = try #require(atJudgeR2.invocations.last)
        #expect(judgeCall.round == 2 && judgeCall.nodeID == nodes[3].id)

        // Stopping without complete-step raises Waiting for reply notification and holds handoff to Repair.
        let disputePrompt = "Dispute on P2-01 (2 consecutive rounds): Reviewer cites trace X; Developer argues unreachable. Please rule Accept or Reject."
        _ = try await store.recordCompletionEvidence(.init(
            runID: run.id, invocation: judgeCall, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "judge-r2-1", transcriptPath: "/mock/j.jsonl", text: disputePrompt)
        ))
        let waiting = try await store.snapshot()
        let waitingRun = try #require(waiting.runs.first)
        #expect(waitingRun.status == .running && waitingRun.hasAwaitingStepCompletion)
        let notice = try #require(waiting.notifications?[run.id])
        #expect(notice.awaitingStepReply == true && notice.nodeName == "Judge findings" && notice.body.contains("Dispute on P2-01"))
        #expect(try AgentWorkflowExecution(validating: waitingRun).readyNodeIDs.isEmpty)

        // User replies with binding ruling -> notification clears -> Developer completes step -> Repair becomes ready.
        _ = try await store.update(runID: run.id) { execution in
            try execution.observeStepTurn(
                invocationID: judgeCall.id, instance: dev,
                turn: .init(id: "judge-r2-2", transcriptPath: "/mock/j.jsonl", prompt: "User ruling: Reject P2-01, out of scope.")
            )
        }
        #expect(try await store.snapshot().notifications?[run.id] == nil)
        let handedOff = try await store.update(runID: run.id) { execution in
            try execution.requestStepCompletion(invocationID: judgeCall.id, instance: dev, turnID: "judge-r2-2", now: now)
            try execution.succeed(
                .init(invocationID: judgeCall.id, nativeTurnID: "judge-r2-2", text: "User ruling recorded: Reject P2-01.", completedAt: now),
                instance: dev, now: now
            )
        }
        #expect(try AgentWorkflowExecution(validating: handedOff).readyNodeIDs == [nodes[4].id])
    }

    @Test
    func releaseVerificationLoopsBackOnBlockersAndValidatesManifestBeforeApproval() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("pkg.zip")
        let bytes = Data("release-payload".utf8)
        try bytes.write(to: file)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let commit = String(repeating: "a", count: 40)
        let fencedManifest = """
        ```json
        {"target":"prod","commit":"\(commit)","artifacts":[{"path":"pkg.zip","sha256":"\(hash)"}],"evidence":"ok","risk":"low","rollback":"revert"}
        ```
        """
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let obs = observations(directory: dir.path)
        let agents = try await store.reconcile(obs)
        var draft = try AgentWorkflowScenario.release.definition(hostID: hostID, publish: true)
        for (role, agent) in zip(draft.agents, agents) {
            draft.bind(agent.target, to: role.id)
        }
        let saved = try await store.saveDefinition(draft, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(600), initialInput: .init(text: "Ship v1"), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let nodes = saved.nodes
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            now: { now }, onFailure: { Issue.record("\($0)") }
        )
        // Round 1: Confirm scope + Prepare candidate -> Verify candidate reports blockers (no exit-loop) -> loops to Round 2.
        let run1 = try await store.update(runID: run.id) { execution in
            try execute(nodes[0], in: &execution, result: "Scope confirmed")
            try execute(nodes[1], in: &execution, result: "Candidate built")
            let call = try execution.prepareInvocation(nodeID: nodes[2].id, now: now)
            #expect(call.delivery.input.text.contains("Publisher working directory (for relative artifact paths and Git HEAD): \(dir.path)"))
            let verifier = try #require(call.instance)
            try execution.beginWriting(invocationID: call.id, instance: verifier, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: verifier, nativeTurnID: "v1", transcriptPath: "/mock/v.jsonl")
        }
        let verifyCall1 = try #require(run1.invocations.last)
        let verifier1 = try #require(verifyCall1.instance)
        try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit)
        } operation: {
            try await runner.succeeded(
                runID: run.id,
                result: .init(invocationID: verifyCall1.id, nativeTurnID: "v1", text: "Blocked: missing notarization", completedAt: now),
                instance: verifier1
            )
        }
        let round2Run = try #require(await store.snapshot().runs.first)
        #expect(round2Run.round == 2 && round2Run.status == .running)

        // Round 2: Prepare candidate fixes -> Verify candidate calls exit-loop with malformed JSON -> fails BEFORE approval, retryable!
        let run2 = try await store.update(runID: run.id) { execution in
            try execute(nodes[1], in: &execution, result: "Notarized candidate")
            let call = try execution.prepareInvocation(nodeID: nodes[2].id, now: now)
            let verifier = try #require(call.instance)
            try execution.beginWriting(invocationID: call.id, instance: verifier, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: verifier, nativeTurnID: "v2", transcriptPath: "/mock/v.jsonl")
            try execution.requestFinish(invocationID: call.id, instance: verifier, reason: "Verified", now: now, exitsLoop: true)
        }
        let verifyCall2 = try #require(run2.invocations.last)
        let verifier2 = try #require(verifyCall2.instance)
        try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit)
        } operation: {
            try await runner.succeeded(
                runID: run.id,
                result: .init(invocationID: verifyCall2.id, nativeTurnID: "v2", text: "Not valid json at all", completedAt: now),
                instance: verifier2
            )
        }
        let failedVerify = try #require(await store.snapshot().runs.first)
        #expect(failedVerify.status == .paused && failedVerify.pendingApproval == nil && failedVerify.invocations.last?.status == .failed)

        // Resume clears loopExitRequest and retries Verify candidate -> fenced JSON with dirty tracked tree also fails cleanly!
        let run3 = try await store.update(runID: run.id) { execution in
            try execution.resume(instances: execution.run.instances, now: now)
            let call = try execution.prepareInvocation(nodeID: nodes[2].id, now: now)
            let verifier = try #require(call.instance)
            try execution.beginWriting(invocationID: call.id, instance: verifier, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: verifier, nativeTurnID: "v3", transcriptPath: "/mock/v.jsonl")
            try execution.requestFinish(invocationID: call.id, instance: verifier, reason: "Verified", now: now, exitsLoop: true)
        }
        let verifyCall3 = try #require(run3.invocations.last)
        let verifier3 = try #require(verifyCall3.instance)
        try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit, dirty: " M scripts/release.sh\n")
        } operation: {
            try await runner.succeeded(
                runID: run.id,
                result: .init(invocationID: verifyCall3.id, nativeTurnID: "v3", text: fencedManifest, completedAt: now),
                instance: verifier3
            )
        }
        let dirtyFailed = try #require(await store.snapshot().runs.first)
        #expect(dirtyFailed.status == .paused && dirtyFailed.issue?.contains("uncommitted tracked changes") == true)

        // Clean working tree + fenced JSON succeeds and pauses at Approve publication!
        let run4 = try await store.update(runID: run.id) { execution in
            try execution.resume(instances: execution.run.instances, now: now)
            let call = try execution.prepareInvocation(nodeID: nodes[2].id, now: now)
            let verifier = try #require(call.instance)
            try execution.beginWriting(invocationID: call.id, instance: verifier, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: verifier, nativeTurnID: "v4", transcriptPath: "/mock/v.jsonl")
            try execution.requestFinish(invocationID: call.id, instance: verifier, reason: "Verified", now: now, exitsLoop: true)
        }
        let verifyCall4 = try #require(run4.invocations.last)
        let verifier4 = try #require(verifyCall4.instance)
        try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit)
        } operation: {
            try await runner.succeeded(
                runID: run.id,
                result: .init(invocationID: verifyCall4.id, nativeTurnID: "v4", text: fencedManifest, completedAt: now),
                instance: verifier4
            )
        }
        for _ in 0..<200 {
            if try await store.snapshot().runs.first?.pendingApproval != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        await runner.shutdown()
        let awaitingApproval = try #require(await store.snapshot().runs.first)
        #expect(awaitingApproval.pendingApproval != nil && awaitingApproval.hasExitedLoop)
        #expect(awaitingApproval.pendingApproval?.approval?.artifactsVerified == true)
    }

    @Test
    func releaseWithoutLocalArtifactsAllowsProseAndDoesNotMarkUncheckedJsonAsVerified() throws {
        var execution = try bound(.release, publish: true, requiresArtifacts: false)
        let nodes = execution.run.definition.nodes
        try execute(nodes[0], in: &execution, result: "Scope ok")
        try execute(nodes[1], in: &execution, result: "Image pushed to staging registry")
        let uncheckedManifest = """
        {"target":"prod","commit":"\(String(repeating: "a", count: 40))","artifacts":[{"path":"missing.zip","sha256":"\(String(repeating: "b", count: 64))"}],"evidence":"ok","risk":"low","rollback":"revert"}
        """
        try execute(nodes[2], in: &execution, result: uncheckedManifest, exit: true)
        let gate = try execution.prepareInvocation(nodeID: nodes[3].id, now: now)
        #expect(gate.approval?.artifactsVerified == nil)
        let sections = try #require(AgentWorkflowCandidate.extractProposal(from: gate.delivery.input.text))
        #expect(sections.action.contains("Publish once"))
        #expect(sections.candidate.artifacts.map(\.path) == ["missing.zip"])
        let publisher = try #require(gate.approval?.target)
        try execution.decideApproval(id: gate.id, approve: true, live: publisher, now: now)
        try execute(nodes[4], in: &execution, result: "Promoted to prod")
        try execute(nodes[5], in: &execution, result: "Prod live check passed")
        #expect(execution.run.status == .completed)
    }

    @Test
    func recoveryAndBackgroundAdoptionVerifyCandidateManifestOnLoopExit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("pkg.zip")
        let bytes = Data("release-payload".utf8)
        try bytes.write(to: file)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let commit = String(repeating: "a", count: 40)
        let validManifest = """
        {"target":"prod","commit":"\(commit)","artifacts":[{"path":"pkg.zip","sha256":"\(hash)"}],"evidence":"ok","risk":"low","rollback":"revert"}
        """

        // 1. Native Codex recovery path:
        //    - without exit-loop: plain prose blockers succeed and advance to round 2
        //    - with exit-loop + plain prose: fails Verify candidate and pauses (retryable, no pendingApproval)
        //    - with exit-loop + valid manifest: succeeds with candidateVerified == true -> approval.artifactsVerified == true
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("recovery-ledger.json"), hostID: hostID)
        let obs = observations(directory: dir.path)
        let agents = try await store.reconcile(obs)
        var draft = try AgentWorkflowScenario.release.definition(hostID: hostID, publish: true)
        for (role, agent) in zip(draft.agents, agents) {
            draft.bind(agent.target, to: role.id)
        }
        let saved = try await store.saveDefinition(draft, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(600), initialInput: .init(text: "Ship"), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let nodes = saved.nodes

        func writeCodexTranscript(path: URL, conversationID: String, turnID: String, prompt: String, answer: String) throws {
            let records: [[String: Any]] = [
                ["type": "session_meta", "payload": ["id": conversationID]],
                ["type": "event_msg", "timestamp": now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)), "payload": ["type": "task_started", "turn_id": turnID]],
                ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": prompt]]]],
                ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": turnID, "last_agent_message": answer]],
            ]
            try records.reduce(into: Data()) { try $0.append(JSONSerialization.data(withJSONObject: $1) + Data([10])) }.write(to: path)
        }

        let transcript1 = dir.appendingPathComponent("codex-r1.jsonl")
        let pausedR1 = try await store.update(runID: run.id) { execution in
            try execute(nodes[0], in: &execution, result: "Scope confirmed")
            try execute(nodes[1], in: &execution, result: "Candidate built")
            let call = try execution.prepareInvocation(nodeID: nodes[2].id, now: now)
            let verifier = try #require(call.instance)
            try execution.beginWriting(invocationID: call.id, instance: verifier, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: verifier, nativeTurnID: "turn-r1", transcriptPath: transcript1.path)
            execution.waitForResult(invocationID: call.id, turnID: "turn-r1", reason: "Missing stop receipt")
        }
        let r1Call = try #require(pausedR1.invocations.last)
        let r1Verifier = try #require(r1Call.instance)
        try writeCodexTranscript(path: transcript1, conversationID: r1Verifier.conversationID, turnID: "turn-r1", prompt: r1Call.submissionText(pluginID: "codex"), answer: "Blocked: missing changelog entry")
        let recovery = AgentWorkflowResultRecovery(store: store, inspect: { $0 }, provider: { _ in CodexPluginCore() }, transcriptPath: { _ in transcript1.path })
        let recoveredR1 = try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit)
        } operation: {
            try await recovery.recover(pausedR1)
        }
        #expect(recoveredR1.invocations.last?.status == .succeeded && recoveredR1.pendingApproval == nil)

        // Round 2: exit-loop + plain prose must FAIL Verify candidate (not exit into approval).
        let transcript2 = dir.appendingPathComponent("codex-r2.jsonl")
        let pausedR2Invalid = try await store.update(runID: run.id) { execution in
            try execution.resume(instances: execution.run.instances, now: now)
            #expect(execution.run.round == 2)
            try execute(nodes[1], in: &execution, result: "Updated candidate")
            let call = try execution.prepareInvocation(nodeID: nodes[2].id, now: now)
            let verifier = try #require(call.instance)
            try execution.beginWriting(invocationID: call.id, instance: verifier, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: verifier, nativeTurnID: "turn-r2-bad", transcriptPath: transcript2.path)
            try execution.requestFinish(invocationID: call.id, instance: verifier, reason: "Verified", now: now, exitsLoop: true)
            execution.waitForResult(invocationID: call.id, turnID: "turn-r2-bad", reason: "Missing stop receipt")
        }
        let badCall = try #require(pausedR2Invalid.invocations.last)
        try writeCodexTranscript(path: transcript2, conversationID: r1Verifier.conversationID, turnID: "turn-r2-bad", prompt: badCall.submissionText(pluginID: "codex"), answer: "Looks good, ready to publish!")
        let recovery2 = AgentWorkflowResultRecovery(store: store, inspect: { $0 }, provider: { _ in CodexPluginCore() }, transcriptPath: { _ in transcript2.path })
        let failedOnRecovery = try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit)
        } operation: {
            try await recovery2.recover(pausedR2Invalid)
        }
        #expect(failedOnRecovery.status == .paused && failedOnRecovery.pendingApproval == nil && failedOnRecovery.invocations.last?.status == .failed)

        // Continue retries cleanly and valid manifest recovers with candidateVerified == true -> approval.artifactsVerified == true.
        let transcript3 = dir.appendingPathComponent("codex-r2-ok.jsonl")
        let pausedR2Valid = try await store.update(runID: run.id) { execution in
            try execution.resume(instances: execution.run.instances, now: now)
            let call = try execution.prepareInvocation(nodeID: nodes[2].id, now: now)
            let verifier = try #require(call.instance)
            try execution.beginWriting(invocationID: call.id, instance: verifier, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: verifier, nativeTurnID: "turn-r2-ok", transcriptPath: transcript3.path)
            try execution.requestFinish(invocationID: call.id, instance: verifier, reason: "Verified", now: now, exitsLoop: true)
            execution.waitForResult(invocationID: call.id, turnID: "turn-r2-ok", reason: "Missing stop receipt")
        }
        let okCall = try #require(pausedR2Valid.invocations.last)
        try writeCodexTranscript(path: transcript3, conversationID: r1Verifier.conversationID, turnID: "turn-r2-ok", prompt: okCall.submissionText(pluginID: "codex"), answer: validManifest)
        let recovery3 = AgentWorkflowResultRecovery(store: store, inspect: { $0 }, provider: { _ in CodexPluginCore() }, transcriptPath: { _ in transcript3.path })
        let succeededOnRecovery = try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit)
        } operation: {
            try await recovery3.recover(pausedR2Valid)
        }
        #expect(succeededOnRecovery.invocations.last?.status == .succeeded)
        #expect(succeededOnRecovery.invocations.last?.result?.candidateVerified == true)
        let preparedGate = try await store.update(runID: run.id) { execution in
            try execution.resume(instances: execution.run.instances, now: now)
            _ = try execution.prepareInvocation(nodeID: nodes[3].id, now: now)
        }
        #expect(preparedGate.pendingApproval?.approval?.artifactsVerified == true)

        // 2. Background result adoption path (Antigravity): invalid prose fails Verify candidate instead of succeeding.
        let bgStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("bg-ledger.json"), hostID: hostID)
        var bgObs = observations(directory: dir.path)
        for index in bgObs.indices {
            bgObs[index].pluginID = "antigravity"
        }
        let bgAgents = try await bgStore.reconcile(bgObs)
        var bgDraft = try AgentWorkflowScenario.release.definition(hostID: hostID, publish: true)
        for (role, agent) in zip(bgDraft.agents, bgAgents) {
            bgDraft.bind(agent.target, to: role.id)
        }
        let bgSaved = try await bgStore.saveDefinition(bgDraft, expectedRevision: nil)
        let bgRun = try await bgStore.start(definitionID: bgSaved.id, expectedRevision: bgSaved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(600), initialInput: .init(text: "Ship BG"), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let bgTranscript = dir.appendingPathComponent("bg.jsonl")
        let bgPaused = try await bgStore.update(runID: bgRun.id) { execution in
            try execute(bgSaved.nodes[0], in: &execution, result: "Scope")
            try execute(bgSaved.nodes[1], in: &execution, result: "Built")
            let call = try execution.prepareInvocation(nodeID: bgSaved.nodes[2].id, now: now)
            let verifier = try #require(call.instance)
            try execution.beginWriting(invocationID: call.id, instance: verifier, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: verifier, nativeTurnID: "step-1", transcriptPath: bgTranscript.path)
            try execution.requestFinish(invocationID: call.id, instance: verifier, reason: "Verified", now: now, exitsLoop: true)
        }
        let bgCall = try #require(bgPaused.invocations.last)
        let bgVerifier = try #require(bgCall.instance)
        let bgAnswer = "Plain text without JSON manifest"
        let bgRecords: [[String: Any]] = [
            ["step_index": 1, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(bgCall.submissionText(pluginID: "antigravity"))\n</USER_REQUEST>"],
            ["step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": bgAnswer],
        ]
        try bgRecords.reduce(into: Data()) { try $0.append(JSONSerialization.data(withJSONObject: $1) + Data([10])) }.write(to: bgTranscript)
        let bgStop = PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "step-1", transcriptPath: bgTranscript.path, text: bgAnswer, hasPendingWork: true)
        _ = try await bgStore.recordCompletionEvidence(.init(runID: bgRun.id, invocation: bgCall, instance: bgVerifier, candidate: bgStop))
        _ = try await bgStore.update(runID: bgRun.id) {
            $0.waitForResult(invocationID: bgCall.id, turnID: "step-1", reason: "Background writer exited")
        }
        var replacement = AgentWorkflowObservation(bgVerifier)
        replacement.processID += 100
        replacement.processRuntimeID = "replacement-bg"
        _ = try await bgStore.reconcile([bgObs[0], replacement])
        let bgRecovery = AgentWorkflowResultRecovery(
            store: bgStore,
            inspect: { $0 },
            provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
            originalProcessHasExited: { _ in true }
        )
        let proof = try await bgRecovery.backgroundResult(runID: bgRun.id, invocationID: bgCall.id)
        let afterAdopt = try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit)
        } operation: {
            try await bgRecovery.acceptBackgroundResult(
                runID: bgRun.id,
                invocationID: bgCall.id,
                expectedRevision: proof.descriptor.revision,
                sha256: proof.descriptor.sha256
            )
        }
        #expect(afterAdopt.status == .paused && afterAdopt.pendingApproval == nil)
        #expect(afterAdopt.invocations.last?.status == .failed)
        #expect(afterAdopt.issue?.contains("JSON release manifest") == true)
        // Continue clears loopExitRequest and retries cleanly.
        let liveBGInstances = try await bgStore.snapshot().instances
        let retried = try await bgStore.update(runID: bgRun.id) { execution in
            try execution.resume(instances: liveBGInstances, now: now)
        }
        #expect(retried.status == .running && retried.loopExitRequest == nil)
    }

    @Test
    func parallelExplicitStepsEmitDistinctNotificationsAndSwitchToRemainingWaitingStep() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, notificationHostName: "Mac")
        let obs = observations(directory: dir.path)
        let agents = try await store.reconcile(obs)
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Kickoff"))
        let stepA = AgentWorkflowNode(name: "Step A", agentInstanceID: agents[0].id, input: .init(text: "Work A"), completion: .explicit)
        let stepB = AgentWorkflowNode(name: "Step B", agentInstanceID: agents[1].id, input: .init(text: "Work B"), completion: .explicit)
        let join = AgentWorkflowNode(name: "Join", content: .init(text: "Done"))
        let definition = AgentWorkflowDefinition(
            name: "Parallel Explicit",
            hostID: hostID,
            nodes: [entry, stepA, stepB, join],
            edges: [
                .init(source: entry.id, target: stepA.id),
                .init(source: entry.id, target: stepB.id),
                .init(source: stepA.id, target: join.id),
                .init(source: stepB.id, target: join.id),
            ],
            entryNodeID: entry.id
        )
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let started = try await store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: now)
            let callA = try execution.prepareInvocation(nodeID: stepA.id, now: now)
            let callB = try execution.prepareInvocation(nodeID: stepB.id, now: now)
            try execution.beginWriting(invocationID: callA.id, instance: agents[0], now: now)
            try execution.didWrite(invocationID: callA.id)
            try execution.accept(invocationID: callA.id, instance: agents[0], nativeTurnID: "a-1", transcriptPath: "/mock/a.jsonl")
            try execution.beginWriting(invocationID: callB.id, instance: agents[1], now: now)
            try execution.didWrite(invocationID: callB.id)
            try execution.accept(invocationID: callB.id, instance: agents[1], nativeTurnID: "b-1", transcriptPath: "/mock/b.jsonl")
        }
        let callA = try #require(started.invocations.first { $0.nodeID == stepA.id })
        let callB = try #require(started.invocations.first { $0.nodeID == stepB.id })

        // B stops first -> notification targets B.
        _ = try await store.recordCompletionEvidence(.init(
            runID: run.id, invocation: callB, instance: agents[1],
            candidate: .init(kind: .stopCandidate, nativeTurnID: "b-1", transcriptPath: "/mock/b.jsonl", text: "Question from B")
        ))
        let n1 = try #require(await store.snapshot().notifications?[run.id])
        #expect(n1.invocationID == callB.id && n1.stepTurnID == "b-1" && n1.nodeName == "Step B")
        #expect(n1.subtitle?.contains("other waiting") != true)

        // A stops second (even though A appears earlier in invocations) -> new eventID targeting A with "+1 other waiting".
        _ = try await store.recordCompletionEvidence(.init(
            runID: run.id, invocation: callA, instance: agents[0],
            candidate: .init(kind: .stopCandidate, nativeTurnID: "a-1", transcriptPath: "/mock/a.jsonl", text: "Question from A")
        ))
        let n2 = try #require(await store.snapshot().notifications?[run.id])
        #expect(n2.id != n1.id && n2.invocationID == callA.id && n2.stepTurnID == "a-1" && n2.nodeName == "Step A")
        #expect(n2.subtitle?.contains("+1 other waiting") == true)

        // Replying to A while B still waits switches notification to B with no stale "+1 other waiting".
        _ = try await store.update(runID: run.id) { execution in
            try execution.observeStepTurn(
                invocationID: callA.id, instance: agents[0],
                turn: .init(id: "a-2", transcriptPath: "/mock/a.jsonl", prompt: "User reply to A")
            )
        }
        let n3 = try #require(await store.snapshot().notifications?[run.id])
        #expect(n3.id != n2.id && n3.invocationID == callB.id && n3.stepTurnID == "b-1" && n3.nodeName == "Step B")
        #expect(n3.subtitle?.contains("other waiting") != true)

        // A stops on turn a-2 -> switches to A; then B replies -> A remains; then A replies -> notification cleared.
        let latestA = try #require(await store.snapshot().runs.first?.invocations.first { $0.id == callA.id })
        _ = try await store.recordCompletionEvidence(.init(
            runID: run.id, invocation: latestA, instance: agents[0],
            candidate: .init(kind: .stopCandidate, nativeTurnID: "a-2", transcriptPath: "/mock/a.jsonl", text: "Second question from A")
        ))
        let n4 = try #require(await store.snapshot().notifications?[run.id])
        #expect(n4.id != n3.id && n4.invocationID == callA.id && n4.stepTurnID == "a-2" && n4.nodeName == "Step A")
        #expect(n4.subtitle?.contains("+1 other waiting") == true)

        // Replying to B while notification targets A keeps A active (preserving eventID/deliveries),
        // refreshes its subtitle to drop the stale "+1 other waiting" count, and delayed delivery sends the refreshed subtitle.
        try await store.setNotificationDeliveries(eventID: n4.id, runID: run.id, deliveries: [.init(destination: "local")])
        _ = try await store.update(runID: run.id) { execution in
            try execution.observeStepTurn(
                invocationID: callB.id, instance: agents[1],
                turn: .init(id: "b-2", transcriptPath: "/mock/b.jsonl", prompt: "User reply to B")
            )
        }
        let n5 = try #require(await store.snapshot().notifications?[run.id])
        #expect(n5.id == n4.id && n5.invocationID == callA.id && n5.nodeName == "Step A")
        #expect(n5.deliveries?.map(\.destination) == ["local"])
        #expect(n5.subtitle?.contains("other waiting") != true)

        let deliveredSubtitles = LockIsolated<[String?]>([])
        let delivery = AgentWorkflowNotificationDelivery(
            store: store,
            destinations: { ["local"] },
            send: { event, _ in deliveredSubtitles.withValue { $0.append(event.subtitle) } }
        )
        try await delivery.flush()
        #expect(deliveredSubtitles.value.count == 1)
        #expect(deliveredSubtitles.value.first??.contains("other waiting") != true)

        _ = try await store.update(runID: run.id) { execution in
            try execution.observeStepTurn(
                invocationID: callA.id, instance: agents[0],
                turn: .init(id: "a-3", transcriptPath: "/mock/a.jsonl", prompt: "Final reply to A")
            )
        }
        #expect(try await store.snapshot().notifications?[run.id] == nil)
    }

    @Test(arguments: [false, true])
    func chainedApprovalsDeliverArtifactManifestContractInFirstApprovalProposal(firstGateAlsoVerifies: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("signed.zip")
        let bytes = Data("signed-release".utf8)
        try bytes.write(to: file)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let commit = String(repeating: "a", count: 40)
        let manifest = """
        {"target":"prod","commit":"\(commit)","artifacts":[{"path":"signed.zip","sha256":"\(hash)"}],"evidence":"signed","risk":"low","rollback":"revert"}
        """
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let obs = observations(directory: dir.path)
        let agents = try await store.reconcile(obs)
        let prepare = AgentWorkflowNode(name: "Prepare", agentInstanceID: agents[0].id, input: .init(text: "Build candidate"))
        let sign = AgentWorkflowNode(name: "Sign", agentInstanceID: agents[0].id, input: .init(text: "Sign candidate and report package and sha256"))
        let publish = AgentWorkflowNode(name: "Publish", agentInstanceID: agents[1].id, input: .init(text: "Publish candidate once"))
        var definition = AgentWorkflowDefinition(
            name: "Chained Release",
            hostID: hostID,
            nodes: [prepare, sign, publish],
            edges: [
                .init(source: prepare.id, target: sign.id),
                .init(source: sign.id, target: publish.id),
            ],
            entryNodeID: prepare.id
        )
        try definition.insertApproval(before: sign.id)
        try definition.insertApproval(before: publish.id)
        let signGate = try #require(definition.nodes.first { $0.kind == .approval && definition.approvalAction(for: $0.id)?.id == sign.id })
        let publishGate = try #require(definition.nodes.first { $0.kind == .approval && definition.approvalAction(for: $0.id)?.id == publish.id })
        definition.setRequiresArtifacts(firstGateAlsoVerifies, for: signGate.id)
        definition.setRequiresArtifacts(true, for: publishGate.id)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)

        // Prepare succeeds (returning manifest if the first gate also requires artifacts), then Approve Sign opens.
        let prepRun = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: prepare.id, now: now)
            let agent = try #require(call.instance)
            try execution.beginWriting(invocationID: call.id, instance: agent, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: agent, nativeTurnID: "prep-1", transcriptPath: "/mock/p.jsonl")
        }
        let prepCall = try #require(prepRun.invocations.last)
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            now: { now }, onFailure: { Issue.record("\($0)") }
        )
        let prepInstance = try #require(prepCall.instance)
        try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit)
        } operation: {
            try await runner.succeeded(
                runID: run.id,
                result: .init(invocationID: prepCall.id, nativeTurnID: "prep-1", text: firstGateAlsoVerifies ? manifest : "Unsigned build ready", completedAt: now),
                instance: prepInstance
            )
        }
        for _ in 0..<200 {
            if try await store.snapshot().runs.first?.pendingApproval?.nodeID == signGate.id {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        await runner.shutdown()

        let awaitingSign = try #require(await store.snapshot().runs.first)
        let signApproval = try #require(awaitingSign.pendingApproval)
        #expect(signApproval.nodeID == signGate.id)
        #expect(signApproval.delivery.input.text.contains("Action: Sign"))
        #expect(signApproval.delivery.input.text.contains("Publisher working directory (for relative artifact paths and Git HEAD): \(dir.path)"))
        #expect(signApproval.delivery.input.text.contains("Host artifact verification is enabled."))
        #expect(signApproval.delivery.input.text.contains("\"rollback\""))
        if firstGateAlsoVerifies {
            #expect(signApproval.approval?.artifactsVerified == true)
            let sections = try #require(AgentWorkflowCandidate.extractProposal(from: signApproval.delivery.input.text))
            #expect(sections.action.contains("Host artifact verification is enabled."))
            #expect(sections.candidate.artifacts.map(\.path) == ["signed.zip"])
        }

        // Approving Sign delivers the exact approved proposal (including the manifest contract) and passes validateApprovedAction.
        let signRun = try await store.update(runID: run.id) { execution in
            try execution.decideApproval(id: signApproval.id, approve: true, live: agents[0], now: now)
            let signCall = try execution.prepareInvocation(nodeID: sign.id, now: now)
            try execution.run.validateApprovedAction(signCall, instance: agents[0], now: now)
            #expect(signCall.delivery.input.text.contains(signApproval.delivery.input.text))
            try execution.beginWriting(invocationID: signCall.id, instance: agents[0], now: now)
            try execution.didWrite(invocationID: signCall.id)
            try execution.accept(invocationID: signCall.id, instance: agents[0], nativeTurnID: "sign-1", transcriptPath: "/mock/s.jsonl")
        }
        let signCall = try #require(signRun.invocations.last)
        let runner2 = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            now: { now }, onFailure: { Issue.record("\($0)") }
        )
        try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit)
        } operation: {
            try await runner2.succeeded(
                runID: run.id,
                result: .init(invocationID: signCall.id, nativeTurnID: "sign-1", text: manifest, completedAt: now),
                instance: agents[0]
            )
        }
        for _ in 0..<200 {
            if try await store.snapshot().runs.first?.pendingApproval?.nodeID == publishGate.id {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        await runner2.shutdown()
        let awaitingPublish = try #require(await store.snapshot().runs.first)
        #expect(awaitingPublish.pendingApproval?.nodeID == publishGate.id)
        #expect(awaitingPublish.pendingApproval?.approval?.artifactsVerified == true)
    }

    @Test
    func approvalKeepsUpstreamTextWithoutForwardingImages() throws {
        let agent = observations()[0].instance(hostID: hostID, id: UUID())
        let screenshot = UUID(), initialImage = UUID()
        let brief = AgentWorkflowNode(name: "Brief", content: .init(text: "Evidence", attachmentIDs: [screenshot]), initialTask: .textAndAttachments)
        let proposal = AgentWorkflowNode(name: "Proposal", content: .init(text: "Review this change"))
        let action = AgentWorkflowNode(name: "Action", agentInstanceID: agent.id, input: .init(text: "Execute once"), initialTask: .omit)
        var definition = AgentWorkflowDefinition(
            name: "Protected", hostID: hostID, nodes: [brief, proposal, action],
            edges: [.init(source: brief.id, target: proposal.id), .init(source: proposal.id, target: action.id)],
            entryNodeID: brief.id, initialInput: .init(text: "Task", attachmentIDs: [initialImage])
        )
        try definition.insertApproval(before: action.id)
        var execution = try AgentWorkflowExecution(definition: definition, instances: [agent], now: now, authorizationExpiresAt: now.addingTimeInterval(600))
        _ = try execution.prepareInvocation(nodeID: brief.id, now: now)
        let content = try execution.prepareInvocation(nodeID: proposal.id, now: now)
        let upstream = try #require(content.result)
        #expect(upstream.attachmentIDs == [screenshot, initialImage])
        let review = try #require(definition.nodes.first { $0.kind == .approval })
        for node in try [review, #require(definition.nodes.last)] {
            let preview = AgentWorkflowPrompt.preview(definition: definition, node: node, round: 1)
            #expect(preview.text.contains("without attachments"))
        }
        let gate = try execution.prepareInvocation(nodeID: review.id, now: now)
        #expect(execution.run.pendingApproval?.id == gate.id)
        #expect(gate.delivery.sources.first?.resultID == upstream.id)
        #expect(gate.delivery.input.text.contains(upstream.text))
        #expect(gate.delivery.input.attachmentIDs.isEmpty)
        try execution.decideApproval(id: gate.id, approve: true, live: agent, now: now)
        let approved = try execution.prepareInvocation(nodeID: action.id, now: now)
        #expect(approved.delivery.input.text.contains(gate.delivery.input.text))
        #expect(approved.delivery.input.attachmentIDs.isEmpty)
    }

    @Test
    func onlyOneViewerCanDecideTheRestoredRequest() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AgentWorkflowStore(fileURL: file, hostID: hostID)
        let observations = observations()
        let agents = try await store.reconcile(observations)
        let action = AgentWorkflowNode(name: "Action", agentInstanceID: agents[0].id, input: .init(text: "Execute exactly once"), initialTask: .text)
        var definition = AgentWorkflowDefinition(name: "Protected", hostID: hostID, nodes: [action], edges: [], entryNodeID: action.id, initialInput: .init(text: "Task"))
        try definition.insertApproval(before: action.id)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let paused = try await store.update(runID: run.id) { _ = try $0.prepareInvocation(nodeID: saved.entryNodeID, now: now) }
        let request = try #require(paused.pendingApproval)
        #expect(request.delivery.input.text.contains("Execute exactly once") && request.delivery.input.text.contains("Task"))
        let restored = AgentWorkflowStore(fileURL: file, hostID: hostID)
        let service = AgentWorkflowService(store: restored, scan: { _ in observations }, schedule: { _ in }, now: { now })
        let snapshot = try await restored.snapshot()
        let pending = try #require(snapshot.runs.first)
        #expect(pending.pendingApproval?.id == request.id)
        await #expect(throws: AgentWorkflowError.self) {
            try await service.resume(runID: run.id, expectedRevision: pending.revision, authorizationExpiresAt: now.addingTimeInterval(7_200))
        }
        let winners = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<2 {
                group.addTask {
                    let command = ManageAgentWorkflows(.decideApproval(runID: run.id, invocationID: request.id, expectedRevision: pending.revision, approve: true), expectedHostID: hostID)
                    return (try? await service.handle(command, operatorName: "Viewer \(index)")) != nil
                }
            }
            var count = 0
            for await won in group where won {
                count += 1
            }
            return count
        }
        #expect(winners == 1)
        let after = try await restored.snapshot()
        var execution = try AgentWorkflowExecution(validating: #require(after.runs.first))
        #expect(execution.run.invocations.first?.approval?.decidedBy?.hasPrefix("Viewer ") == true)
        let call = try execution.prepareInvocation(nodeID: action.id, now: now)
        #expect(call.delivery.input.text.contains(request.delivery.input.text))
        try execution.beginWriting(invocationID: call.id, instance: agents[0], now: now)
        try execution.writeUncertain(invocationID: call.id, reason: "Response lost")
        var reopened = try AgentWorkflowExecution(restoring: execution.run)
        #expect(throws: AgentWorkflowError.self) { try reopened.resume(instances: [agents[0]], now: now) }
        #expect(reopened.readyNodeIDs.isEmpty)
    }

    @Test
    func protectedActionCannotLoseItsGateWhenEditing() throws {
        var draft = try AgentWorkflowScenario.release.definition(hostID: hostID, publish: true)
        let gate = draft.nodes.remove(at: 3)
        draft.edges.removeAll { $0.source == gate.id || $0.target == gate.id }
        draft.edges.append(.init(source: draft.nodes[2].id, target: draft.nodes[3].id))
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(draft) }
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowScenario.investigation.definition(hostID: hostID, commit: true) }
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowScenario.feature.definition(hostID: hostID, publish: true) }
    }

    @Test
    func releaseDenialExpiryAndTargetMismatchDoNotPublish() throws {
        var execution = try bound(.release, publish: true)
        for (index, node) in execution.run.definition.nodes.prefix(3).enumerated() {
            try execute(node, in: &execution, exit: index == 2)
        }
        let gate = execution.run.definition.nodes[3]
        let pending = try execution.prepareInvocation(nodeID: gate.id, now: now)
        let agent = try #require(pending.approval?.target)
        var moved = agent
        moved.workingDirectory = "/different"
        #expect(throws: AgentWorkflowError.self) { try execution.decideApproval(id: pending.id, approve: true, live: moved, now: now) }
        #expect(throws: AgentWorkflowError.self) { try execution.decideApproval(id: pending.id, approve: true, live: agent, now: now.addingTimeInterval(3_600)) }
        try execution.decideApproval(id: pending.id, approve: false, live: nil, now: now)
        #expect(execution.run.status == .ended && execution.readyNodeIDs.isEmpty)
        _ = try AgentWorkflowExecution(validating: execution.run)
        #expect(throws: AgentWorkflowError.self) { try execution.decideApproval(id: pending.id, approve: true, live: agent, now: now) }
    }

    enum CandidateChange: CaseIterable {
        case duringPreparation
        case artifactDuringConfiguration
        case headDuringConfiguration
        case unchanged
    }

    @Test(arguments: CandidateChange.allCases)
    func runnerNeverRepeatsPublicationAfterRestart(_ change: CandidateChange) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = directory.appendingPathComponent("ledger.json")
        let artifact = directory.appendingPathComponent("candidate.zip")
        let data = Data("candidate".utf8)
        try data.write(to: artifact)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let commit = String(repeating: "a", count: 40)
        let manifest = """
        {"target":"test","artifacts":[{"path":"candidate.zip","sha256":"\(hash)"}],"commit":"\(commit)","evidence":"checks","risk":"low","rollback":"revert"}
        """
        let store = AgentWorkflowStore(fileURL: ledger, hostID: hostID)
        let observations = observations(directory: directory.path)
        let agents = try await store.reconcile(observations)
        var definition = try AgentWorkflowScenario.release.definition(hostID: hostID, publish: true)
        for (role, agent) in zip(definition.agents, agents) {
            definition.bind(agent.target, to: role.id)
        }
        definition.nodes[4].modelSelection = .init(model: "publisher", effort: "high")
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(600), initialInput: .init(text: "Release"), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let paused = try await store.update(runID: run.id) { execution in
            for (index, node) in saved.nodes.prefix(3).enumerated() {
                try execute(node, in: &execution, result: manifest, exit: index == 2)
            }
            _ = try execution.prepareInvocation(nodeID: saved.nodes[3].id, now: now)
        }
        let request = try #require(paused.pendingApproval)
        let head = LockIsolated(commit)
        let configured = LockIsolated(false)
        let writes = LockIsolated(0)
        var transport = await AgentWorkflowTerminalTransport(
            store: store, gate: .init(), temporaryDirectory: directory.appendingPathComponent("input"), inspect: { $0 },
            configureModel: { _, _, input in
                try input.authorization.performConfiguration {
                    configured.setValue(true)
                    if change == .artifactDuringConfiguration {
                        try Data("changed".utf8).write(to: artifact)
                    } else if change == .headDuringConfiguration {
                        head.setValue(String(repeating: "b", count: 40))
                    }
                }
            }, submit: { _, _, _, launch, _ in
                try launch { writes.withValue { $0 += 1 } }
                throw AgentWorkflowError("Receipt lost")
            }, onFailure: { Issue.record("\($0)") }
        ).transport
        let prepare = transport.prepare
        transport.prepare = { call, live in
            try await prepare(call, live)
            if change == .duringPreparation {
                try Data("changed".utf8).write(to: artifact)
            }
        }
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("status") {
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(head.value.utf8), stderr: Data())
            }
        } operation: {
            let runner = AgentWorkflowRunner(store: store, transport: transport, now: { now }, onFailure: { Issue.record("\($0)") })
            let service = AgentWorkflowService(store: store, scan: { _ in observations }, schedule: { await runner.schedule(runID: $0) }, now: { now })
            _ = try await service.decideApproval(runID: run.id, invocationID: request.id, expectedRevision: paused.revision, approve: true)
            await runner.schedule(runID: run.id)
            for _ in 0..<500 {
                if try await store.snapshot().runs.first?.status == .paused {
                    break
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            await runner.shutdown()
        }
        let restored = AgentWorkflowStore(fileURL: ledger, hostID: hostID)
        let state = try await restored.snapshot()
        let stopped = try #require(state.runs.first)
        #expect(stopped.status == .paused)
        #expect(configured.value == (change != .duringPreparation))
        #expect(stopped.invocations.last?.status == (change == .unchanged ? .uncertain : .failed))
        #expect(writes.value == (change == .unchanged ? 1 : 0))
        #expect((AgentWorkflowRunSummary(stopped).blockedApprovedAction == true) == (change != .unchanged))
        let service = AgentWorkflowService(store: restored, scan: { _ in observations }, schedule: { _ in Issue.record("Unexpected retry") }, now: { now })
        await #expect(throws: AgentWorkflowError.self) {
            try await service.resume(runID: run.id, expectedRevision: stopped.revision)
        }
    }

    @Test(arguments: [false, true])
    func publicationChecksTheOriginalEvidenceAgainAndDoesNotReplayFailures(_ succeeds: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("artifact")
        let data = Data("verified".utf8)
        try data.write(to: file)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let commit = String(repeating: "a", count: 40)
        let manifest = """
        {"target":"test channel","artifacts":[{"path":"artifact","sha256":"\(hash)"}],"commit":"\(commit)","evidence":"verified","risk":"test","rollback":"revert"}
        """
        var execution = try bound(.release, publish: true, directory: dir.path)
        let nodes = execution.run.definition.nodes
        for (index, node) in nodes.prefix(3).enumerated() {
            try execute(node, in: &execution, result: manifest, exit: index == 2)
        }
        let request = try execution.prepareInvocation(nodeID: nodes[3].id, now: now)
        let agent = try #require(request.approval?.target)
        try await withDependencies {
            $0[ProcessRunner.self].run = mockGit(commit)
        } operation: {
            try await execution.run.verifyCandidate(for: request)
        }
        try execution.decideApproval(id: request.id, approve: true, live: agent, now: now)
        let action = try execution.prepareInvocation(nodeID: nodes[4].id, now: now)
        try Data("modified".utf8).write(to: file)
        await #expect(throws: AgentWorkflowError.self) { try await execution.run.verifyCandidate(for: request) }
        try data.write(to: file)
        await withDependencies {
            $0[ProcessRunner.self].run = mockGit(String(repeating: "b", count: 40))
        } operation: {
            await #expect(throws: AgentWorkflowError.self) { try await execution.run.verifyCandidate(for: request) }
        }
        var observation = AgentWorkflowObservation(agent)
        observation.processID += 1
        let replacement = observation.instance(hostID: hostID, id: UUID())
        #expect(throws: AgentWorkflowError.self) { try execution.beginWriting(invocationID: action.id, instance: replacement, now: now) }
        try execution.beginWriting(invocationID: action.id, instance: agent, now: now)
        try execution.didWrite(invocationID: action.id)
        try execution.accept(invocationID: action.id, instance: agent, nativeTurnID: "publish")
        if succeeds {
            try execution.succeed(.init(invocationID: action.id, nativeTurnID: "publish", text: "Publication receipt.", completedAt: now), instance: agent, now: now)
            #expect(execution.readyNodeIDs == [nodes[5].id])
            try execute(nodes[5], in: &execution)
            #expect(execution.run.status == .completed)
            #expect(execution.run.invocations.last?.delivery.input.text.contains("Publication receipt.") == true)
            return
        }
        try execution.fail(invocationID: action.id, instance: agent, nativeTurnID: "publish", reason: "network timeout")
        #expect(execution.run.hasUnresolvedApprovedAction)
        #expect(AgentWorkflowAutoResume.candidate(in: execution.run) == nil)
        #expect(throws: AgentWorkflowError.self) { try execution.resume(instances: execution.run.instances, now: now) }
    }
}
