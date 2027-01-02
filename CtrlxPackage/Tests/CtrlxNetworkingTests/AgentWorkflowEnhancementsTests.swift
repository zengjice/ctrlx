import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentWorkflowEnhancementsTests {
    // MARK: - Built-in Preset Configurations (AC4 / D5 / D6)

    @Test
    func allEightBuiltInPresetsCoverAllTwentyFiveValidOptionCombinationsWithDeterministicIDs() throws {
        let hostID = UUID()
        let builtIns = AgentWorkflowScenario.builtInDefinitions(hostID: hostID)
        #expect(builtIns.count == 8)
        #expect(builtIns.map { $0.template?.scenarioID } == AgentWorkflowScenario.allCases.map(\.id))

        var validComboCount = 0
        var seenPresetIDs: Set<UUID> = []
        for scenario in AgentWorkflowScenario.allCases {
            let base = try scenario.builtInDefinition(hostID: hostID)
            let second = try scenario.builtInDefinition(hostID: hostID)
            #expect(base == second)
            #expect(seenPresetIDs.insert(base.id).inserted)
            #expect(base.id == scenario.presetID)
            #expect(AgentWorkflowScenario.builtIn(id: base.id) == scenario)
            #expect(AgentWorkflowScenario.isBuiltInDefinitionID(base.id))
            #expect(base.isBuiltIn == true)
            #expect(base.isReadOnlyBuiltIn)
            #expect(base.revision == AgentWorkflowScenario.currentVersion)
            #expect(AgentWorkflowScenario.currentVersion == 9)
            #expect(base.usesRoles == true)
            #expect(base.agentTargets == nil)
            #expect(base.agentLaunchSpecs == nil)
            #expect(!base.usesAcceptanceFeature)
            try AgentWorkflowWire.validate(base)

            let optionSets: [AgentWorkflowPresetOptions?]
            if scenario.group == .development {
                optionSets = [
                    nil,
                    .init(commit: true),
                    .init(acceptance: true),
                    .init(commit: true, acceptance: true),
                ]
            } else if scenario == .release {
                optionSets = [nil, .init(publish: true), .init(publish: true, requiresArtifacts: false)]
            } else {
                optionSets = [nil]
            }
            for options in optionSets {
                validComboCount += 1
                let expanded = try scenario.builtInDefinition(hostID: hostID, options: options)
                try AgentWorkflowWire.validate(expanded)
                #expect(expanded.id == base.id)
                #expect(expanded.isReadOnlyBuiltIn)
                if options?.acceptance == true {
                    #expect(expanded.agents.count == base.agents.count + 1)
                    #expect(expanded.agents.last == .init(agentInstanceID: scenario.qaRoleID, name: "QA"))
                    #expect(expanded.usesAcceptanceFeature)
                } else {
                    #expect(expanded.agents == base.agents)
                    #expect(!expanded.usesAcceptanceFeature)
                }
                #expect(expanded.agentTargets == nil && expanded.agentLaunchSpecs == nil)
                if options?.commit == true {
                    #expect(expanded.nodes.last?.name == "Commit")
                }
                if options?.publish == true {
                    let approval = try #require(expanded.nodes.first { $0.kind == .approval })
                    #expect(approval.requiresArtifacts == (options?.requiresArtifacts ?? true))
                }
            }
        }
        #expect(validComboCount == 25)
        // Legacy "review-loop" scenarioID stays protected by strict directory guard even after removing AgentWorkflowReviewTemplate.
        #expect(AgentWorkflowDirectoryCheck.isStrictScenario("review-loop"))
    }

    @Test
    func builtInPresetOptionsRejectInvalidCombinations() {
        let hostID = UUID()
        for scenario in [AgentWorkflowScenario.release, .investigation, .codeReview] {
            #expect(throws: AgentWorkflowError.self) {
                try scenario.builtInDefinition(hostID: hostID, options: .init(commit: true))
            }
        }
        for scenario in AgentWorkflowScenario.allCases where scenario != .release {
            #expect(throws: AgentWorkflowError.self) {
                try scenario.builtInDefinition(hostID: hostID, options: .init(publish: true))
            }
            #expect(throws: AgentWorkflowError.self) {
                try scenario.builtInDefinition(hostID: hostID, options: .init(requiresArtifacts: false))
            }
        }
        #expect(throws: AgentWorkflowError.self) {
            try AgentWorkflowScenario.release.builtInDefinition(hostID: hostID, options: .init(publish: false, requiresArtifacts: false))
        }
        #expect(throws: AgentWorkflowError.self) {
            try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID, options: .init(commit: true, publish: true))
        }
    }

    // MARK: - Auto-Create Fork Mode, DAG Dominance & Auto-Recycle (AC2 / AC3 / D2 / D4)

    @Test
    func forkLaunchSpecValidatesRoleDependenciesCyclesDominanceAndArtifactPublisherOrdering() throws {
        let hostID = UUID(), otherHostID = UUID()
        let roleA = UUID(), roleB = UUID(), roleC = UUID()

        // 1. Valid linear chain: A (fresh) -> B (fork from A) -> C (fork from B)
        let n1 = AgentWorkflowNode(name: "A", agentInstanceID: roleA)
        let n2 = AgentWorkflowNode(name: "B", agentInstanceID: roleB)
        let n3 = AgentWorkflowNode(name: "C", agentInstanceID: roleC)
        var validDef = AgentWorkflowDefinition(
            name: "Chained Fork",
            hostID: hostID,
            nodes: [n1, n2, n3],
            edges: [.init(source: n1.id, target: n2.id), .init(source: n2.id, target: n3.id)],
            entryNodeID: n1.id,
            participants: [
                .init(agentInstanceID: roleA, name: "Lead"),
                .init(agentInstanceID: roleB, name: "Review"),
                .init(agentInstanceID: roleC, name: "Audit"),
            ]
        )
        validDef.usesRoles = true
        validDef.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/repo", autoRecycle: true), for: roleA)
        validDef.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(roleA), forkModelPolicy: .inheritSource, autoRecycle: true), for: roleB)
        validDef.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(roleB)), for: roleC)
        try AgentWorkflowWire.validate(validDef)

        // 2. Self-reference rejected
        var selfRef = validDef
        selfRef.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(roleB)), for: roleB)
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(selfRef) }

        // 3. Cycle rejected (A forks from B, B forks from A)
        var cycle = validDef
        cycle.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(roleB)), for: roleA)
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(cycle) }

        // 4. Cross-plugin rejected
        var crossPlugin = validDef
        crossPlugin.setLaunchSpec(.init(pluginID: "claude-code", destination: .followBoundRole, mode: .fork, forkSource: .role(roleA)), for: roleB)
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(crossPlugin) }

        // 5. Cross-Host rejected (both in Room-agnostic saved configs and cross-Host runtime validation)
        var crossHost = validDef
        crossHost.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, hostID: otherHostID, mode: .fork, forkSource: .role(roleA)), for: roleB)
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(crossHost) }
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(crossHost, allowsCrossHost: true) }

        // 6. Parallel fork rejected (source A does not dominate B)
        let entryContent = AgentWorkflowNode(name: "Start", content: .init(text: "Kickoff"))
        var parallel = AgentWorkflowDefinition(
            name: "Parallel Fork",
            hostID: hostID,
            nodes: [entryContent, n1, n2],
            edges: [.init(source: entryContent.id, target: n1.id), .init(source: entryContent.id, target: n2.id)],
            entryNodeID: entryContent.id,
            participants: [.init(agentInstanceID: roleA, name: "Lead"), .init(agentInstanceID: roleB, name: "Review")]
        )
        parallel.usesRoles = true
        parallel.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/repo"), for: roleA)
        parallel.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(roleA)), for: roleB)
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(parallel) }

        // 7. Artifact-approval publisher pre-provisioning race rejected:
        //    Node A (roleA, auto-create) feeds artifact-requiring Approval gate whose Publisher (roleB) forks from roleA.
        //    Publisher would be pre-provisioned BEFORE roleA runs Node A, so DAG dominance must reject it.
        let gate = AgentWorkflowNode(name: "Approve", approval: "Ship?", requiresArtifacts: true)
        var publish = AgentWorkflowNode(name: "Publish", agentInstanceID: roleB, input: .init(text: "Publish verified candidate"))
        publish.approvalID = gate.id
        var artifactRace = AgentWorkflowDefinition(
            name: "Artifact Publisher Race",
            hostID: hostID,
            nodes: [n1, gate, publish],
            edges: [.init(source: n1.id, target: gate.id, includesResult: true), .init(source: gate.id, target: publish.id, includesResult: true)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: roleA, name: "Verifier"), .init(agentInstanceID: roleB, name: "Publisher")]
        )
        artifactRace.usesRoles = true
        artifactRace.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/repo"), for: roleA)
        artifactRace.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(roleA)), for: roleB)
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(artifactRace) }

        // 8. Artifact-approval publisher forking from an EARLIER role (Lead -> Verifier -> Approval -> Publisher) IS valid
        //    because Lead executes strictly before Verifier pre-provisions Publisher.
        let leadStep = AgentWorkflowNode(name: "Lead", agentInstanceID: roleC)
        var artifactValid = AgentWorkflowDefinition(
            name: "Artifact Publisher Dominated",
            hostID: hostID,
            nodes: [leadStep, n1, gate, publish],
            edges: [
                .init(source: leadStep.id, target: n1.id),
                .init(source: n1.id, target: gate.id, includesResult: true),
                .init(source: gate.id, target: publish.id, includesResult: true),
            ],
            entryNodeID: leadStep.id,
            participants: [
                .init(agentInstanceID: roleC, name: "Lead"),
                .init(agentInstanceID: roleA, name: "Verifier"),
                .init(agentInstanceID: roleB, name: "Publisher"),
            ]
        )
        artifactValid.usesRoles = true
        artifactValid.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/repo"), for: roleC)
        artifactValid.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole), for: roleA)
        artifactValid.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(roleC)), for: roleB)
        // R12: 2-role cross-Host Fork where source role uses implicit Coordinator hostID == nil
        // and downstream role targets a remote Participant Host (no third role) MUST be rejected.
        var implicitLocalToRemote = AgentWorkflowDefinition(
            name: "Implicit Local To Remote Fork",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: roleA, name: "Dev"), .init(agentInstanceID: roleB, name: "Rev")]
        )
        implicitLocalToRemote.usesRoles = true
        implicitLocalToRemote.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/repo", hostID: nil), for: roleA)
        implicitLocalToRemote.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/repo", hostID: UUID(), mode: .fork, forkSource: .role(roleA)), for: roleB)
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(implicitLocalToRemote) }
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(implicitLocalToRemote, allowsCrossHost: true) }

        // Preserved path: same-Host 2-role Fork with both hostID == nil still passes validation.
        var implicitLocalSameHost = implicitLocalToRemote
        implicitLocalSameHost.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/repo", hostID: nil, mode: .fork, forkSource: .role(roleA)), for: roleB)
        try AgentWorkflowWire.validate(implicitLocalSameHost)

        // R13: Invalid release preset option combinations MUST be rejected rather than silently stripped.
        #expect(throws: AgentWorkflowError.self) {
            _ = try AgentWorkflowPresetOptions(publish: false, requiresArtifacts: true).normalized(for: .release)
        }
        #expect(throws: AgentWorkflowError.self) {
            _ = try AgentWorkflowPresetOptions(requiresArtifacts: true).normalized(for: .release)
        }
        #expect(throws: AgentWorkflowError.self) {
            _ = try AgentWorkflowPresetOptions(requiresArtifacts: false).normalized(for: .release)
        }
        let normalizedDefaultArtifacts = try AgentWorkflowPresetOptions(publish: true, requiresArtifacts: true).normalized(for: .release)
        #expect(normalizedDefaultArtifacts.publish == true && normalizedDefaultArtifacts.requiresArtifacts == nil)
        let normalizedNoArtifacts = try AgentWorkflowPresetOptions(publish: true, requiresArtifacts: false).normalized(for: .release)
        #expect(normalizedNoArtifacts.publish == true && normalizedNoArtifacts.requiresArtifacts == false)
    }

    @Test
    func forkSourceWorkingDirectoryAndDirectoryCheckFingerprintTrackForkSource() {
        let hostID = UUID()
        let roleA = UUID(), roleB = UUID()
        let sourceAgent = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 10,
            processRuntimeID: "rt-10",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: UUID().uuidString,
            displayName: "Source",
            workingDirectory: "/work/repo-a",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let otherAgent = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 11,
            processRuntimeID: "rt-11",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%2",
            conversationID: UUID().uuidString,
            displayName: "Other",
            workingDirectory: "/work/repo-a",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let n1 = AgentWorkflowNode(name: "A", agentInstanceID: roleA)
        let n2 = AgentWorkflowNode(name: "B", agentInstanceID: roleB)
        var def = AgentWorkflowDefinition(
            name: "Fork Dir",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: roleA, name: "Dev"), .init(agentInstanceID: roleB, name: "Rev")]
        )
        def.usesRoles = true
        def.bind(sourceAgent.target, to: roleA)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(sourceAgent.target)), for: roleB)
        #expect(def.resolvedWorkingDirectory(for: roleB, in: [sourceAgent, otherAgent]) == "/work/repo-a")

        let check1 = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [sourceAgent, otherAgent])
        #expect(check1.roles.first(where: { $0.roleID == roleB })?.source == .autoCreateForkSource)
        #expect(!check1.hasCrossRoleMismatch)

        def.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(otherAgent.target)), for: roleB)
        let check2 = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [sourceAgent, otherAgent])
        #expect(check2.fingerprint != check1.fingerprint)

        // R11 (Round 3): `.existingRoom` Fork with workflow target directory X and Room Y uses Room Y
        // when `sessionDirectories` provides Y, and returns nil/unresolved (never falling back to source X)
        // if Room Y's directory snapshot is missing.
        let roomYRef = AgentWorkflowSessionReference(
            WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        )
        var existingRoomDef = def
        existingRoomDef.workingDirectory = "/work/repo-a"
        existingRoomDef.setLaunchSpec(
            .init(pluginID: "codex", destination: .existingRoom, session: roomYRef, workingDirectory: nil, mode: .fork, forkSource: .agent(sourceAgent.target)),
            for: roleB
        )
        #expect(existingRoomDef.resolvedWorkingDirectory(for: roleB, in: [sourceAgent], sessionDirectories: [roomYRef: "/work/room-y"]) == "/work/room-y")
        #expect(existingRoomDef.resolvedWorkingDirectory(for: roleB, in: [sourceAgent], sessionDirectories: [:]) == nil)
        let checkWithRoomY = AgentWorkflowDirectoryCheck.evaluate(
            definition: existingRoomDef,
            instances: [sourceAgent],
            sessionDirectories: [roomYRef: "/work/room-y"]
        )
        #expect(checkWithRoomY.roles.first(where: { $0.roleID == roleB })?.source == .autoCreateExistingRoom)
        #expect(checkWithRoomY.roles.first(where: { $0.roleID == roleB })?.rawDirectory == "/work/room-y")
        let checkMissingRoomY = AgentWorkflowDirectoryCheck.evaluate(
            definition: existingRoomDef,
            instances: [sourceAgent],
            sessionDirectories: [:]
        )
        #expect(checkMissingRoomY.roles.first(where: { $0.roleID == roleB })?.rawDirectory == nil)
    }

    @Test
    func capabilityGatingAndWireBackwardCompatibilityForEnhancements() throws {
        let hostID = UUID(), roleID = UUID(), roomID = UUID()
        let freshSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .followBoundRole)
        let recycleSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .followBoundRole, autoRecycle: true)
        let forkSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(UUID()))

        let plainStart = ManageAgentWorkflows.Operation.start(
            definitionID: UUID(), expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: Date(),
            roleLaunchSpecs: [roleID: freshSpec]
        )
        #expect(!plainStart.requiresEnhancementsCapability)
        #expect(!plainStart.requiresRoomWorkflowCapability)

        let presetStart = ManageAgentWorkflows.Operation.start(
            definitionID: UUID(), expectedRevision: 8, requestID: UUID(), authorizationExpiresAt: Date(),
            presetOptions: .init(commit: true)
        )
        #expect(presetStart.requiresEnhancementsCapability)
        #expect(!presetStart.requiresRoomWorkflowCapability)

        let roomStart = ManageAgentWorkflows.Operation.start(
            definitionID: UUID(), expectedRevision: 8, requestID: UUID(), authorizationExpiresAt: Date(),
            startRoomID: roomID
        )
        #expect(roomStart.requiresEnhancementsCapability)
        #expect(roomStart.requiresRoomWorkflowCapability)

        let recycleStart = ManageAgentWorkflows.Operation.start(
            definitionID: UUID(), expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: Date(),
            roleLaunchSpecs: [roleID: recycleSpec]
        )
        #expect(recycleStart.requiresEnhancementsCapability)

        let forkStart = ManageAgentWorkflows.Operation.start(
            definitionID: UUID(), expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: Date(),
            roleLaunchSpecs: [roleID: forkSpec]
        )
        #expect(forkStart.requiresEnhancementsCapability)

        let recycleRemote = RemoteWorkflowRequest.recycleProvisionedRole(.init(roomID: roomID, runID: UUID(), roleID: roleID, creationID: UUID()))
        #expect(recycleRemote.requiresEnhancementsCapability)
        #expect(ManageAgentWorkflows.Operation.remoteWorkflow(recycleRemote).requiresEnhancementsCapability)

        // Legacy launch spec JSON without mode/forkSource/forkModelPolicy/autoRecycle decodes cleanly.
        let legacySpecJSON = #"{"pluginID":"codex","destination":"followBoundRole"}"#
        let decodedLegacy = try JSONDecoder().decode(AgentWorkflowAgentLaunchSpec.self, from: Data(legacySpecJSON.utf8))
        #expect(decodedLegacy.effectiveMode == .fresh && decodedLegacy.autoRecycle != true && !decodedLegacy.usesEnhancementsFeature)

        // RemoteWorkflowRecycleOutcome enum round-trips.
        for outcome in [
            RemoteWorkflowRecycleOutcome.recycled(detail: "Closed."),
            .skipped(reason: "Busy."),
            .retryLater(reason: "Offline."),
        ] {
            let roundTripped = try JSONDecoder().decode(RemoteWorkflowRecycleOutcome.self, from: JSONEncoder().encode(outcome))
            #expect(roundTripped == outcome)
        }
        // R9: Legacy ManageAgentWorkflows JSON without workflowEnhancementsVersion decodes as nil,
        // while newly constructed requests default to AgentWorkflowWire.enhancementsVersion.
        let legacyReqJSON = #"{"version":17,"operation":{"definitions":{"offset":0}}}"#
        let decodedLegacyReq = try JSONDecoder().decode(ManageAgentWorkflows.self, from: Data(legacyReqJSON.utf8))
        #expect(decodedLegacyReq.workflowEnhancementsVersion == nil)
        let modernReq = ManageAgentWorkflows(.definitions(offset: 0))
        #expect(modernReq.workflowEnhancementsVersion == AgentWorkflowWire.enhancementsVersion)

        var plainDef = try AgentWorkflowScenario.codeReview.definition(hostID: hostID)
        let plainRoleID = plainDef.agents[0].id
        plainDef.setLaunchSpec(freshSpec, for: plainRoleID)
        #expect(!plainDef.usesEnhancementsFeature)
        plainDef.setLaunchSpec(recycleSpec, for: plainRoleID)
        #expect(plainDef.usesEnhancementsFeature)
        plainDef.setLaunchSpec(forkSpec, for: plainRoleID)
        #expect(plainDef.usesEnhancementsFeature)

        // R7 (Round 4): forkCopyBlockedReason round-trips on provisioned role & remote response.
        let blockedRole = AgentWorkflowProvisionedRole(
            roleID: roleID,
            creationID: UUID(),
            pluginID: "antigravity",
            workingDirectory: "/repo",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            forkCopyBlockedReason: "ACP fork timed out."
        )
        let decodedBlockedRole = try JSONDecoder().decode(AgentWorkflowProvisionedRole.self, from: JSONEncoder().encode(blockedRole))
        #expect(decodedBlockedRole.forkCopyBlockedReason == "ACP fork timed out.")
        let blockedResp = RemoteWorkflowResponse(forkCopyBlockedReason: "ACP fork timed out.")
        let decodedBlockedResp = try JSONDecoder().decode(RemoteWorkflowResponse.self, from: JSONEncoder().encode(blockedResp))
        #expect(decodedBlockedResp.forkCopyBlockedReason == "ACP fork timed out.")
        _ = hostID
    }

    // MARK: - Built-in Preset Max Rounds (AC1 / AC2 / AC4)

    @Test
    func presetMaxRoundsNormalizationCodableValidationAndCapabilityGating() throws {
        let hostID = UUID(), roomID = UUID()

        // 1. All looping built-in presets accept 1, custom, default (collapsing to nil), and Int32.max.
        let loopingCases: [(AgentWorkflowScenario, Bool, Int)] = [
            (.feature, false, 30),
            (.bugfix, false, 20),
            (.refactor, false, 20),
            (.performance, false, 20),
            (.hotfix, false, 10),
            (.release, true, 10),
        ]
        for (scenario, publish, expectedDefault) in loopingCases {
            #expect(scenario.defaultMaximumRounds(publish: publish) == expectedDefault)
            #expect(scenario.supportedOptions.contains("max-rounds"))

            let defaultOptions = AgentWorkflowPresetOptions(publish: publish ? true : nil, maximumRounds: expectedDefault)
            let normalizedDefault = try defaultOptions.normalized(for: scenario)
            #expect(normalizedDefault.maximumRounds == nil)
            if !publish {
                #expect(try defaultOptions.normalizedOrNil(for: scenario) == nil)
            } else {
                #expect(try defaultOptions.normalizedOrNil(for: scenario) == AgentWorkflowPresetOptions(publish: true))
            }

            for customValue in [1, 5, AgentWorkflowLoop.maximumAllowedRounds] {
                let customOptions = AgentWorkflowPresetOptions(publish: publish ? true : nil, maximumRounds: customValue)
                let normalizedCustom = try customOptions.normalizedOrNil(for: scenario)
                #expect(normalizedCustom?.maximumRounds == customValue)
                let builtIn = try scenario.builtInDefinition(hostID: hostID, options: customOptions)
                #expect(builtIn.loop?.maximumRounds == customValue)
                try AgentWorkflowWire.validate(builtIn)

                let direct = try scenario.definition(hostID: hostID, publish: publish, maximumRounds: customValue)
                #expect(direct.loop?.maximumRounds == customValue)
                try AgentWorkflowWire.validate(direct)
            }

            // Out-of-range values rejected.
            for invalid in [0, -1, AgentWorkflowLoop.maximumAllowedRounds + 1] {
                #expect(throws: AgentWorkflowError.self) {
                    _ = try AgentWorkflowPresetOptions(publish: publish ? true : nil, maximumRounds: invalid).normalized(for: scenario)
                }
            }
        }

        // 2. Non-looping built-ins (investigation, codeReview, release without publish) reject maximumRounds.
        for scenario in [AgentWorkflowScenario.investigation, .codeReview] {
            #expect(scenario.supportedOptions.isEmpty)
            #expect(throws: AgentWorkflowError.self) {
                _ = try AgentWorkflowPresetOptions(maximumRounds: 5).normalized(for: scenario)
            }
            #expect(throws: AgentWorkflowError.self) {
                _ = try scenario.builtInDefinition(hostID: hostID, options: .init(maximumRounds: 5))
            }
        }
        #expect(throws: AgentWorkflowError.self) {
            _ = try AgentWorkflowPresetOptions(maximumRounds: 5).normalized(for: .release)
        }
        #expect(throws: AgentWorkflowError.self) {
            _ = try AgentWorkflowPresetOptions(publish: false, maximumRounds: 5).normalized(for: .release)
        }

        // 3. Codable backward compatibility: old JSON omits maximumRounds; normalized default omits key on encode.
        let legacyJSON = #"{"commit":true}"#
        let decodedLegacy = try JSONDecoder().decode(AgentWorkflowPresetOptions.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy == AgentWorkflowPresetOptions(commit: true, maximumRounds: nil))
        let encodedDefaultData = try JSONEncoder().encode(try AgentWorkflowPresetOptions(commit: true, maximumRounds: 30).normalized(for: .feature))
        let encodedDefault = try #require(String(bytes: encodedDefaultData, encoding: .utf8))
        #expect(!encodedDefault.contains("maximumRounds"))
        let customRoundTrip = try JSONDecoder().decode(AgentWorkflowPresetOptions.self, from: JSONEncoder().encode(AgentWorkflowPresetOptions(commit: true, maximumRounds: 7)))
        #expect(customRoundTrip == AgentWorkflowPresetOptions(commit: true, maximumRounds: 7))

        // 4. Operation normalization & capability flags: default max rounds does NOT require capability; custom DOES.
        let defaultOp = ManageAgentWorkflows.Operation.start(
            definitionID: AgentWorkflowScenario.feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            authorizationExpiresAt: Date(),
            presetOptions: .init(maximumRounds: 30)
        )
        #expect(!defaultOp.requiresPresetMaxRoundsCapability)
        #expect(!defaultOp.requiresEnhancementsCapability)
        if case let .start(_, _, _, _, _, _, _, _, _, _, _, normalizedPreset, _) = try defaultOp.normalizingStartPresetOptions() {
            #expect(normalizedPreset == nil)
        } else {
            Issue.record("Expected normalized .start operation")
        }

        let commitAndDefaultOp = ManageAgentWorkflows.Operation.start(
            definitionID: AgentWorkflowScenario.feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            authorizationExpiresAt: Date(),
            presetOptions: .init(commit: true, maximumRounds: 30),
            startRoomID: roomID
        )
        #expect(!commitAndDefaultOp.requiresPresetMaxRoundsCapability)
        #expect(commitAndDefaultOp.requiresEnhancementsCapability)
        if case let .start(_, _, _, _, _, _, _, _, _, _, _, normalizedPreset, _) = try commitAndDefaultOp.normalizingStartPresetOptions() {
            #expect(normalizedPreset == AgentWorkflowPresetOptions(commit: true, maximumRounds: nil))
        }

        let customOp = ManageAgentWorkflows.Operation.start(
            definitionID: AgentWorkflowScenario.feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            authorizationExpiresAt: Date(),
            presetOptions: .init(maximumRounds: 5),
            startRoomID: roomID
        )
        #expect(customOp.requiresPresetMaxRoundsCapability)
        #expect(customOp.requiresEnhancementsCapability)

        // Custom (non-built-in) definition with maximumRounds still fails closed on older Hosts.
        let customDefOp = ManageAgentWorkflows.Operation.start(
            definitionID: UUID(),
            expectedRevision: 1,
            requestID: UUID(),
            authorizationExpiresAt: Date(),
            presetOptions: .init(maximumRounds: 5),
            startRoomID: roomID
        )
        #expect(customDefOp.requiresPresetMaxRoundsCapability)
    }
}
