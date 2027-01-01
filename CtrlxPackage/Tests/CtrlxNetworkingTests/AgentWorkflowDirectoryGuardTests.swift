import CtrlxNetworking
import Foundation
import Testing

struct AgentWorkflowDirectoryGuardTests {
    private func makeInstance(
        hostID: UUID,
        name: String,
        paneID: String,
        directory: String,
        sessionID: UUID = UUID()
    ) -> AgentWorkflowInstance {
        AgentWorkflowInstance(
            id: UUID(),
            hostID: hostID,
            pluginID: "codex",
            processID: 1_234,
            processRuntimeID: "rt-\(paneID)",
            workspacePane: .init(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID()),
            paneID: paneID,
            conversationID: "conv-\(paneID)",
            displayName: name,
            workingDirectory: directory,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
    }

    private func makeTwoRoleDefinition(
        hostID: UUID,
        scenarioID: String? = "feature",
        devRole: UUID = UUID(),
        revRole: UUID = UUID(),
        workingDirectory: String? = nil
    ) -> (AgentWorkflowDefinition, UUID, UUID) {
        let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole, input: .init(text: "Build"))
        let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole, input: .init(text: "Review"))
        var definition = AgentWorkflowDefinition(
            name: "Two role",
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [.init(source: devNode.id, target: revNode.id)],
            entryNodeID: devNode.id,
            participants: [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")],
            workingDirectory: workingDirectory
        )
        definition.usesRoles = true
        if let scenarioID {
            definition.template = .init(scenarioID: scenarioID, version: 1)
        }
        return (definition, devRole, revRole)
    }

    @Test
    func pathNormalizationHandlesAliasesHomeAndStrictlySeparatesWorktrees() {
        #expect(AgentWorkflowDirectoryPath.normalize("/Users/alice/ctrlx/") == "/Users/alice/ctrlx")
        #expect(AgentWorkflowDirectoryPath.normalize("/Users/alice/./ctrlx/../ctrlx/") == "/Users/alice/ctrlx")
        #expect(AgentWorkflowDirectoryPath.normalize("/private/tmp/work/") == "/tmp/work")
        #expect(AgentWorkflowDirectoryPath.normalize("/private/var/folders/a") == "/var/folders/a")
        #expect(AgentWorkflowDirectoryPath.normalize("/private/etc/hosts") == "/etc/hosts")
        #expect(AgentWorkflowDirectoryPath.normalize("~/Projects/ctrlx/", homeDirectory: "/Users/alice/") == "/Users/alice/Projects/ctrlx")
        #expect(AgentWorkflowDirectoryPath.normalize("~", homeDirectory: "/Users/alice") == "/Users/alice")
        // Without target Host home, `~` is never expanded against the local process's home.
        #expect(AgentWorkflowDirectoryPath.normalize("~/Projects/ctrlx/", homeDirectory: nil) == "~/Projects/ctrlx")
        // Main repo vs worktree and parent vs subdirectory are strictly distinct.
        let mainRepo = AgentWorkflowDirectoryPath.normalize("/Users/alice/ctrlx")
        let worktree = AgentWorkflowDirectoryPath.normalize("/Users/alice/ctrlx/.worktrees/performance")
        let subdir = AgentWorkflowDirectoryPath.normalize("/Users/alice/ctrlx/CtrlxPackage")
        #expect(mainRepo != worktree)
        #expect(mainRepo != subdir)
    }

    @Test
    func scenarioEnforcementMatchesApprovedRules() {
        let hostID = UUID()
        let devAgent = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/Users/alice/ctrlx")
        let revAgent = makeInstance(hostID: hostID, name: "Rev", paneID: "%2", directory: "/Users/alice/ctrlx/.worktrees/perf")

        for scenario in [Optional("feature"), Optional("bugfix"), Optional("hotfix"), Optional("refactor"), Optional("performance"), Optional("review-loop"), Optional("code-review"), Optional("release"), Optional("investigation"), nil] {
            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: scenario)
            def.bind(devAgent.target, to: devRole)
            def.bind(revAgent.target, to: revRole)
            let check = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [devAgent, revAgent])
            #expect(check.isStrictScenario, "Expected \(scenario ?? "custom") to enforce strict same working directory")
            #expect(check.hasCrossRoleMismatch)
            #expect(check.hasWarning)
            #expect(check.requiresConfirmation)
            #expect(check.blocksStart)

            // Adding a workflow target directory also blocks mismatching roles.
            def.workingDirectory = "/Users/alice/ctrlx"
            let targeted = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [devAgent, revAgent])
            #expect(targeted.deviatesFromTargetDirectory)
            #expect(targeted.requiresConfirmation)
            #expect(targeted.blocksStart)
        }

        // Cross-Host runs compare directories per Host rather than across different Hosts.
        let hostB = UUID()
        let hostADev = makeInstance(hostID: hostID, name: "Host A Dev", paneID: "%10", directory: "/Users/alice/ctrlx")
        let hostARev = makeInstance(hostID: hostID, name: "Host A Rev", paneID: "%11", directory: "/Users/alice/ctrlx")
        let hostBRev = makeInstance(hostID: hostB, name: "Host B Rev", paneID: "%12", directory: "/Users/bob/ctrlx")
        let hostBDrift = makeInstance(hostID: hostB, name: "Host B Drift", paneID: "%13", directory: "/Users/bob/other")

        var (crossDef, roleA, roleB) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
        crossDef.bind(hostADev.target, to: roleA)
        crossDef.bind(hostBRev.target, to: roleB)
        let crossAligned = AgentWorkflowDirectoryCheck.evaluate(
            definition: crossDef,
            instances: [hostADev, hostBRev],
            homeDirectoriesByHostID: [hostID: "/Users/alice", hostB: "/Users/bob"]
        )
        #expect(!crossAligned.hasCrossRoleMismatch)
        #expect(!crossAligned.blocksStart)

        // Two roles on the SAME remote Host B with different directories still trigger a mismatch.
        let roleC = UUID()
        let nodeC = AgentWorkflowNode(name: "Extra", agentInstanceID: roleC, input: .init(text: "Check"))
        crossDef.nodes.append(nodeC)
        crossDef.edges.append(.init(source: crossDef.nodes[1].id, target: nodeC.id))
        crossDef.participants?.append(.init(agentInstanceID: roleC, name: "Extra"))
        crossDef.bind(hostBDrift.target, to: roleC)
        let crossSameHostMismatch = AgentWorkflowDirectoryCheck.evaluate(
            definition: crossDef,
            instances: [hostADev, hostARev, hostBRev, hostBDrift],
            homeDirectoriesByHostID: [hostID: "/Users/alice", hostB: "/Users/bob"]
        )
        #expect(crossSameHostMismatch.hasCrossRoleMismatch)
        #expect(crossSameHostMismatch.blocksStart)
    }

    @Test
    func singleRoleTargetDeviationAndEquivalentPathsAndOrphanRoles() {
        let hostID = UUID()
        let activeRole = UUID()
        let unusedRole = UUID()
        let activeAgent = makeInstance(hostID: hostID, name: "Solo", paneID: "%1", directory: "/private/tmp/repo/")
        let unusedAgent = makeInstance(hostID: hostID, name: "Orphan", paneID: "%2", directory: "/Users/alice/other")
        let node = AgentWorkflowNode(name: "Work", agentInstanceID: activeRole, input: .init(text: "Go"))
        var def = AgentWorkflowDefinition(
            name: "Solo",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            participants: [.init(agentInstanceID: activeRole, name: "Worker"), .init(agentInstanceID: unusedRole, name: "Unused")],
            workingDirectory: "/tmp/repo"
        )
        def.usesRoles = true
        def.bind(activeAgent.target, to: activeRole)
        def.bind(unusedAgent.target, to: unusedRole)

        // Equivalent `/private/tmp/repo/` == `/tmp/repo`; unused role is excluded.
        let aligned = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [activeAgent, unusedAgent])
        #expect(aligned.roles.count == 1)
        #expect(!aligned.hasWarning)
        #expect(!aligned.requiresConfirmation)

        // Changing target to another path requires confirmation even for a single-role custom workflow.
        def.workingDirectory = "~/other-repo"
        let deviated = AgentWorkflowDirectoryCheck.evaluate(
            definition: def,
            instances: [activeAgent, unusedAgent],
            homeDirectory: "/Users/alice"
        )
        #expect(deviated.deviatesFromTargetDirectory)
        #expect(deviated.requiresConfirmation)
        #expect(deviated.normalizedTargetDirectory == "/Users/alice/other-repo")
    }

    @Test
    func autoCreatePriorityAndUnresolvedExistingRoomAndNewRoomValidation() throws {
        let hostID = UUID()
        let sharedSessionID = UUID()
        let sessionA = AgentWorkflowSessionReference(.init(serverID: "srv-1", sessionID: sharedSessionID, windowID: UUID(), paneID: UUID()))
        let sessionB = AgentWorkflowSessionReference(.init(serverID: "srv-2", sessionID: sharedSessionID, windowID: UUID(), paneID: UUID()))
        let (baseDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature", workingDirectory: "/repo/target")
        var def = baseDef
        // `.newRoom` without role-level `workingDirectory` is valid when workflow target directory is set.
        def.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom), for: devRole)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: sessionA), for: revRole)
        try def.validate()

        // Priority: role explicit > workflow target > existingRoom session directory.
        #expect(def.resolvedWorkingDirectory(for: devRole, in: []) == "/repo/target")
        #expect(def.resolvedWorkingDirectory(for: revRole, in: [], sessionDirectories: [sessionA: "/repo/roomA"]) == "/repo/target")

        // Explicit role override wins over workflow target and triggers deviation.
        def.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: sessionA, workingDirectory: "/repo/override"), for: revRole)
        let checkOverride = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [])
        #expect(checkOverride.deviatesFromTargetDirectory)
        #expect(checkOverride.requiresConfirmation)

        // Without workflow target, `.newRoom` without role dir fails validation.
        def.workingDirectory = nil
        #expect(throws: AgentWorkflowError.self) { try def.validate() }

        // `.existingRoom` matches by `serverID + sessionID` and reports unresolved when absent.
        def.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: sessionA), for: devRole)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: sessionB), for: revRole)
        let unresolved = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [], sessionDirectories: [sessionA: "/repo/a"])
        #expect(unresolved.hasUnresolvedRoles)
        #expect(unresolved.roles.first { $0.roleID == devRole }?.normalizedDirectory == "/repo/a")
        #expect(unresolved.roles.first { $0.roleID == revRole }?.source == AgentWorkflowDirectoryCheck.RoleSource.unresolved)

        let resolvedDifferent = AgentWorkflowDirectoryCheck.evaluate(
            definition: def,
            instances: [],
            sessionDirectories: [sessionA: "/repo/a", sessionB: "/repo/b"]
        )
        #expect(!resolvedDifferent.hasUnresolvedRoles)
        #expect(resolvedDifferent.hasCrossRoleMismatch)
        #expect(resolvedDifferent.requiresConfirmation)
    }

    @Test
    func fingerprintChangesWhenDirectoriesOrRevisionChange() {
        let hostID = UUID()
        let devA = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/repo/a")
        var revB = makeInstance(hostID: hostID, name: "Rev", paneID: "%2", directory: "/repo/b")
        var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
        def.bind(devA.target, to: devRole)
        def.bind(revB.target, to: revRole)

        let checkB = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [devA, revB])
        revB.workingDirectory = "/repo/c"
        let checkC = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [devA, revB])
        #expect(checkB.fingerprint != checkC.fingerprint)

        revB.workingDirectory = "/repo/b"
        def.revision += 1
        let checkNextRev = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [devA, revB])
        #expect(checkB.fingerprint != checkNextRev.fingerprint)
    }

    @Test
    func maxRolesWithLongDirectoriesStayWithinWireResponseBudget() throws {
        let hostID = UUID()
        var nodes: [AgentWorkflowNode] = []
        var edges: [AgentWorkflowEdge] = []
        var participants: [AgentWorkflowParticipant] = []
        var instances: [AgentWorkflowInstance] = []
        var bindings: [UUID: AgentWorkflowTarget] = [:]
        let longPrefix = "/" + String(repeating: "segment/", count: 480)
        for index in 0..<AgentWorkflowWire.maximumNodes {
            let roleID = UUID()
            let dir = "\(longPrefix)wt-\(index)"
            let inst = makeInstance(hostID: hostID, name: "Agent \(index)", paneID: "%\(index + 1)", directory: dir)
            let node = AgentWorkflowNode(name: "Step \(index)", agentInstanceID: roleID, input: .init(text: "Run"))
            if let prev = nodes.last {
                edges.append(.init(source: prev.id, target: node.id))
            }
            nodes.append(node)
            participants.append(.init(agentInstanceID: roleID, name: "Role \(index)"))
            instances.append(inst)
            bindings[roleID] = inst.target
        }
        var def = AgentWorkflowDefinition(
            name: "Max Roles",
            hostID: hostID,
            nodes: nodes,
            edges: edges,
            entryNodeID: nodes[0].id,
            participants: participants,
            workingDirectory: "\(longPrefix)target"
        )
        def.usesRoles = true
        def.agentTargets = bindings
        def.template = .init(scenarioID: "feature", version: 1)

        let fullCheck = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: instances)
        let bounded = fullCheck.boundedForWire()
        #expect(bounded.fingerprint == fullCheck.fingerprint)
        #expect(bounded.roles.count == AgentWorkflowWire.maximumNodes)

        var response = AgentWorkflowResponse(hostID: hostID)
        response.startRejection = AgentWorkflowStartRejection(bounded.rejectionMessage(), directoryMismatch: bounded)
        let encoded = try JSONEncoder().encode(response)
        #expect(encoded.count < AgentWorkflowWire.maximumEncodedBytes)
        let decoded = try JSONDecoder().decode(AgentWorkflowResponse.self, from: encoded)
        #expect(decoded.startRejection?.directoryMismatch?.fingerprint == fullCheck.fingerprint)
    }

    @Test
    func legacyWireAndSessionStateDecodingAndWithPairIdForwarding() throws {
        let defID = UUID()
        let reqID = UUID()
        // Legacy `.start` without `allowDirectoryMismatch` or `confirmedDirectoryFingerprint`.
        let legacyStartJSON = """
        {
          "version": \(AgentWorkflowWire.version),
          "operation": {
            "start": {
              "definitionID": "\(defID.uuidString)",
              "expectedRevision": 1,
              "requestID": "\(reqID.uuidString)",
              "authorizationExpiresAt": 1800000000
            }
          }
        }
        """
        let decodedStart = try JSONDecoder().decode(ManageAgentWorkflows.self, from: Data(legacyStartJSON.utf8))
        guard case let .start(dID, rev, rID, _, _, _, _, _, _, allowMismatch, fp, presetOptions, startRoomID) = decodedStart.operation else {
            Issue.record("Expected .start")
            return
        }
        #expect(dID == defID && rev == 1 && rID == reqID && allowMismatch == nil && fp == nil && presetOptions == nil && startRoomID == nil)

        // Legacy `AgentWorkflowStartRejection` without `directoryMismatch`.
        let legacyRejectionJSON = #"{"message":"Busy","conflicts":[]}"#
        let decodedRejection = try JSONDecoder().decode(AgentWorkflowStartRejection.self, from: Data(legacyRejectionJSON.utf8))
        #expect(decodedRejection.message == "Busy" && decodedRejection.directoryMismatch == nil)

        // `SessionStateMessage` forwards `supportsWorkflowDirectoryGuard`, `supportsWorkflowEnhancements`,
        // `supportsRequiredStartRoomID`, and `supportsPresetMaxRounds` through Codable and `withPairId`.
        let state = SessionStateMessage(
            pairId: "pair-a",
            paneStates: [:],
            homeDirectory: "/Users/alice",
            supportsWorkflowDirectoryGuard: true,
            supportsWorkflowEnhancements: true,
            supportsRequiredStartRoomID: true,
            supportsPresetMaxRounds: true
        )
        let rebound = state.withPairId("pair-b")
        #expect(rebound.pairId == "pair-b")
        #expect(rebound.supportsWorkflowDirectoryGuard == true)
        #expect(rebound.supportsWorkflowEnhancements == true)
        #expect(rebound.supportsRequiredStartRoomID == true)
        #expect(rebound.supportsPresetMaxRounds == true)
        #expect(rebound.homeDirectory == "/Users/alice")
        let roundTripped = try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(rebound))
        #expect(roundTripped.supportsWorkflowDirectoryGuard == true)
        #expect(roundTripped.supportsWorkflowEnhancements == true)
        #expect(roundTripped.supportsRequiredStartRoomID == true)
        #expect(roundTripped.supportsPresetMaxRounds == true)
        let legacyState = SessionStateMessage(pairId: "pair-legacy", paneStates: [:])
        let legacyDecoded = try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(legacyState))
        #expect(legacyDecoded.supportsRequiredStartRoomID == nil)
        #expect(legacyDecoded.supportsPresetMaxRounds == nil)

        // Round 7 #1: `RemoteWorkflowControlAction` preserves optional `expectedWorkingDirectory`
        // through Codable while decoding legacy JSON omitting that field as `nil`.
        let remindWithDir = RemoteWorkflowControlAction.remindStep(prompt: "Continue", expectedWorkingDirectory: "/work/b")
        let remindDecoded = try JSONDecoder().decode(RemoteWorkflowControlAction.self, from: JSONEncoder().encode(remindWithDir))
        #expect(remindDecoded == remindWithDir)
        let checkInWithDir = RemoteWorkflowControlAction.checkIn(prompt: "Status?", expectedWorkingDirectory: "/work/b")
        let checkInDecoded = try JSONDecoder().decode(RemoteWorkflowControlAction.self, from: JSONEncoder().encode(checkInWithDir))
        #expect(checkInDecoded == checkInWithDir)
        let legacyRemindJSON = #"{"remindStep":{"prompt":"Continue"}}"#
        let legacyRemindDecoded = try JSONDecoder().decode(RemoteWorkflowControlAction.self, from: Data(legacyRemindJSON.utf8))
        #expect(legacyRemindDecoded == .remindStep(prompt: "Continue", expectedWorkingDirectory: nil))
        let legacyCheckInJSON = #"{"checkIn":{"prompt":"Status?"}}"#
        let legacyCheckInDecoded = try JSONDecoder().decode(RemoteWorkflowControlAction.self, from: Data(legacyCheckInJSON.utf8))
        #expect(legacyCheckInDecoded == .checkIn(prompt: "Status?", expectedWorkingDirectory: nil))

        // Round 8 #1: `RemoteWorkflowResponse.inputNotWrittenReason` survives Codable while
        // older payloads omitting that field decode as `nil`.
        let rejectedControl = RemoteWorkflowResponse(inputNotWrittenReason: "Directory drifted before submission.")
        let rejectedControlDecoded = try JSONDecoder().decode(RemoteWorkflowResponse.self, from: JSONEncoder().encode(rejectedControl))
        #expect(rejectedControlDecoded.inputNotWrittenReason == "Directory drifted before submission.")
        #expect(rejectedControlDecoded.invocation == nil)
        let legacyResponseDecoded = try JSONDecoder().decode(RemoteWorkflowResponse.self, from: Data("{}".utf8))
        #expect(legacyResponseDecoded.inputNotWrittenReason == nil)
    }

    @Test
    func saveNormalizationTrimsOuterWhitespaceAndDistinguishesExplicitBlankFromOmitted() throws {
        let hostID = UUID()
        let (base, _, _) = makeTwoRoleDefinition(hostID: hostID, workingDirectory: nil)

        // Omitted `nil` does not signal clear intent.
        let omitted = base.normalizingWorkingDirectoryForSave()
        #expect(omitted.definition.workingDirectory == nil && !omitted.clearedByBlankValue)

        // Outer whitespace is trimmed.
        var padded = base
        padded.workingDirectory = "  /Users/alice/ctrlx  "
        let trimmed = padded.normalizingWorkingDirectoryForSave()
        #expect(trimmed.definition.workingDirectory == "/Users/alice/ctrlx" && !trimmed.clearedByBlankValue)
        try trimmed.definition.validate()

        // Explicit blank string normalizes to `nil` and signals clear intent.
        var blank = base
        blank.workingDirectory = "   \t "
        let cleared = blank.normalizingWorkingDirectoryForSave()
        #expect(cleared.definition.workingDirectory == nil && cleared.clearedByBlankValue)
        try cleared.definition.validate()

        // Embedded control characters remain rejected after normalization.
        var control = base
        control.workingDirectory = " /Users/alice/ctrlx\u{0007}bad "
        let normalizedControl = control.normalizingWorkingDirectoryForSave()
        #expect(throws: AgentWorkflowError.self) { try normalizedControl.definition.validate() }
    }
}
