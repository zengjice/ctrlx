import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCore

@Suite("Workflow D2/D3/D5 Directory Lock, Quick-Fill & Ranking Affinity")
struct AgentWorkflowRankingAndDirectoryTests {
    private func makeInstance(
        hostID: UUID,
        sessionID: UUID = UUID(),
        paneUUID: UUID = UUID(),
        serverID: String = "s1",
        pid: Int32,
        paneID: String? = nil,
        roomName: String = "ctrlx",
        tabName: String,
        pluginID: String = "codex",
        directory: String = "/Users/dev/ctrlx",
        readiness: AgentWorkflowReadiness = .ready
    ) -> AgentWorkflowInstance {
        AgentWorkflowInstance(
            hostID: hostID,
            pluginID: pluginID,
            processID: pid,
            processRuntimeID: "rt-\(pid)",
            workspacePane: .init(serverID: serverID, sessionID: sessionID, windowID: UUID(), paneID: paneUUID),
            paneID: paneID ?? "%\(pid)",
            conversationID: UUID().uuidString,
            displayName: "\(roomName) · \(tabName)",
            workingDirectory: directory,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: readiness
        )
    }

    private func makeTwoRoleDefinition(
        hostID: UUID,
        devRoleID: UUID = UUID(),
        revRoleID: UUID = UUID(),
        workingDirectory: String? = nil,
        scenarioID: String? = "feature"
    ) -> (AgentWorkflowDefinition, UUID, UUID) {
        let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRoleID)
        let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRoleID)
        var definition = AgentWorkflowDefinition(
            name: "Feature",
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [.init(source: devNode.id, target: revNode.id)],
            entryNodeID: devNode.id,
            workingDirectory: workingDirectory
        )
        definition.participants = [
            .init(agentInstanceID: devRoleID, name: "Developer"),
            .init(agentInstanceID: revRoleID, name: "Reviewer"),
        ]
        definition.usesRoles = true
        if let scenarioID {
            definition.template = .init(scenarioID: scenarioID, version: 8)
        }
        return (definition, devRoleID, revRoleID)
    }

    @Test("AC5 / D5: main dev on a never-run workflow ALWAYS ranks and matches main review ahead of relay regardless of paneID order, other-workflow history, saved binding, or engine")
    func mainDevMatchesMainReviewAheadOfRelayAcrossAllAdversarialOrdersAndDistractors() throws {
        let hostID = UUID()
        let sessionID = UUID()
        let (baseDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)

        // relay has LOWER paneID (%1), is FIRST in input array, shares the same engine as saved default,
        // has a saved default binding, AND ran with main dev in ANOTHER workflow!
        let relay = makeInstance(
            hostID: hostID,
            sessionID: sessionID,
            pid: 1,
            paneID: "%1",
            roomName: "ctrlx",
            tabName: "relay",
            pluginID: "claude-code",
            directory: "/Users/dev/ctrlx"
        )
        let mainDev = makeInstance(
            hostID: hostID,
            sessionID: sessionID,
            pid: 2,
            paneID: "%2",
            roomName: "ctrlx",
            tabName: "main dev",
            pluginID: "codex",
            directory: "/Users/dev/ctrlx"
        )
        let mainReview = makeInstance(
            hostID: hostID,
            sessionID: sessionID,
            pid: 9,
            paneID: "%9",
            roomName: "ctrlx",
            tabName: "main review",
            pluginID: "codex",
            directory: "/Users/dev/ctrlx"
        )
        let differentDirReview = makeInstance(
            hostID: hostID,
            sessionID: sessionID,
            pid: 3,
            paneID: "%3",
            roomName: "ctrlx",
            tabName: "main review wt",
            pluginID: "claude-code",
            directory: "/Users/dev/ctrlx/.worktrees/other"
        )

        var savedDef = baseDef
        savedDef.bind(relay.target, to: revRole)

        let otherWorkflowRun = AgentWorkflowRecentRun(
            runID: UUID(),
            definitionID: UUID(), // DIFFERENT workflow!
            createdAt: Date(),
            agentIDs: [mainDev.agentID, relay.agentID],
            roleAgentIDs: [:]
        )

        let allOrders: [[AgentWorkflowInstance]] = [
            [relay, mainDev, mainReview, differentDirReview],
            [differentDirReview, mainReview, relay, mainDev],
            [mainDev, relay, differentDirReview, mainReview],
        ]

        for order in allOrders {
            // 1. Prebind from `main dev` must select `main review`, NEVER `relay` and NEVER different-dir review!
            let prebound = AgentWorkflowRoleMatcher.prebindForAgent(
                definition: savedDef,
                target: mainDev.target,
                instances: order,
                occupancy: .known([]),
                homeDirectory: "/Users/dev",
                recentRuns: [otherWorkflowRun]
            )
            #expect(prebound.definition.agentTargets?[devRole] == mainDev.target)
            #expect(prebound.definition.agentTargets?[revRole] == mainReview.target)
            #expect(prebound.unfilledRoleIDs.isEmpty)

            // 2. Manual Picker for Reviewer with `main dev` bound to Developer ranks `main review` #1 and EXCLUDES differentDirReview!
            var working = savedDef
            working.bind(mainDev.target, to: devRole)
            let picker = AgentWorkflowAgentPickerModel.build(
                instances: order,
                definition: working,
                roleID: revRole,
                occupancy: .known([]),
                homeDirectory: "/Users/dev",
                savedDefinition: savedDef,
                historyAnchorAgentID: mainDev.agentID,
                recentRuns: [otherWorkflowRun],
                sameDirectoryOnly: true
            )
            #expect(picker.primaryVisibleInstances.first?.agentID == mainReview.agentID)
            #expect(picker.reasonsByAgentID[mainReview.agentID] == .nameAndRoleMatch)
            #expect(!picker.primaryVisibleInstances.contains { $0.agentID == differentDirReview.agentID })
            #expect(picker.excludedByDirectoryCount == 1)

            // 3. Same-workflow recent partner (Tier 2/3) DOES outrank `main review` (Tier 4)!
            let sameWorkflowRun = AgentWorkflowRecentRun(
                runID: UUID(),
                definitionID: savedDef.id,
                createdAt: Date(),
                agentIDs: [mainDev.agentID, relay.agentID],
                roleAgentIDs: [devRole: mainDev.agentID, revRole: relay.agentID]
            )
            let pickerWithSameWorkflowHistory = AgentWorkflowAgentPickerModel.build(
                instances: order,
                definition: working,
                roleID: revRole,
                occupancy: .known([]),
                homeDirectory: "/Users/dev",
                savedDefinition: savedDef,
                historyAnchorAgentID: mainDev.agentID,
                recentRuns: [sameWorkflowRun, otherWorkflowRun],
                sameDirectoryOnly: true
            )
            #expect(pickerWithSameWorkflowHistory.primaryVisibleInstances.first?.agentID == relay.agentID)
            #expect(pickerWithSameWorkflowHistory.reasonsByAgentID[relay.agentID] == .recentPartnerExactRole)

            // 4. Explicit manual selection for this run (Tier 1) outranks even same-workflow history!
            let pickerWithExplicit = AgentWorkflowAgentPickerModel.build(
                instances: order,
                definition: working,
                roleID: revRole,
                occupancy: .known([]),
                homeDirectory: "/Users/dev",
                savedDefinition: savedDef,
                historyAnchorAgentID: mainDev.agentID,
                explicitSelectedAgentID: mainReview.agentID,
                recentRuns: [sameWorkflowRun],
                sameDirectoryOnly: true
            )
            #expect(pickerWithExplicit.primaryVisibleInstances.first?.agentID == mainReview.agentID)
            #expect(pickerWithExplicit.reasonsByAgentID[mainReview.agentID] == .explicitSelection)
        }
    }

    @Test("AC4 / D3: Directory Quick-Fill never falls back to wrong-directory Agents, leaves unfilled roles as Needs Agent, and Clear roles unlocks switching directory")
    func directoryQuickFillHardExcludesWrongDirectoryAndClearRolesUnlocksSwitch() throws {
        let hostA = UUID()
        let hostB = UUID()
        let (baseDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostA)

        let dirADev = makeInstance(hostID: hostA, pid: 1, tabName: "main dev", directory: "/Users/alice/ctrlx")
        let dirBRev = makeInstance(hostID: hostA, pid: 2, tabName: "wt review", directory: "/Users/alice/ctrlx/.worktrees/wt")
        let hostBAgent = makeInstance(hostID: hostB, pid: 3, tabName: "remote review", directory: "/Users/bob/ctrlx")

        // Directory groups split same tmux session into separate directory groups rather than using pane 0's path.
        let groups = AgentWorkflowRoomGroup.buildDirectoryGroups(
            instances: [dirADev, dirBRev, hostBAgent],
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: [hostA: "/Users/alice", hostB: "/Users/bob"]
        )
        #expect(groups.count == 3)
        let dirAGroup = try #require(groups.first { $0.directory == "/Users/alice/ctrlx" })
        #expect(dirAGroup.instances.map(\.agentID) == [dirADev.agentID])

        // Quick-Fill for dirA binds dirADev and leaves revRole UNFILLED (no fallback to dirBRev or hostBAgent).
        var working = baseDef
        working.bind(dirBRev.target, to: revRole)
        guard case let .planned(plan) = AgentWorkflowRoleMatcher.plan(
            for: working,
            originalDefinition: baseDef,
            room: dirAGroup,
            instances: [dirADev, dirBRev, hostBAgent],
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: [hostA: "/Users/alice", hostB: "/Users/bob"]
        ) else {
            Issue.record("Expected planned result")
            return
        }
        #expect(plan.assignedTargets[devRole] == dirADev.target)
        #expect(plan.assignedTargets[revRole] == nil)
        #expect(plan.unfilledRoleIDs == [revRole])

        AgentWorkflowRoleMatcher.apply(plan, to: &working, instances: [dirADev, dirBRev, hostBAgent])
        #expect(working.agentTargets?[revRole] == nil)

        // Manual picker on Host A hides dirBRev (locked to /Users/alice/ctrlx), while unlocked Host B stays selectable!
        let lockedPicker = AgentWorkflowAgentPickerModel.build(
            instances: [dirADev, dirBRev, hostBAgent],
            definition: working,
            roleID: revRole,
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: [hostA: "/Users/alice", hostB: "/Users/bob"],
            sameDirectoryOnly: true
        )
        #expect(lockedPicker.lockedDirectoryByHostID[hostA] == "~/ctrlx")
        #expect(lockedPicker.referenceDirectory == "/Users/alice/ctrlx")
        #expect(lockedPicker.lockedDirectoryByHostID[hostB] == nil)
        #expect(lockedPicker.excludedByDirectoryCount == 1)
        #expect(lockedPicker.primaryVisibleInstances.map(\.agentID) == [hostBAgent.agentID])

        // Clearing active roles removes the directory lock so dirBRev becomes selectable again (no deadlock).
        _ = AgentWorkflowRoleMatcher.clearAllActiveRoles(in: &working)
        let unlockedPicker = AgentWorkflowAgentPickerModel.build(
            instances: [dirADev, dirBRev, hostBAgent],
            definition: working,
            roleID: devRole,
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: [hostA: "/Users/alice", hostB: "/Users/bob"],
            sameDirectoryOnly: true
        )
        #expect(unlockedPicker.lockedDirectoryByHostID.isEmpty)
        #expect(unlockedPicker.excludedByDirectoryCount == 0)
        #expect(Set(unlockedPicker.primaryVisibleInstances.map(\.agentID)) == Set([dirADev.agentID, dirBRev.agentID, hostBAgent.agentID]))
    }

    @Test("AC5 / D5: Natural display name sorting breaks equal-tier ties instead of raw tmux paneID order")
    func naturalDisplayNameBreaksTiesInsteadOfRawPaneIDOrder() {
        let hostID = UUID()
        let (baseDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        let anchor = makeInstance(hostID: hostID, pid: 50, paneID: "%50", tabName: "alpha dev")
        let agent10 = makeInstance(hostID: hostID, pid: 1, paneID: "%1", tabName: "worker 10")
        let agent2 = makeInstance(hostID: hostID, pid: 99, paneID: "%99", tabName: "worker 2")

        var working = baseDef
        working.bind(anchor.target, to: devRole)
        let picker = AgentWorkflowAgentPickerModel.build(
            instances: [agent10, anchor, agent2],
            definition: working,
            roleID: revRole,
            occupancy: .known([]),
            homeDirectory: "/Users/dev",
            sameDirectoryOnly: true
        )
        // Natural compare puts "worker 2" ahead of "worker 10" despite %99 > %1!
        #expect(picker.primaryVisibleInstances.map(\.agentID) == [agent2.agentID, agent10.agentID])
    }

    @Test("Round 1 #8/#9: prebindForAgent matches dir: group IDs and Quick-Fill preserves explicit Tier 1 manual selection")
    func prebindUsesDirectoryGroupIDAndQuickFillPreservesExplicitManualSelection() throws {
        let hostA = UUID()
        let (baseDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostA)
        let mainDev = makeInstance(hostID: hostA, pid: 1, tabName: "main dev", directory: "/Users/alice/ctrlx")
        let mainReview = makeInstance(hostID: hostA, pid: 2, tabName: "main review", directory: "/Users/alice/ctrlx")
        let relay = makeInstance(hostID: hostA, pid: 3, tabName: "relay", directory: "/Users/alice/ctrlx")
        let otherWt = makeInstance(hostID: hostA, pid: 4, tabName: "wt review", directory: "/Users/alice/ctrlx/.worktrees/wt")

        let dirGroups = AgentWorkflowRoomGroup.buildDirectoryGroups(
            instances: [mainDev, otherWt],
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: [hostA: "/Users/alice"]
        )
        let dirAGroup = try #require(dirGroups.first { $0.directory == "/Users/alice/ctrlx" })

        // #8: prebindForAgent returns `dir:` group ID matching buildDirectoryGroups so StartView exposes Auto-create remaining.
        let prebound = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: baseDef,
            target: mainDev.target,
            instances: [mainDev, otherWt],
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: [hostA: "/Users/alice"]
        )
        #expect(prebound.matchedRoom?.id == dirAGroup.id)
        #expect(prebound.matchedRoom?.id.hasPrefix("dir:") == true)
        #expect(prebound.unfilledRoleIDs == [revRole])

        // #9: Same-directory Quick-Fill preserves user's explicit manual selection (`relay`) instead of overwriting with `main review`.
        let allSameDir = [mainDev, mainReview, relay]
        let sameDirGroup = try #require(AgentWorkflowRoomGroup.buildDirectoryGroups(
            instances: allSameDir,
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: [hostA: "/Users/alice"]
        ).first)
        guard case let .planned(plan) = AgentWorkflowRoleMatcher.plan(
            for: baseDef,
            originalDefinition: baseDef,
            room: sameDirGroup,
            instances: allSameDir,
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: [hostA: "/Users/alice"],
            explicitSelectedAgentIDsByRoleID: [revRole: relay.agentID]
        ) else {
            Issue.record("Expected planned Quick-Fill result")
            return
        }
        #expect(plan.assignedTargets[revRole] == relay.target)
        #expect(plan.assignedTargets[devRole] == mainDev.target)
    }

    @Test("Round 2 #9: Cross-Host Quick-Fill preserves explicit Tier 1 manual selection on Host A while filling remaining roles from Host B")
    func round2CrossHostQuickFillPreservesExplicitManualSelection() throws {
        let hostA = UUID(), hostB = UUID()
        let devRole = UUID(), revRole = UUID()
        let n1 = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "Cross-Host Quick-Fill",
            hostID: hostA,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
        )
        def.usesRoles = true

        let hostADev = makeInstance(hostID: hostA, pid: 1, roomName: "ctrlx", tabName: "main dev", directory: "/Users/alice/repo")
        let hostBDev = makeInstance(hostID: hostB, pid: 2, roomName: "ctrlx", tabName: "main dev", directory: "/Users/bob/repo")
        let hostBRev = makeInstance(hostID: hostB, pid: 3, roomName: "ctrlx", tabName: "main review", directory: "/Users/bob/repo")
        let homes: [UUID: String] = [hostA: "/Users/alice", hostB: "/Users/bob"]
        let all = [hostADev, hostBDev, hostBRev]
        let allowed = Set(all.map(\.agentID))

        let groups = AgentWorkflowRoomGroup.buildDirectoryGroups(
            instances: all,
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: homes
        )
        let hostBGroup = try #require(groups.first { $0.instances.first?.hostID == hostB })

        // Case 1: Host B has 2 candidates; Quick-Fill on Host B MUST keep Host A's explicit dev selection and only fill Reviewer from Host B!
        guard case let .planned(planTwo) = AgentWorkflowRoleMatcher.plan(
            for: def,
            originalDefinition: def,
            room: hostBGroup,
            instances: all,
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: homes,
            allowedAgentIDs: allowed,
            explicitSelectedAgentIDsByRoleID: [devRole: hostADev.agentID]
        ) else {
            Issue.record("Expected planned cross-Host Quick-Fill result")
            return
        }
        #expect(planTwo.assignedTargets[devRole] == hostADev.target)
        #expect(planTwo.assignedTargets[revRole] == hostBRev.target)
        #expect(planTwo.unfilledRoleIDs.isEmpty)

        // Case 2: Host B has only 1 candidate; explicit Host A dev MUST NOT be cleared!
        let oneHostBAll = [hostADev, hostBRev]
        let oneHostBGroup = try #require(AgentWorkflowRoomGroup.buildDirectoryGroups(
            instances: oneHostBAll,
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: homes
        ).first { $0.instances.first?.hostID == hostB })
        guard case let .planned(planOne) = AgentWorkflowRoleMatcher.plan(
            for: def,
            originalDefinition: def,
            room: oneHostBGroup,
            instances: oneHostBAll,
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            homeDirectoriesByHostID: homes,
            allowedAgentIDs: Set(oneHostBAll.map(\.agentID)),
            explicitSelectedAgentIDsByRoleID: [devRole: hostADev.agentID]
        ) else {
            Issue.record("Expected planned cross-Host Quick-Fill result with 1 Host B agent")
            return
        }
        #expect(planOne.assignedTargets[devRole] == hostADev.target)
        #expect(planOne.assignedTargets[revRole] == hostBRev.target)
        #expect(planOne.unfilledRoleIDs.isEmpty)
    }
}
