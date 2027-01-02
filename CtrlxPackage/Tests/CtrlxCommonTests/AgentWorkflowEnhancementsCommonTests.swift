@testable import CtrlxCommon
@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing

struct AgentWorkflowEnhancementsCommonTests {
    @Test
    func duplicatingBuiltInPresetAppliesCurrentOptionsClearsBuiltInAndPreservesStrictScenario() throws {
        let hostID = UUID()
        let feature = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)
        let copyDefault = feature.duplicated(applying: nil)
        #expect(copyDefault.id != feature.id)
        #expect(copyDefault.isBuiltIn == nil && !copyDefault.isReadOnlyBuiltIn)
        #expect(copyDefault.revision == 1)
        #expect(copyDefault.template?.scenarioID == AgentWorkflowScenario.feature.id)
        #expect(AgentWorkflowDirectoryCheck.isStrictScenario(copyDefault.template?.scenarioID))
        #expect(copyDefault.nodes.last?.name == "Delivery")

        let copyCommit = feature.duplicated(applying: .init(commit: true))
        #expect(copyCommit.isBuiltIn == nil && !copyCommit.isReadOnlyBuiltIn)
        #expect(copyCommit.nodes.last?.name == "Commit")
        #expect(copyCommit.template?.scenarioID == AgentWorkflowScenario.feature.id)
        try AgentWorkflowWire.validate(copyCommit)

        let release = try AgentWorkflowScenario.release.builtInDefinition(hostID: hostID)
        let copyRelease = release.duplicated(applying: .init(publish: true, requiresArtifacts: false))
        #expect(copyRelease.isBuiltIn == nil)
        let gate = try #require(copyRelease.nodes.first { $0.kind == .approval })
        #expect(gate.requiresArtifacts == false)
        try AgentWorkflowWire.validate(copyRelease)
    }

    @Test
    @MainActor
    func endpointGatesEnhancementsOperationsWhenHostLacksCapability() async throws {
        let hostID = UUID(), roleID = UUID(), roomID = UUID()
        var sentRequests: [ManageAgentWorkflows] = []
        var supportsEnhancements = false
        let endpoint = AgentWorkflowEndpoint(
            id: "remote",
            name: "Older Mac",
            connected: { true },
            supported: { true },
            supportsRoomWorkflows: { true },
            supportsEnhancements: { supportsEnhancements }
        ) { request in
            sentRequests.append(request)
            return AgentWorkflowResponse(hostID: hostID)
        }

        // Plain Fresh start without startRoomID succeeds even when enhancements capability is false, omitting workflowEnhancementsVersion.
        let freshStart = ManageAgentWorkflows.Operation.start(
            definitionID: UUID(), expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: Date().addingTimeInterval(600),
            roleLaunchSpecs: [roleID: .init(pluginID: "codex", destination: .followBoundRole)]
        )
        _ = try await endpoint.request(freshStart, hostID: hostID)
        #expect(sentRequests.count == 1)
        #expect(sentRequests[0].workflowEnhancementsVersion == nil)

        // Preset options, startRoomID (#3), Fork, and autoRecycle are rejected BEFORE sending over transport when enhancements are unsupported.
        let gatedOps: [ManageAgentWorkflows.Operation] = [
            .start(definitionID: UUID(), expectedRevision: 8, requestID: UUID(), authorizationExpiresAt: Date().addingTimeInterval(600), presetOptions: .init(commit: true), startRoomID: roomID),
            .start(definitionID: UUID(), expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: Date().addingTimeInterval(600), startRoomID: roomID),
            .start(definitionID: UUID(), expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: Date().addingTimeInterval(600), roleLaunchSpecs: [roleID: .init(pluginID: "codex", destination: .followBoundRole, autoRecycle: true)], startRoomID: roomID),
            .start(definitionID: UUID(), expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: Date().addingTimeInterval(600), roleLaunchSpecs: [roleID: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(UUID()))], startRoomID: roomID),
        ]
        for op in gatedOps {
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await endpoint.request(op, hostID: hostID)
            }
        }
        #expect(sentRequests.count == 1)

        // Once Host upgrades and advertises supportsEnhancements, all gated ops pass through with enhancementsVersion.
        supportsEnhancements = true
        for op in gatedOps {
            _ = try await endpoint.request(op, hostID: hostID)
        }
        #expect(sentRequests.count == 1 + gatedOps.count)
        #expect(sentRequests.dropFirst().allSatisfy { $0.workflowEnhancementsVersion == AgentWorkflowWire.enhancementsVersion })
    }

    @Test
    @MainActor
    func builtInPresetStartUnassignedRolesRoomSwitchPruningAndExpandedValidation() throws {
        let hostID = UUID(), remoteHostID = UUID()
        let preset = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)

        // Built-in presets have zero bound Agents and immediately report every active role as unassigned.
        let unassigned = Set(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: preset, instances: []))
        #expect(unassigned == Set(preset.agents.map(\.id)))

        // Expanded built-in preview (with commit: true) passes validateBeforeInitialStart without tripping on savedDefinition != definition.
        let devRole = preset.agents[0].id
        let revRole = preset.agents[1].id
        var expanded = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID, options: .init(commit: true))
        expanded.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work"), for: devRole)
        expanded.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(devRole), autoRecycle: true), for: revRole)
        try AgentWorkflowStartView.validateBeforeInitialStart(
            savedDefinition: preset,
            definition: expanded,
            initialInput: .init(text: "Ship feature"),
            authorizationExpiresAt: Date().addingTimeInterval(3_600),
            now: Date()
        )

        // Room switch prunes remote bindings, remote launch specs, remote Fork sources, and orphaned chained role Forks.
        var roomDef = expanded
        let remoteTarget = AgentWorkflowTarget(hostID: remoteHostID, windowID: UUID(), paneID: UUID())
        roomDef.bind(remoteTarget, to: devRole)
        roomDef.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, hostID: remoteHostID, mode: .fork, forkSource: .role(devRole)), for: revRole)
        AgentWorkflowStartView.pruneIncompatibleBindingsForRoomSwitch(
            in: &roomDef,
            coordinatorHostID: hostID,
            clearingAllTargets: true
        )
        #expect(roomDef.agentTargets == nil)
        #expect(roomDef.agentLaunchSpecs == nil)

        // Local Fresh spec survives switching from single-Host (nil) -> Room (clearingAllTargets: false),
        // while remote Fork `.agent` spec is removed.
        var localDef = preset
        let localTarget = AgentWorkflowTarget(hostID: hostID, windowID: UUID(), paneID: UUID())
        localDef.bind(localTarget, to: devRole)
        localDef.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(remoteTarget)), for: revRole)
        AgentWorkflowStartView.pruneIncompatibleBindingsForRoomSwitch(
            in: &localDef,
            coordinatorHostID: hostID,
            clearingAllTargets: false
        )
        #expect(localDef.agentTargets == [devRole: localTarget])
        #expect(localDef.agentLaunchSpecs == nil)
    }

    @Test
    func summaryExposesAutoRecycleRoleCountAndLaunchSpecSummaryText() throws {
        let hostID = UUID()
        var def = try AgentWorkflowScenario.bugfix.builtInDefinition(hostID: hostID)
        let roleA = def.agents[0].id
        let roleB = def.agents[1].id
        let forkSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .followBoundRole,
            mode: .fork,
            forkSource: .role(roleA),
            autoRecycle: true
        )
        #expect(forkSpec.summaryText.contains("Fork"))
        #expect(forkSpec.summaryText.contains("Auto-close"))

        def.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/repo", autoRecycle: true), for: roleA)
        def.setLaunchSpec(forkSpec, for: roleB)
        var run = AgentWorkflowRun(definition: def, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        run.provisionedRoles = [
            roleA: .init(roleID: roleA, creationID: UUID(), pluginID: "codex", workingDirectory: "/repo", status: .bound, startedAt: Date(), autoRecycle: true),
            roleB: .init(roleID: roleB, creationID: UUID(), pluginID: "codex", workingDirectory: "/repo", status: .launching, startedAt: Date(), autoRecycle: false),
        ]
        let summary = AgentWorkflowRunSummary(run)
        #expect(summary.autoRecycleRoleCount == 1)
    }

    @Test
    func autoCreateSpecPreservesSameHostForkAndResetsCrossHost() throws {
        let hostA = UUID(), hostB = UUID()
        let devRole = UUID(), revRole = UUID()
        let n1 = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "Fork Selection",
            hostID: hostA,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
        )
        def.usesRoles = true
        let engines: [AgentWorkflowLaunchCatalog.Engine] = [
            .init(id: "codex", name: "Codex", supportsLaunchModelSelection: true, supportsFork: true, supportsForkProviderOverride: true, supportsForkModelCustomization: true),
            .init(id: "opencode", name: "OpenCode", supportsLaunchModelSelection: false, supportsFork: true, forkRequiresCurrentDirectory: true),
        ]
        let room = AgentWorkflowRoomGroup(
            id: "room-a",
            name: "Work",
            sessionReference: nil,
            directory: "/work/room",
            normalizedDirectory: "/work/room",
            instances: [],
            readyFreeCount: 0
        )

        // R10: Re-selecting same-Host Fork spec preserves mode, forkSource, forkModelPolicy, and autoRecycle.
        let existingFork = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            providerID: "openai",
            modelSelection: .init(model: "gpt-5.4", effort: "high"),
            destination: .followBoundRole,
            hostID: hostA,
            mode: .fork,
            forkSource: .role(devRole),
            forkModelPolicy: .custom,
            autoRecycle: true
        )
        def.setLaunchSpec(existingFork, for: revRole)
        let preserved = try #require(AgentWorkflowRoleMatcher.autoCreateSpec(
            for: revRole,
            originalDefinition: def,
            instances: [],
            room: room,
            engines: engines,
            targetHostID: hostA,
            coordinatorHostID: hostA
        ))
        #expect(preserved.effectiveMode == .fork)
        #expect(preserved.forkSource == .role(devRole))
        #expect(preserved.forkModelPolicy == .custom)
        #expect(preserved.autoRecycle == true)

        // OpenCode Fork preserves explicit workingDirectory on same-Host reuse.
        let openCodeFork = AgentWorkflowAgentLaunchSpec(
            pluginID: "opencode",
            destination: .newRoom,
            workingDirectory: "/work/opencode-repo",
            hostID: hostA,
            mode: .fork,
            forkSource: .role(devRole),
            autoRecycle: true
        )
        def.setLaunchSpec(openCodeFork, for: revRole)
        let preservedOpenCode = try #require(AgentWorkflowRoleMatcher.autoCreateSpec(
            for: revRole,
            originalDefinition: def,
            instances: [],
            room: room,
            engines: engines,
            targetHostID: hostA,
            coordinatorHostID: hostA
        ))
        #expect(preservedOpenCode.effectiveMode == .fork)
        #expect(preservedOpenCode.workingDirectory == "/work/opencode-repo")

        // Switching targetHostID to another Host resets Fork safely to Fresh without dangling forkSource.
        def.setLaunchSpec(existingFork, for: revRole)
        let switchedHost = try #require(AgentWorkflowRoleMatcher.autoCreateSpec(
            for: revRole,
            originalDefinition: def,
            instances: [],
            room: room,
            engines: engines,
            targetHostID: hostB,
            coordinatorHostID: hostA
        ))
        #expect(switchedHost.effectiveMode == .fresh)
        #expect(switchedHost.forkSource == nil)
        #expect(switchedHost.hostID == hostB)

        // Preserved path: Fresh spec reuse continues to preserve workingDirectory and autoRecycle.
        let freshSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .newRoom,
            workingDirectory: "/work/fresh",
            hostID: hostA,
            autoRecycle: true
        )
        def.setLaunchSpec(freshSpec, for: revRole)
        let preservedFresh = try #require(AgentWorkflowRoleMatcher.autoCreateSpec(
            for: revRole,
            originalDefinition: def,
            instances: [],
            room: room,
            engines: engines,
            targetHostID: hostA,
            coordinatorHostID: hostA
        ))
        #expect(preservedFresh.effectiveMode == .fresh)
        #expect(preservedFresh.workingDirectory == "/work/room")
        #expect(preservedFresh.autoRecycle == true)
    }

    @Test
    @MainActor
    func duplicateInheritsCustomMaxRoundsAndEndpointGatesOldHostAfterDefaultNormalization() async throws {
        let hostID = UUID(), roomID = UUID()
        let feature = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)
        let copyCustom = feature.duplicated(applying: .init(commit: true, maximumRounds: 6))
        #expect(copyCustom.isBuiltIn == nil && !copyCustom.isReadOnlyBuiltIn)
        #expect(copyCustom.nodes.last?.name == "Commit")
        #expect(copyCustom.loop?.maximumRounds == 6)
        try AgentWorkflowWire.validate(copyCustom)

        let release = try AgentWorkflowScenario.release.builtInDefinition(hostID: hostID)
        let copyRelease = release.duplicated(applying: .init(publish: true, requiresArtifacts: false, maximumRounds: 4))
        #expect(copyRelease.isBuiltIn == nil)
        #expect(copyRelease.loop?.maximumRounds == 4)
        try AgentWorkflowWire.validate(copyRelease)

        // Older v3.1.69 Host: supportsEnhancements == true, supportsPresetMaxRounds == false.
        var sentRequests: [ManageAgentWorkflows] = []
        var supportsPresetMaxRounds = false
        let endpoint = AgentWorkflowEndpoint(
            id: "remote-v3169",
            name: "Mac v3.1.69",
            connected: { true },
            supported: { true },
            supportsRoomWorkflows: { true },
            supportsEnhancements: { true },
            supportsPresetMaxRounds: { supportsPresetMaxRounds }
        ) { request in
            sentRequests.append(request)
            return AgentWorkflowResponse(hostID: hostID)
        }

        // Explicit default (30 on Feature) + Commit normalizes out maximumRounds and succeeds on v3.1.69!
        _ = try await endpoint.request(
            .start(
                definitionID: AgentWorkflowScenario.feature.presetID,
                expectedRevision: AgentWorkflowScenario.currentVersion,
                requestID: UUID(),
                authorizationExpiresAt: Date().addingTimeInterval(600),
                presetOptions: .init(commit: true, maximumRounds: 30),
                startRoomID: roomID
            ),
            hostID: hostID
        )
        #expect(sentRequests.count == 1)
        if case let .start(_, _, _, _, _, _, _, _, _, _, _, sentPreset, _) = sentRequests[0].operation {
            #expect(sentPreset == AgentWorkflowPresetOptions(commit: true, maximumRounds: nil))
        } else {
            Issue.record("Expected normalized .start request")
        }

        // Custom non-default maximumRounds (5 on Feature) fails closed with 0 wire sends on v3.1.69.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await endpoint.request(
                .start(
                    definitionID: AgentWorkflowScenario.feature.presetID,
                    expectedRevision: AgentWorkflowScenario.currentVersion,
                    requestID: UUID(),
                    authorizationExpiresAt: Date().addingTimeInterval(600),
                    presetOptions: .init(maximumRounds: 5),
                    startRoomID: roomID
                ),
                hostID: hostID
            )
        }
        #expect(sentRequests.count == 1)

        // Once Host upgrades to advertise supportsPresetMaxRounds, custom maximumRounds succeeds.
        supportsPresetMaxRounds = true
        _ = try await endpoint.request(
            .start(
                definitionID: AgentWorkflowScenario.feature.presetID,
                expectedRevision: AgentWorkflowScenario.currentVersion,
                requestID: UUID(),
                authorizationExpiresAt: Date().addingTimeInterval(600),
                presetOptions: .init(maximumRounds: 5),
                startRoomID: roomID
            ),
            hostID: hostID
        )
        #expect(sentRequests.count == 2)
        if case let .start(_, _, _, _, _, _, _, _, _, _, _, sentPreset, _) = sentRequests[1].operation {
            #expect(sentPreset == AgentWorkflowPresetOptions(maximumRounds: 5))
        }
    }

    @Test
    @MainActor
    func acceptanceEndpointGatingDuplicateAndRunStateMetadata() async throws {
        let hostID = UUID(), roomID = UUID()

        // 1. Independent acceptance gating: Host with supportsEnhancements == true & supportsAcceptance == false
        //    allows commit-only start while blocking acceptance start & acceptance definition save!
        var sentRequests: [ManageAgentWorkflows] = []
        var supportsAcceptance = false
        let endpoint = AgentWorkflowEndpoint(
            id: "remote",
            name: "v8 Mac",
            connected: { true },
            supported: { true },
            supportsRoomWorkflows: { true },
            supportsEnhancements: { true },
            supportsAcceptance: { supportsAcceptance }
        ) { request in
            sentRequests.append(request)
            return AgentWorkflowResponse(hostID: hostID)
        }

        let commitOnly = ManageAgentWorkflows.Operation.start(
            definitionID: AgentWorkflowScenario.feature.presetID,
            expectedRevision: 9,
            requestID: UUID(),
            authorizationExpiresAt: Date().addingTimeInterval(600),
            presetOptions: .init(commit: true),
            startRoomID: roomID
        )
        _ = try await endpoint.request(commitOnly, hostID: hostID)
        #expect(sentRequests.count == 1)
        #expect(sentRequests[0].workflowEnhancementsVersion == AgentWorkflowWire.enhancementsVersion)
        #expect(sentRequests[0].workflowAcceptanceVersion == nil)

        let acceptanceStart = ManageAgentWorkflows.Operation.start(
            definitionID: AgentWorkflowScenario.feature.presetID,
            expectedRevision: 9,
            requestID: UUID(),
            authorizationExpiresAt: Date().addingTimeInterval(600),
            presetOptions: .init(commit: true, acceptance: true),
            startRoomID: roomID
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await endpoint.request(acceptanceStart, hostID: hostID)
        }
        #expect(sentRequests.count == 1)

        // Duplicate preserves expanded 3-role acceptance graph, loop reentry fields, and strips isBuiltIn/bindings (D5).
        let feature = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)
        let copyAcceptance = feature.duplicated(applying: .init(commit: true, acceptance: true))
        #expect(copyAcceptance.isBuiltIn == nil && !copyAcceptance.isReadOnlyBuiltIn)
        #expect(copyAcceptance.agents.count == 3)
        #expect(copyAcceptance.agents.last?.name == "QA")
        #expect(copyAcceptance.usesAcceptanceFeature)
        #expect(copyAcceptance.nodes.contains { $0.name == "Design test cases" })
        #expect(copyAcceptance.nodes.contains { $0.name == "Verify test cases" })
        #expect(copyAcceptance.nodes.last?.name == "Commit")
        try AgentWorkflowWire.validate(copyAcceptance)

        await #expect(throws: AgentWorkflowError.self) {
            _ = try await endpoint.request(.save(copyAcceptance, expectedRevision: nil), hostID: hostID)
        }
        #expect(sentRequests.count == 1)

        // Once Host advertises supportsAcceptance, both acceptance start and save succeed with workflowAcceptanceVersion!
        supportsAcceptance = true
        _ = try await endpoint.request(acceptanceStart, hostID: hostID)
        _ = try await endpoint.request(.save(copyAcceptance, expectedRevision: nil), hostID: hostID)
        #expect(sentRequests.count == 3)
        #expect(sentRequests[1].workflowAcceptanceVersion == AgentWorkflowWire.acceptanceVersion)
        #expect(sentRequests[2].workflowAcceptanceVersion == AgentWorkflowWire.acceptanceVersion)

        // 2. AgentWorkflowRunState exposes requiresAcceptanceDecision on Verify test cases and propagates acceptanceDecision.
        let run = AgentWorkflowRun(
            definition: copyAcceptance,
            instances: [],
            createdAt: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(600),
            roomID: roomID
        )
        let state = AgentWorkflowRunState(run, currentInstances: [])
        let verifyNode = try #require(state.nodes.first { $0.name == "Verify test cases" })
        let reviewNode = try #require(state.nodes.first { $0.name == "Review" })
        #expect(verifyNode.requiresAcceptanceDecision == true)
        #expect(reviewNode.requiresAcceptanceDecision == nil)
    }

    @Test
    @MainActor
    func startViewPreservesLegacyHostRevisionForCommitAndReleaseAndPreviewMarksVerifyRepeatable() throws {
        let hostID = UUID()
        // R4: Rev-8 Feature + Commit preserves revision 8.
        var rev8Feature = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)
        rev8Feature.revision = 8
        let expandedCommit = try #require(
            AgentWorkflowStartView.expandedBuiltInDefinition(from: rev8Feature, options: .init(commit: true))
        )
        #expect(expandedCommit.revision == 8)
        #expect(expandedCommit.nodes.last?.name == "Commit")

        // R4: Rev-8 Release + Publish/RequiresArtifacts preserves revision 8.
        var rev8Release = try AgentWorkflowScenario.release.builtInDefinition(hostID: hostID)
        rev8Release.revision = 8
        let expandedRelease = try #require(
            AgentWorkflowStartView.expandedBuiltInDefinition(from: rev8Release, options: .init(publish: true, requiresArtifacts: false))
        )
        #expect(expandedRelease.revision == 8)
        #expect(expandedRelease.nodes.contains { $0.name == "Publish once" })

        // R4 preserved path: Rev-9 Feature + Acceptance preserves revision 9.
        let rev9Feature = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)
        let expandedAcceptance = try #require(
            AgentWorkflowStartView.expandedBuiltInDefinition(from: rev9Feature, options: .init(commit: true, acceptance: true))
        )
        #expect(expandedAcceptance.revision == AgentWorkflowScenario.currentVersion)

        // R9: Verify test cases is repeatable acceptance verification, while Commit stays single-run after loop.
        let verifyNode = try #require(expandedAcceptance.nodes.first { $0.name == "Verify test cases" })
        let commitNode = try #require(expandedAcceptance.nodes.first { $0.name == "Commit" })
        let reviewNode = try #require(expandedAcceptance.nodes.first { $0.name == "Review" })
        #expect(AgentWorkflowInputPreview.scheduleMode(definition: expandedAcceptance, node: verifyNode) == .repeatableAcceptanceVerification)
        #expect(AgentWorkflowInputPreview.scheduleMode(definition: expandedAcceptance, node: commitNode) == .singleRunAfterLoop)
        #expect(AgentWorkflowInputPreview.scheduleMode(definition: expandedAcceptance, node: reviewNode) == .loopParticipant)
    }
}
