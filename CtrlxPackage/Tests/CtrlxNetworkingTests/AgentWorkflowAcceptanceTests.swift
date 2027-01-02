import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentWorkflowAcceptanceTests {
    // MARK: - AC1: Preset expansion, deterministic IDs, and unsupported-preset rejections

    @Test
    func developmentPresetsExpandAcceptanceTopologyAndPreserveDefaults() throws {
        let hostID = UUID()
        let devScenarios: [AgentWorkflowScenario] = [.feature, .bugfix, .hotfix, .refactor, .performance]
        for scenario in devScenarios {
            #expect(scenario.supportedOptions == ["commit", "acceptance", "max-rounds"])
            let base = try scenario.builtInDefinition(hostID: hostID)
            #expect(base.agents.count == 2)
            #expect(!base.usesAcceptanceFeature)
            #expect(!base.nodes.contains { $0.name == "Design test cases" || $0.name == "Verify test cases" })

            let customMaxAcceptance = try scenario.builtInDefinition(
                hostID: hostID,
                options: .init(commit: true, acceptance: true, maximumRounds: 7)
            )
            try AgentWorkflowWire.validate(customMaxAcceptance)
            #expect(customMaxAcceptance.loop?.maximumRounds == 7)
            #expect(customMaxAcceptance.usesAcceptanceFeature)

            for commit in [false, true] {
                let expanded = try scenario.builtInDefinition(
                    hostID: hostID,
                    options: .init(commit: commit ? true : nil, acceptance: true)
                )
                try AgentWorkflowWire.validate(expanded)
                #expect(expanded.agents.count == 3)
                #expect(expanded.agents.map(\.name) == ["Developer", "Reviewer", "QA"])
                #expect(expanded.agents[2].id == scenario.qaRoleID)
                #expect(expanded.usesAcceptanceFeature)

                let design = try #require(expanded.nodes.first { $0.name == "Design test cases" })
                let verify = try #require(expanded.nodes.first { $0.name == "Verify test cases" })
                let review = try #require(expanded.nodes.first { $0.name == "Review" })
                let judge = try #require(expanded.nodes.first { $0.name == "Judge findings" })
                let final = try #require(expanded.nodes.last)

                #expect(design.id == scenario.nodeID(slug: "design-test-cases"))
                #expect(verify.id == scenario.nodeID(slug: "verify-test-cases"))
                #expect(design.agentInstanceID == scenario.qaRoleID)
                #expect(verify.agentInstanceID == scenario.qaRoleID)
                #expect(design.completion == .explicit)
                #expect(verify.completion == .explicit)
                #expect(!verify.allowsFinish)
                #expect(final.name == (commit ? "Commit" : "Delivery"))

                // D1: Review -> Verify -> Delivery/Commit; direct Review -> Delivery/Commit edge removed.
                #expect(expanded.loop?.exitNodeID == verify.id)
                #expect(expanded.loop?.reentrySourceNodeID == verify.id)
                #expect(expanded.loop?.reentryTargetNodeID == judge.id)
                #expect(expanded.edges.contains(.init(source: review.id, target: verify.id, includesResult: true)))
                #expect(expanded.edges.contains(.init(source: verify.id, target: final.id, includesResult: true)))
                #expect(!expanded.edges.contains { $0.source == review.id && $0.target == final.id })

                // D2: Developer implementation receives Design test cases (and Feature retains Review design).
                if scenario == .feature {
                    let define = try #require(expanded.nodes.first { $0.name == "Define acceptance" })
                    let reviewDesign = try #require(expanded.nodes.first { $0.name == "Review design" })
                    let implement = try #require(expanded.nodes.first { $0.name == "Implement and verify" })
                    #expect(expanded.edges.contains(.init(source: define.id, target: design.id, includesResult: true)))
                    #expect(expanded.edges.contains(.init(source: reviewDesign.id, target: design.id, includesResult: true)))
                    #expect(expanded.edges.contains(.init(source: design.id, target: implement.id, includesResult: true)))
                    #expect(expanded.edges.contains(.init(source: reviewDesign.id, target: implement.id, includesResult: true)))
                }
            }
        }
    }

    @Test
    func nonDevelopmentPresetsRejectAcceptanceOption() {
        let hostID = UUID()
        for scenario in [AgentWorkflowScenario.release, .investigation, .codeReview] {
            #expect(!scenario.supportedOptions.contains("acceptance"))
            #expect(throws: AgentWorkflowError.self) {
                try scenario.builtInDefinition(hostID: hostID, options: .init(acceptance: true))
            }
            #expect(throws: AgentWorkflowError.self) {
                try scenario.builtInDefinition(hostID: hostID, options: .init(acceptance: false))
            }
            #expect(throws: AgentWorkflowError.self) {
                try AgentWorkflowPresetOptions(acceptance: true).normalized(for: scenario)
            }
        }
    }

    // MARK: - D1: Strict loop reentry graph validation

    @Test
    func loopReentryValidationRejectsMalformedConfigurations() throws {
        let hostID = UUID()
        let valid = try AgentWorkflowScenario.bugfix.builtInDefinition(hostID: hostID, options: .init(acceptance: true))
        try valid.validate()

        // Missing reentryTargetNodeID
        var missingTarget = valid
        missingTarget.loop?.reentryTargetNodeID = nil
        #expect(throws: AgentWorkflowError.self) { try missingTarget.validate() }

        // Missing reentrySourceNodeID
        var missingSource = valid
        missingSource.loop?.reentrySourceNodeID = nil
        #expect(throws: AgentWorkflowError.self) { try missingSource.validate() }

        // Reentry source is replyEnded instead of explicit
        var replyEndedVerify = valid
        if let idx = replyEndedVerify.nodes.firstIndex(where: { $0.id == valid.loopReentrySourceNodeID }) {
            replyEndedVerify.nodes[idx].completion = .replyEnded
        }
        #expect(throws: AgentWorkflowError.self) { try replyEndedVerify.validate() }

        // Reentry source allowsFinish == true
        var finishVerify = valid
        if let idx = finishVerify.nodes.firstIndex(where: { $0.id == valid.loopReentrySourceNodeID }) {
            finishVerify.nodes[idx].allowsFinish = true
        }
        #expect(throws: AgentWorkflowError.self) { try finishVerify.validate() }

        // Reentry target points to exit.source (Review) instead of strictly downstream Judge
        var targetReview = valid
        targetReview.loop?.reentryTargetNodeID = valid.loopExit?.source
        #expect(throws: AgentWorkflowError.self) { try targetReview.validate() }

        // Reentry target outside repeated (Design test cases)
        var targetPreLoop = valid
        targetPreLoop.loop?.reentryTargetNodeID = valid.nodes.first { $0.name == "Design test cases" }?.id
        #expect(throws: AgentWorkflowError.self) { try targetPreLoop.validate() }
    }

    // MARK: - D2 & D6: Context sources, prompt exits, first vs re-verification, preview

    @Test
    func acceptancePromptsAndPreviewsExposeUnifiedContextAndBothExits() throws {
        let hostID = UUID()
        let feature = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID, options: .init(commit: true, acceptance: true))
        let design = try #require(feature.nodes.first { $0.name == "Design test cases" })
        let verify = try #require(feature.nodes.first { $0.name == "Verify test cases" })
        let judge = try #require(feature.nodes.first { $0.name == "Judge findings" })
        let invocationID = UUID()

        // Design test cases prompt covers tools/skills, stable IDs, clarification, read-only.
        #expect(design.input.text.contains("Read only"))
        #expect(design.input.text.contains("iOS Simulator"))
        #expect(design.input.text.contains("Browser"))
        #expect(design.input.text.contains("TC1"))
        #expect(design.input.text.contains("clarify"))

        // Judge prompt reinforces User Ruling #1 (Reject alone never waives a mandatory test case).
        #expect(judge.input.text.contains("Reject alone never waives a mandatory test case"))

        // First verification compose includes full-execution notice + both complete-step and return-to-loop + clarification rule.
        let firstCompose = AgentWorkflowPrompt.compose(
            definition: feature,
            node: verify,
            answers: [],
            invocationReference: invocationID.uuidString,
            round: 2,
            workingDirectory: "/repo",
            isFirstAcceptanceVerification: true
        )
        #expect(firstCompose.text.contains("first acceptance verification run"))
        #expect(firstCompose.text.contains("ctrlx workflow complete-step --invocation \(invocationID.uuidString)"))
        #expect(firstCompose.text.contains("ctrlx workflow return-to-loop --invocation \(invocationID.uuidString)"))
        #expect(firstCompose.text.contains("continue to Commit"))
        #expect(firstCompose.text.contains("return to Judge findings"))
        #expect(firstCompose.text.contains("including P3"))

        // Re-verification compose switches to focused retest guidance.
        let reverifyCompose = AgentWorkflowPrompt.compose(
            definition: feature,
            node: verify,
            answers: [],
            invocationReference: invocationID.uuidString,
            round: 2,
            workingDirectory: "/repo",
            isFirstAcceptanceVerification: false
        )
        #expect(reverifyCompose.text.contains("re-verification run"))
        #expect(reverifyCompose.text.contains("preserved passing path"))

        // Continuation & progress check-in prompts both state both exits clearly.
        let cont = AgentWorkflowPrompt.continuation(definition: feature, nodeID: verify.id, invocationID: invocationID)
        #expect(cont.contains("complete-step --invocation \(invocationID.uuidString)"))
        #expect(cont.contains("return-to-loop --invocation \(invocationID.uuidString)"))
        let checkIn = AgentWorkflowPrompt.progressCheckIn(definition: feature, nodeID: verify.id, invocationID: invocationID, silenceMinutes: 10)
        #expect(checkIn.contains("complete-step --invocation \(invocationID.uuidString)"))
        #expect(checkIn.contains("return-to-loop --invocation \(invocationID.uuidString)"))

        // Preview matches unified expectedContextSources for Round 1 and Round 2.
        let previewR1 = AgentWorkflowPrompt.preview(definition: feature, node: verify, round: 1)
        #expect(previewR1.text.contains("Answer from Design test cases (round 1)"))
        #expect(previewR1.text.contains("Answer from Implement and verify (round 1)"))
        #expect(previewR1.text.contains("Answer from Review (round 1)"))

        let previewR2 = AgentWorkflowPrompt.preview(definition: feature, node: verify, round: 2)
        #expect(previewR2.text.contains("Answer from Design test cases (round 1)"))
        #expect(previewR2.text.contains("Answer from Verify test cases (round 1)"))
        #expect(previewR2.text.contains("Answer from Judge findings (round 1)"))
        #expect(previewR2.text.contains("Answer from Repair (round 1)"))
        #expect(previewR2.text.contains("Answer from Review (round 2)"))
    }

    @Test
    func reentryValidationRequiresUniqueImmediateDownstreamTarget() throws {
        let hostID = UUID()
        let base = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID, options: .init(acceptance: true))
        try base.validate()

        // R6: Pointing reentryTargetNodeID at Repair (downstream of Judge) must fail validation.
        var badRepairTarget = base
        let repairID = try #require(badRepairTarget.nodes.first { $0.name == "Repair" }?.id)
        badRepairTarget.loop?.reentryTargetNodeID = repairID
        #expect(throws: AgentWorkflowError.self) {
            try badRepairTarget.validate()
        }

        // R6 sibling: Parallel immediate loop-body successors after Review must also fail reentry validation.
        var parallelBody = base
        let reviewID = try #require(parallelBody.nodes.first { $0.name == "Review" }?.id)
        let extra = AgentWorkflowNode(name: "Parallel Triage", agentInstanceID: AgentWorkflowScenario.feature.leadRoleID)
        parallelBody.nodes.append(extra)
        parallelBody.edges.append(.init(source: reviewID, target: extra.id, includesResult: true))
        parallelBody.edges.append(.init(source: extra.id, target: repairID, includesResult: true))
        #expect(throws: AgentWorkflowError.self) {
            try parallelBody.validate()
        }
    }

    @Test
    func contextSourcesIncludePriorVerificationRepairAndMultiReentryUserWaivers() throws {
        let hostID = UUID()
        let feature = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID, options: .init(acceptance: true))
        let designID = try #require(feature.nodes.first { $0.name == "Design test cases" }?.id)
        let implID = try #require(feature.nodes.first { $0.name == "Implement and verify" }?.id)
        let reviewID = try #require(feature.nodes.first { $0.name == "Review" }?.id)
        let judgeID = try #require(feature.nodes.first { $0.name == "Judge findings" }?.id)
        let repairID = try #require(feature.nodes.first { $0.name == "Repair" }?.id)
        let verifyID = try #require(feature.nodes.first { $0.name == "Verify test cases" }?.id)

        // R7: R2 QA fail -> R3 Review fail -> R4 Verify includes Design(1), Verify(2), Judge(2), Repair(2), Judge(3), Repair(3), Review(4).
        let r4Plans = feature.expectedContextSources(
            for: verifyID,
            round: 4,
            hasCompletedAcceptanceBeforeRound: true,
            acceptanceReentryRounds: [2]
        )
        #expect(r4Plans.map { "\($0.nodeID):\($0.round)" } == [
            "\(designID):1",
            "\(verifyID):2",
            "\(judgeID):2",
            "\(repairID):2",
            "\(judgeID):3",
            "\(repairID):3",
            "\(reviewID):4",
        ])
        #expect(feature.includesContextSource(verifyID, sourceRound: 2, for: verifyID, targetRound: 4))

        // R7 multi-reentry: R1 QA fail (user waiver in Judge R1) -> R2 QA fail -> R3 Verify preserves Judge(1) plus Verify(2)/Judge(2)/Repair(2)/Review(3).
        let r3MultiPlans = feature.expectedContextSources(
            for: verifyID,
            round: 3,
            hasCompletedAcceptanceBeforeRound: true,
            acceptanceReentryRounds: [1, 2]
        )
        #expect(r3MultiPlans.map { "\($0.nodeID):\($0.round)" } == [
            "\(designID):1",
            "\(judgeID):1",
            "\(verifyID):2",
            "\(judgeID):2",
            "\(repairID):2",
            "\(reviewID):3",
        ])

        // Preserved path: first-time R2 Verify (after R1 Review fail, zero prior reentries) keeps Implementation(1).
        let r2FirstPlans = feature.expectedContextSources(
            for: verifyID,
            round: 2,
            hasCompletedAcceptanceBeforeRound: false,
            acceptanceReentryRounds: []
        )
        #expect(r2FirstPlans.map { "\($0.nodeID):\($0.round)" } == [
            "\(designID):1",
            "\(implID):1",
            "\(judgeID):1",
            "\(repairID):1",
            "\(reviewID):2",
        ])
    }

    @Test
    func allFiveDevelopmentPresetsHaveScenarioSpecificAcceptancePromptsAndIsolatedExecutionWording() throws {
        let hostID = UUID()
        let expectedKeywords: [(AgentWorkflowScenario, design: String, verify: String)] = [
            (.feature, "acceptance criterion", "agreed design"),
            (.bugfix, "before/after reproduction", "before/after behavior"),
            (.hotfix, "affected release/baseline", "affected release baseline"),
            (.refactor, "behavioral-equivalence", "matched and legacy inputs"),
            (.performance, "identical-condition benchmark", "identical conditions"),
        ]
        var distinctDesignPrompts: Set<String> = []
        var distinctVerifyPrompts: Set<String> = []
        for (scenario, designKeyword, verifyKeyword) in expectedKeywords {
            let def = try scenario.builtInDefinition(hostID: hostID, options: .init(acceptance: true))
            let design = try #require(def.nodes.first { $0.name == "Design test cases" })
            let verify = try #require(def.nodes.first { $0.name == "Verify test cases" })
            #expect(design.input.text.hasPrefix("Read only. Do not edit source code."))
            #expect(design.input.text.localizedStandardContains(designKeyword))
            #expect(!verify.input.text.hasPrefix("Read only."))
            #expect(verify.input.text.contains("Do not edit repository source code or project files."))
            #expect(verify.input.text.contains("isolated test environment or workspace output path"))
            #expect(verify.input.text.localizedStandardContains(verifyKeyword))
            distinctDesignPrompts.insert(design.input.text)
            distinctVerifyPrompts.insert(verify.input.text)
        }
        #expect(distinctDesignPrompts.count == 5)
        #expect(distinctVerifyPrompts.count == 5)
    }

    // MARK: - Wire & Capability Gating Compatibility (D5)

    @Test
    func acceptanceCapabilityGatesIndependentlyFromEnhancementsAndDecodesLegacyPayloads() throws {
        let hostID = UUID(), roomID = UUID(), defID = UUID()
        let commitOnlyStart = ManageAgentWorkflows.Operation.start(
            definitionID: defID,
            expectedRevision: 9,
            requestID: UUID(),
            authorizationExpiresAt: Date().addingTimeInterval(600),
            presetOptions: .init(commit: true),
            startRoomID: roomID
        )
        #expect(commitOnlyStart.requiresEnhancementsCapability)
        #expect(!commitOnlyStart.requiresAcceptanceCapability)

        let acceptanceStart = ManageAgentWorkflows.Operation.start(
            definitionID: defID,
            expectedRevision: 9,
            requestID: UUID(),
            authorizationExpiresAt: Date().addingTimeInterval(600),
            presetOptions: .init(acceptance: true),
            startRoomID: roomID
        )
        #expect(acceptanceStart.requiresEnhancementsCapability)
        #expect(acceptanceStart.requiresAcceptanceCapability)

        let featureAcceptance = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID, options: .init(acceptance: true))
        let saveAcceptance = ManageAgentWorkflows.Operation.save(featureAcceptance, expectedRevision: nil)
        #expect(saveAcceptance.requiresAcceptanceCapability)

        // Legacy loop JSON without reentry fields decodes cleanly.
        let legacyLoopJSON = #"{"finalNodeID":"\#(UUID().uuidString)","maximumRounds":10,"includesResult":true}"#
        let decodedLoop = try JSONDecoder().decode(AgentWorkflowLoop.self, from: Data(legacyLoopJSON.utf8))
        #expect(decodedLoop.reentrySourceNodeID == nil && decodedLoop.reentryTargetNodeID == nil)

        // AcceptanceDecision Codable round-trip.
        let decision = AgentWorkflowAcceptanceDecision(outcome: .returnToLoop, reason: "TC2 failed", decidedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let roundTripped = try JSONDecoder().decode(AgentWorkflowAcceptanceDecision.self, from: JSONEncoder().encode(decision))
        #expect(roundTripped == decision)
    }
}
