import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
#if os(macOS)
    import AppKit
    import SwiftUI
#endif

@Suite("Agent Workflow Agent Selection, Room Fill & Draft Guard")
struct AgentWorkflowAgentSelectionTests {
    private func makeInstance(
        hostID: UUID,
        sessionID: UUID = UUID(),
        paneUUID: UUID = UUID(),
        serverID: String = "s1",
        pid: Int32,
        roomName: String = "ctrlx",
        tabName: String = "codex",
        pluginID: String = "codex",
        directory: String = "/Users/dev/ctrlx",
        readiness: AgentWorkflowReadiness = .ready,
        capabilityIssue: String? = nil
    ) -> AgentWorkflowInstance {
        AgentWorkflowInstance(
            hostID: hostID,
            pluginID: pluginID,
            processID: pid,
            processRuntimeID: "rt-\(pid)",
            workspacePane: .init(serverID: serverID, sessionID: sessionID, windowID: UUID(), paneID: paneUUID),
            paneID: "%\(pid)",
            conversationID: UUID().uuidString,
            displayName: "\(roomName) · \(tabName)",
            workingDirectory: directory,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: readiness,
            capabilityIssue: capabilityIssue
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
            definition.template = .init(scenarioID: scenarioID, version: 5)
        }
        return (definition, devRoleID, revRoleID)
    }

    @Test("Room groups deduplicate by stable AgentID and degrade cleanly without launchCatalog")
    func roomGroupsDeduplicateAndDegradeWithoutLaunchCatalog() {
        let hostID = UUID()
        let roomA = UUID(), roomB = UUID()
        let sharedPane = UUID()
        let first = makeInstance(hostID: hostID, sessionID: roomA, paneUUID: sharedPane, pid: 10, roomName: "ctrlx", tabName: "codex-1", directory: "/Users/dev/ctrlx")
        // Duplicate of same stable AgentID (hostID + paneUUID) with a different instance UUID.
        let duplicate = makeInstance(hostID: hostID, sessionID: roomA, paneUUID: sharedPane, pid: 10, roomName: "ctrlx", tabName: "codex-dup", directory: "/Users/dev/ctrlx")
        let second = makeInstance(hostID: hostID, sessionID: roomB, pid: 11, roomName: "hearlo", tabName: "claude", pluginID: "claude-code", directory: "/Users/dev/hearlo")

        let groups = AgentWorkflowRoomGroup.buildGroups(
            instances: [first, duplicate, second],
            sessions: [],
            occupancy: .known([]),
            homeDirectory: "/Users/dev"
        )
        #expect(groups.count == 2)
        let ctrlx = groups.first { $0.name == "ctrlx" }
        #expect(ctrlx?.instances.count == 1)
        #expect(ctrlx?.instances.first?.id == first.id)
        #expect(ctrlx?.readyFreeCount == 1)
        #expect(AgentWorkflowRoomGroup.shortenedDisplayPath(ctrlx?.directory, homeDirectory: "/Users/dev") == "~/ctrlx")
    }

    @Test("Room Quick-Fill pauses when occupancy is unknown, then matches preferred engines cleanly when known")
    func roomQuickFillRespectsOccupancyAndPreferredEngines() throws {
        let hostID = UUID()
        let oldRoom = UUID(), targetRoom = UUID()
        let oldCodex = makeInstance(hostID: hostID, sessionID: oldRoom, pid: 1, roomName: "old", tabName: "codex", pluginID: "codex", directory: "/Users/dev/old")
        let oldClaude = makeInstance(hostID: hostID, sessionID: oldRoom, pid: 2, roomName: "old", tabName: "claude", pluginID: "claude-code", directory: "/Users/dev/old")
        let targetClaude = makeInstance(hostID: hostID, sessionID: targetRoom, pid: 3, roomName: "ctrlx", tabName: "claude", pluginID: "claude-code", directory: "/Users/dev/ctrlx")
        let targetCodex = makeInstance(hostID: hostID, sessionID: targetRoom, pid: 4, roomName: "ctrlx", tabName: "codex", pluginID: "codex", directory: "/Users/dev/ctrlx")
        let occupiedCodex = makeInstance(hostID: hostID, sessionID: targetRoom, pid: 5, roomName: "ctrlx", tabName: "busy-codex", pluginID: "codex", directory: "/Users/dev/ctrlx")

        var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        def.bind(oldCodex.target, to: devRole)
        def.bind(oldClaude.target, to: revRole)

        var activeRun = AgentWorkflowRun(definition: def, instances: [occupiedCodex], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        activeRun.status = .running
        let occupancy = AgentWorkflowOccupancy(runs: [AgentWorkflowRunSummary(activeRun, includingAgents: true)])
        let instances = [oldCodex, oldClaude, occupiedCodex, targetClaude, targetCodex]
        let session = AgentWorkflowLaunchCatalog.Session(name: "ctrlx", identity: targetCodex.workspacePane, directory: "/Users/dev/ctrlx")
        let room = try #require(AgentWorkflowRoomGroup.buildGroups(
            instances: instances,
            sessions: [session],
            occupancy: occupancy,
            homeDirectory: "/Users/dev"
        ).first { $0.name == "ctrlx" })

        // Unknown occupancy must pause automatic fill.
        let unknownResult = AgentWorkflowRoleMatcher.plan(
            for: def,
            room: room,
            instances: instances,
            occupancy: .unknown,
            homeDirectory: "/Users/dev"
        )
        #expect(unknownResult == .occupancyUnknown)

        // Known occupancy matches each role to its preferred engine without assigning occupied agents.
        let result = AgentWorkflowRoleMatcher.plan(
            for: def,
            room: room,
            instances: instances,
            occupancy: occupancy,
            homeDirectory: "/Users/dev"
        )
        guard case let .planned(plan) = result else {
            Issue.record("Expected planned match")
            return
        }
        #expect(plan.isComplete)
        #expect(plan.assignedTargets[devRole] == targetCodex.target)
        #expect(plan.assignedTargets[revRole] == targetClaude.target)
    }

    @Test("Partial Room Quick-Fill clears stale bindings for unfilled roles and auto-create follows priority rules")
    func partialRoomFillClearsStaleBindingsAndAutoCreateFollowsPriority() throws {
        let hostID = UUID()
        let oldRoom = UUID(), targetRoom = UUID()
        let oldDev = makeInstance(hostID: hostID, sessionID: oldRoom, pid: 1, roomName: "old", tabName: "dev", pluginID: "codex", directory: "/Users/dev/old")
        let targetDev = makeInstance(hostID: hostID, sessionID: targetRoom, pid: 2, roomName: "ctrlx", tabName: "dev", pluginID: "codex", directory: "/Users/dev/ctrlx")

        var (saved, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        saved.bind(oldDev.target, to: devRole)
        let savedRevSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "claude-code",
            providerID: "custom-claude",
            modelSelection: .init(model: "claude-opus-4-6", effort: "high"),
            destination: .followBoundRole
        )
        saved.setLaunchSpec(savedRevSpec, for: revRole)

        var working = saved
        let instances = [oldDev, targetDev]
        let session = AgentWorkflowLaunchCatalog.Session(name: "ctrlx", identity: targetDev.workspacePane, directory: "/Users/dev/ctrlx")
        let room = try #require(AgentWorkflowRoomGroup.buildGroups(
            instances: instances,
            sessions: [session],
            occupancy: .known([]),
            homeDirectory: "/Users/dev"
        ).first { $0.name == "ctrlx" })

        guard
            case let .planned(plan) = AgentWorkflowRoleMatcher.plan(
                for: working,
                originalDefinition: saved,
                room: room,
                instances: instances,
                occupancy: .known([]),
                homeDirectory: "/Users/dev"
            ) else {
            Issue.record("Expected partial plan")
            return
        }
        #expect(!plan.isComplete)
        #expect(plan.assignedTargets[devRole] == targetDev.target)
        #expect(plan.unfilledRoleIDs == [revRole])

        AgentWorkflowRoleMatcher.apply(plan, to: &working)
        // Unfilled role MUST have BOTH target and launchSpec cleared so stale bindings cannot leak.
        #expect(working.agentTargets?[revRole] == nil)
        #expect(working.launchSpec(for: revRole) == nil)
        #expect(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: working, instances: instances) == [revRole])

        // Priority 1: reuse existing valid auto-create spec (retaining provider & model).
        let engines: [AgentWorkflowLaunchCatalog.Engine] = [
            .init(id: "claude-code", name: "Claude", providers: [.init(id: "custom-claude", name: "Custom"), .init(id: "default", name: "Default")], defaultProviderID: "default"),
            .init(id: "codex", name: "Codex", providers: [.init(id: "openai", name: "OpenAI")], defaultProviderID: "openai"),
        ]
        let reused = AgentWorkflowRoleMatcher.autoCreateSpec(
            for: revRole,
            originalDefinition: saved,
            instances: instances,
            room: room,
            engines: engines
        )
        #expect(reused?.pluginID == "claude-code")
        #expect(reused?.providerID == "custom-claude")
        #expect(reused?.modelSelection == .init(model: "claude-opus-4-6", effort: "high"))
        #expect(reused?.destination == .existingRoom)
        #expect(reused?.session == room.sessionReference)

        // Priority 2: when no valid saved auto-create spec exists, use original live engine + Host default provider.
        let origRevLive = makeInstance(hostID: hostID, sessionID: oldRoom, pid: 9, roomName: "old", tabName: "rev", pluginID: "codex", directory: "/Users/dev/old")
        var savedLive = saved
        savedLive.bind(origRevLive.target, to: revRole)
        let fallback = AgentWorkflowRoleMatcher.autoCreateSpec(
            for: revRole,
            originalDefinition: savedLive,
            instances: instances + [origRevLive],
            room: room,
            engines: engines
        )
        #expect(fallback?.pluginID == "codex")
        #expect(fallback?.providerID == "openai")
        #expect(fallback?.modelSelection == nil)

        // Priority 3: missing/unavailable engine returns nil (requiring manual selection).
        let unavailableEngines: [AgentWorkflowLaunchCatalog.Engine] = [
            .init(id: "codex", name: "Codex", unavailableReason: "Not installed"),
        ]
        let none = AgentWorkflowRoleMatcher.autoCreateSpec(
            for: revRole,
            originalDefinition: savedLive,
            instances: instances + [origRevLive],
            room: room,
            engines: unavailableEngines
        )
        #expect(none == nil)
    }

    @Test("Swap and Reset preserve both live targets and auto-create launchSpecs consistently")
    func swapAndResetHandleTargetsAndAutoCreateSpecs() {
        let hostID = UUID()
        let dev = makeInstance(hostID: hostID, pid: 1, roomName: "ctrlx", tabName: "dev")
        var (saved, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        let spec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .followBoundRole)
        saved.bind(dev.target, to: devRole)
        saved.setLaunchSpec(spec, for: revRole)

        var working = saved
        #expect(AgentWorkflowRoleMatcher.swapTwoActiveRoles(in: &working))
        #expect(working.agentTargets?[devRole] == nil)
        #expect(working.launchSpec(for: devRole) == spec)
        #expect(working.agentTargets?[revRole] == dev.target)
        #expect(working.launchSpec(for: revRole) == nil)

        AgentWorkflowRoleMatcher.resetRoles(in: &working, to: saved)
        #expect(working.agentTargets == saved.agentTargets)
        #expect(working.agentLaunchSpecs == saved.agentLaunchSpecs)
    }

    @Test("Picker model prioritizes same-directory recommendations only when occupancy is known and groups remaining by Room")
    func pickerModelGroupsByRoomAndGuardsRecommendationsOnOccupancy() {
        let hostID = UUID()
        let roomA = UUID(), roomB = UUID()
        let devA = makeInstance(hostID: hostID, sessionID: roomA, pid: 1, roomName: "ctrlx", tabName: "dev", pluginID: "codex", directory: "/private/tmp/ctrlx")
        let revA = makeInstance(hostID: hostID, sessionID: roomA, pid: 2, roomName: "ctrlx", tabName: "rev", pluginID: "claude-code", directory: "/tmp/ctrlx")
        let busyA = makeInstance(hostID: hostID, sessionID: roomA, pid: 3, roomName: "ctrlx", tabName: "busy", pluginID: "codex", directory: "/tmp/ctrlx", readiness: .busy)
        let otherB = makeInstance(hostID: hostID, sessionID: roomB, pid: 4, roomName: "hearlo", tabName: "codex", pluginID: "codex", directory: "/Users/dev/hearlo")
        let extraB = makeInstance(hostID: hostID, sessionID: roomB, pid: 5, roomName: "hearlo", tabName: "extra", pluginID: "codex", directory: "/Users/dev/hearlo")

        var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        def.bind(devA.target, to: devRole)
        def.bind(otherB.target, to: revRole)

        let instances = [devA, revA, busyA, otherB, extraB]
        // Unknown occupancy: no automatic recommendations, manual room grouping still lists ready candidates.
        let unknownModel = AgentWorkflowAgentPickerModel.build(
            instances: instances,
            definition: def,
            roleID: revRole,
            occupancy: .unknown,
            homeDirectory: "/Users/dev"
        )
        #expect(unknownModel.recommended.isEmpty)
        #expect(!unknownModel.occupancyKnown)
        #expect(unknownModel.roomSections.flatMap(\.instances).map(\.agentID).contains(revA.agentID))
        #expect(unknownModel.unavailableOrOccupied.map(\.agentID) == [busyA.agentID])
        #expect(AgentWorkflowRoleMatcher.sameDirectorySuggestion(
            for: revRole, definition: def, instances: instances, occupancy: .unknown, homeDirectory: "/Users/dev"
        ) == nil)

        // Known occupancy: D3 hard same-directory filter (default `sameDirectoryOnly: true`) excludes `otherB` & `extraB`
        // so ONLY same-directory `revA` appears; explicit `sameDirectoryOnly: false` shows cross-dir candidates too.
        let knownModel = AgentWorkflowAgentPickerModel.build(
            instances: instances,
            definition: def,
            roleID: revRole,
            occupancy: .known([]),
            homeDirectory: "/Users/dev"
        )
        #expect(knownModel.primaryVisibleInstances.map(\.agentID) == [revA.agentID])
        #expect(knownModel.recommended.map(\.agentID) == [revA.agentID])
        #expect(knownModel.excludedByDirectoryCount == 2)
        let unfilteredModel = AgentWorkflowAgentPickerModel.build(
            instances: instances,
            definition: def,
            roleID: revRole,
            occupancy: .known([]),
            homeDirectory: "/Users/dev",
            sameDirectoryOnly: false
        )
        #expect(unfilteredModel.recommended.map(\.agentID) == [revA.agentID, otherB.agentID])
        #expect(unfilteredModel.roomSections.map(\.roomName) == ["hearlo"])
        #expect(unfilteredModel.roomSections.flatMap(\.instances).map(\.agentID) == [extraB.agentID])
        #expect(unfilteredModel.availablePluginIDs == ["claude-code", "codex"])
        #expect(AgentWorkflowRoleMatcher.sameDirectorySuggestion(
            for: revRole, definition: def, instances: instances, occupancy: .known([]), homeDirectory: "/Users/dev"
        )?.agentID == revA.agentID)
    }

    @Test("Navigation guards dirty start drafts on config/host switch, queues notifications, and keeps dual navigations isolated")
    @MainActor
    func navigationDraftGuardQueuesNotificationsAndIsolatesInstances() async {
        let hostID = UUID(), defA = UUID(), defB = UUID(), runID = UUID()
        let mainNav = AgentWorkflowNavigation()
        let standaloneNav = AgentWorkflowNavigation()

        mainNav.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
        standaloneNav.applyNavigationImmediately(to: [.host("remote-1")])

        var cleanupCount = 0
        mainNav.activeStartDraft = .init(route: "local", hostID: hostID, definitionID: defA, hasUncommittedChanges: true, hasUnconfirmedStart: false)
        mainNav.pendingStartDraftCleanup = { cleanupCount += 1 }

        // User switching to another configuration or Host is held pending confirmation.
        mainNav.requestNavigation(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defB)], source: .userSelection)
        #expect(mainNav.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
        #expect(mainNav.pendingUserNavigation?.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: defB)])
        #expect(standaloneNav.path == [.host("remote-1")])

        mainNav.cancelPendingUserNavigation()
        #expect(mainNav.pendingUserNavigation == nil)
        #expect(cleanupCount == 0)

        // Incoming external notification while draft is dirty is queued instead of overwriting the draft.
        mainNav.open(.init(hostID: hostID, runID: runID, eventID: UUID()), route: "local", source: .externalNotification)
        #expect(mainNav.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
        #expect(mainNav.queuedExternalNavigation?.path == [.host("local"), .run(route: "local", hostID: hostID, id: runID)])

        // Switching Host while dirty triggers user confirmation; confirming runs cleanup & navigates.
        mainNav.openHost(route: "remote-1", source: .userSelection)
        #expect(mainNav.pendingUserNavigation?.path == [.host("remote-1")])
        await mainNav.confirmPendingUserNavigation()
        #expect(cleanupCount == 1)
        #expect(mainNav.path == [.host("remote-1")])
        #expect(mainNav.activeStartDraft == nil)

        // Unconfirmed start keeps draft blocked and queues notifications until resolved.
        mainNav.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
        mainNav.activeStartDraft = .init(route: "local", hostID: hostID, definitionID: defA, hasUncommittedChanges: false, hasUnconfirmedStart: true)
        mainNav.open(.init(hostID: hostID, runID: runID, eventID: UUID()), route: "local", source: .externalNotification)
        #expect(mainNav.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
        #expect(mainNav.queuedExternalNavigation?.path == [.host("local"), .run(route: "local", hostID: hostID, id: runID)])
        // Standalone navigation remained completely unaffected throughout.
        #expect(standaloneNav.path == [.host("remote-1")])
    }

    @Test("Finding #7: Edit reload selectively merges modified roles, preserves untouched edits/default task, and blocks duplicate AgentIDs")
    func editReloadMergeEnforcesMutualExclusionAndPreservesNewRoles() throws {
        let hostID = UUID()
        let dev = makeInstance(hostID: hostID, pid: 1, roomName: "ctrlx", tabName: "dev", pluginID: "codex")
        let dev2 = makeInstance(hostID: hostID, pid: 10, roomName: "ctrlx", tabName: "dev-2", pluginID: "codex")
        let rev = makeInstance(hostID: hostID, pid: 2, roomName: "ctrlx", tabName: "rev", pluginID: "claude-code")
        let rev2 = makeInstance(hostID: hostID, pid: 20, roomName: "ctrlx", tabName: "rev-2", pluginID: "claude-code")
        let qa = makeInstance(hostID: hostID, pid: 3, roomName: "ctrlx", tabName: "qa", pluginID: "codex")

        // Direction 1: saved live -> draft ONLY switched revRole to Auto-create -> Edit updated devRole to dev2,
        // changed default task, and added qaRole. Untouched devRole's edit must NOT be overwritten!
        let (savedLiveBase, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        var savedLive = savedLiveBase
        savedLive.bind(dev.target, to: devRole)
        savedLive.bind(rev.target, to: revRole)

        var draftToAuto = savedLive
        let autoSpec = AgentWorkflowAgentLaunchSpec(pluginID: "claude-code", destination: .followBoundRole)
        draftToAuto.setLaunchSpec(autoSpec, for: revRole)

        var reloadedWithNewRole = savedLive
        reloadedWithNewRole.bind(dev2.target, to: devRole)
        reloadedWithNewRole.initialInput = .init(text: "Updated default task from Edit")
        let qaRole = UUID()
        let qaNode = AgentWorkflowNode(name: "QA", agentInstanceID: qaRole)
        reloadedWithNewRole.nodes.append(qaNode)
        reloadedWithNewRole.edges.append(.init(source: reloadedWithNewRole.nodes[1].id, target: qaNode.id))
        reloadedWithNewRole.participants?.append(.init(agentInstanceID: qaRole, name: "QA"))
        reloadedWithNewRole.bind(qa.target, to: qaRole)

        let merged1 = AgentWorkflowRoleMatcher.mergeDraftRoles(
            draftTargets: draftToAuto.agentTargets,
            draftLaunchSpecs: draftToAuto.agentLaunchSpecs,
            modifiedRoleIDs: [revRole],
            unfilledRoleIDs: [],
            into: reloadedWithNewRole
        )
        #expect(merged1.conflictedRoleIDs.isEmpty)
        #expect(merged1.unfilledRoleIDs.isEmpty)
        #expect(merged1.definition.agentTargets?[revRole] == nil)
        #expect(merged1.definition.launchSpec(for: revRole) == autoSpec)
        #expect(merged1.definition.agentTargets?[devRole] == dev2.target)
        #expect(merged1.definition.agentTargets?[qaRole] == qa.target)
        _ = try reloadedWithNewRole.applyingRoleOverrides(
            bindings: merged1.definition.agentTargets,
            launchSpecs: merged1.definition.agentLaunchSpecs
        )

        // Direction 2: saved Auto-create -> draft switched revRole to live rev2 -> Edit returned.
        var savedAuto = savedLiveBase
        savedAuto.bind(dev.target, to: devRole)
        savedAuto.setLaunchSpec(autoSpec, for: revRole)

        var draftToLive = savedAuto
        draftToLive.bind(rev2.target, to: revRole)

        let merged2 = AgentWorkflowRoleMatcher.mergeDraftRoles(
            draftTargets: draftToLive.agentTargets,
            draftLaunchSpecs: draftToLive.agentLaunchSpecs,
            modifiedRoleIDs: [revRole],
            unfilledRoleIDs: [],
            into: savedAuto
        )
        #expect(merged2.conflictedRoleIDs.isEmpty)
        #expect(merged2.definition.agentTargets?[revRole] == rev2.target)
        #expect(merged2.definition.launchSpec(for: revRole) == nil)
        _ = try savedAuto.applyingRoleOverrides(
            bindings: merged2.definition.agentTargets,
            launchSpecs: merged2.definition.agentLaunchSpecs
        )

        // Direction 3 (Round 2 #7): draft temporarily bound devRole -> qa; Edit added qaRole -> qa.
        // Duplicate AgentID must be blocked by clearing devRole into conflictedRoleIDs & unfilledRoleIDs!
        var draftConflicting = savedLive
        draftConflicting.bind(qa.target, to: devRole)
        let mergedConflict = AgentWorkflowRoleMatcher.mergeDraftRoles(
            draftTargets: draftConflicting.agentTargets,
            draftLaunchSpecs: draftConflicting.agentLaunchSpecs,
            modifiedRoleIDs: [devRole],
            unfilledRoleIDs: [],
            into: reloadedWithNewRole
        )
        #expect(mergedConflict.conflictedRoleIDs == [devRole])
        #expect(mergedConflict.unfilledRoleIDs == [devRole])
        #expect(mergedConflict.definition.agentTargets?[devRole] == nil)
        #expect(mergedConflict.definition.launchSpec(for: devRole) == nil)
        #expect(mergedConflict.definition.agentTargets?[qaRole] == qa.target)
        #expect(mergedConflict.definition.agentTargets?[revRole] == rev.target)
        let boundAgentIDs = mergedConflict.definition.agentTargets?.values.map(\.agentID) ?? []
        #expect(Set(boundAgentIDs).count == boundAgentIDs.count)
    }

    @Test("Finding #10: Room Quick-Fill reserves AgentIDs already bound to inactive roles so definition validation passes")
    func roomQuickFillExcludesInactiveRoleBindings() throws {
        let hostID = UUID()
        let roomID = UUID()
        let inactiveAgent = makeInstance(hostID: hostID, sessionID: roomID, pid: 1, roomName: "ctrlx", tabName: "inactive-codex", pluginID: "codex")
        let freeAgent = makeInstance(hostID: hostID, sessionID: roomID, pid: 2, roomName: "ctrlx", tabName: "free-codex", pluginID: "codex")

        let (base, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        let unusedRole = UUID()
        var def = base
        def.participants?.append(.init(agentInstanceID: unusedRole, name: "Unused"))
        def.bind(inactiveAgent.target, to: unusedRole)

        let instances = [inactiveAgent, freeAgent]
        let room = try #require(AgentWorkflowRoomGroup.buildGroups(
            instances: instances,
            sessions: [.init(name: "ctrlx", identity: inactiveAgent.workspacePane, directory: "/Users/dev/ctrlx")],
            occupancy: .known([]),
            homeDirectory: "/Users/dev"
        ).first)

        guard
            case let .planned(plan) = AgentWorkflowRoleMatcher.plan(
                for: def,
                room: room,
                instances: instances,
                occupancy: .known([]),
                homeDirectory: "/Users/dev"
            ) else {
            Issue.record("Expected planned fill")
            return
        }
        #expect(!plan.assignedTargets.values.contains(inactiveAgent.target))
        #expect(plan.assignedTargets[devRole] == freeAgent.target)
        #expect(plan.unfilledRoleIDs == [revRole])

        AgentWorkflowRoleMatcher.apply(plan, to: &def)
        try def.validate()
    }

    @Test("Finding #16: Same-directory suggestion skips roles already matching explicit target directory and never recommends a role's own Agent")
    func sameDirectorySuggestionSkipsAlignedTargetRoleAndOwnAgent() {
        let hostID = UUID()
        let roomA = UUID(), roomB = UUID()
        let devInTarget = makeInstance(hostID: hostID, sessionID: roomA, pid: 1, roomName: "ctrlx", tabName: "dev", pluginID: "codex", directory: "/Users/dev/ctrlx")
        let revOffTarget = makeInstance(hostID: hostID, sessionID: roomB, pid: 2, roomName: "hearlo", tabName: "rev", pluginID: "claude-code", directory: "/Users/dev/hearlo")
        let freeInTarget = makeInstance(hostID: hostID, sessionID: roomA, pid: 3, roomName: "ctrlx", tabName: "rev-free", pluginID: "claude-code", directory: "/Users/dev/ctrlx")

        var (def, devRole, revRole) = makeTwoRoleDefinition(
            hostID: hostID,
            workingDirectory: "/Users/dev/ctrlx"
        )
        def.bind(devInTarget.target, to: devRole)
        def.bind(revOffTarget.target, to: revRole)

        let instances = [devInTarget, revOffTarget, freeInTarget]
        // Dev already matches explicit workflow target directory -> must NOT receive a suggestion.
        #expect(AgentWorkflowRoleMatcher.sameDirectorySuggestion(
            for: devRole, definition: def, instances: instances, occupancy: .known([]), homeDirectory: "/Users/dev"
        ) == nil)
        // Rev deviates from target directory -> receives freeInTarget (never revOffTarget or devInTarget).
        let revSuggestion = AgentWorkflowRoleMatcher.sameDirectorySuggestion(
            for: revRole, definition: def, instances: instances, occupancy: .known([]), homeDirectory: "/Users/dev"
        )
        #expect(revSuggestion?.agentID == freeInTarget.agentID)
        #expect(revSuggestion?.agentID != revOffTarget.agentID)
    }

    @Test("Findings #8/#15: iOS direct tab entry syncs default Host, starts from empty path, and handles notifications and per-Agent sheet")
    @MainActor
    func iosWorkflowTabRoutingCoversDirectEntryStartNotificationAndAgentSheet() async throws {
        let hostID = UUID(), defID = UUID(), runID = UUID()
        let nav = AgentWorkflowNavigation()
        let sheetNav = AgentWorkflowNavigation()

        // Single-Host direct Workflows tab entry syncs `.host("mac-1")`.
        IOSWorkflowTabRouting.syncHostForDirectTabEntry(navigation: nav, hosts: [("mac-1", true)])
        #expect(nav.path == [.host("mac-1")])

        // Unique connected Host among multiple Hosts syncs that online Host.
        let multiNav = AgentWorkflowNavigation()
        IOSWorkflowTabRouting.syncHostForDirectTabEntry(navigation: multiNav, hosts: [("mac-offline", false), ("mac-online", true)])
        #expect(multiNav.path == [.host("mac-online")])

        // Starting directly from an empty path (defense-in-depth for #8) navigates to `.run`.
        let emptyNav = AgentWorkflowNavigation()
        let node = AgentWorkflowNode(name: "Run", agentInstanceID: UUID())
        let def = AgentWorkflowDefinition(id: defID, name: "Quick", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
        let startedRun = AgentWorkflowRun(id: runID, definition: def, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        let endpoint = AgentWorkflowEndpoint(id: "mac-1", name: "Mac 1", connected: { true }, supported: { true }) { _ in
            var response = AgentWorkflowResponse(hostID: hostID)
            response.run = .init(startedRun, currentInstances: [])
            return response
        }
        _ = try await emptyNav.startRun(
            .start(definitionID: defID, expectedRevision: def.revision, requestID: UUID(), authorizationExpiresAt: Date().addingTimeInterval(3_600), initialInput: .init(), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
            endpoint: endpoint,
            hostID: hostID,
            configurationID: defID,
            fromSplitSidebar: false
        )
        #expect(emptyNav.path == [.host("mac-1"), .run(route: "mac-1", hostID: hostID, id: runID)])

        // Notification routing for paired vs unpaired Host.
        let notifOK = IOSWorkflowTabRouting.openWorkflowNotification(
            target: .init(hostID: hostID, runID: runID, eventID: UUID()),
            pairID: "mac-1",
            pairedHostIDs: ["mac-1"],
            navigation: nav
        )
        #expect(notifOK.tab == .workflows)
        #expect(notifOK.issue == nil)
        #expect(nav.path == [.host("mac-1"), .run(route: "mac-1", hostID: hostID, id: runID)])

        let notifMissing = IOSWorkflowTabRouting.openWorkflowNotification(
            target: .init(hostID: hostID, runID: runID, eventID: UUID()),
            pairID: "removed-mac",
            pairedHostIDs: ["mac-1"],
            navigation: nav
        )
        #expect(notifMissing.tab == nil)
        #expect(notifMissing.issue != nil)

        // Per-Agent sheet stays isolated and "All Workflows" routes back to main Workflows tab.
        let pane = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        IOSWorkflowTabRouting.openAgentSheet(sheetNavigation: sheetNav, pane: pane, route: "mac-1")
        #expect(sheetNav.path == [.host("mac-1"), .agent(route: "mac-1", pane: pane)])
        let allTab = IOSWorkflowTabRouting.completeAgentSheetAllWorkflows(route: "mac-1", mainNavigation: nav)
        #expect(allTab == .workflows)
        #expect(nav.path == [.host("mac-1")])
    }

    @Test("Findings #5/#9: Async auto-create rejects stale Room/generation responses and supports empty shell-only Rooms")
    func asyncAutoCreateRejectsStaleRoomResponsesAndSupportsEmptyRooms() throws {
        let hostID = UUID()
        let roomAIdentity = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let roomBIdentity = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let devOld = makeInstance(hostID: hostID, pid: 1, roomName: "old", tabName: "dev", pluginID: "codex", directory: "/Users/dev/old")
        let revOld = makeInstance(hostID: hostID, pid: 2, roomName: "old", tabName: "rev", pluginID: "claude-code", directory: "/Users/dev/old")
        let (base, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        var saved = base
        saved.bind(devOld.target, to: devRole)
        saved.bind(revOld.target, to: revRole)

        // Finding #9: Empty shell-only Rooms (no live Agents) appear when launchCatalog sessions are included.
        let sessions: [AgentWorkflowLaunchCatalog.Session] = [
            .init(name: "shell-room-a", identity: roomAIdentity, directory: "/Users/dev/room-a"),
            .init(name: "shell-room-b", identity: roomBIdentity, directory: "/Users/dev/room-b"),
        ]
        let groups = AgentWorkflowRoomGroup.buildGroups(
            instances: [devOld, revOld],
            sessions: sessions,
            occupancy: .known([]),
            homeDirectory: "/Users/dev",
            includeEmptySessions: true
        )
        let roomA = try #require(groups.first { $0.name == "shell-room-a" })
        let roomB = try #require(groups.first { $0.name == "shell-room-b" })
        #expect(roomA.instances.isEmpty && roomB.instances.isEmpty)

        let engines: [AgentWorkflowLaunchCatalog.Engine] = [
            .init(id: "codex", name: "Codex", providers: [.init(id: "openai", name: "OpenAI")], defaultProviderID: "openai"),
            .init(id: "claude-code", name: "Claude", providers: [.init(id: "anthropic", name: "Anthropic")], defaultProviderID: "anthropic"),
        ]

        // User selected Room A (generation 1), started async auto-create, then switched to Room B (generation 2) before A returned.
        let ticketA = AgentWorkflowRoleMatcher.AutoCreateTicket(roomID: roomA.id, generation: 1)
        var working = saved
        AgentWorkflowRoleMatcher.clearAssignment(for: devRole, in: &working)
        AgentWorkflowRoleMatcher.clearAssignment(for: revRole, in: &working)

        // Out-of-order / stale response for Room A must be rejected cleanly and NOT configure Room B's roles into Room A.
        let staleResult = AgentWorkflowRoleMatcher.applyAutoCreateRemaining(
            ticket: ticketA,
            currentRoomID: roomB.id,
            currentGeneration: 2,
            unfilledRoleIDs: [devRole, revRole],
            room: roomA,
            originalDefinition: saved,
            instances: [devOld, revOld],
            engines: engines,
            to: &working
        )
        #expect(!staleResult.applied)
        #expect(working.launchSpec(for: devRole) == nil)
        #expect(working.launchSpec(for: revRole) == nil)

        // Stale generation even on the same Room (e.g., user clicked Reset or Swap or manually bound) must also be rejected.
        let staleGenResult = AgentWorkflowRoleMatcher.applyAutoCreateRemaining(
            ticket: ticketA,
            currentRoomID: roomA.id,
            currentGeneration: 3,
            unfilledRoleIDs: [devRole, revRole],
            room: roomA,
            originalDefinition: saved,
            instances: [devOld, revOld],
            engines: engines,
            to: &working
        )
        #expect(!staleGenResult.applied)

        // Matching ticket for Room B applies auto-create cleanly into Room B.
        let ticketB = AgentWorkflowRoleMatcher.AutoCreateTicket(roomID: roomB.id, generation: 2)
        let validResult = AgentWorkflowRoleMatcher.applyAutoCreateRemaining(
            ticket: ticketB,
            currentRoomID: roomB.id,
            currentGeneration: 2,
            unfilledRoleIDs: [devRole, revRole],
            room: roomB,
            originalDefinition: saved,
            instances: [devOld, revOld],
            engines: engines,
            to: &working
        )
        #expect(validResult.applied)
        #expect(validResult.filledCount == 2)
        #expect(validResult.stillUnfilled.isEmpty)
        #expect(working.launchSpec(for: devRole)?.session == roomB.sessionReference)
        #expect(working.launchSpec(for: revRole)?.session == roomB.sessionReference)
    }

    @Test("Round 2 #5: Auto-create remaining re-resolves refreshed Room session directory over pre-catalog instance fallback")
    func autoCreateRemainingUsesRefreshedRoomDirectoryOverFallback() throws {
        let hostID = UUID()
        let sharedSessionID = UUID()
        let devInSubdir = makeInstance(
            hostID: hostID,
            sessionID: sharedSessionID,
            pid: 1,
            roomName: "repo",
            tabName: "dev",
            pluginID: "codex",
            directory: "/Users/dev/repo/subdir"
        )
        let (base, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        var saved = base
        saved.bind(devInSubdir.target, to: devRole)

        // Before launchCatalog loads, Room group falls back to the instance's working directory.
        let initialGroups = AgentWorkflowRoomGroup.buildGroups(
            instances: [devInSubdir],
            sessions: [],
            occupancy: .known([]),
            homeDirectory: "/Users/dev",
            includeEmptySessions: true
        )
        let staleRoom = try #require(initialGroups.first)
        #expect(staleRoom.directory == "/Users/dev/repo/subdir")

        // After launchCatalog loads, the Room's canonical session directory is the repo root.
        let refreshedSession = AgentWorkflowLaunchCatalog.Session(
            name: "repo",
            identity: WorkspacePaneIdentity(serverID: "s1", sessionID: sharedSessionID, windowID: UUID(), paneID: UUID()),
            directory: "/Users/dev/repo"
        )
        let refreshedGroups = AgentWorkflowRoomGroup.buildGroups(
            instances: [devInSubdir],
            sessions: [refreshedSession],
            occupancy: .known([]),
            homeDirectory: "/Users/dev",
            includeEmptySessions: true
        )
        let latestRoom = try #require(refreshedGroups.first { $0.id == staleRoom.id })
        #expect(latestRoom.directory == "/Users/dev/repo")

        let engines: [AgentWorkflowLaunchCatalog.Engine] = [
            .init(id: "codex", name: "Codex", providers: [.init(id: "openai", name: "OpenAI")], defaultProviderID: "openai"),
            .init(id: "claude-code", name: "Claude", providers: [.init(id: "anthropic", name: "Anthropic")], defaultProviderID: "anthropic"),
        ]
        var working = saved
        AgentWorkflowRoleMatcher.clearAssignment(for: revRole, in: &working)
        let ticket = AgentWorkflowRoleMatcher.AutoCreateTicket(roomID: latestRoom.id, generation: 1)
        let outcome = AgentWorkflowRoleMatcher.applyAutoCreateRemaining(
            ticket: ticket,
            currentRoomID: latestRoom.id,
            currentGeneration: 1,
            unfilledRoleIDs: [revRole],
            room: latestRoom,
            originalDefinition: saved,
            instances: [devInSubdir],
            engines: engines,
            to: &working
        )
        #expect(outcome.applied)
        #expect(working.launchSpec(for: revRole)?.workingDirectory == "/Users/dev/repo")
    }

    @MainActor
    @Test("Round 2/5 #4-1a: startRun blocks a conflicting requestID Y before sending and preserves stored unconfirmed X until matching X succeeds")
    func externalStartWithDifferentRequestIDPreservesStoredUnconfirmedStart() async throws {
        let hostID = UUID()
        let defID = UUID()
        let runXID = UUID()
        let requestX = UUID()
        let requestY = UUID()
        let node = AgentWorkflowNode(name: "Work", agentInstanceID: UUID())
        let def = AgentWorkflowDefinition(id: defID, name: "Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)

        let nav = AgentWorkflowNavigation()
        let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: defID)
        let pendingOp = ManageAgentWorkflows.Operation.start(
            definitionID: defID,
            expectedRevision: def.revision,
            requestID: requestX,
            authorizationExpiresAt: Date().addingTimeInterval(3_600),
            initialInput: .init(text: "Original pending task"),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        nav.storeStartDraft(
            .init(
                input: .init(text: "Original pending task"),
                taskInputModified: true,
                attachments: [:],
                importedIDs: [],
                roleTargets: def.agentTargets,
                roleLaunchSpecs: def.agentLaunchSpecs,
                modifiedRoleIDs: [],
                unfilledRoleIDs: [],
                selectedRoomID: nil,
                roomFillNotice: nil,
                roomFillUnavailableEngineNotice: nil,
                expiresAt: Date().addingTimeInterval(3_600),
                expiresAtModified: false,
                pendingStart: pendingOp
            ),
            for: key
        )
        nav.applyNavigationImmediately(to: [.host("local")])

        var sentRequestIDs: [UUID] = []
        let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: hostID)
            if case let .start(_, _, reqID, _, _, _, _, _, _, _, _, _, _) = request.operation {
                sentRequestIDs.append(reqID)
                let run = AgentWorkflowRun(id: runXID, definition: def, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                response.run = .init(run, currentInstances: [])
            }
            return response
        }

        // Attempting to start the SAME config with conflicting request Y MUST fail pre-send
        // without transmitting Y to the Host, and stored unconfirmed request X MUST remain intact.
        await #expect(throws: AgentWorkflowPreflightError.self) {
            _ = try await nav.startRun(
                .start(definitionID: defID, expectedRevision: def.revision, requestID: requestY, authorizationExpiresAt: Date().addingTimeInterval(3_600), initialInput: .init(text: "Run again task"), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
                endpoint: endpoint,
                hostID: hostID,
                configurationID: defID,
                fromSplitSidebar: true,
                clearsEmbeddedDraft: false
            )
        }
        #expect(sentRequestIDs.isEmpty)
        #expect(nav.storedStartDraft(for: key)?.pendingStartRequestID == requestX)

        // Retrying with the matching request X transmits X, succeeds, and clears the stored draft.
        _ = try await nav.startRun(
            pendingOp,
            endpoint: endpoint,
            hostID: hostID,
            configurationID: defID,
            fromSplitSidebar: true,
            clearsEmbeddedDraft: true
        )
        #expect(sentRequestIDs == [requestX])
        #expect(nav.storedStartDraft(for: key) == nil)
    }

    @MainActor
    @Test("Round 2 #15: Internal sheet coordination queues dirty/editor notifications and auto-dismisses clean sheets")
    func internalSheetCoordinationHandlesCleanDirtyAndCrossHostNotifications() {
        let hostA = UUID(), hostB = UUID(), runA = UUID(), runB = UUID()
        let nav = AgentWorkflowNavigation()
        nav.applyNavigationImmediately(to: [.host("mac-a")])

        let cleanSheet = UUID()
        nav.registerInternalSheet(cleanSheet, blocksAutoDismiss: false)
        let beforeCleanToken = nav.dismissInternalSheetsToken
        nav.open(.init(hostID: hostA, runID: runA, eventID: UUID()), route: "mac-a", source: .externalNotification)
        #expect(nav.dismissInternalSheetsToken == beforeCleanToken + 1)
        #expect(nav.path == [.host("mac-a"), .run(route: "mac-a", hostID: hostA, id: runA)])
        #expect(nav.queuedExternalNavigation == nil)

        // Cross-Host notification while a dirty/editor sheet is active queues instead of clobbering.
        nav.registerInternalSheet(cleanSheet, blocksAutoDismiss: true)
        let beforeDirtyToken = nav.dismissInternalSheetsToken
        nav.open(.init(hostID: hostB, runID: runB, eventID: UUID()), route: "mac-b", source: .externalNotification)
        #expect(nav.dismissInternalSheetsToken == beforeDirtyToken)
        #expect(nav.path == [.host("mac-a"), .run(route: "mac-a", hostID: hostA, id: runA)])
        #expect(nav.queuedExternalNavigation?.path == [.host("mac-b"), .run(route: "mac-b", hostID: hostB, id: runB)])

        // Dismissing/unregistering the blocking sheet flushes the queued cross-Host notification.
        nav.unregisterInternalSheet(cleanSheet)
        nav.flushQueuedExternalNavigationIfClean()
        #expect(nav.path == [.host("mac-b"), .run(route: "mac-b", hostID: hostB, id: runB)])
        #expect(nav.queuedExternalNavigation == nil)
    }

    @MainActor
    @Test("Round 2 #3: Client preflight errors and Host revision mismatch are distinguished from unconfirmed start errors")
    func preflightAndRevisionMismatchErrorClassification() async {
        let hostID = UUID(), defID = UUID()
        let nav = AgentWorkflowNavigation()
        let offlineEndpoint = AgentWorkflowEndpoint(id: "local", name: "Offline Mac", connected: { false }, supported: { true }) { _ in
            AgentWorkflowResponse(hostID: hostID)
        }
        // Direct endpoint.request preserves its AgentWorkflowError contract for callers.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await offlineEndpoint.request(.definitions(offset: 0), hostID: hostID)
        }
        // startRun wraps unsent client preflight failures as AgentWorkflowPreflightError.
        await #expect(throws: AgentWorkflowPreflightError.self) {
            _ = try await nav.startRun(
                .start(definitionID: defID, expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
                endpoint: offlineEndpoint,
                hostID: hostID,
                configurationID: defID
            )
        }

        let oversizedText = String(repeating: "a", count: AgentWorkflowWire.maximumEncodedBytes + 1_024)
        let onlineEndpoint = AgentWorkflowEndpoint(id: "local", name: "Online Mac", connected: { true }, supported: { true }) { _ in
            AgentWorkflowResponse(hostID: hostID)
        }
        await #expect(throws: AgentWorkflowPreflightError.self) {
            _ = try await nav.startRun(
                .start(definitionID: defID, expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: Date().addingTimeInterval(3_600), initialInput: .init(text: oversizedText), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
                endpoint: onlineEndpoint,
                hostID: hostID,
                configurationID: defID
            )
        }

        #expect(AgentWorkflowStartView.isDefiniteRevisionMismatch(AgentWorkflowError("The workflow changed. Reload before starting.")))
        #expect(!AgentWorkflowStartView.isDefiniteRevisionMismatch(AgentWorkflowError("An Agent is already reserved by another active workflow.")))
        #expect(!AgentWorkflowStartView.isDefiniteRevisionMismatch(AgentWorkflowError("Timed out waiting for Host.")))
    }

    @MainActor
    @Test("Round 3 #3-2: Initial start validation rejects >128 KiB definition and expired authorization before sending")
    func round3ValidationRejectsOversizedDefinitionAndExpiredAuthorization() throws {
        let hostID = UUID(), roleID = UUID()
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
        var definition = AgentWorkflowDefinition(name: "Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
        definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
        definition.usesRoles = true
        let agent = makeInstance(hostID: hostID, pid: 10, roomName: "repo", tabName: "dev", pluginID: "codex")
        definition.bind(agent.target, to: roleID)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // ~140 KiB task text fits 256 KiB command limit but exceeds Host's 128 KiB definition limit.
        let largeTask = AgentWorkflowInput(text: String(repeating: "a", count: 140 * 1_024))
        #expect(throws: AgentWorkflowError.self) {
            try AgentWorkflowStartView.validateBeforeInitialStart(
                definition: definition,
                initialInput: largeTask,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                now: now
            )
        }
        // Expired authorization fails before sending.
        #expect(throws: AgentWorkflowError.self) {
            try AgentWorkflowStartView.validateBeforeInitialStart(
                definition: definition,
                initialInput: .init(text: "Normal task"),
                authorizationExpiresAt: now.addingTimeInterval(-5),
                now: now
            )
        }
        // Valid task + future authorization passes.
        try AgentWorkflowStartView.validateBeforeInitialStart(
            definition: definition,
            initialInput: .init(text: "Normal task"),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            now: now
        )
        #expect(AgentWorkflowStartView.isDefiniteAuthorizationExpired(AgentWorkflowError("The workflow authorization has expired.")))
        #expect(!AgentWorkflowStartView.isDefiniteAuthorizationExpired(AgentWorkflowError("An Agent is already reserved by another active workflow.")))
    }

    @MainActor
    @Test("Round 4 #3-2: Pre-send validation also mirrors Host's savedDefinition + initialInput 128 KiB check before role overrides")
    func round4ValidationChecksSavedDefinitionSizeBeforeRoleOverrides() throws {
        let hostID = UUID(), roleID = UUID()
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
        let now = Date()
        let future = now.addingTimeInterval(3_600)

        var savedDefinition = AgentWorkflowDefinition(name: "Large Auto-Create", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
        savedDefinition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
        savedDefinition.usesRoles = true
        savedDefinition.setLaunchSpec(
            AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                providerID: "default-provider",
                destination: .newRoom,
                workingDirectory: "/Users/dev/" + String(repeating: "a", count: 3_000),
                roomName: "auto-room"
            ),
            for: roleID
        )

        let compactAgent = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 99,
            processRuntimeID: "r",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%9",
            conversationID: "c",
            displayName: "a",
            workingDirectory: "/a",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        var overriddenDefinition = savedDefinition
        overriddenDefinition.bind(compactAgent.target, to: roleID)

        let encoder = JSONEncoder()
        var overriddenBase = overriddenDefinition
        overriddenBase.initialInput = .init(text: "")
        let overriddenBaseBytes = try encoder.encode(overriddenBase).count
        var savedBase = savedDefinition
        savedBase.initialInput = .init(text: "")
        let savedBaseBytes = try encoder.encode(savedBase).count
        #expect(savedBaseBytes > overriddenBaseBytes + 1_000)

        // Choose an input size where overriddenDefinition + input fits <= 128 KiB,
        // while savedDefinition + input exceeds 128 KiB (Host's definitionAttachments stage).
        let textBytes = AgentWorkflowWire.maximumDefinitionBytes - overriddenBaseBytes - 200
        let input = AgentWorkflowInput(text: String(repeating: "b", count: textBytes))

        var overriddenWithInput = overriddenDefinition
        overriddenWithInput.initialInput = input
        try AgentWorkflowWire.validate(overriddenWithInput)

        var savedWithInput = savedDefinition
        savedWithInput.initialInput = input
        #expect(throws: AgentWorkflowError.self) {
            try AgentWorkflowWire.validate(savedWithInput)
        }

        // Pre-send validation MUST reject this before sending so pendingStart is never locked.
        #expect(throws: AgentWorkflowError.self) {
            try AgentWorkflowStartView.validateBeforeInitialStart(
                savedDefinition: savedDefinition,
                definition: overriddenDefinition,
                initialInput: input,
                authorizationExpiresAt: future,
                now: now
            )
        }

        // Preserved normal path: smaller input that satisfies both stages succeeds.
        try AgentWorkflowStartView.validateBeforeInitialStart(
            savedDefinition: savedDefinition,
            definition: overriddenDefinition,
            initialInput: .init(text: "Normal sized task"),
            authorizationExpiresAt: future,
            now: now
        )
    }

    @MainActor
    @Test("Round 3 #4: storeStartDraft never silently overwrites an existing unconfirmed start with a different requestID")
    func round3StoreStartDraftRefusesToOverwriteExistingUnconfirmedStart() {
        let hostID = UUID(), defID = UUID(), requestX = UUID(), requestY = UUID()
        let nav = AgentWorkflowNavigation()
        let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: defID)
        let opX = ManageAgentWorkflows.Operation.start(definitionID: defID, expectedRevision: 1, requestID: requestX, authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let opY = ManageAgentWorkflows.Operation.start(definitionID: defID, expectedRevision: 1, requestID: requestY, authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let draftX = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Task X"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: Date().addingTimeInterval(3_600), pendingStart: opX
        )
        let draftY = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Task Y"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: Date().addingTimeInterval(3_600), pendingStart: opY
        )

        nav.storeStartDraft(draftX, for: key)
        #expect(nav.storedStartDraft(for: key)?.pendingStartRequestID == requestX)

        // Attempting to overwrite with a different unconfirmed requestID must be rejected.
        nav.storeStartDraft(draftY, for: key)
        #expect(nav.storedStartDraft(for: key)?.pendingStartRequestID == requestX)
        #expect(nav.storedStartDraft(for: key)?.input.text == "Task X")

        // Local draft clearing (`nil`) MUST NOT delete a shared unconfirmed request.
        nav.storeStartDraft(nil, for: key)
        #expect(nav.storedStartDraft(for: key)?.pendingStartRequestID == requestX)

        // Resolving with the matching requestID clears the shared unconfirmed request.
        nav.markStartRequestResolved(requestX, for: key)
        #expect(nav.storedStartDraft(for: key) == nil)

        // Preserved normal path: local editable draft (non-unconfirmed) is cleared by `nil`.
        let localEditable = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Local edit"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: Date().addingTimeInterval(3_600), pendingStart: nil
        )
        nav.storeStartDraft(localEditable, for: key)
        #expect(nav.storedStartDraft(for: key)?.input.text == "Local edit")
        nav.storeStartDraft(nil, for: key)
        #expect(nav.storedStartDraft(for: key) == nil)
    }

    @MainActor
    @Test("Round 5 #15-1: Unpaired-host workflow notification preserves already-queued Dashboard/deep-link action, while valid notification replaces it")
    func round5UnpairedHostNotificationPreservesQueuedNonWorkflowAction() async throws {
        enum QueuedAction: Equatable { case dashboard, deepLink(String) }

        let hostID = UUID(), runID = UUID(), validRunID = UUID()
        let pane = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let mainNav = AgentWorkflowNavigation()
        let sheetNav = AgentWorkflowNavigation(handoffsExternalNotificationsToParent: true)
        IOSWorkflowTabRouting.openAgentSheet(sheetNavigation: sheetNav, pane: pane, route: "mac-1")

        // 1. Blocking per-Agent sheet queues a Dashboard interruption.
        let sheetID = UUID()
        sheetNav.registerInternalSheet(sheetID, blocksAutoDismiss: true)
        #expect(IOSWorkflowTabRouting.routeNonWorkflowInterruption(tag: "dashboard", agentSheetNavigation: sheetNav) == .queuedInBlockingAgentSheet)
        var queuedAction: QueuedAction? = .dashboard

        // 2. Stale workflow notification from an UNPAIRED Host arrives -> MUST NOT clear queuedAction or replace queue!
        let staleOutcome = IOSWorkflowTabRouting.routeWorkflowNotification(
            target: .init(hostID: hostID, runID: runID, eventID: UUID()),
            pairID: "unpaired-mac",
            pairedHostIDs: ["mac-1"],
            mainNavigation: mainNav,
            agentSheetNavigation: sheetNav
        )
        #expect(staleOutcome.issue != nil)
        #expect(staleOutcome.consumePending)
        #expect(!staleOutcome.dismissAgentSheet)
        #expect(!staleOutcome.replacesQueuedExternalAction)
        if staleOutcome.replacesQueuedExternalAction {
            queuedAction = nil
        }
        #expect(queuedAction == .dashboard)
        #expect(sheetNav.queuedExternalNavigation?.externalTag == "dashboard")

        // Confirming departure still resolves to the original Dashboard action (NOT an empty workflow handoff).
        sheetNav.unregisterInternalSheet(sheetID)
        await sheetNav.confirmQueuedExternalNavigation()
        let handoff1 = try #require(sheetNav.consumeReadyExternalNotificationHandoff())
        let resolution1 = IOSWorkflowTabRouting.resolveAgentSheetExternalHandoff(handoff1, queuedExternalAction: &queuedAction)
        #expect(resolution1 == .externalAction(.dashboard))
        #expect(queuedAction == nil)

        // Defense-in-depth: an external-tagged handoff with no matching queued action is ignored instead of jumping to path=[].
        var emptyAction: QueuedAction?
        let orphanResolution = IOSWorkflowTabRouting.resolveAgentSheetExternalHandoff(handoff1, queuedExternalAction: &emptyAction)
        #expect(orphanResolution == .ignoreUnmatchedExternalTag)

        // 3. Preserved path: a VALID (paired-host) workflow notification replaces a queued deep link cleanly.
        let sheetID2 = UUID()
        sheetNav.registerInternalSheet(sheetID2, blocksAutoDismiss: true)
        #expect(IOSWorkflowTabRouting.routeNonWorkflowInterruption(tag: "deep-link", agentSheetNavigation: sheetNav) == .queuedInBlockingAgentSheet)
        var queuedDeepLink: QueuedAction? = .deepLink("%9")

        let validOutcome = IOSWorkflowTabRouting.routeWorkflowNotification(
            target: .init(hostID: hostID, runID: validRunID, eventID: UUID()),
            pairID: "mac-1",
            pairedHostIDs: ["mac-1"],
            mainNavigation: mainNav,
            agentSheetNavigation: sheetNav
        )
        #expect(validOutcome.issue == nil)
        #expect(validOutcome.replacesQueuedExternalAction)
        if validOutcome.replacesQueuedExternalAction {
            queuedDeepLink = nil
        }
        #expect(queuedDeepLink == nil)
        #expect(sheetNav.queuedExternalNavigation?.externalTag == nil)
        #expect(sheetNav.queuedExternalNavigation?.path == [.host("mac-1"), .run(route: "mac-1", hostID: hostID, id: validRunID)])

        sheetNav.unregisterInternalSheet(sheetID2)
        await sheetNav.confirmQueuedExternalNavigation()
        let handoff2 = try #require(sheetNav.consumeReadyExternalNotificationHandoff())
        let resolution2 = IOSWorkflowTabRouting.resolveAgentSheetExternalHandoff(handoff2, queuedExternalAction: &queuedDeepLink)
        #expect(resolution2 == .workflow(handoff2))
    }

    @MainActor
    @Test("Round 3 #15-1: iOS per-Agent sheet notification routing respects blocking drafts/sheets and transfers unconfirmed starts")
    func round3IOSAgentSheetNotificationRoutingRespectsBlockingWorkAndTransfersUnconfirmedStart() async throws {
        let hostID = UUID(), defID = UUID(), runID = UUID(), requestX = UUID()
        let mainNav = AgentWorkflowNavigation()
        let agentSheetNav = AgentWorkflowNavigation(handoffsExternalNotificationsToParent: true)
        let pane = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        IOSWorkflowTabRouting.openAgentSheet(sheetNavigation: agentSheetNav, pane: pane, route: "mac-1")
        #expect(agentSheetNav.isPresented)

        let target = AgentWorkflowNotificationTarget(hostID: hostID, runID: runID, eventID: UUID())

        // 1. Clean Agent sheet: auto-dismisses so onDismiss completes routing to main Workflows tab.
        let cleanOutcome = IOSWorkflowTabRouting.routeWorkflowNotification(
            target: target,
            pairID: "mac-1",
            pairedHostIDs: ["mac-1"],
            mainNavigation: mainNav,
            agentSheetNavigation: agentSheetNav
        )
        #expect(cleanOutcome.dismissAgentSheet)
        #expect(!cleanOutcome.consumePending)
        #expect(cleanOutcome.issue == nil)

        // 2. Blocking Agent sheet (e.g. dirty/unconfirmed Start sheet): queues inside Agent sheet instead of tearing down.
        let startSheetID = UUID()
        agentSheetNav.registerInternalSheet(startSheetID, blocksAutoDismiss: true)
        let blockedOutcome = IOSWorkflowTabRouting.routeWorkflowNotification(
            target: target,
            pairID: "mac-1",
            pairedHostIDs: ["mac-1"],
            mainNavigation: mainNav,
            agentSheetNavigation: agentSheetNav
        )
        #expect(!blockedOutcome.dismissAgentSheet)
        #expect(blockedOutcome.consumePending)
        #expect(agentSheetNav.queuedExternalNavigation?.path == [.host("mac-1"), .run(route: "mac-1", hostID: hostID, id: runID)])
        #expect(mainNav.path.isEmpty)

        // 3. User confirms Leave & Open with unconfirmed request X -> hands off to mainNav & transfers X safely.
        let keyA = AgentWorkflowNavigation.StartDraftKey(route: "mac-1", hostID: hostID, definitionID: defID)
        let opX = ManageAgentWorkflows.Operation.start(definitionID: defID, expectedRevision: 1, requestID: requestX, authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        agentSheetNav.storeStartDraft(
            .init(
                input: .init(text: "Unconfirmed from Agent sheet"), attachments: [:], importedIDs: [],
                roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                expiresAt: Date().addingTimeInterval(3_600), pendingStart: opX
            ),
            for: keyA
        )
        agentSheetNav.unregisterInternalSheet(startSheetID)
        await agentSheetNav.confirmQueuedExternalNavigation()
        let handoff = try #require(agentSheetNav.consumeReadyExternalNotificationHandoff())

        let tab = IOSWorkflowTabRouting.completeAgentSheetExternalHandoff(
            handoff,
            agentSheetNavigation: agentSheetNav,
            mainNavigation: mainNav
        )
        #expect(tab == .workflows)
        #expect(mainNav.path == [.host("mac-1"), .run(route: "mac-1", hostID: hostID, id: runID)])
        #expect(mainNav.storedStartDraft(for: keyA)?.pendingStartRequestID == requestX)
        #expect(agentSheetNav.storedStartDraft(for: keyA) == nil)
    }

    @MainActor
    @Test("Round 4 #4-1/#15-1: Shared unconfirmed start store prevents cross-entry collisions and isolated transfer retains conflicts")
    func round4SharedUnconfirmedStartStoreAndConflictSafeTransfer() {
        let hostID = UUID(), defID = UUID(), requestX = UUID(), requestY = UUID()
        let keyA = AgentWorkflowNavigation.StartDraftKey(route: "mac-1", hostID: hostID, definitionID: defID)
        let opX = ManageAgentWorkflows.Operation.start(definitionID: defID, expectedRevision: 1, requestID: requestX, authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let opY = ManageAgentWorkflows.Operation.start(definitionID: defID, expectedRevision: 1, requestID: requestY, authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let draftX = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Main tab X"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: Date().addingTimeInterval(3_600), pendingStart: opX
        )
        let draftY = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Agent sheet Y"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: Date().addingTimeInterval(3_600), pendingStart: opY
        )

        // 1. Shared store (iOS main tab + per-Agent sheet, Mac main + standalone + popover):
        // main tab unconfirmed X is immediately visible in agent sheet so Y cannot be minted/overwritten.
        let sharedStore = AgentWorkflowUnconfirmedStartStore()
        let mainNav = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
        let sheetNav = AgentWorkflowNavigation(handoffsExternalNotificationsToParent: true, unconfirmedStartStore: sharedStore)
        mainNav.storeStartDraft(draftX, for: keyA)
        #expect(sheetNav.storedStartDraft(for: keyA)?.pendingStartRequestID == requestX)
        sheetNav.storeStartDraft(draftY, for: keyA)
        #expect(mainNav.storedStartDraft(for: keyA)?.pendingStartRequestID == requestX)
        #expect(sheetNav.storedStartDraft(for: keyA)?.pendingStartRequestID == requestX)

        // Editable (non-unconfirmed) drafts remain isolated per navigation stack.
        let keyB = AgentWorkflowNavigation.StartDraftKey(route: "mac-1", hostID: hostID, definitionID: UUID())
        let editableB = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Local edit B"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: Date().addingTimeInterval(3_600), pendingStart: nil
        )
        mainNav.storeStartDraft(editableB, for: keyB)
        #expect(mainNav.storedStartDraft(for: keyB)?.input.text == "Local edit B")
        #expect(sheetNav.storedStartDraft(for: keyB) == nil)

        // Marking X resolved clears it across all siblings and refuses stale re-writes of X.
        sheetNav.markStartRequestResolved(requestX, for: keyA)
        #expect(mainNav.storedStartDraft(for: keyA) == nil)
        #expect(sheetNav.storedStartDraft(for: keyA) == nil)
        mainNav.storeStartDraft(draftX, for: keyA)
        #expect(mainNav.storedStartDraft(for: keyA) == nil)

        // 2. Isolated fallback: if two separate stores conflict on transfer, destination keeps X AND source retains Y!
        let isolatedMain = AgentWorkflowNavigation()
        let isolatedSheet = AgentWorkflowNavigation(handoffsExternalNotificationsToParent: true)
        isolatedMain.storeStartDraft(draftX, for: keyA)
        isolatedSheet.storeStartDraft(draftY, for: keyA)
        isolatedSheet.transferUnconfirmedStartDrafts(to: isolatedMain)
        #expect(isolatedMain.storedStartDraft(for: keyA)?.pendingStartRequestID == requestX)
        #expect(isolatedSheet.storedStartDraft(for: keyA)?.pendingStartRequestID == requestY)
    }

    @MainActor
    @Test("Round 4 #15-1: Dashboard notifications and Agent deep links respect blocking per-Agent sheet and auto-dismiss clean sheet")
    func round4NonWorkflowInterruptionsRespectBlockingAgentSheet() async throws {
        let pane = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sheetNav = AgentWorkflowNavigation(handoffsExternalNotificationsToParent: true)

        // Not presented -> proceed immediately.
        #expect(IOSWorkflowTabRouting.routeNonWorkflowInterruption(tag: "dashboard", agentSheetNavigation: sheetNav) == .proceedImmediately)
        #expect(IOSWorkflowTabRouting.routeNonWorkflowInterruption(tag: "deep-link", agentSheetNavigation: sheetNav) == .proceedImmediately)

        // Presented & clean -> auto-dismiss cleanly (preserved normal behavior).
        IOSWorkflowTabRouting.openAgentSheet(sheetNavigation: sheetNav, pane: pane, route: "mac-1")
        #expect(IOSWorkflowTabRouting.routeNonWorkflowInterruption(tag: "dashboard", agentSheetNavigation: sheetNav) == .dismissCleanAgentSheet)
        #expect(IOSWorkflowTabRouting.routeNonWorkflowInterruption(tag: "deep-link", agentSheetNavigation: sheetNav) == .dismissCleanAgentSheet)
        #expect(sheetNav.queuedExternalNavigation == nil)

        // Presented & blocking (dirty/unconfirmed Start sheet) -> queue Dashboard notification, do not force-dismiss.
        let startSheetID = UUID()
        sheetNav.registerInternalSheet(startSheetID, blocksAutoDismiss: true)
        #expect(IOSWorkflowTabRouting.routeNonWorkflowInterruption(tag: "dashboard", agentSheetNavigation: sheetNav) == .queuedInBlockingAgentSheet)
        #expect(sheetNav.isPresented)
        #expect(sheetNav.queuedExternalNavigation?.externalTag == "dashboard")

        // Confirming handoff emits readyExternalNotificationHandoff carrying the tag.
        sheetNav.unregisterInternalSheet(startSheetID)
        await sheetNav.confirmQueuedExternalNavigation()
        let dashboardHandoff = try #require(sheetNav.consumeReadyExternalNotificationHandoff())
        #expect(dashboardHandoff.externalTag == "dashboard")

        // Same protection for Agent deep links when blocking sheet is active.
        let secondSheetID = UUID()
        sheetNav.registerInternalSheet(secondSheetID, blocksAutoDismiss: true)
        #expect(IOSWorkflowTabRouting.routeNonWorkflowInterruption(tag: "deep-link", agentSheetNavigation: sheetNav) == .queuedInBlockingAgentSheet)
        #expect(sheetNav.isPresented)
        #expect(sheetNav.queuedExternalNavigation?.externalTag == "deep-link")
        sheetNav.unregisterInternalSheet(secondSheetID)
        await sheetNav.confirmQueuedExternalNavigation()
        let deepLinkHandoff = try #require(sheetNav.consumeReadyExternalNotificationHandoff())
        #expect(deepLinkHandoff.externalTag == "deep-link")
    }

    @Test("Prebind resolves entry role directly and via BFS across non-agent entry nodes")
    func prebindResolvesEntryRoleDirectlyAndViaBFS() throws {
        let hostID = UUID()
        let devRole = UUID(), revRole = UUID()
        let brief = AgentWorkflowNode(name: "Brief", content: .init(text: "Context"))
        let implement = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole, input: .init(text: "Execute work"))
        let review = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "Gated Feature",
            hostID: hostID,
            nodes: [brief, implement, review],
            edges: [
                .init(source: brief.id, target: implement.id),
                .init(source: implement.id, target: review.id),
            ],
            entryNodeID: brief.id
        )
        def.participants = [
            .init(agentInstanceID: revRole, name: "Reviewer"),
            .init(agentInstanceID: devRole, name: "Developer"),
        ]
        def.usesRoles = true

        // Even though Reviewer is listed first in `participants`, BFS from `entryNodeID` resolves Developer.
        #expect(AgentWorkflowRoleMatcher.entryRoleID(in: def) == devRole)

        // Verify BFS across approval nodes and cycle safety on graphs containing back-edges.
        let gate = AgentWorkflowNode(name: "Approve", approval: "Confirm before implementing")
        var gatedDef = AgentWorkflowDefinition(
            name: "Approval Gated",
            hostID: hostID,
            nodes: [brief, gate, implement, review],
            edges: [
                .init(source: brief.id, target: gate.id),
                .init(source: gate.id, target: implement.id),
                .init(source: implement.id, target: review.id),
                .init(source: review.id, target: brief.id),
            ],
            entryNodeID: brief.id
        )
        gatedDef.participants = def.participants
        gatedDef.usesRoles = true
        #expect(AgentWorkflowRoleMatcher.entryRoleID(in: gatedDef) == devRole)

        let room = UUID()
        let current = makeInstance(hostID: hostID, sessionID: room, pid: 10, roomName: "ctrlx", tabName: "dev", pluginID: "codex")
        let peer = makeInstance(hostID: hostID, sessionID: room, pid: 11, roomName: "ctrlx", tabName: "rev", pluginID: "claude-code")
        def.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work"), for: devRole)
        def.nodes[1].modelSelection = .init(model: "gpt-5", effort: nil)

        let result = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: def,
            target: current.target,
            instances: [current, peer],
            occupancy: .known([])
        )
        #expect(!result.blockedByInactiveRoleConflict)
        #expect(result.entryRoleID == devRole)
        #expect(result.definition.agentTargets?[devRole] == current.target)
        #expect(result.definition.launchSpec(for: devRole) == nil)
        #expect(result.definition.nodes[1].modelSelection == nil)
        #expect(result.definition.agentTargets?[revRole] == peer.target)
        #expect(result.unfilledRoleIDs.isEmpty)
        let applied = try def.applyingRoleOverrides(
            bindings: result.definition.agentTargets,
            launchSpecs: result.definition.agentLaunchSpecs
        )
        #expect(applied.agentTargets?[devRole] == current.target)
        #expect(applied.agentTargets?[revRole] == peer.target)
    }

    @Test("Prebind honors A3 policy: preserves Auto-create, matches same-Room peers, keeps non-colliding saved bindings, clears collisions, and guards occupancy/inactive roles")
    func prebindMultiRolePolicyAndEdgeCases() throws {
        let hostID = UUID()
        let oldRoom = UUID(), curRoom = UUID()
        let oldDev = makeInstance(hostID: hostID, sessionID: oldRoom, pid: 1, roomName: "old", tabName: "dev", pluginID: "antigravity", directory: "/Users/dev/old")
        let oldRev = makeInstance(hostID: hostID, sessionID: oldRoom, pid: 2, roomName: "old", tabName: "rev", pluginID: "codex", directory: "/Users/dev/old")
        let curDev = makeInstance(hostID: hostID, sessionID: curRoom, pid: 3, roomName: "ctrlx", tabName: "dev", pluginID: "antigravity", directory: "/Users/dev/ctrlx")
        let curBusyCodex = makeInstance(hostID: hostID, sessionID: curRoom, pid: 4, roomName: "ctrlx", tabName: "busy-codex", pluginID: "codex", directory: "/Users/dev/ctrlx")
        let curIdleClaude = makeInstance(hostID: hostID, sessionID: curRoom, pid: 5, roomName: "ctrlx", tabName: "claude", pluginID: "claude-code", directory: "/Users/dev/ctrlx")
        let curIdleCodexOtherDir = makeInstance(hostID: hostID, sessionID: curRoom, pid: 6, roomName: "ctrlx", tabName: "codex-other", pluginID: "codex", directory: "/Users/dev/other")
        let curIdleCodexSameDir = makeInstance(hostID: hostID, sessionID: curRoom, pid: 7, roomName: "ctrlx", tabName: "codex-same", pluginID: "codex", directory: "/Users/dev/ctrlx")

        // 1. Auto-create (`followBoundRole`) on Reviewer is preserved untouched.
        var (autoDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        autoDef.bind(oldDev.target, to: devRole)
        let followSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .followBoundRole)
        autoDef.setLaunchSpec(followSpec, for: revRole)
        let autoResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: autoDef,
            target: curDev.target,
            instances: [oldDev, curDev, curIdleCodexSameDir],
            occupancy: .known([]),
            homeDirectory: "/Users/dev"
        )
        #expect(autoResult.definition.agentTargets?[devRole] == curDev.target)
        #expect(autoResult.definition.launchSpec(for: revRole) == followSpec)
        #expect(autoResult.matchedPeerRoleIDs.isEmpty)
        #expect(autoResult.unfilledRoleIDs.isEmpty)
        _ = try autoDef.applyingRoleOverrides(bindings: autoResult.definition.agentTargets, launchSpecs: autoResult.definition.agentLaunchSpecs)

        // 2. Non-auto-create Reviewer matches same-Room idle peer preferring original engine + same directory and skipping busy peers.
        var (peerDef, pDev, pRev) = makeTwoRoleDefinition(hostID: hostID)
        peerDef.bind(oldDev.target, to: pDev)
        peerDef.bind(oldRev.target, to: pRev)
        var busyRun = AgentWorkflowRun(definition: peerDef, instances: [curBusyCodex], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        busyRun.status = .running
        let knownOccupancy = AgentWorkflowOccupancy(runs: [AgentWorkflowRunSummary(busyRun, includingAgents: true)])
        let peerResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: peerDef,
            target: curDev.target,
            instances: [oldDev, oldRev, curDev, curBusyCodex, curIdleClaude, curIdleCodexOtherDir, curIdleCodexSameDir],
            occupancy: knownOccupancy,
            homeDirectory: "/Users/dev"
        )
        #expect(peerResult.definition.agentTargets?[pDev] == curDev.target)
        #expect(peerResult.definition.agentTargets?[pRev] == curIdleCodexSameDir.target)
        #expect(peerResult.matchedPeerRoleIDs == [pRev])
        #expect(peerResult.unfilledRoleIDs.isEmpty)
        _ = try peerDef.applyingRoleOverrides(bindings: peerResult.definition.agentTargets, launchSpecs: peerResult.definition.agentLaunchSpecs)

        // 3. D2/D3: When current directory has NO idle peers, a cross-directory saved Reviewer (`oldRev` in `/Users/dev/other`)
        //    is cleared into `unfilledRoleIDs` rather than keeping an invalid cross-directory pair, while a same-directory saved Reviewer IS preserved.
        let soloResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: peerDef,
            target: curDev.target,
            instances: [oldDev, oldRev, curDev, curBusyCodex],
            occupancy: knownOccupancy,
            homeDirectory: "/Users/dev"
        )
        #expect(soloResult.definition.agentTargets?[pDev] == curDev.target)
        #expect(soloResult.definition.agentTargets?[pRev] == nil)
        #expect(soloResult.unfilledRoleIDs == [pRev])

        let oldRevSameDir = makeInstance(hostID: hostID, sessionID: oldRoom, pid: 109, roomName: "old", tabName: "rev-same", pluginID: "codex", directory: "/Users/dev/ctrlx")
        var sameDirPeerDef = peerDef
        sameDirPeerDef.bind(oldRevSameDir.target, to: pRev)
        let soloSameDirResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: sameDirPeerDef,
            target: curDev.target,
            instances: [oldDev, oldRevSameDir, curDev, curBusyCodex],
            occupancy: knownOccupancy,
            homeDirectory: "/Users/dev"
        )
        #expect(soloSameDirResult.definition.agentTargets?[pDev] == curDev.target)
        #expect(soloSameDirResult.definition.agentTargets?[pRev] == oldRevSameDir.target)
        #expect(soloSameDirResult.unfilledRoleIDs.isEmpty)
        _ = try sameDirPeerDef.applyingRoleOverrides(bindings: soloSameDirResult.definition.agentTargets, launchSpecs: soloSameDirResult.definition.agentLaunchSpecs)

        // 4. Collision case: current Agent was previously saved as Reviewer and its Room has no idle peer -> clear Reviewer into unfilledRoleIDs.
        var (collisionDef, cDev, cRev) = makeTwoRoleDefinition(hostID: hostID)
        collisionDef.bind(oldDev.target, to: cDev)
        collisionDef.bind(curDev.target, to: cRev)
        let collisionResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: collisionDef,
            target: curDev.target,
            instances: [oldDev, curDev, curBusyCodex],
            occupancy: knownOccupancy,
            homeDirectory: "/Users/dev"
        )
        #expect(collisionResult.definition.agentTargets?[cDev] == curDev.target)
        #expect(collisionResult.definition.agentTargets?[cRev] == nil)
        #expect(collisionResult.unfilledRoleIDs == [cRev])
        #expect(collisionResult.clearedConflictingRoleIDs == [cRev])

        // 5. Unknown occupancy pauses automatic peer matching while still binding entry role, clearing collisions,
        //    and enforcing D2/D3 directory compatibility on preserved saved bindings.
        let unknownResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: sameDirPeerDef,
            target: curDev.target,
            instances: [oldDev, oldRevSameDir, curDev, curIdleCodexSameDir],
            occupancy: .unknown,
            homeDirectory: "/Users/dev"
        )
        #expect(unknownResult.definition.agentTargets?[pDev] == curDev.target)
        #expect(unknownResult.definition.agentTargets?[pRev] == oldRevSameDir.target)
        #expect(unknownResult.matchedPeerRoleIDs.isEmpty)
        #expect(unknownResult.unfilledRoleIDs.isEmpty)

        let unknownCollision = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: collisionDef,
            target: curDev.target,
            instances: [oldDev, curDev, curIdleCodexSameDir],
            occupancy: .unknown,
            homeDirectory: "/Users/dev"
        )
        #expect(unknownCollision.definition.agentTargets?[cDev] == curDev.target)
        #expect(unknownCollision.definition.agentTargets?[cRev] == nil)
        #expect(unknownCollision.unfilledRoleIDs == [cRev])

        // 6. Inactive role holding current Agent blocks prebinding instead of creating duplicate AgentIDs.
        let unusedRole = UUID()
        var inactiveDef = peerDef
        inactiveDef.participants?.append(.init(agentInstanceID: unusedRole, name: "Unused"))
        inactiveDef.bind(curDev.target, to: unusedRole)
        let inactiveResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: inactiveDef,
            target: curDev.target,
            instances: [oldDev, oldRev, curDev],
            occupancy: .known([])
        )
        #expect(inactiveResult.blockedByInactiveRoleConflict)
        #expect(inactiveResult.definition == inactiveDef)
        try inactiveResult.definition.validate()
    }

    @Test("Agent workflow open arms one-shot auto-open token on Mac & iOS and clears on consume or navigation")
    @MainActor
    func agentWorkflowOpenAutoOpenTokenLifecycle() throws {
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let nav = AgentWorkflowNavigation()

        // Default open(for:route:) does not arm auto-open.
        nav.open(for: pane, route: "local")
        #expect(nav.path == [.host("local"), .agent(route: "local", pane: pane)])
        #expect(nav.pendingAutoOpenActiveRun == nil)

        // Mac toolbar open(for:route:autoOpenActiveRun: true) arms one-shot token.
        nav.open(for: pane, route: "local", autoOpenActiveRun: true)
        let firstToken = try #require(nav.pendingAutoOpenActiveRun)
        #expect(firstToken.route == "local" && firstToken.pane == pane)

        // Mismatched route/pane or wrong tokenID cannot consume it.
        #expect(!nav.consumePendingAutoOpenActiveRun(tokenID: UUID(), route: "local", pane: pane))
        #expect(!nav.consumePendingAutoOpenActiveRun(tokenID: firstToken.id, route: "remote", pane: pane))
        #expect(nav.pendingAutoOpenActiveRun == firstToken)

        // Matching consume succeeds exactly once.
        #expect(nav.consumePendingAutoOpenActiveRun(tokenID: firstToken.id, route: "local", pane: pane))
        #expect(nav.pendingAutoOpenActiveRun == nil)
        #expect(!nav.consumePendingAutoOpenActiveRun(tokenID: firstToken.id, route: "local", pane: pane))

        // iOS openAgentSheet arms one-shot token and manual navigation clears it.
        let sheetNav = AgentWorkflowNavigation(handoffsExternalNotificationsToParent: true)
        IOSWorkflowTabRouting.openAgentSheet(sheetNavigation: sheetNav, pane: pane, route: "host-1")
        let iosToken = try #require(sheetNav.pendingAutoOpenActiveRun)
        #expect(sheetNav.path == [.host("host-1"), .agent(route: "host-1", pane: pane)])
        #expect(iosToken.route == "host-1" && iosToken.pane == pane)

        // Any explicit navigation immediately cancels pending auto-open.
        sheetNav.applyNavigationImmediately(to: [.host("host-1")])
        #expect(sheetNav.pendingAutoOpenActiveRun == nil)

        // Re-opening mints a distinct token ID.
        IOSWorkflowTabRouting.openAgentSheet(sheetNavigation: sheetNav, pane: pane, route: "host-1")
        let secondToken = try #require(sheetNav.pendingAutoOpenActiveRun)
        #expect(secondToken.id != iosToken.id)

        // Finding #6: Dismissing the sheet (`isPresented = false`) synchronously cancels auto-open
        // across Workflow notification, Dashboard, Agent deep link, or swipe dismiss.
        sheetNav.isPresented = false
        #expect(sheetNav.pendingAutoOpenActiveRun == nil)
    }

    @Test("Finding #4: Legacy usesRoles != true cleared roles stay unassigned across instance lookup, double swap, Room Quick-Fill, and Reset")
    func legacyDefinitionClearedRolesStayUnassignedAcrossSwapAndRoomFill() throws {
        let hostID = UUID()
        let roomA = UUID(), roomB = UUID()
        let agentA = makeInstance(hostID: hostID, sessionID: roomA, pid: 21, roomName: "room-a", tabName: "dev", pluginID: "codex", directory: "/work/a")
        let agentB = makeInstance(hostID: hostID, sessionID: roomB, pid: 22, roomName: "room-b", tabName: "rev", pluginID: "claude-code", directory: "/work/b")
        let devNode = AgentWorkflowNode(name: "Developer", agentInstanceID: agentA.id)
        let revNode = AgentWorkflowNode(name: "Reviewer", agentInstanceID: agentB.id)
        let legacyDef = AgentWorkflowDefinition(
            name: "Legacy Two Role",
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [.init(source: devNode.id, target: revNode.id)],
            entryNodeID: devNode.id
        )
        #expect(legacyDef.usesRoles != true)

        // 1. Prebinding from Reviewer B with no idle peer in Room B clears Reviewer and disables legacy fallback.
        let instances = [agentA, agentB]
        let prebound = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: legacyDef.resolvingAgents(in: instances),
            target: agentB.target,
            instances: instances,
            occupancy: .known([])
        )
        #expect(prebound.unfilledRoleIDs == [agentB.id])
        #expect(prebound.definition.agentTargets?[agentA.id] == agentB.target)
        #expect(prebound.definition.agentTargets?[agentB.id] == nil)
        #expect(prebound.definition.instance(for: agentB.id, in: instances) == nil)
        #expect(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: prebound.definition, instances: instances) == [agentB.id])

        // Double Swap must preserve the unassigned role instead of reviving legacy instance B.
        var swapped = prebound.definition
        #expect(AgentWorkflowRoleMatcher.swapTwoActiveRoles(in: &swapped))
        #expect(swapped.instance(for: agentA.id, in: instances) == nil)
        #expect(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: swapped, instances: instances) == [agentA.id])
        #expect(AgentWorkflowRoleMatcher.swapTwoActiveRoles(in: &swapped))
        #expect(swapped.instance(for: agentB.id, in: instances) == nil)
        #expect(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: swapped, instances: instances) == [agentB.id])

        // Reset restores legacy flag and original bindings cleanly.
        let resolvedSaved = legacyDef.resolvingAgents(in: instances)
        AgentWorkflowRoleMatcher.resetRoles(in: &swapped, to: resolvedSaved)
        #expect(swapped.usesRoles == resolvedSaved.usesRoles)
        #expect(swapped.agentTargets?[agentA.id] == agentA.target)
        #expect(swapped.agentTargets?[agentB.id] == agentB.target)
        #expect(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: swapped, instances: instances).isEmpty)

        // 2. Sibling path: Partial Room Quick-Fill on legacy definition also keeps unfilled role unassigned.
        let roomBGroup = try #require(AgentWorkflowRoomGroup.buildGroups(
            instances: instances,
            sessions: [],
            occupancy: .known([]),
            homeDirectory: nil
        ).first { $0.name == "room-b" })
        guard
            case let .planned(plan) = AgentWorkflowRoleMatcher.plan(
                for: resolvedSaved,
                room: roomBGroup,
                instances: instances,
                occupancy: .known([]),
                homeDirectory: nil
            ) else {
            Issue.record("Expected partial Room Quick-Fill plan")
            return
        }
        #expect(plan.unfilledRoleIDs.count == 1)
        var roomFilled = resolvedSaved
        AgentWorkflowRoleMatcher.apply(plan, to: &roomFilled)
        let unfilledID = try #require(plan.unfilledRoleIDs.first)
        #expect(roomFilled.instance(for: unfilledID, in: instances) == nil)
        #expect(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: roomFilled, instances: instances) == [unfilledID])
    }

    @Test("Round 2 #4: Legacy mergeDraftRoles, prebindForAgent, and partial Room Quick-Fill preserve untouched and inactive legacy role bindings before disabling fallback")
    func legacyMergeDraftAndInactiveRoleRetention() throws {
        let hostID = UUID()
        let roomA = UUID(), roomB = UUID(), roomC = UUID()
        let agentA = makeInstance(hostID: hostID, sessionID: roomA, pid: 31, roomName: "room-a", tabName: "dev", pluginID: "codex", directory: "/work/a")
        let agentB = makeInstance(hostID: hostID, sessionID: roomB, pid: 32, roomName: "room-b", tabName: "rev", pluginID: "claude-code", directory: "/work/b")
        let agentC = makeInstance(hostID: hostID, sessionID: roomC, pid: 33, roomName: "room-c", tabName: "extra", pluginID: "codex", directory: "/work/c")
        let devNode = AgentWorkflowNode(name: "Developer", agentInstanceID: agentA.id)
        let revNode = AgentWorkflowNode(name: "Reviewer", agentInstanceID: agentB.id)
        let rawLegacyDef = AgentWorkflowDefinition(
            name: "Raw Legacy Two Role",
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [.init(source: devNode.id, target: revNode.id)],
            entryNodeID: devNode.id
        )
        #expect(rawLegacyDef.usesRoles != true && rawLegacyDef.agentTargets == nil)
        let instances = [agentA, agentB, agentC]

        // 1. mergeDraftRoles on unresolved legacy definition with B cleared preserves A's legacy target.
        let merged = AgentWorkflowRoleMatcher.mergeDraftRoles(
            draftTargets: [agentA.id: agentA.target],
            draftLaunchSpecs: nil,
            modifiedRoleIDs: [agentB.id],
            unfilledRoleIDs: [agentB.id],
            into: rawLegacyDef,
            instances: instances
        )
        #expect(merged.definition.usesRoles == true)
        #expect(merged.definition.agentTargets?[agentA.id] == agentA.target)
        #expect(merged.definition.instance(for: agentA.id, in: instances)?.agentID == agentA.agentID)
        #expect(merged.definition.agentTargets?[agentB.id] == nil)
        #expect(merged.definition.instance(for: agentB.id, in: instances) == nil)
        #expect(merged.unfilledRoleIDs == [agentB.id])
        #expect(merged.conflictedRoleIDs.isEmpty)

        // 2. mergeDraftRoles detects collision between modified B -> A and untouched legacy role A.
        let collided = AgentWorkflowRoleMatcher.mergeDraftRoles(
            draftTargets: [agentB.id: agentA.target],
            draftLaunchSpecs: nil,
            modifiedRoleIDs: [agentB.id],
            unfilledRoleIDs: [],
            into: rawLegacyDef,
            instances: instances
        )
        #expect(collided.definition.agentTargets?[agentA.id] == agentA.target)
        #expect(collided.definition.agentTargets?[agentB.id] == nil)
        #expect(collided.conflictedRoleIDs == [agentB.id])
        #expect(collided.unfilledRoleIDs == [agentB.id])

        // 3. Sibling paths with an inactive legacy participant C (`usesRoles == nil`, `agentTargets == nil`):
        var legacyWithInactive = rawLegacyDef
        legacyWithInactive.participants = [
            .init(agentInstanceID: agentA.id, name: "Developer"),
            .init(agentInstanceID: agentB.id, name: "Reviewer"),
            .init(agentInstanceID: agentC.id, name: "Unused"),
        ]
        #expect(legacyWithInactive.usesRoles != true && legacyWithInactive.agentTargets == nil)

        // 3a. prebindForAgent from B clears Reviewer but materializes untouched inactive role C before flipping usesRoles.
        let prebound = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: legacyWithInactive,
            target: agentB.target,
            instances: [agentA, agentB, agentC],
            occupancy: .known([])
        )
        #expect(prebound.definition.usesRoles == true)
        #expect(prebound.unfilledRoleIDs == [agentB.id])
        #expect(prebound.definition.agentTargets?[agentC.id] == agentC.target)
        #expect(prebound.definition.instance(for: agentC.id, in: instances)?.agentID == agentC.agentID)

        // 3b. Partial Room Quick-Fill (`apply(_:to:instances:)`) also preserves inactive legacy role C.
        let roomAGroup = try #require(AgentWorkflowRoomGroup.buildGroups(
            instances: instances,
            sessions: [],
            occupancy: .known([]),
            homeDirectory: nil
        ).first { $0.name == "room-a" })
        guard
            case let .planned(plan) = AgentWorkflowRoleMatcher.plan(
                for: legacyWithInactive,
                room: roomAGroup,
                instances: instances,
                occupancy: .known([]),
                homeDirectory: nil
            ) else {
            Issue.record("Expected partial plan for room-a")
            return
        }
        var applied = legacyWithInactive
        AgentWorkflowRoleMatcher.apply(plan, to: &applied, instances: instances)
        #expect(applied.usesRoles == true)
        #expect(applied.agentTargets?[agentA.id] == agentA.target)
        #expect(applied.agentTargets?[agentB.id] == nil)
        #expect(applied.agentTargets?[agentC.id] == agentC.target)
        #expect(applied.instance(for: agentC.id, in: instances)?.agentID == agentC.agentID)
    }

    @Test("Prebind prioritizes recent same-workflow partners across Rooms with fallback, swapped roles, 3-role exact mapping, and guardrails")
    func prebindPrioritizesRecentSameWorkflowPartnersAcrossRoomsFallbackAndGuardrails() {
        let hostID = UUID()
        let roomA = UUID(), roomB = UUID(), roomC = UUID(), roomD = UUID()
        let devA = makeInstance(hostID: hostID, sessionID: roomA, pid: 101, roomName: "room-a", tabName: "dev", pluginID: "codex", directory: "/work/a")
        let sameRoomIdle = makeInstance(hostID: hostID, sessionID: roomA, pid: 102, roomName: "room-a", tabName: "rev-local", pluginID: "claude-code", directory: "/work/a")
        let recentPartner = makeInstance(hostID: hostID, sessionID: roomB, pid: 103, roomName: "room-b", tabName: "rev-partner", pluginID: "claude-code", directory: "/work/a")
        let olderPartner = makeInstance(hostID: hostID, sessionID: roomC, pid: 104, roomName: "room-c", tabName: "rev-older", pluginID: "claude-code", directory: "/work/a")
        let savedRev = makeInstance(hostID: hostID, sessionID: roomD, pid: 105, roomName: "room-d", tabName: "rev-saved", pluginID: "claude-code", directory: "/work/other")
        let busyPartner = makeInstance(hostID: hostID, sessionID: roomB, pid: 106, roomName: "room-b", tabName: "rev-busy", pluginID: "claude-code", directory: "/work/a", readiness: .busy)
        let differentDirPartner = makeInstance(hostID: hostID, sessionID: roomD, pid: 109, roomName: "room-d", tabName: "rev-diff-dir", pluginID: "claude-code", directory: "/work/other")
        let now = Date()

        var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        def.bind(savedRev.target, to: revRole)
        let otherWorkflowID = UUID()

        // 1. Same-directory recent partner across sessions of SAME workflow beats same-session idle peer and different-dir newer partner;
        //    newer run of a DIFFERENT workflow is outranked by current-workflow partner.
        let instances = [devA, sameRoomIdle, recentPartner, olderPartner, savedRev, busyPartner, differentDirPartner]
        let runs: [AgentWorkflowRecentRun] = [
            .init(runID: UUID(), definitionID: def.id, createdAt: now.addingTimeInterval(30), agentIDs: [devA.agentID, differentDirPartner.agentID]),
            .init(runID: UUID(), definitionID: otherWorkflowID, createdAt: now, agentIDs: [devA.agentID, sameRoomIdle.agentID]),
            .init(runID: UUID(), definitionID: def.id, createdAt: now.addingTimeInterval(-60), agentIDs: [devA.agentID, recentPartner.agentID]),
            .init(runID: UUID(), definitionID: def.id, createdAt: now.addingTimeInterval(-120), agentIDs: [devA.agentID, olderPartner.agentID]),
        ]
        let crossRoomResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: def,
            target: devA.target,
            instances: instances,
            occupancy: .known([]),
            recentRuns: runs
        )
        #expect(crossRoomResult.definition.agentTargets?[devRole] == devA.target)
        #expect(crossRoomResult.definition.agentTargets?[revRole] == recentPartner.target)
        #expect(crossRoomResult.matchedRecentPartnerRoleIDs == [revRole])
        #expect(crossRoomResult.matchedPeerRoleIDs.isEmpty)

        // 2. When newest partner is occupied or busy, walk back to older matching run.
        var activeRunDef = AgentWorkflowDefinition(
            id: otherWorkflowID,
            name: "Active",
            hostID: hostID,
            nodes: [],
            edges: [],
            entryNodeID: UUID()
        )
        activeRunDef.usesRoles = true
        let activeRun = AgentWorkflowRun(
            id: UUID(),
            definition: activeRunDef,
            instances: [recentPartner],
            createdAt: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        let activeOccupancy = AgentWorkflowOccupancy.known([
            AgentWorkflowRunSummary(activeRun, includingAgents: true),
        ])
        let busyNewestRuns: [AgentWorkflowRecentRun] = [
            .init(runID: UUID(), definitionID: def.id, createdAt: now, agentIDs: [devA.agentID, busyPartner.agentID]),
            .init(runID: UUID(), definitionID: def.id, createdAt: now.addingTimeInterval(-30), agentIDs: [devA.agentID, recentPartner.agentID]),
            .init(runID: UUID(), definitionID: def.id, createdAt: now.addingTimeInterval(-90), agentIDs: [devA.agentID, olderPartner.agentID]),
        ]
        let walkBackResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: def,
            target: devA.target,
            instances: instances,
            occupancy: activeOccupancy,
            recentRuns: busyNewestRuns
        )
        #expect(walkBackResult.definition.agentTargets?[revRole] == olderPartner.target)
        #expect(walkBackResult.matchedRecentPartnerRoleIDs == [revRole])

        // 3. When ALL past partners are unavailable/occupied, fall back to same-Room idle peer.
        let allPartnersBusyRuns: [AgentWorkflowRecentRun] = [
            .init(runID: UUID(), definitionID: def.id, createdAt: now, agentIDs: [devA.agentID, busyPartner.agentID]),
            .init(runID: UUID(), definitionID: def.id, createdAt: now.addingTimeInterval(-30), agentIDs: [devA.agentID, recentPartner.agentID]),
        ]
        let roomFallback = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: def,
            target: devA.target,
            instances: instances,
            occupancy: activeOccupancy,
            recentRuns: allPartnersBusyRuns
        )
        #expect(roomFallback.definition.agentTargets?[revRole] == sameRoomIdle.target)
        #expect(roomFallback.matchedRecentPartnerRoleIDs.isEmpty)
        #expect(roomFallback.matchedPeerRoleIDs == [revRole])

        // 4. Swapped-role past run falls back to Tier 1 co-runner cleanly.
        let swappedRuns: [AgentWorkflowRecentRun] = [
            .init(
                runID: UUID(),
                definitionID: def.id,
                createdAt: now,
                agentIDs: [olderPartner.agentID, devA.agentID],
                roleAgentIDs: [devRole: olderPartner.agentID, revRole: devA.agentID]
            ),
        ]
        let swappedResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: def,
            target: devA.target,
            instances: instances,
            occupancy: .known([]),
            recentRuns: swappedRuns
        )
        #expect(swappedResult.definition.agentTargets?[revRole] == olderPartner.target)
        #expect(swappedResult.matchedRecentPartnerRoleIDs == [revRole])

        // 5. Unknown occupancy pauses recent-partner auto-matching and keeps non-colliding saved binding.
        let unknownResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: def,
            target: devA.target,
            instances: instances,
            occupancy: .unknown,
            recentRuns: runs
        )
        #expect(unknownResult.definition.agentTargets?[revRole] == nil)
        #expect(unknownResult.unfilledRoleIDs == [revRole])
        #expect(unknownResult.matchedRecentPartnerRoleIDs.isEmpty)

        // 6. 3-role workflow maps exact `roleAgentIDs`, preserves Auto-create, and respects inactive-role conflict block.
        let roleDev = UUID(), roleRev = UUID(), roleTester = UUID(), roleUnused = UUID()
        let nodeDev = AgentWorkflowNode(name: "Dev", agentInstanceID: roleDev)
        let nodeRev = AgentWorkflowNode(name: "Rev", agentInstanceID: roleRev)
        let nodeTest = AgentWorkflowNode(name: "Test", agentInstanceID: roleTester)
        var threeRoleDef = AgentWorkflowDefinition(
            name: "Three Role",
            hostID: hostID,
            nodes: [nodeDev, nodeRev, nodeTest],
            edges: [
                .init(source: nodeDev.id, target: nodeRev.id),
                .init(source: nodeRev.id, target: nodeTest.id),
            ],
            entryNodeID: nodeDev.id
        )
        threeRoleDef.participants = [
            .init(agentInstanceID: roleDev, name: "Developer"),
            .init(agentInstanceID: roleRev, name: "Reviewer"),
            .init(agentInstanceID: roleTester, name: "Tester"),
            .init(agentInstanceID: roleUnused, name: "Unused"),
        ]
        threeRoleDef.usesRoles = true
        let pastRev = makeInstance(hostID: hostID, sessionID: roomB, pid: 107, roomName: "room-b", tabName: "past-rev", pluginID: "codex", directory: "/work/a")
        let pastTester = makeInstance(hostID: hostID, sessionID: roomC, pid: 108, roomName: "room-c", tabName: "past-tester", pluginID: "claude-code", directory: "/work/a")
        let threeRoleRuns: [AgentWorkflowRecentRun] = [
            .init(
                runID: UUID(),
                definitionID: threeRoleDef.id,
                createdAt: now,
                agentIDs: [devA.agentID, pastRev.agentID, pastTester.agentID],
                roleAgentIDs: [roleDev: devA.agentID, roleRev: pastRev.agentID, roleTester: pastTester.agentID]
            ),
        ]
        let threeExact = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: threeRoleDef,
            target: devA.target,
            instances: [devA, sameRoomIdle, pastRev, pastTester],
            occupancy: .known([]),
            recentRuns: threeRoleRuns
        )
        #expect(threeExact.definition.agentTargets?[roleRev] == pastRev.target)
        #expect(threeExact.definition.agentTargets?[roleTester] == pastTester.target)
        #expect(Set(threeExact.matchedRecentPartnerRoleIDs) == [roleRev, roleTester])

        // Auto-create on Tester stays preserved while Reviewer gets recent partner.
        let spec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/a")
        var withAutoCreate = threeRoleDef
        withAutoCreate.setLaunchSpec(spec, for: roleTester)
        let autoCreateResult = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: withAutoCreate,
            target: devA.target,
            instances: [devA, sameRoomIdle, pastRev, pastTester],
            occupancy: .known([]),
            recentRuns: threeRoleRuns
        )
        #expect(autoCreateResult.definition.agentTargets?[roleRev] == pastRev.target)
        #expect(autoCreateResult.definition.launchSpec(for: roleTester) == spec)
        #expect(autoCreateResult.definition.agentTargets?[roleTester] == nil)

        // Inactive role owning devA still blocks prebind.
        var inactiveConflictDef = threeRoleDef
        inactiveConflictDef.bind(devA.target, to: roleUnused)
        let blocked = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: inactiveConflictDef,
            target: devA.target,
            instances: [devA, sameRoomIdle, pastRev, pastTester],
            occupancy: .known([]),
            recentRuns: threeRoleRuns
        )
        #expect(blocked.blockedByInactiveRoleConflict)
        #expect(blocked.matchedRecentPartnerRoleIDs.isEmpty)
    }

    @Test("Recent run loader makes 0 RPCs for 2-role workflows and bounds 3+ role hydration to 3 runs and 1s timeout")
    func recentRunLoaderZeroRPCForTwoRoleAndBoundedTimeoutForMultiRole() async throws {
        let hostID = UUID()
        let roomA = UUID(), roomB = UUID(), roomC = UUID()
        let devA = makeInstance(hostID: hostID, sessionID: roomA, pid: 201, roomName: "room-a", tabName: "dev", pluginID: "codex", directory: "/work/a")
        let rev1 = makeInstance(hostID: hostID, sessionID: roomB, pid: 202, roomName: "room-b", tabName: "rev1", pluginID: "claude-code", directory: "/work/b")
        let rev2 = makeInstance(hostID: hostID, sessionID: roomB, pid: 203, roomName: "room-b", tabName: "rev2", pluginID: "claude-code", directory: "/work/b")
        let test1 = makeInstance(hostID: hostID, sessionID: roomC, pid: 204, roomName: "room-c", tabName: "test1", pluginID: "codex", directory: "/work/c")
        let offlineBusy = makeInstance(hostID: hostID, sessionID: roomC, pid: 205, roomName: "room-c", tabName: "busy", pluginID: "codex", directory: "/work/c", readiness: .busy)
        let instances = [devA, rev1, rev2, test1, offlineBusy]
        let now = Date()

        func makeRunSummary(
            id: UUID = UUID(),
            definition: AgentWorkflowDefinition,
            runInstances: [AgentWorkflowInstance],
            createdAt: Date
        ) -> AgentWorkflowRunSummary {
            var run = AgentWorkflowRun(
                id: id,
                definition: definition,
                instances: runInstances,
                createdAt: createdAt,
                authorizationExpiresAt: createdAt.addingTimeInterval(3_600)
            )
            run.status = .completed
            return AgentWorkflowRunSummary(run, includingAgents: true)
        }

        // 1. 2-role workflow: 0 `.runDefinition` RPCs.
        let (twoDef, _, _) = makeTwoRoleDefinition(hostID: hostID)
        let twoRunSummaries = [
            makeRunSummary(definition: twoDef, runInstances: [devA, rev1], createdAt: now),
            makeRunSummary(definition: twoDef, runInstances: [devA, rev2], createdAt: now.addingTimeInterval(-60)),
        ]
        let twoRoleFetchCount = LockIsolated(0)
        let twoLoaded = try await AgentWorkflowRecentRunLoader.load(
            for: twoDef,
            runs: twoRunSummaries,
            instances: instances,
            occupancy: .known([]),
            anchorAgentIDs: [devA.agentID],
            peerRoleCount: 1,
            fetchRunDefinition: { _ in
                twoRoleFetchCount.withValue { $0 += 1 }
                return nil
            }
        )
        #expect(twoRoleFetchCount.value == 0)
        #expect(twoLoaded.map(\.runID) == twoRunSummaries.map(\.id))

        // 2. 3-role workflow with 5 matching runs: caps hydration at 3 runs and degrades cleanly on 1s timeout.
        let rDev = UUID(), rRev = UUID(), rTest = UUID()
        let nDev = AgentWorkflowNode(name: "Dev", agentInstanceID: rDev)
        let nRev = AgentWorkflowNode(name: "Rev", agentInstanceID: rRev)
        let nTest = AgentWorkflowNode(name: "Test", agentInstanceID: rTest)
        var threeDef = AgentWorkflowDefinition(
            name: "Three Role Loader",
            hostID: hostID,
            nodes: [nDev, nRev, nTest],
            edges: [.init(source: nDev.id, target: nRev.id), .init(source: nRev.id, target: nTest.id)],
            entryNodeID: nDev.id
        )
        threeDef.participants = [
            .init(agentInstanceID: rDev, name: "Developer"),
            .init(agentInstanceID: rRev, name: "Reviewer"),
            .init(agentInstanceID: rTest, name: "Tester"),
        ]
        threeDef.usesRoles = true

        var mutableFastDef = threeDef
        mutableFastDef.bind(devA.target, to: rDev)
        mutableFastDef.bind(rev1.target, to: rRev)
        mutableFastDef.bind(test1.target, to: rTest)
        let fastDef = mutableFastDef

        let runIDs = (0..<5).map { _ in UUID() }
        let busyOnlyRunID = UUID()
        let threeRunSummaries: [AgentWorkflowRunSummary] = [
            // All other agents in this newest run are busy -> skipped before counting toward the 3-run cap.
            makeRunSummary(id: busyOnlyRunID, definition: threeDef, runInstances: [devA, offlineBusy], createdAt: now.addingTimeInterval(10)),
        ] + runIDs.enumerated().map { idx, id in
            makeRunSummary(
                id: id,
                definition: threeDef,
                runInstances: [devA, rev1, test1],
                createdAt: now.addingTimeInterval(TimeInterval(-idx * 30))
            )
        }

        let clock = TestClock()
        let requestedRunIDs = LockIsolated<[UUID]>([])
        let loadTask = Task {
            try await AgentWorkflowRecentRunLoader.load(
                for: threeDef,
                runs: threeRunSummaries,
                instances: instances,
                occupancy: .known([]),
                anchorAgentIDs: [devA.agentID],
                peerRoleCount: 2,
                sleep: { try await clock.sleep(for: $0) },
                fetchRunDefinition: { id in
                    requestedRunIDs.withValue { $0.append(id) }
                    if id == runIDs[0] {
                        return fastDef
                    }
                    if id == runIDs[1] {
                        throw AgentWorkflowError("Transient RPC failure")
                    }
                    // Simulate slow Host hanging past the 1s cap on runIDs[2].
                    try await clock.sleep(for: .seconds(10))
                    return fastDef
                }
            )
        }

        // Wait until all 3 bounded fetches have been issued, then advance TestClock past the 1s timeout.
        let waitDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while requestedRunIDs.value.count < 3, ContinuousClock.now < waitDeadline {
            await Task.yield()
        }
        #expect(Set(requestedRunIDs.value) == Set(runIDs.prefix(3)))
        #expect(!requestedRunIDs.value.contains(busyOnlyRunID))
        #expect(!requestedRunIDs.value.contains(runIDs[3]))
        #expect(!requestedRunIDs.value.contains(runIDs[4]))

        await clock.advance(by: .seconds(1))
        let threeLoaded = try await loadTask.value
        let byID = Dictionary(uniqueKeysWithValues: threeLoaded.map { ($0.runID, $0) })
        #expect(byID[runIDs[0]]?.roleAgentIDs == [rDev: devA.agentID, rRev: rev1.agentID, rTest: test1.agentID])
        // Errored run and timed-out run both degrade cleanly to empty roleAgentIDs while preserving agentIDs.
        #expect(byID[runIDs[1]]?.roleAgentIDs.isEmpty == true)
        #expect(byID[runIDs[1]]?.agentIDs == [devA.agentID, rev1.agentID, test1.agentID])
        #expect(byID[runIDs[2]]?.roleAgentIDs.isEmpty == true)
        #expect(byID[runIDs[2]]?.agentIDs == [devA.agentID, rev1.agentID, test1.agentID])
    }

    @Test("Picker model enforces unified 8-tier priority order, reason badges, cleared-role fallback, and unknown-occupancy guard")
    func pickerModelFollowsUnifiedEightTierPriorityOrderAndUnknownOccupancyGuard() {
        let hostID = UUID()
        let roomA = UUID(), roomB = UUID(), roomC = UUID(), roomD = UUID(), roomE = UUID(), roomF = UUID()
        let now = Date()

        // Anchor role (`devA`) lives in roomA at `/work/repo`.
        // Target role (`revRole`) originally prefers engine `"claude-code"`.
        // All 8 ranked tiers share `/work/repo` (D2/D3 hard directory gate), while `differentDirExcluded` verifies D3 exclusion.
        let devA = makeInstance(hostID: hostID, sessionID: roomA, pid: 301, roomName: "room-a", tabName: "dev", pluginID: "codex", directory: "/work/repo")
        let tier0Exact = makeInstance(hostID: hostID, sessionID: roomE, pid: 302, roomName: "room-e", tabName: "exact-partner", pluginID: "codex", directory: "/work/repo")
        let tier1CoRunner = makeInstance(hostID: hostID, sessionID: roomF, pid: 303, roomName: "room-f", tabName: "corunner", pluginID: "codex", directory: "/work/repo")
        let tier3SameRoomSameEngine = makeInstance(hostID: hostID, sessionID: roomA, pid: 304, roomName: "room-a", tabName: "same-room-claude", pluginID: "claude-code", directory: "/work/repo")
        let tier4SameRoomOtherEngine = makeInstance(hostID: hostID, sessionID: roomA, pid: 305, roomName: "room-a", tabName: "same-room-codex", pluginID: "codex", directory: "/work/repo")
        let tier5SavedOtherRoom = makeInstance(hostID: hostID, sessionID: roomB, pid: 306, roomName: "room-b", tabName: "saved-other-room", pluginID: "claude-code", directory: "/work/repo")
        let tier7OrdinaryInRoomB = makeInstance(hostID: hostID, sessionID: roomB, pid: 312, roomName: "room-b", tabName: "ordinary-in-room-b", pluginID: "codex", directory: "/work/repo")
        let tier6SameDirOtherRoom = makeInstance(hostID: hostID, sessionID: roomC, pid: 307, roomName: "room-c", tabName: "same-dir-other-room", pluginID: "codex", directory: "/work/repo")
        let tier7OtherAvailable = makeInstance(hostID: hostID, sessionID: roomD, pid: 308, roomName: "room-d", tabName: "other", pluginID: "codex", directory: "/work/unrelated")
        let busyHighPriority = makeInstance(hostID: hostID, sessionID: roomA, pid: 309, roomName: "room-a", tabName: "busy-same-room", pluginID: "claude-code", directory: "/work/repo", readiness: .busy)
        let busyLowPriority = makeInstance(hostID: hostID, sessionID: roomD, pid: 310, roomName: "room-d", tabName: "busy-other", pluginID: "codex", directory: "/work/repo", readiness: .busy)

        var (savedDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID)
        savedDef.bind(devA.target, to: devRole)
        savedDef.bind(tier5SavedOtherRoom.target, to: revRole)

        // Simulate `revRole` temporarily cleared to Needs Agent in working definition while savedDef retains its binding & engine.
        var workingDef = savedDef
        AgentWorkflowRoleMatcher.clearAssignment(for: revRole, in: &workingDef)

        let recentRuns: [AgentWorkflowRecentRun] = [
            .init(
                runID: UUID(),
                definitionID: savedDef.id,
                createdAt: now,
                agentIDs: [devA.agentID, tier0Exact.agentID],
                roleAgentIDs: [devRole: devA.agentID, revRole: tier0Exact.agentID]
            ),
            .init(
                runID: UUID(),
                definitionID: savedDef.id,
                createdAt: now.addingTimeInterval(-60),
                agentIDs: [devA.agentID, tier1CoRunner.agentID],
                roleAgentIDs: [devRole: tier1CoRunner.agentID, revRole: devA.agentID]
            ),
        ]

        // Intentionally supply instances in reverse order to prove ranking is priority-driven, not input-order-driven.
        let instances = [
            busyLowPriority,
            busyHighPriority,
            tier7OtherAvailable,
            tier7OrdinaryInRoomB,
            tier6SameDirOtherRoom,
            tier5SavedOtherRoom,
            tier4SameRoomOtherEngine,
            tier3SameRoomSameEngine,
            tier1CoRunner,
            tier0Exact,
            devA,
        ]

        let model = AgentWorkflowAgentPickerModel.build(
            instances: instances,
            definition: workingDef,
            roleID: revRole,
            occupancy: .known([]),
            savedDefinition: savedDef,
            recentRuns: recentRuns
        )

        // Exact D5 unified priority order (with D3 hard directory exclusion of `tier7OtherAvailable` at `/work/unrelated`):
        // Tier 2 (exact partner) > Tier 3 (co-runner) > Tier 6 (saved) > Tier 7 (same-session + engine > same-session) > Tier 8 (remaining same-dir sections).
        #expect(model.excludedByDirectoryCount == 1)
        #expect(model.primaryVisibleInstances.map(\.agentID) == [
            tier0Exact.agentID,
            tier1CoRunner.agentID,
            tier5SavedOtherRoom.agentID,
            tier3SameRoomSameEngine.agentID,
            tier4SameRoomOtherEngine.agentID,
            tier7OrdinaryInRoomB.agentID,
            tier6SameDirOtherRoom.agentID,
        ])
        #expect(model.recommended.map(\.agentID) == [
            tier0Exact.agentID,
            tier1CoRunner.agentID,
            tier5SavedOtherRoom.agentID,
            tier3SameRoomSameEngine.agentID,
            tier4SameRoomOtherEngine.agentID,
        ])
        #expect(model.roomSections.map(\.roomName) == ["room-b", "room-c"])
        #expect(model.roomSections[0].instances.map(\.agentID) == [tier7OrdinaryInRoomB.agentID])
        #expect(model.reasonsByAgentID[tier0Exact.agentID] == .recentPartnerExactRole)
        #expect(model.reasonsByAgentID[tier1CoRunner.agentID] == .recentPartner)
        #expect(model.reasonsByAgentID[tier3SameRoomSameEngine.agentID] == .sameSessionSameEngine)
        #expect(model.reasonsByAgentID[tier4SameRoomOtherEngine.agentID] == .sameSession)
        #expect(model.reasonsByAgentID[tier5SavedOtherRoom.agentID] == .savedBinding)
        #expect(model.reasonsByAgentID[tier6SameDirOtherRoom.agentID] == nil)
        #expect(model.reasonsByAgentID[tier7OtherAvailable.agentID] == nil)
        #expect(model.unavailableOrOccupied.map(\.agentID) == [busyHighPriority.agentID, busyLowPriority.agentID])

        // Sub-check Tier 6 (`savedBinding`) ranks after Tier 3 and before Tier 7 (`sameSession`).
        let tier2SavedInRoom = makeInstance(hostID: hostID, sessionID: roomA, pid: 311, roomName: "room-a", tabName: "saved-in-room", pluginID: "codex", directory: "/work/repo")
        var savedInRoomDef = savedDef
        savedInRoomDef.bind(tier2SavedInRoom.target, to: revRole)
        let tier2Model = AgentWorkflowAgentPickerModel.build(
            instances: instances + [tier2SavedInRoom],
            definition: workingDef,
            roleID: revRole,
            occupancy: .known([]),
            savedDefinition: savedInRoomDef,
            recentRuns: recentRuns
        )
        #expect(tier2Model.recommended.prefix(4).map(\.agentID) == [
            tier0Exact.agentID,
            tier1CoRunner.agentID,
            tier2SavedInRoom.agentID,
            tier4SameRoomOtherEngine.agentID,
        ])
        #expect(tier2Model.reasonsByAgentID[tier2SavedInRoom.agentID] == .savedBinding)

        // Sub-check cross-directory recent partners are excluded by D3 hard directory filter.
        let crossDirPartner = makeInstance(hostID: hostID, sessionID: roomE, pid: 319, roomName: "room-e", tabName: "cross-dir-partner", pluginID: "codex", directory: "/work/e")
        let crossDirModel = AgentWorkflowAgentPickerModel.build(
            instances: [devA, crossDirPartner, tier3SameRoomSameEngine, tier4SameRoomOtherEngine, tier6SameDirOtherRoom],
            definition: workingDef,
            roleID: revRole,
            occupancy: .known([]),
            savedDefinition: savedDef,
            recentRuns: [.init(runID: UUID(), definitionID: savedDef.id, createdAt: now, agentIDs: [devA.agentID, crossDirPartner.agentID], roleAgentIDs: [devRole: devA.agentID, revRole: crossDirPartner.agentID])],
            sameDirectoryOnly: true
        )
        #expect(crossDirModel.primaryVisibleInstances.map(\.agentID) == [
            tier3SameRoomSameEngine.agentID,
            tier4SameRoomOtherEngine.agentID,
            tier6SameDirOtherRoom.agentID,
        ])
        #expect(crossDirModel.excludedByDirectoryCount == 1)

        // Sub-check unknown occupancy pauses Recommended & badges while keeping same-directory Room list intact.
        let unknownModel = AgentWorkflowAgentPickerModel.build(
            instances: instances,
            definition: workingDef,
            roleID: revRole,
            occupancy: .unknown,
            savedDefinition: savedDef,
            recentRuns: recentRuns
        )
        #expect(unknownModel.recommended.isEmpty)
        #expect(unknownModel.reasonsByAgentID.isEmpty)
        #expect(unknownModel.primaryVisibleInstances.count == 7)

        // Sub-check single-role / no bound anchor never emits spurious `.recentPartner` badges.
        var noAnchorDef = savedDef
        AgentWorkflowRoleMatcher.clearAssignment(for: devRole, in: &noAnchorDef)
        AgentWorkflowRoleMatcher.clearAssignment(for: revRole, in: &noAnchorDef)
        let noAnchorModel = AgentWorkflowAgentPickerModel.build(
            instances: instances,
            definition: noAnchorDef,
            roleID: revRole,
            occupancy: .known([]),
            savedDefinition: savedDef,
            recentRuns: recentRuns
        )
        #expect(noAnchorModel.reasonsByAgentID[tier0Exact.agentID] == nil)
        #expect(noAnchorModel.reasonsByAgentID[tier1CoRunner.agentID] == nil)
    }

    @Test("Review round 1 #1–#4: deduplicates cross-page runs, locks newest-run roles first, pins history anchor, and unifies directory priority")
    func reviewRound1FixesDeduplicationMultiRoleOrderingAnchorAndDirectoryPriority() async throws {
        let hostID = UUID()
        let roomA = UUID(), roomB = UUID(), roomC = UUID()
        let now = Date()

        // --- #1: Cross-page duplicate runIDs are deduplicated stably without wasting the 3-run hydration cap ---
        let rDev = UUID(), rRev = UUID(), rTest = UUID()
        let nDev = AgentWorkflowNode(name: "Dev", agentInstanceID: rDev)
        let nRev = AgentWorkflowNode(name: "Rev", agentInstanceID: rRev)
        let nTest = AgentWorkflowNode(name: "Test", agentInstanceID: rTest)
        var threeDef = AgentWorkflowDefinition(
            name: "Three Role R1",
            hostID: hostID,
            nodes: [nDev, nRev, nTest],
            edges: [.init(source: nDev.id, target: nRev.id), .init(source: nRev.id, target: nTest.id)],
            entryNodeID: nDev.id
        )
        threeDef.participants = [
            .init(agentInstanceID: rDev, name: "Developer"),
            .init(agentInstanceID: rRev, name: "Reviewer"),
            .init(agentInstanceID: rTest, name: "Tester"),
        ]
        threeDef.usesRoles = true

        let agentA = makeInstance(hostID: hostID, sessionID: roomA, pid: 601, roomName: "room-a", tabName: "a", pluginID: "codex", directory: "/work/a")
        let agentB = makeInstance(hostID: hostID, sessionID: roomB, pid: 602, roomName: "room-b", tabName: "b", pluginID: "claude-code", directory: "/work/a")
        let agentC = makeInstance(hostID: hostID, sessionID: roomC, pid: 603, roomName: "room-c", tabName: "c", pluginID: "codex", directory: "/work/a")
        let agentD = makeInstance(hostID: hostID, sessionID: roomB, pid: 604, roomName: "room-b", tabName: "d-busy", pluginID: "claude-code", directory: "/work/a", readiness: .busy)
        let agentE = makeInstance(hostID: hostID, sessionID: roomC, pid: 605, roomName: "room-c", tabName: "e", pluginID: "claude-code", directory: "/work/a")
        let agentX = makeInstance(hostID: hostID, sessionID: roomB, pid: 606, roomName: "room-b", tabName: "x", pluginID: "codex", directory: "/work/a")
        let agentY = makeInstance(hostID: hostID, sessionID: roomB, pid: 607, roomName: "room-b", tabName: "y", pluginID: "claude-code", directory: "/work/a")
        let agentT = makeInstance(hostID: hostID, sessionID: roomC, pid: 608, roomName: "room-c", tabName: "t", pluginID: "codex", directory: "/work/a")

        func makeSummary(id: UUID, runInstances: [AgentWorkflowInstance], createdAt: Date) -> AgentWorkflowRunSummary {
            var run = AgentWorkflowRun(
                id: id,
                definition: threeDef,
                instances: runInstances,
                createdAt: createdAt,
                authorizationExpiresAt: createdAt.addingTimeInterval(3_600)
            )
            run.status = .completed
            return AgentWorkflowRunSummary(run, includingAgents: true)
        }

        let dupRun1 = UUID(), run2 = UUID(), run3 = UUID(), run4 = UUID()
        let overlappingPages = [
            makeSummary(id: dupRun1, runInstances: [agentA, agentB, agentC], createdAt: now),
            // Duplicate of dupRun1 appearing at start of page 2 after a concurrent run insert.
            makeSummary(id: dupRun1, runInstances: [agentA, agentB, agentC], createdAt: now),
            makeSummary(id: run2, runInstances: [agentA, agentB, agentC], createdAt: now.addingTimeInterval(-30)),
            makeSummary(id: run3, runInstances: [agentA, agentB, agentC], createdAt: now.addingTimeInterval(-60)),
            makeSummary(id: run4, runInstances: [agentA, agentB, agentC], createdAt: now.addingTimeInterval(-90)),
        ]
        let dedupBaseline = AgentWorkflowRecentRunLoader.baselineRuns(for: threeDef.id, from: overlappingPages)
        #expect(dedupBaseline.map(\.runID) == [dupRun1, run2, run3, run4])

        let fetchedIDs = LockIsolated<[UUID]>([])
        let loadedDedup = try await AgentWorkflowRecentRunLoader.load(
            for: threeDef,
            runs: overlappingPages,
            instances: [agentA, agentB, agentC],
            occupancy: .known([]),
            anchorAgentIDs: [agentA.agentID],
            peerRoleCount: 2,
            fetchRunDefinition: { id in
                fetchedIDs.withValue { $0.append(id) }
                return nil
            }
        )
        #expect(loadedDedup.map(\.runID) == [dupRun1, run2, run3, run4])
        #expect(Set(fetchedIDs.value) == [dupRun1, run2, run3])
        #expect(fetchedIDs.value.count == 3)

        // Duplicate entries in `matching` also preserve non-empty `roleAgentIDs`.
        let mergedMatching = AgentWorkflowRecentRun.matching([
            .init(runID: dupRun1, definitionID: threeDef.id, createdAt: now, agentIDs: [agentA.agentID, agentB.agentID]),
            .init(runID: dupRun1, definitionID: threeDef.id, createdAt: now, agentIDs: [agentA.agentID, agentB.agentID], roleAgentIDs: [rDev: agentA.agentID, rRev: agentB.agentID]),
        ], definitionID: threeDef.id, anchorAgentIDs: [agentA.agentID])
        #expect(mergedMatching.count == 1)
        #expect(mergedMatching[0].roleAgentIDs == [rDev: agentA.agentID, rRev: agentB.agentID])

        // --- #2: Multi-role walk-back assigns newest run's free exact-role partner B to Tester before older run can assign B to Reviewer ---
        let multiRoleHistory: [AgentWorkflowRecentRun] = [
            .init(runID: UUID(), definitionID: threeDef.id, createdAt: now, agentIDs: [agentA.agentID, agentD.agentID, agentB.agentID], roleAgentIDs: [rDev: agentA.agentID, rRev: agentD.agentID, rTest: agentB.agentID]),
            .init(runID: UUID(), definitionID: threeDef.id, createdAt: now.addingTimeInterval(-30), agentIDs: [agentA.agentID, agentB.agentID, agentC.agentID], roleAgentIDs: [rDev: agentA.agentID, rRev: agentB.agentID, rTest: agentC.agentID]),
            .init(runID: UUID(), definitionID: threeDef.id, createdAt: now.addingTimeInterval(-60), agentIDs: [agentA.agentID, agentE.agentID, agentC.agentID], roleAgentIDs: [rDev: agentA.agentID, rRev: agentE.agentID, rTest: agentC.agentID]),
        ]
        let multiRolePrebind = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: threeDef,
            target: agentA.target,
            instances: [agentA, agentB, agentC, agentD, agentE],
            occupancy: .known([]),
            recentRuns: multiRoleHistory
        )
        #expect(multiRolePrebind.definition.agentTargets?[rTest] == agentB.target)
        #expect(multiRolePrebind.definition.agentTargets?[rRev] == agentE.target)
        #expect(Set(multiRolePrebind.matchedRecentPartnerRoleIDs) == [rRev, rTest])

        // --- #3: Pinned historyAnchorAgentID keeps Reviewer picker anchored on A (excluding X+Y+T from Recent partner) ---
        var preboundWorking = threeDef
        preboundWorking.bind(agentA.target, to: rDev)
        preboundWorking.bind(agentB.target, to: rRev)
        preboundWorking.bind(agentT.target, to: rTest)
        let crossTeamRuns: [AgentWorkflowRecentRun] = [
            .init(runID: UUID(), definitionID: threeDef.id, createdAt: now, agentIDs: [agentX.agentID, agentY.agentID, agentT.agentID], roleAgentIDs: [rDev: agentX.agentID, rRev: agentY.agentID, rTest: agentT.agentID]),
            .init(runID: UUID(), definitionID: threeDef.id, createdAt: now.addingTimeInterval(-60), agentIDs: [agentA.agentID, agentB.agentID, agentT.agentID], roleAgentIDs: [rDev: agentA.agentID, rRev: agentB.agentID, rTest: agentT.agentID]),
        ]
        let anchoredPicker = AgentWorkflowAgentPickerModel.build(
            instances: [agentA, agentB, agentT, agentX, agentY],
            definition: preboundWorking,
            roleID: rRev,
            occupancy: .known([]),
            savedDefinition: threeDef,
            historyAnchorAgentID: agentA.agentID,
            recentRuns: crossTeamRuns
        )
        #expect(anchoredPicker.primaryVisibleInstances.first?.agentID == agentB.agentID)
        #expect(anchoredPicker.reasonsByAgentID[agentB.agentID] == .recentPartnerExactRole)
        #expect(anchoredPicker.reasonsByAgentID[agentY.agentID] == nil)

        // When entry role changes away from A to X, stale A anchor is ignored and X+Y+T matches cleanly.
        var changedEntryWorking = preboundWorking
        changedEntryWorking.bind(agentX.target, to: rDev)
        let changedAnchorPicker = AgentWorkflowAgentPickerModel.build(
            instances: [agentA, agentB, agentT, agentX, agentY],
            definition: changedEntryWorking,
            roleID: rRev,
            occupancy: .known([]),
            savedDefinition: threeDef,
            historyAnchorAgentID: agentA.agentID,
            recentRuns: crossTeamRuns
        )
        #expect(changedAnchorPicker.primaryVisibleInstances.first?.agentID == agentY.agentID)
        #expect(changedAnchorPicker.reasonsByAgentID[agentY.agentID] == .recentPartnerExactRole)

        // --- #4: Explicit workflow target directory overrides anchor Agent's directory in BOTH prebindForAgent and Picker ---
        let peerCurrentDir = makeInstance(hostID: hostID, sessionID: roomA, pid: 609, roomName: "room-a", tabName: "peer-a", pluginID: "claude-code", directory: "/work/a")
        let peerTargetDir = makeInstance(hostID: hostID, sessionID: roomA, pid: 610, roomName: "room-a", tabName: "peer-target", pluginID: "claude-code", directory: "/work/target")
        let savedOfflineRev = makeInstance(hostID: hostID, sessionID: roomB, pid: 611, roomName: "room-b", tabName: "saved", pluginID: "claude-code", directory: "/work/other")
        var (explicitDirDef, expDev, expRev) = makeTwoRoleDefinition(hostID: hostID, workingDirectory: "/work/target")
        explicitDirDef.bind(savedOfflineRev.target, to: expRev)

        let explicitDirInstances = [agentA, peerCurrentDir, peerTargetDir, savedOfflineRev]
        let explicitPrebind = AgentWorkflowRoleMatcher.prebindForAgent(
            definition: explicitDirDef,
            target: agentA.target,
            instances: explicitDirInstances,
            occupancy: .known([])
        )
        let explicitPicker = AgentWorkflowAgentPickerModel.build(
            instances: explicitDirInstances,
            definition: explicitPrebind.definition,
            roleID: expRev,
            occupancy: .known([]),
            savedDefinition: explicitDirDef,
            historyAnchorAgentID: agentA.agentID
        )
        #expect(explicitPrebind.definition.agentTargets?[expRev] == peerTargetDir.target)
        #expect(explicitPicker.primaryVisibleInstances.first?.agentID == peerTargetDir.agentID)
        let dirCheck = AgentWorkflowDirectoryCheck.evaluate(
            definition: explicitPrebind.definition,
            instances: explicitDirInstances,
            homeDirectory: nil
        )
        #expect(dirCheck.requiresConfirmation)
    }

    @Test("Review round 2 #3: bound peer agents excluded from Picker do not consume the 3-run hydration budget")
    func reviewRound2ExcludedCandidatesDoNotConsumeHydrationBudget() async throws {
        let hostID = UUID()
        let roomA = UUID(), roomB = UUID(), roomC = UUID(), roomD = UUID()
        let now = Date()

        let agentA = makeInstance(hostID: hostID, sessionID: roomA, pid: 801, roomName: "room-a", tabName: "a", pluginID: "codex", directory: "/work/a")
        let busyD1 = makeInstance(hostID: hostID, sessionID: roomB, pid: 802, roomName: "room-b", tabName: "d1", pluginID: "claude-code", directory: "/work/b", readiness: .busy)
        let busyD2 = makeInstance(hostID: hostID, sessionID: roomB, pid: 803, roomName: "room-b", tabName: "d2", pluginID: "claude-code", directory: "/work/b", readiness: .busy)
        let busyD3 = makeInstance(hostID: hostID, sessionID: roomB, pid: 804, roomName: "room-b", tabName: "d3", pluginID: "claude-code", directory: "/work/b", readiness: .busy)
        let agentT = makeInstance(hostID: hostID, sessionID: roomC, pid: 805, roomName: "room-c", tabName: "t", pluginID: "codex", directory: "/work/a")
        // B has a DIFFERENT engine ("codex") from Reviewer's saved engine ("claude-code"), whereas E matches "claude-code".
        let agentB = makeInstance(hostID: hostID, sessionID: roomD, pid: 806, roomName: "room-d", tabName: "b-rev", pluginID: "codex", directory: "/work/a")
        let agentE = makeInstance(hostID: hostID, sessionID: roomD, pid: 807, roomName: "room-d", tabName: "e-test", pluginID: "claude-code", directory: "/work/a")
        let savedRev = makeInstance(hostID: hostID, sessionID: roomB, pid: 808, roomName: "room-b", tabName: "saved-rev", pluginID: "claude-code", directory: "/work/b", readiness: .unavailable)
        let instances = [agentA, busyD1, busyD2, busyD3, agentT, agentB, agentE, savedRev]

        let rDev = UUID(), rRev = UUID(), rTest = UUID()
        let nDev = AgentWorkflowNode(name: "Dev", agentInstanceID: rDev)
        let nRev = AgentWorkflowNode(name: "Rev", agentInstanceID: rRev)
        let nTest = AgentWorkflowNode(name: "Test", agentInstanceID: rTest)
        var savedDef = AgentWorkflowDefinition(
            name: "Three Role Budget R2",
            hostID: hostID,
            nodes: [nDev, nRev, nTest],
            edges: [.init(source: nDev.id, target: nRev.id), .init(source: nRev.id, target: nTest.id)],
            entryNodeID: nDev.id
        )
        savedDef.participants = [
            .init(agentInstanceID: rDev, name: "Developer"),
            .init(agentInstanceID: rRev, name: "Reviewer"),
            .init(agentInstanceID: rTest, name: "Tester"),
        ]
        savedDef.usesRoles = true
        savedDef.bind(savedRev.target, to: rRev)

        var workingDef = savedDef
        workingDef.bind(agentA.target, to: rDev)
        workingDef.bind(agentT.target, to: rTest)
        AgentWorkflowRoleMatcher.clearAssignment(for: rRev, in: &workingDef)

        var mutableRun4Def = savedDef
        mutableRun4Def.bind(agentA.target, to: rDev)
        mutableRun4Def.bind(agentB.target, to: rRev)
        mutableRun4Def.bind(agentE.target, to: rTest)
        let run4Def = mutableRun4Def

        func summary(_ id: UUID, _ runInstances: [AgentWorkflowInstance], offsetSeconds: TimeInterval) -> AgentWorkflowRunSummary {
            var run = AgentWorkflowRun(
                id: id,
                definition: savedDef,
                instances: runInstances,
                createdAt: now.addingTimeInterval(-offsetSeconds),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            run.status = .completed
            return AgentWorkflowRunSummary(run, includingAgents: true)
        }

        let run1ID = UUID(), run2ID = UUID(), run3ID = UUID(), run4ID = UUID()
        let summaries = [
            summary(run1ID, [agentA, busyD1, agentT], offsetSeconds: 10),
            summary(run2ID, [agentA, busyD2, agentT], offsetSeconds: 20),
            summary(run3ID, [agentA, busyD3, agentT], offsetSeconds: 30),
            summary(run4ID, [agentA, agentB, agentE], offsetSeconds: 40),
        ]

        let fetchedRunIDs = LockIsolated<[UUID]>([])
        let loaded = try await AgentWorkflowRecentRunLoader.load(
            for: workingDef,
            runs: summaries,
            instances: instances,
            occupancy: .known([]),
            anchorAgentIDs: [agentA.agentID],
            excludedCandidateAgentIDs: [agentA.agentID, agentT.agentID],
            peerRoleCount: 2,
            fetchRunDefinition: { id in
                fetchedRunIDs.withValue { $0.append(id) }
                return id == run4ID ? run4Def : nil
            }
        )

        #expect(fetchedRunIDs.value == [run4ID])
        let pickerModel = AgentWorkflowAgentPickerModel.build(
            instances: instances,
            definition: workingDef,
            roleID: rRev,
            occupancy: .known([]),
            savedDefinition: savedDef,
            historyAnchorAgentID: agentA.agentID,
            recentRuns: loaded
        )
        #expect(pickerModel.primaryVisibleInstances.first?.agentID == agentB.agentID)
        #expect(pickerModel.reasonsByAgentID[agentB.agentID] == .recentPartnerExactRole)
        #expect(pickerModel.reasonsByAgentID[agentE.agentID] == .recentPartner)
    }
}

#if os(macOS)
    @MainActor
    @Suite(.serialized)
    struct AgentWorkflowSelectionAndDraftUITests {
        @MainActor
        @Observable
        final class LateBoundaryState {
            var text = ""
            var ids: [UUID] = []
            var attachments: [UUID: AgentWorkflowAttachment] = [:]
            var importedIDs: Set<UUID> = []
            var importing = false
            var activeImport: AgentWorkflowImageImport?
            var abandonLateImports = false
            var uncancelledTask: Task<Void, Never>?
        }

        @MainActor
        struct LateBoundaryHarness: View {
            let endpoint: AgentWorkflowEndpoint
            let hostID: UUID
            @Bindable var state: LateBoundaryState
            var body: some View {
                AgentWorkflowImageInput(
                    endpoint: endpoint,
                    hostID: hostID,
                    title: "Task",
                    text: $state.text,
                    ids: $state.ids,
                    attachments: $state.attachments,
                    importedIDs: $state.importedIDs,
                    importing: $state.importing,
                    activeImport: $state.activeImport,
                    shouldDiscardLateCancelledImport: { state.abandonLateImports },
                    onDiscardLateCancelledImport: { id in
                        Task { _ = try? await endpoint.request(.discardAttachments([id]), hostID: hostID) }
                    }
                )
                .onChange(of: state.activeImport?.id) { _, _ in
                    guard let current = state.activeImport else { return }
                    // Run without cancelling on importing=false so importImage returns normally
                    // and exercises AgentWorkflowImageInput's post-importImage boundary directly.
                    state.uncancelledTask = Task { await current.perform() }
                }
            }
        }

        @MainActor
        @Observable
        final class SheetHostState {
            var showingSheet = false
        }

        @MainActor
        struct StartSheetHostHarness: View {
            let endpoint: AgentWorkflowEndpoint
            let hostID: UUID
            let definitionID: UUID
            let navigation: AgentWorkflowNavigation
            var instances: [AgentWorkflowInstance] = []
            @Bindable var state: SheetHostState
            var body: some View {
                Color.clear
                    .frame(width: 760, height: 680)
                    .sheet(isPresented: $state.showingSheet) {
                        AgentWorkflowStartView(
                            endpoint: endpoint,
                            hostID: hostID,
                            definitionID: definitionID,
                            sourceRunID: UUID(),
                            presentationStyle: .sheet,
                            navigation: navigation,
                            openAgent: { _ in }
                        ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: instances))
                    }
            }
        }

        @MainActor
        @Observable
        final class SwitchableEndpoints {
            var includeRemote = true
        }

        @MainActor
        @Observable
        final class PickerHarnessState {
            var instances: [AgentWorkflowInstance]
            var occupancy: AgentWorkflowOccupancy = .unknown
            var recentRuns: [AgentWorkflowRecentRun] = []
            var chosen: AgentWorkflowInstance?
            init(instances: [AgentWorkflowInstance]) {
                self.instances = instances
            }
        }

        @MainActor
        struct PickerHarnessView: View {
            let savedDef: AgentWorkflowDefinition
            let workingDef: AgentWorkflowDefinition
            let revRole: UUID
            @Bindable var state: PickerHarnessState
            var body: some View {
                AgentWorkflowAgentPicker(
                    instances: state.instances,
                    definition: workingDef,
                    purpose: .role(revRole),
                    occupancy: state.occupancy,
                    savedDefinition: savedDef,
                    recentRuns: state.recentRuns,
                    isPopover: false,
                    refreshing: false,
                    error: nil,
                    refresh: { }
                ) { picked in
                    state.chosen = picked
                }
            }
        }

        private func element(_ value: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            var visited = Set<ObjectIdentifier>()
            return findElement(value, in: root, attributeName: attributeName, visited: &visited)
        }

        private func findElement(
            _ value: String,
            in root: Any,
            attributeName: String,
            visited: inout Set<ObjectIdentifier>
        ) -> NSObject? {
            guard let object = root as? NSObject else { return nil }
            guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
            if let found = attribute(attributeName, from: object) as? String, found == value {
                return object
            }
            for key in ["accessibilityChildren", "accessibilityContents"] {
                guard let children = attribute(key, from: object) as? [Any] else { continue }
                for child in children {
                    if let match = findElement(value, in: child, attributeName: attributeName, visited: &visited) {
                        return match
                    }
                }
            }
            if let view = object as? NSView {
                for subview in view.subviews {
                    if let match = findElement(value, in: subview, attributeName: attributeName, visited: &visited) {
                        return match
                    }
                }
            }
            if let window = object as? NSWindow {
                if let content = window.contentView, let match = findElement(value, in: content, attributeName: attributeName, visited: &visited) {
                    return match
                }
                for sheet in window.sheets {
                    if let match = findElement(value, in: sheet, attributeName: attributeName, visited: &visited) {
                        return match
                    }
                }
            }
            return nil
        }

        private func attribute(_ name: String, from object: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }

        private func isEnabled(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            guard node.responds(to: selector), let implementation = node.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        private func press(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let implementation = node.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        private func waitUntil(_ description: String, timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out waiting for: \(description)")
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        @Test("Embedded Quick Start degrades cleanly when older Host fails launchCatalog, preserves requestID on start timeout retry, and never discards pendingStart attachments")
        func embeddedQuickStartDegradesOnLaunchCatalogErrorAndRetriesIdempotently() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 42,
                processRuntimeID: "rt-42",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%42",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(
                name: "Feature",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                initialInput: .init(text: "Ship feature")
            )
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            definition.bind(agent.target, to: roleID)

            var requestIDs: [UUID] = []
            var discardedIDs: [UUID] = []
            var launchCatalogCalls = 0
            var startAttempt = 0

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    response.definitions = .init(items: [.init(definition, includingAgents: true)], nextOffset: nil)
                case .definition:
                    response.definition = definition
                case .catalog:
                    response.instances = .init(items: [agent], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog:
                    launchCatalogCalls += 1
                    // Simulate older Host / transient catalog failure.
                    throw AgentWorkflowError("Launch catalog unsupported on older Host.")
                case let .discardAttachments(ids):
                    discardedIDs.append(contentsOf: ids)
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    requestIDs.append(requestID)
                    startAttempt += 1
                    if startAttempt == 1 {
                        throw AgentWorkflowError("Timed out waiting for Host response.")
                    }
                    let run = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                    response.run = .init(run, currentInstances: [agent])
                default:
                    break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            // Finding #9: Optional launchCatalog is actually requested for live-bound workflows,
            // and older Host failure must NOT block Start.
            try await waitUntil("Optional launchCatalog attempted and Embedded Quick Start enabled despite failure") {
                launchCatalogCalls >= 1
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }

            // First attempt times out -> preserves pendingStart & marks unconfirmed start on navigation.
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("First start timed out and Retry is enabled") {
                requestIDs.count == 1
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
                    && element("workflow-start-unconfirmed", in: window) != nil
                    && navigation.activeStartDraft?.hasUnconfirmedStart == true
            }
            #expect(requestIDs.count == 1)
            #expect(discardedIDs.isEmpty)

            // Attempting to switch to Details while unconfirmed must prompt confirmation instead of dropping retry state.
            _ = try press(#require(element("workflow-open-configuration-details", in: window)))
            try await waitUntil("Pending confirmation blocks switching to Details during unconfirmed start") {
                navigation.pendingUserNavigation?.configurationPresentation == .details
            }
            navigation.cancelPendingUserNavigation()

            // Finding #3: Leaving via queued notification ("Discard & Open") while unconfirmed
            // must STILL preserve pendingStart in navigation so returning reuses the exact same requestID!
            let otherRunID = UUID()
            navigation.open(.init(hostID: hostID, runID: otherRunID, eventID: UUID()), route: "local", source: .externalNotification)
            try await waitUntil("Queued notification banner visible during unconfirmed start") {
                element("workflow-queued-notification-open", in: window) != nil
            }
            _ = try press(#require(element("workflow-queued-notification-open", in: window)))
            try await waitUntil("Navigated away to queued run while keeping persisted pendingStart") {
                navigation.path.last == .run(route: "local", hostID: hostID, id: otherRunID)
                    && navigation.storedStartDraft(for: .init(route: "local", hostID: hostID, definitionID: definition.id))?.hasUnconfirmedStart == true
            }
            #expect(discardedIDs.isEmpty)

            // Return to configuration -> restores exact unconfirmed pendingStart and Retry reuses the same requestID.
            navigation.requestNavigation(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)], source: .userSelection)
            try await waitUntil("Returning restored unconfirmed Retry button") {
                element("workflow-start-unconfirmed", in: window) != nil
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Idempotent retry succeeded and navigated to run") {
                if case let .run(_, _, startedID) = navigation.path.last, startedID != otherRunID {
                    return true
                }
                return false
            }
            try #require(requestIDs.count == 2)
            #expect(requestIDs[0] == requestIDs[1])
            #expect(discardedIDs.isEmpty)
        }

        @Test("Switching Host or configuration with dirty start draft discards draft attachments only after confirmation and preserves them when staying")
        func switchingConfigurationOrHostCleansUpDraftAttachmentsOnlyWhenConfirmed() async {
            let hostID = UUID(), defA = UUID(), defB = UUID()
            let draftImageID = UUID()
            var discarded: [UUID] = []
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                if case let .discardAttachments(ids) = request.operation {
                    discarded.append(contentsOf: ids)
                }
                return AgentWorkflowResponse(hostID: hostID)
            }
            let nav = AgentWorkflowNavigation()
            nav.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
            nav.activeStartDraft = .init(route: "local", hostID: hostID, definitionID: defA, hasUncommittedChanges: true, hasUnconfirmedStart: false)
            nav.pendingStartDraftCleanup = {
                _ = try? await endpoint.request(.discardAttachments([draftImageID]), hostID: hostID)
            }

            // Switching to another configuration while dirty holds pendingUserNavigation; canceling keeps attachments.
            nav.requestNavigation(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defB)], source: .userSelection)
            #expect(nav.pendingUserNavigation != nil)
            nav.cancelPendingUserNavigation()
            #expect(discarded.isEmpty)
            #expect(nav.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])

            // Switching to another Host and confirming discards draft attachments once and completes navigation.
            nav.openHost(route: "remote-mac", source: .userSelection)
            #expect(nav.pendingUserNavigation?.path == [.host("remote-mac")])
            await nav.confirmPendingUserNavigation()
            #expect(discarded == [draftImageID])
            #expect(nav.path == [.host("remote-mac")])
            #expect(nav.activeStartDraft == nil)
        }

        @Test("Embedded Quick Start pauses automatic room fill when occupancy is unknown and supports Swap, Reset, and same-dir alignment when known")
        func embeddedQuickStartSupportsOccupancyUnknownGuardSameDirAlignSwapAndReset() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), devRole = UUID(), revRole = UUID()
            let roomA = UUID(), roomB = UUID()
            let devAgent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 10,
                processRuntimeID: "rt-10",
                workspacePane: .init(serverID: "s1", sessionID: roomA, windowID: UUID(), paneID: UUID()),
                paneID: "%10",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · dev",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let revSameDir = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "claude-code",
                processID: 11,
                processRuntimeID: "rt-11",
                workspacePane: .init(serverID: "s1", sessionID: roomA, windowID: UUID(), paneID: UUID()),
                paneID: "%11",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · rev",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let revOtherRoom = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "claude-code",
                processID: 12,
                processRuntimeID: "rt-12",
                workspacePane: .init(serverID: "s1", sessionID: roomB, windowID: UUID(), paneID: UUID()),
                paneID: "%12",
                conversationID: UUID().uuidString,
                displayName: "hearlo · rev",
                workingDirectory: "/Users/dev/hearlo",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var definition = AgentWorkflowDefinition(
                name: "Feature",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id,
                initialInput: .init(text: "Ship feature")
            )
            definition.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
            ]
            definition.usesRoles = true
            definition.bind(devAgent.target, to: devRole)
            definition.bind(revOtherRoom.target, to: revRole)

            // Phase 1: occupancy unknown (runs RPC fails) disables Room Quick-Fill and suppresses auto-align chip,
            // while keeping manual Change Agent button enabled.
            let unknownEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [devAgent, revSameDir, revOtherRoom], nextOffset: nil)
                case .runs: throw AgentWorkflowError("Transient runs query failure")
                default: break
                }
                return response
            }
            let unknownNav = AgentWorkflowNavigation()
            unknownNav.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            let unknownWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 780), styleMask: .titled, backing: .buffered, defer: false)
            unknownWindow.isReleasedWhenClosed = false
            unknownWindow.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [unknownEndpoint] },
                openAgent: { _, _ in },
                navigation: unknownNav
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revSameDir, revOtherRoom])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            unknownWindow.orderBack(nil)
            defer { unknownWindow.close() }

            try await waitUntil("Occupancy unknown disables room quick-fill while preserving manual agent picker") {
                element("workflow-start-occupancy-unknown", in: unknownWindow) != nil
                    && element("workflow-start-room-picker", in: unknownWindow).map(isEnabled) == false
                    && element("workflow-role-agent-\(revRole)", in: unknownWindow).map(isEnabled) == true
            }
            #expect(element("workflow-role-align-dir-\(revRole)", in: unknownWindow) == nil)
            unknownWindow.close()

            // Phase 2: occupancy known enables Room Quick-Fill, 1-click same-dir align, Swap, and Reset.
            let knownEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [devAgent, revSameDir, revOtherRoom], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                default: break
                }
                return response
            }
            let knownNav = AgentWorkflowNavigation()
            knownNav.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            let knownWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 780), styleMask: .titled, backing: .buffered, defer: false)
            knownWindow.isReleasedWhenClosed = false
            knownWindow.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [knownEndpoint] },
                openAgent: { _, _ in },
                navigation: knownNav
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revSameDir, revOtherRoom])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            knownWindow.orderBack(nil)
            defer { knownWindow.close() }

            try await waitUntil("Same-directory alignment chip and Swap appear when occupancy is known") {
                element("workflow-start-room-picker", in: knownWindow).map(isEnabled) == true
                    && element("workflow-role-align-dir-\(revRole)", in: knownWindow) != nil
                    && element("workflow-start-swap-roles", in: knownWindow) != nil
            }
            // Clicking same-directory alignment aligns Reviewer to ctrlx · rev, clears warning, marks draft dirty, and enables Reset.
            _ = try press(#require(element("workflow-role-align-dir-\(revRole)", in: knownWindow)))
            try await waitUntil("Same-dir alignment applied and Reset appeared") {
                element("workflow-role-align-dir-\(revRole)", in: knownWindow) == nil
                    && element("workflow-start-reset-roles", in: knownWindow) != nil
                    && knownNav.activeStartDraft?.hasUncommittedChanges == true
            }
            // Reset restores saved roles and clears dirty draft state.
            _ = try press(#require(element("workflow-start-reset-roles", in: knownWindow)))
            try await waitUntil("Reset restored saved roles and cleared dirty state") {
                element("workflow-start-reset-roles", in: knownWindow) == nil
                    && knownNav.activeStartDraft?.hasUncommittedChanges == false
            }
        }

        @Test("Findings #2/#15: Embedded draft survives transient disappearance, and real Alert Discard button cleans up attachments and navigates")
        func embeddedDraftSurvivesDisappearanceAndRealAlertConfirmDiscardsAndNavigates() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), otherDefID = UUID()
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 30,
                processRuntimeID: "rt-30",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%30",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(
                name: "Feature",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                initialInput: .init(text: "Initial")
            )
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            definition.bind(agent.target, to: roleID)

            var uploaded: [UUID] = []
            var discarded: [UUID] = []
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .uploadAttachment(.image(id, name, mediaType, bytes, hash)):
                    uploaded.append(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [.init(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: hash)]
                case let .discardAttachments(ids):
                    discarded.append(contentsOf: ids)
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 760), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Embedded text editor loaded") { findTextView(hosting) != nil }
            let editor = try #require(findTextView(hosting))
            editor.string = "Edited task draft"
            editor.delegate?.textDidChange?(Notification(name: NSText.didChangeNotification, object: editor))
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            editor.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Image uploaded and draft marked dirty") {
                uploaded.count == 1 && navigation.activeStartDraft?.hasUncommittedChanges == true
            }

            // Simulate transient disappearance (iOS Tab switch / conflict Run push): tear down view without abandoning navigation.
            window.contentView = NSView()
            try await Task.sleep(for: .milliseconds(80))
            #expect(discarded.isEmpty)

            // Re-mount view: draft text and uploaded image must both be restored cleanly with 0 discards.
            let remounted = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = remounted
            try await waitUntil("Remounted embedded StartView restored task text draft") {
                findTextView(remounted)?.string == "Edited task draft"
            }
            #expect(discarded.isEmpty)

            // Finding #15: trigger real SwiftUI Alert and click the REAL Discard button inside the alert sheet!
            navigation.requestNavigation(
                to: [.host("local"), .configuration(route: "local", hostID: hostID, id: otherDefID)],
                source: .userSelection
            )
            try await waitUntil("Alert confirmation sheet presented") {
                window.sheets.contains { element("workflow-draft-confirm-discard", in: $0) != nil }
                    || element("workflow-draft-confirm-discard", in: window) != nil
            }
            let discardButton = try #require(
                window.sheets.compactMap { element("workflow-draft-confirm-discard", in: $0) }.first
                    ?? element("workflow-draft-confirm-discard", in: window)
            )
            _ = press(discardButton)
            try await waitUntil("Real Alert Discard button discarded uploaded image and completed navigation") {
                discarded == uploaded
                    && navigation.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: otherDefID)]
            }
        }

        @Test("Finding #4: Split-mode Run again and New workflow start respect dirty start draft before replacing detail")
        func splitSidebarRerunAndStartRunRespectActiveDraftGuard() async throws {
            let hostID = UUID(), defA = UUID(), defB = UUID(), runB = UUID()
            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
            navigation.activeStartDraft = .init(route: "local", hostID: hostID, definitionID: defA, hasUncommittedChanges: true, hasUnconfirmedStart: false)

            // Protected action holds Run again Sheet launch until user confirms.
            var openedRerunSheet = false
            navigation.requestProtectedAction { openedRerunSheet = true }
            #expect(!openedRerunSheet)
            #expect(navigation.pendingUserNavigation != nil)
            navigation.cancelPendingUserNavigation()
            #expect(!openedRerunSheet)

            // Confirming protected action discards draft and opens the sheet.
            navigation.requestProtectedAction { openedRerunSheet = true }
            await navigation.confirmPendingUserNavigation()
            #expect(openedRerunSheet)
            #expect(navigation.activeStartDraft == nil)

            // Defense-in-depth in startRun: if a sheet starts B while A's draft is dirty, startRun queues instead of overwriting A.
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
            navigation.activeStartDraft = .init(route: "local", hostID: hostID, definitionID: defA, hasUncommittedChanges: true, hasUnconfirmedStart: false)
            let nodeB = AgentWorkflowNode(name: "Run B", agentInstanceID: UUID())
            let definitionB = AgentWorkflowDefinition(id: defB, name: "Config B", hostID: hostID, nodes: [nodeB], edges: [], entryNodeID: nodeB.id)
            let startedB = AgentWorkflowRun(id: runB, definition: definitionB, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { _ in
                var response = AgentWorkflowResponse(hostID: hostID)
                response.run = .init(startedB, currentInstances: [])
                return response
            }
            _ = try await navigation.startRun(
                .start(definitionID: defB, expectedRevision: definitionB.revision, requestID: UUID(), authorizationExpiresAt: Date().addingTimeInterval(3_600), initialInput: .init(), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
                endpoint: endpoint,
                hostID: hostID,
                configurationID: defB,
                fromSplitSidebar: true
            )
            #expect(navigation.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
            #expect(navigation.queuedExternalNavigation?.path == [.host("local"), .run(route: "local", hostID: hostID, id: runB)])
        }

        @Test("Finding #6: Hidden Workflow RunView pauses polling and never marks unread notifications read until visible")
        func hiddenRunViewDoesNotAcknowledgeUnreadNotifications() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), runID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: UUID())
            let def = AgentWorkflowDefinition(name: "Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(id: runID, definition: def, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            run.status = .paused
            let unreadNotification = AgentWorkflowNotification(run: run, hostID: hostID, kind: .attention)
            var readNotification = unreadNotification
            readNotification.viewedAt = Date()

            var ackCount = 0
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                response.supportsNotificationRead = true
                switch request.operation {
                case .run:
                    response.run = .init(run, currentInstances: [])
                    response.run?.notification = ackCount > 0 ? readNotification : unreadNotification
                case .invocations:
                    response.invocations = .init(items: [], nextOffset: nil)
                case .acknowledgeNotification:
                    ackCount += 1
                    response.run = .init(run, currentInstances: [])
                    response.run?.notification = readNotification
                default: break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowRunView(
                endpoint: endpoint,
                hostID: hostID,
                runID: runID,
                openAgent: { _ in }
            ).environment(\.scenePhase, .active)
                .environment(\.isWorkflowWorkspaceVisible, false)
                .dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            try await Task.sleep(for: .milliseconds(150))
            #expect(ackCount == 0)

            // Switching visibility to true allows immediate read acknowledgment.
            window.contentView = NSHostingView(rootView: AgentWorkflowRunView(
                endpoint: endpoint,
                hostID: hostID,
                runID: runID,
                openAgent: { _ in }
            ).environment(\.scenePhase, .active)
                .environment(\.isWorkflowWorkspaceVisible, true)
                .dependency(\.continuousClock, TestClock()))
            try await waitUntil("Visible RunView acknowledged unread notification") { ackCount == 1 }
        }

        @Test("Findings #11/#12: Picker defaults to Available only with collapsed unavailable count, never auto-selects busy Agents, and Editor passes full shared Picker props")
        func pickerDefaultsAvailableOnlyAndEditorWiresSharedPickerProps() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let busyAgent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 50,
                processRuntimeID: "rt-50",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%50",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · busy",
                workingDirectory: "/Users/remote/repo",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .busy
            )
            let readyRemoteAgent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 51,
                processRuntimeID: "rt-51",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%51",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · ready",
                workingDirectory: "/Users/remote/repo",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var def = AgentWorkflowDefinition(name: "Remote Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, workingDirectory: "~/repo")
            def.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            def.usesRoles = true

            // 1. Picker with ONLY busy agent: collapsed by default, explicit empty-available notice, toggle expands it.
            var picked: AgentWorkflowInstance?
            let pickerWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 520), styleMask: .titled, backing: .buffered, defer: false)
            pickerWindow.isReleasedWhenClosed = false
            pickerWindow.contentView = NSHostingView(rootView: AgentWorkflowAgentPicker(
                instances: [busyAgent],
                definition: def,
                purpose: .role(roleID),
                occupancy: .known([]),
                homeDirectory: "/Users/remote",
                isPopover: false,
                refreshing: false,
                error: nil,
                refresh: { },
                onAutoCreate: { },
                onNewAgent: { }
            ) { picked = $0 })
            pickerWindow.orderBack(nil)
            defer { pickerWindow.close() }

            try await waitUntil("Picker defaults to Available only with collapsed unavailable toggle and search field") {
                element("workflow-agent-picker-no-available", in: pickerWindow) != nil
                    && element("workflow-agent-picker-toggle-unavailable", in: pickerWindow) != nil
                    && element("workflow-agent-picker-search", in: pickerWindow) != nil
                    && element("workflow-choose-agent-\(busyAgent.id)", in: pickerWindow) == nil
            }
            // Explicitly expanding shows busyAgent.
            _ = try press(#require(element("workflow-agent-picker-toggle-unavailable", in: pickerWindow)))
            try await waitUntil("Explicit Show reveals busy Agent") {
                element("workflow-choose-agent-\(busyAgent.id)", in: pickerWindow) != nil
            }
            #expect(picked == nil)
            pickerWindow.close()

            // 2. Editor wires homeDirectory (~ expansion), onAutoCreate, and onNewAgent to shared Picker.
            let remoteEndpoint = AgentWorkflowEndpoint(
                id: "remote",
                name: "Remote Mac",
                connected: { true },
                supported: { true },
                hostHomeDirectory: { "/Users/remote" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: [readyRemoteAgent, busyAgent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                default: break
                }
                return response
            }
            let editorWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            editorWindow.isReleasedWhenClosed = false
            editorWindow.contentView = NSHostingView(rootView: AgentWorkflowEditor(
                endpoint: remoteEndpoint,
                definition: def,
                isNew: false,
                createAgent: { _ in throw AgentWorkflowError("Should not load until clicked") },
                expandRolesOnOpen: true,
                initialInstances: [readyRemoteAgent, busyAgent]
            ))
            editorWindow.orderBack(nil)
            defer { editorWindow.close() }

            try await waitUntil("Editor role picker button visible") {
                element("workflow-role-agent-\(roleID)", in: editorWindow) != nil
            }
            _ = try press(#require(element("workflow-role-agent-\(roleID)", in: editorWindow)))
            try await waitUntil("Editor Picker shows shared Auto-create, New Agent, and locked-directory banner for ~/repo") {
                editorWindow.sheets.contains { sheet in
                    element("workflow-agent-picker-autocreate", in: sheet) != nil
                        && element("workflow-agent-picker-new-agent", in: sheet) != nil
                        && element("workflow-agent-picker-directory-locked", in: sheet) != nil
                        && element("workflow-choose-agent-\(readyRemoteAgent.id)", in: sheet) != nil
                }
            }
        }

        @Test("Finding #13: Sidebar quick-start play button focuses the embedded task input on first open and repeated clicks")
        func quickStartButtonFocusesTaskInputRepeatedly() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 60,
                processRuntimeID: "rt-60",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%60",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Focus Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            definition.bind(agent.target, to: roleID)

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(definition, includingAgents: true)], nextOffset: nil)
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local")])

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 960, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation,
                usesSplitView: true
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Sidebar quick-start play button appeared") {
                element("workflow-quick-start-\(definition.id)", in: window) != nil
            }
            // First click opens embedded StartView and focuses task input.
            _ = try press(#require(element("workflow-quick-start-\(definition.id)", in: window)))
            try await waitUntil("First quick-start click focused task input") {
                guard let textView = findTextView(hosting) else { return false }
                return window.firstResponder === textView
            }

            // Resign focus, then click the SAME config's quick-start play button again -> refocuses task input.
            window.makeFirstResponder(nil)
            #expect(!(window.firstResponder is AgentWorkflowTextInput.TextView))
            _ = try press(#require(element("workflow-quick-start-\(definition.id)", in: window)))
            try await waitUntil("Repeated quick-start click refocused task input and consumed focus request") {
                guard let textView = findTextView(hosting) else { return false }
                return window.firstResponder === textView && navigation.pendingTaskFocus == nil
            }
        }

        @Test("Round 2 #3: Preflight and concurrent revision mismatch unlock & reload while real timeout keeps idempotent Retry")
        func definiteStartFailuresUnlockWhileTimeoutKeepsIdempotentRetry() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let node = AgentWorkflowNode(name: "Work", agentInstanceID: roleID)
            var rev1 = AgentWorkflowDefinition(name: "Retryable Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            rev1.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            rev1.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 71,
                processRuntimeID: "rt-71",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%71",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            rev1.bind(agent.target, to: roleID)
            var rev2 = rev1
            rev2.revision = 2

            enum StartMode { case revisionMismatch, timeout, succeed }
            final class StateBox: @unchecked Sendable {
                var ready = true
                var currentRevision = 1
                var startMode: StartMode = .revisionMismatch
                var seenRequests: [(revision: Int, requestID: UUID, text: String)] = []
            }
            let box = StateBox()
            let runID = UUID()

            let endpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                ready: { box.ready }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = box.currentRevision == 1 ? rev1 : rev2
                case .catalog:
                    response.instances = .init(items: [agent], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(_, expectedRevision, requestID, _, initialInput, _, _, _, _, _, _, _, _):
                    box.seenRequests.append((expectedRevision, requestID, initialInput?.text ?? ""))
                    switch box.startMode {
                    case .revisionMismatch:
                        box.currentRevision = 2
                        throw AgentWorkflowError("The workflow changed. Reload before starting.")
                    case .timeout:
                        throw AgentWorkflowError("Timed out waiting for Host.")
                    case .succeed:
                        let activeDef = box.currentRevision == 1 ? rev1 : rev2
                        let run = AgentWorkflowRun(id: runID, definition: activeDef, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                        response.run = .init(run, currentInstances: [agent])
                    }
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: rev1.id)])

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: rev1.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: navigation,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Start view loaded revision 1 and enabled Start") {
                element("workflow-start-confirm", in: window).map(isEnabled) == true
                    && findTextView(hosting) != nil
                    && navigation.activeStartDraft != nil
            }
            let textView = try #require(findTextView(hosting))
            textView.string = "Preserve my task"
            textView.didChangeText()
            try await waitUntil("Task draft marked dirty") {
                navigation.activeStartDraft?.hasUncommittedChanges == true
            }

            // 0. Client preflight error (endpoint not ready) unlocks immediately without locking into Retry or sending to Host.
            box.ready = false
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Preflight error surfaced and unlocked without locking pendingStart") {
                box.seenRequests.isEmpty
                    && element("Waiting for the Host's workflow information.", in: window, attributeName: "accessibilityValue") != nil
                    && navigation.activeStartDraft?.hasUnconfirmedStart == false
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
                    && element("workflow-start-unconfirmed", in: window) == nil
                    && textView.isEditable
            }
            box.ready = true

            // 1. Concurrent revision mismatch unlocks editing and reloads revision 2 while preserving user's task.
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Revision mismatch reloaded rev 2 without locking pendingStart") {
                box.seenRequests.count == 1
                    && navigation.activeStartDraft?.hasUnconfirmedStart == false
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
                    && element("workflow-start-unconfirmed", in: window) == nil
                    && box.currentRevision == 2
            }
            #expect(findTextView(hosting)?.string == "Preserve my task")

            // 2. Real timeout locks pendingStart into idempotent Retry; retrying reuses the exact same requestID.
            box.startMode = .timeout
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Timeout locked into unconfirmed Retry") {
                box.seenRequests.count == 2
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
                    && element("workflow-start-unconfirmed", in: window) != nil
                    && navigation.activeStartDraft?.hasUnconfirmedStart == true
            }
            try #require(box.seenRequests.count == 2)
            #expect(box.seenRequests[1].revision == 2)
            #expect(box.seenRequests[1].requestID != box.seenRequests[0].requestID)

            box.startMode = .succeed
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Idempotent Retry reused requestID and navigated to run") {
                box.seenRequests.count == 3
                    && navigation.path.last == .run(route: "local", hostID: hostID, id: runID)
            }
            try #require(box.seenRequests.count == 3)
            #expect(box.seenRequests[2].requestID == box.seenRequests[1].requestID)
            #expect(box.seenRequests[2].text == "Preserve my task")
        }

        @Test("Round 2 #2/#4: Expires-only draft survives remount and confirmed Run again discard resets embedded attachments")
        func expiresOnlyDraftSurvivesAndConfirmedDiscardResetsEmbeddedAttachments() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), attachmentID = UUID(), oldRunID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Protected Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 72,
                processRuntimeID: "rt-72",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%72",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            definition.bind(agent.target, to: roleID)
            var finishedRun = AgentWorkflowRun(
                id: oldRunID,
                definition: definition,
                instances: [agent],
                createdAt: Date(),
                authorizationExpiresAt: Date().addingTimeInterval(3_600)
            )
            finishedRun.status = .completed
            let historyRun = AgentWorkflowRunSummary(finishedRun)

            final class CleanupBox: @unchecked Sendable {
                var discardedIDs: [UUID] = []
            }
            let cleanupBox = CleanupBox()
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(definition, includingAgents: true)], nextOffset: nil)
                case .definition,
                     .runDefinition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [historyRun], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case .attachments:
                    response.attachments = [.init(id: attachmentID, name: "shot.png", mediaType: "image/png", byteCount: 128, sha256: "abc")]
                case let .discardAttachments(ids):
                    cleanupBox.discardedIDs.append(contentsOf: ids)
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: definition.id)
            // Part A (#2): Expires-only modification persisted in StoredStartDraft survives reload.
            let customExpiry = Date().addingTimeInterval(7_200)
            navigation.storeStartDraft(
                .init(
                    input: definition.initialInput,
                    taskInputModified: false,
                    attachments: [:],
                    importedIDs: [],
                    roleTargets: definition.agentTargets,
                    roleLaunchSpecs: definition.agentLaunchSpecs,
                    modifiedRoleIDs: [],
                    unfilledRoleIDs: [],
                    selectedRoomID: nil,
                    roomFillNotice: nil,
                    roomFillUnavailableEngineNotice: nil,
                    expiresAt: customExpiry,
                    expiresAtModified: true,
                    pendingStart: nil
                ),
                for: key
            )
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 960, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation,
                usesSplitView: true
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Expires-only draft restored and marked activeStartDraft dirty") {
                navigation.activeStartDraft?.hasUncommittedChanges == true
                    && navigation.storedStartDraft(for: key)?.expiresAtModified == true
            }
            let storedExpiry = try #require(navigation.storedStartDraft(for: key)?.expiresAt)
            #expect(abs(storedExpiry.timeIntervalSince(customExpiry)) < 5)

            // Part B (#4 补充): Draft with imported attachment -> Run again confirmed discard deletes attachment
            // AND resets embedded StartView so cancelling Run again leaves clean state (no deleted attachment IDs).
            navigation.storeStartDraft(
                .init(
                    input: .init(text: "Draft with image", attachmentIDs: [attachmentID]),
                    taskInputModified: true,
                    attachments: [attachmentID: .init(id: attachmentID, name: "shot.png", mediaType: "image/png", byteCount: 128, sha256: "abc")],
                    importedIDs: [attachmentID],
                    roleTargets: definition.agentTargets,
                    roleLaunchSpecs: definition.agentLaunchSpecs,
                    modifiedRoleIDs: [],
                    unfilledRoleIDs: [],
                    selectedRoomID: nil,
                    roomFillNotice: nil,
                    roomFillUnavailableEngineNotice: nil,
                    expiresAt: customExpiry,
                    expiresAtModified: false,
                    pendingStart: nil
                ),
                for: key
            )
            var ranProtectedAction = false
            navigation.requestProtectedAction { ranProtectedAction = true }
            #expect(navigation.pendingUserNavigation != nil)
            await navigation.confirmPendingUserNavigation()
            #expect(ranProtectedAction)
            #expect(cleanupBox.discardedIDs == [attachmentID])
            try await waitUntil("Embedded StartView reset after confirmed discard") {
                navigation.storedStartDraft(for: key) == nil
                    && navigation.activeStartDraft?.hasUncommittedChanges == false
            }
        }

        @Test("Round 2 #13: Hidden Workflows tab does not steal focus when delayed definition load completes")
        func hiddenWorkspaceDoesNotStealFocusOnDelayedLoad() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let node = AgentWorkflowNode(name: "Work", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Hidden Focus", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 73,
                processRuntimeID: "rt-73",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%73",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            definition.bind(agent.target, to: roleID)

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    try? await Task.sleep(for: .milliseconds(60))
                    response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(
                to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)],
                configurationPresentation: .quickStart,
                focusTaskInput: true
            )
            #expect(navigation.pendingTaskFocus != nil)

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let container = NSView(frame: .init(x: 0, y: 0, width: 760, height: 680))
            let externalField = NSTextField(frame: .init(x: 10, y: 630, width: 200, height: 24))
            container.addSubview(externalField)

            let hosting = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: definition.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: navigation,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent]))
            .environment(\.isWorkflowWorkspaceVisible, false)
            .environment(\.scenePhase, .active)
            .dependency(\.continuousClock, TestClock()))
            hosting.frame = .init(x: 0, y: 0, width: 760, height: 600)
            container.addSubview(hosting)
            window.contentView = container
            window.orderBack(nil)
            window.makeFirstResponder(externalField)
            defer { window.close() }

            try await waitUntil("Delayed definition finished loading while hidden") {
                element("workflow-start-confirm", in: window) != nil
            }
            try await Task.sleep(for: .milliseconds(80))
            // Focus must remain on the external field's editor, never stolen by the hidden task input.
            #expect(!(window.firstResponder is AgentWorkflowTextInput.TextView))
        }

        @Test("Round 2 #15: Dirty Start sheet queues external notification, shows banner inside sheet, and navigates on confirm")
        func dirtyStartSheetShowsQueuedNotificationBannerAndNavigatesOnConfirm() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), runID = UUID()
            let node = AgentWorkflowNode(name: "Work", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Sheet Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 74,
                processRuntimeID: "rt-74",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%74",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            definition.bind(agent.target, to: roleID)

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local")])

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: definition.id,
                presentationStyle: .sheet,
                navigation: navigation,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Sheet StartView loaded") {
                findTextView(hosting) != nil && navigation.hasInternalSheet
            }
            #expect(!navigation.hasBlockingInternalSheet)

            let textView = try #require(findTextView(hosting))
            textView.string = "Unsaved sheet task"
            textView.didChangeText()
            try await waitUntil("Sheet registered as blocking internal sheet") {
                navigation.hasBlockingInternalSheet
            }

            // Dispatch external notification -> queued and banner shown inside the sheet.
            navigation.open(.init(hostID: hostID, runID: runID, eventID: UUID()), route: "local", source: .externalNotification)
            #expect(navigation.path == [.host("local")])
            try await waitUntil("Queued notification banner appeared inside sheet") {
                element("workflow-queued-notification-banner", in: window) != nil
                    && element("workflow-queued-notification-open", in: window) != nil
            }

            // Confirm Discard & Open -> navigates to notified Run and unregisters sheet.
            _ = try press(#require(element("workflow-queued-notification-open", in: window)))
            try await waitUntil("Sheet confirmed queued notification and navigated to run") {
                navigation.path == [.host("local"), .run(route: "local", hostID: hostID, id: runID)]
                    && !navigation.hasBlockingInternalSheet
            }
        }

        @Test("Round 2 #4: Split sidebar Start saved from creation sheet routes through draft protection")
        func splitSidebarStartSavedRoutesThroughDraftProtection() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Feature Saved", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.template = .init(scenarioID: AgentWorkflowScenario.feature.id, version: AgentWorkflowScenario.currentVersion)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 75,
                processRuntimeID: "rt-75",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%75",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            definition.bind(agent.target, to: roleID)

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(definition, includingAgents: true)], nextOffset: nil)
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .save(draft, _, _):
                    var persisted = draft
                    persisted.revision = 1
                    response.definition = persisted
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 960, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation,
                usesSplitView: true
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Split Start view loaded with text view and New button") {
                findTextView(hosting) != nil && element("workflow-new-button", in: window) != nil
            }
            let textView = try #require(findTextView(hosting))
            textView.string = "Active unsaved draft"
            textView.didChangeText()
            try await waitUntil("Embedded draft became dirty") {
                navigation.activeStartDraft?.hasUncommittedChanges == true
            }

            // Open New blank workflow sheet -> add a content step + name -> tap Save and run.
            _ = try press(#require(element("workflow-new-button", in: window)))
            try await waitUntil("Blank editor sheet appeared") {
                window.sheets.contains { element("workflow-add-content-step", in: $0) != nil }
            }
            let editorSheet = try #require(window.sheets.first { element("workflow-add-content-step", in: $0) != nil })
            _ = try press(#require(element("workflow-add-content-step", in: editorSheet)))
            try await waitUntil("Name field appeared") {
                AgentWorkflowUITestHelpers.textField("workflow-name-field", in: editorSheet) != nil
            }
            let nameField = try #require(AgentWorkflowUITestHelpers.textField("workflow-name-field", in: editorSheet))
            nameField.stringValue = "Saved Draft Check"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: nameField)
            try await waitUntil("Save and run enabled") {
                element("workflow-save-and-run", in: editorSheet).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-save-and-run", in: editorSheet)))

            // Dismissing the editor sheet MUST trigger draft confirmation (pendingUserNavigation != nil)
            // instead of bypassing draft protection and opening Start directly.
            try await waitUntil("Save and run routed through requestProtectedAction draft protection") {
                navigation.pendingUserNavigation != nil
            }
            navigation.cancelPendingUserNavigation()
            #expect(navigation.activeStartDraft?.hasUncommittedChanges == true)
        }

        @Test("Round 3 #3-1/#3-2: Retry preflight failure keeps original requestID and expired auth unlocks cleanly")
        func round3RetryPreflightFailurePreservesRequestIDAndExpiredAuthUnlocks() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), runID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Idempotent Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 81,
                processRuntimeID: "rt-81",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%81",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            definition.bind(agent.target, to: roleID)

            enum StartMode { case hostExpired, timeout, succeed }
            final class Box: @unchecked Sendable {
                var ready = true
                var currentNow = Date().addingTimeInterval(2 * 86_400) // StartView default expiresAt (~+24h) is already in the past!
                var mode: StartMode = .hostExpired
                var requests: [UUID] = []
            }
            let box = Box()

            let endpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                ready: { box.ready }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    box.requests.append(requestID)
                    switch box.mode {
                    case .hostExpired:
                        throw AgentWorkflowError("The workflow authorization has expired.")
                    case .timeout:
                        throw URLError(.timedOut)
                    case .succeed:
                        let run = AgentWorkflowRun(id: runID, definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                        response.run = .init(run, currentInstances: [agent])
                    }
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: definition.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: navigation,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent]))
            .environment(\.agentWorkflowNow) { box.currentNow }
            .environment(\.scenePhase, .active)
            .dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Start view loaded") {
                element("workflow-start-confirm", in: window).map(isEnabled) == true && findTextView(hosting) != nil
            }
            let textView = try #require(findTextView(hosting))

            // 1 (#3-2 client pre-send check): Expired authorization fails BEFORE sending and never locks pendingStart.
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await Task.sleep(for: .milliseconds(60))
            #expect(box.requests.isEmpty)
            #expect(element("workflow-start-unconfirmed", in: window) == nil)
            #expect(textView.isEditable)

            // 2 (#3-2 Host clock-skew check): Client clock says valid, Host returns authorization expired -> unlocks cleanly.
            box.currentNow = Date()
            box.mode = .hostExpired
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Host expired error unlocked without locking pendingStart") {
                box.requests.count == 1
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
                    && element("workflow-start-unconfirmed", in: window) == nil
                    && textView.isEditable
            }

            // 3 (#3-1): Initial timeout locks request X; retry while !isReady hits preflight error and MUST preserve X!
            box.mode = .timeout
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Timeout locked into unconfirmed Retry") {
                box.requests.count == 2
                    && element("workflow-start-unconfirmed", in: window) != nil
                    && navigation.activeStartDraft?.hasUnconfirmedStart == true
            }
            let originalRequestID = try #require(box.requests.last)

            box.ready = false
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await Task.sleep(for: .milliseconds(80))
            #expect(box.requests.count == 2)
            #expect(element("workflow-start-unconfirmed", in: window) != nil)
            #expect(navigation.activeStartDraft?.hasUnconfirmedStart == true)
            #expect(navigation.storedStartDraft(for: .init(route: "local", hostID: hostID, definitionID: definition.id))?.pendingStartRequestID == originalRequestID)

            // Recover readiness -> Retry reuses the EXACT same requestID and succeeds.
            box.ready = true
            box.mode = .succeed
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Retry after preflight recovery reused original requestID") {
                box.requests.count == 3
                    && navigation.path.last == .run(route: "local", hostID: hostID, id: runID)
            }
            #expect(box.requests[2] == originalRequestID)
        }

        @Test("Round 3 #4: Reopening same configuration as Start sheet restores existing unconfirmed request instead of overwriting")
        func round3SecondSheetStartForSameConfigRestoresExistingUnconfirmedRequest() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), requestX = UUID(), otherRunID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Same Config", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 82,
                processRuntimeID: "rt-82",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%82",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            definition.bind(agent.target, to: roleID)

            final class ReqBox: @unchecked Sendable {
                var requestIDs: [UUID] = []
            }
            let reqBox = ReqBox()
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition,
                     .runDefinition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    reqBox.requestIDs.append(requestID)
                    throw URLError(.timedOut)
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: definition.id)
            let pendingX = ManageAgentWorkflows.Operation.start(
                definitionID: definition.id,
                expectedRevision: definition.revision,
                requestID: requestX,
                authorizationExpiresAt: Date().addingTimeInterval(3_600),
                initialInput: .init(text: "Original task X"),
                roleBindings: definition.agentTargets,
                roleLaunchSpecs: definition.agentLaunchSpecs,
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            navigation.storeStartDraft(
                .init(
                    input: .init(text: "Original task X"),
                    taskInputModified: true,
                    attachments: [:],
                    importedIDs: [],
                    roleTargets: definition.agentTargets,
                    roleLaunchSpecs: definition.agentLaunchSpecs,
                    modifiedRoleIDs: [],
                    unfilledRoleIDs: [],
                    selectedRoomID: nil,
                    roomFillNotice: nil,
                    roomFillUnavailableEngineNotice: nil,
                    expiresAt: Date().addingTimeInterval(3_600),
                    pendingStart: pendingX
                ),
                for: key
            )
            navigation.applyNavigationImmediately(to: [.host("local")])

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: definition.id,
                sourceRunID: UUID(),
                presentationStyle: .sheet,
                navigation: navigation,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            // Sheet MUST restore existing unconfirmed request X instead of minting a conflicting request Y.
            try await waitUntil("Sheet restored existing unconfirmed request X") {
                element("workflow-start-unconfirmed", in: window) != nil
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Sheet retry sent request X") {
                reqBox.requestIDs.count == 1
            }
            #expect(reqBox.requestIDs == [requestX])

            // Incoming notification + Leave & Open keeps request X intact and navigates.
            navigation.open(.init(hostID: hostID, runID: otherRunID, eventID: UUID()), route: "local", source: .externalNotification)
            try await waitUntil("Leave & Open banner shown") {
                element("workflow-queued-notification-open", in: window) != nil
            }
            _ = try press(#require(element("workflow-queued-notification-open", in: window)))
            try await waitUntil("Navigated to notified run while keeping request X intact") {
                navigation.path.last == .run(route: "local", hostID: hostID, id: otherRunID)
            }
            #expect(navigation.storedStartDraft(for: key)?.pendingStartRequestID == requestX)
        }

        @Test("Round 3 #7: Double Swap restoring saved bindings does not overwrite Editor role change on reload")
        func round3DoubleSwapRestoringSavedRolesDoesNotOverwriteEditorChange() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), devRole = UUID(), revRole = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            let dev1 = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 83, processRuntimeID: "rt-83",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%83", conversationID: UUID().uuidString, displayName: "ctrlx · dev1",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            let rev1 = AgentWorkflowInstance(
                hostID: hostID, pluginID: "claude-code", processID: 84, processRuntimeID: "rt-84",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%84", conversationID: UUID().uuidString, displayName: "ctrlx · rev1",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            let rev2 = AgentWorkflowInstance(
                hostID: hostID, pluginID: "claude-code", processID: 85, processRuntimeID: "rt-85",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%85", conversationID: UUID().uuidString, displayName: "ctrlx · rev2",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            var rev1Def = AgentWorkflowDefinition(name: "Swap Reload", hostID: hostID, nodes: [devNode, revNode], edges: [.init(source: devNode.id, target: revNode.id)], entryNodeID: devNode.id)
            rev1Def.participants = [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
            rev1Def.usesRoles = true
            rev1Def.bind(dev1.target, to: devRole)
            rev1Def.bind(rev1.target, to: revRole)

            var rev2Def = rev1Def
            rev2Def.revision = 2
            rev2Def.bind(rev2.target, to: revRole)

            final class DefBox: @unchecked Sendable {
                var current: AgentWorkflowDefinition
                init(_ def: AgentWorkflowDefinition) {
                    self.current = def
                }
            }
            let defBox = DefBox(rev1Def)

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = defBox.current
                case .catalog: response.instances = .init(items: [dev1, rev1, rev2], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: rev1Def.id)
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: rev1Def.id)])

            let roomStore = AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [dev1, rev1, rev2])

            @MainActor
            struct ReloadableHost: View {
                let endpoint: AgentWorkflowEndpoint
                let hostID: UUID
                let definitionID: UUID
                let navigation: AgentWorkflowNavigation
                let reloadToken: Int
                let roomStore: WorkspaceRoomStore
                var body: some View {
                    AgentWorkflowStartView(
                        endpoint: endpoint,
                        hostID: hostID,
                        definitionID: definitionID,
                        presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                        reloadToken: reloadToken,
                        navigation: navigation,
                        openAgent: { _ in }
                    ).environment(roomStore)
                }
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: ReloadableHost(endpoint: endpoint, hostID: hostID, definitionID: rev1Def.id, navigation: navigation, reloadToken: 0, roomStore: roomStore)
                .environment(\.scenePhase, .active)
                .dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Start view loaded with Swap button") {
                findTextView(hosting) != nil && element("workflow-start-swap-roles", in: window) != nil
            }
            // Modify task text, then Swap TWICE to return roles to original saved bindings.
            let textView = try #require(findTextView(hosting))
            textView.string = "Keep my custom task"
            textView.didChangeText()
            _ = try press(#require(element("workflow-start-swap-roles", in: window)))
            try await waitUntil("First swap marked both roles modified") {
                navigation.storedStartDraft(for: key)?.modifiedRoleIDs == [devRole, revRole]
            }
            _ = try press(#require(element("workflow-start-swap-roles", in: window)))
            try await waitUntil("Second swap cleared modifiedRoleIDs back to empty") {
                navigation.storedStartDraft(for: key)?.modifiedRoleIDs.isEmpty == true
            }

            // Simulate Edit updating revRole -> rev2 and reloading StartView.
            defBox.current = rev2Def
            hosting.rootView = ReloadableHost(endpoint: endpoint, hostID: hostID, definitionID: rev1Def.id, navigation: navigation, reloadToken: 1, roomStore: roomStore)
                .environment(\.scenePhase, .active)
                .dependency(\.continuousClock, TestClock())

            try await waitUntil("Reloaded StartView kept Editor's rev2 and preserved custom task") {
                navigation.storedStartDraft(for: key)?.roleTargets?[revRole] == rev2.target
                    && findTextView(hosting)?.string == "Keep my custom task"
            }
        }

        @Test("Round 3/4 #15-2: First image upload blocks notifications, valid-receipt cancel cleans up, and view-level late receipt hook discards without importImage cancellation")
        func round3FirstImageUploadBlocksNotificationsHandlesCancelAndLateReceipt() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), runID = UUID(), secondRunID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Upload Guard", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 86, processRuntimeID: "rt-86",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%86", conversationID: UUID().uuidString, displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(agent.target, to: roleID)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            struct CapturedUpload: Sendable {
                let id: UUID
                let name: String
                let mediaType: String
                let byteCount: Int
                let sha256: String

                func validResponse(hostID: UUID) -> AgentWorkflowResponse {
                    var response = AgentWorkflowResponse(hostID: hostID)
                    response.uploadedOffset = byteCount
                    response.attachments = [
                        .init(id: id, name: name, mediaType: mediaType, byteCount: Int64(byteCount), sha256: sha256),
                    ]
                    return response
                }
            }

            final class UploadBox: @unchecked Sendable {
                var uploadStarted = false
                var uploadContinuation: CheckedContinuation<AgentWorkflowResponse, Error>?
                var captured: CapturedUpload?
                var cancelledUploadIDs: [UUID] = []
                var discardedIDs: [UUID] = []
            }
            let box = UploadBox()

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    box.uploadStarted = true
                    box.captured = .init(id: id, name: name, mediaType: mediaType, byteCount: bytes.count, sha256: sha256)
                    return try await withCheckedThrowingContinuation { continuation in
                        box.uploadContinuation = continuation
                    }
                case let .uploadAttachment(.cancel(id)):
                    box.cancelledUploadIDs.append(id)
                case let .discardAttachments(ids):
                    box.discardedIDs.append(contentsOf: ids)
                default: break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            // Part A: First image uploading blocks notification; cancelling upload before ack flushes queued notification.
            let nav1 = AgentWorkflowNavigation()
            nav1.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            let win1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            win1.isReleasedWhenClosed = false
            let host1 = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint, hostID: hostID, definitionID: definition.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: nav1, openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win1.contentView = host1
            win1.orderBack(nil)
            defer { win1.close() }

            try await waitUntil("Clean StartView 1 loaded") {
                findTextView(host1) != nil && nav1.activeStartDraft?.blocksNavigation == false
            }
            let tv1 = try #require(findTextView(host1))
            tv1.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("First upload started and blocked navigation before importedIDs populated") {
                box.uploadStarted && box.uploadContinuation != nil && nav1.activeStartDraft?.blocksNavigation == true
            }
            nav1.open(.init(hostID: hostID, runID: runID, eventID: UUID()), route: "local", source: .externalNotification)
            #expect(nav1.path.last == .configuration(route: "local", hostID: hostID, id: definition.id))
            try await waitUntil("Queued banner appeared during upload") {
                element("workflow-queued-notification-banner", in: win1) != nil
                    && element("Cancel upload", in: win1, attributeName: "accessibilityLabel") != nil
            }
            _ = try press(#require(element("Cancel upload", in: win1, attributeName: "accessibilityLabel")))
            let cont1 = try #require(box.uploadContinuation)
            box.uploadContinuation = nil
            cont1.resume(throwing: CancellationError())
            try await waitUntil("Cancelling upload unblocked and flushed queued notification") {
                nav1.path.last == .run(route: "local", hostID: hostID, id: runID)
            }

            // Part B: Abandoning via Discard & Open while Host returns a 100% VALID receipt
            // passes importImage receipt validation and cleans up via Task.checkCancellation().
            box.uploadStarted = false
            box.captured = nil
            box.cancelledUploadIDs.removeAll()
            box.discardedIDs.removeAll()
            let nav2 = AgentWorkflowNavigation()
            nav2.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            let win2 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            win2.isReleasedWhenClosed = false
            let host2 = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint, hostID: hostID, definitionID: definition.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: nav2, openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win2.contentView = host2
            win2.orderBack(nil)
            defer { win2.close() }

            try await waitUntil("Clean StartView 2 loaded") {
                findTextView(host2) != nil && nav2.activeStartDraft?.blocksNavigation == false
            }
            let tv2 = try #require(findTextView(host2))
            tv2.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Second upload suspended") {
                box.uploadStarted && box.uploadContinuation != nil && nav2.activeStartDraft?.blocksNavigation == true
            }
            let captured2 = try #require(box.captured)
            nav2.open(.init(hostID: hostID, runID: secondRunID, eventID: UUID()), route: "local", source: .externalNotification)
            try await waitUntil("Discard & Open button appeared") {
                element("workflow-queued-notification-open", in: win2) != nil
            }
            _ = try press(#require(element("workflow-queued-notification-open", in: win2)))
            try await waitUntil("Navigated to second notified run") {
                nav2.path.last == .run(route: "local", hostID: hostID, id: secondRunID)
            }
            let cont2 = try #require(box.uploadContinuation)
            box.uploadContinuation = nil
            cont2.resume(returning: captured2.validResponse(hostID: hostID))
            try await waitUntil("Valid receipt on cancelled upload triggered cancel + discard cleanup") {
                box.cancelledUploadIDs.contains(captured2.id) && box.discardedIDs.contains(captured2.id)
            }

            // Part C: View-level post-importImage boundary (importImage returns a VALID receipt
            // WITHOUT Task.isCancelled, while importing was reset to false and abandon flag is true).
            // Proves AgentWorkflowImageInput.onDiscardLateCancelledImport handles the boundary and
            // does NOT insert the attachment into importedIDs.
            box.uploadStarted = false
            box.captured = nil
            box.cancelledUploadIDs.removeAll()
            box.discardedIDs.removeAll()

            let boundaryState = LateBoundaryState()
            let win3 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            win3.isReleasedWhenClosed = false
            let host3 = NSHostingView(rootView: LateBoundaryHarness(endpoint: endpoint, hostID: hostID, state: boundaryState))
            win3.contentView = host3
            win3.orderBack(nil)
            defer {
                boundaryState.uncancelledTask?.cancel()
                win3.close()
            }

            try await waitUntil("Late-boundary harness loaded") { findTextView(host3) != nil }
            let tv3 = try #require(findTextView(host3))
            tv3.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Boundary upload suspended") {
                box.uploadStarted && box.uploadContinuation != nil && boundaryState.importing
            }
            let captured3 = try #require(box.captured)

            // Mark abandoned and reset importing (which clears `request = nil` inside AgentWorkflowImageInput)
            // WITHOUT cancelling `uncancelledTask`.
            boundaryState.abandonLateImports = true
            boundaryState.importing = false
            try await Task.sleep(for: .milliseconds(50))

            let cont3 = try #require(box.uploadContinuation)
            box.uploadContinuation = nil
            cont3.resume(returning: captured3.validResponse(hostID: hostID))
            await boundaryState.uncancelledTask?.value
            try await waitUntil("View-level late receipt callback discarded attachment on Host") {
                box.discardedIDs == [captured3.id]
            }
            // Crucially, importImage never cancelled (0 .cancel calls) and attachment was never added to importedIDs.
            #expect(box.cancelledUploadIDs.isEmpty)
            #expect(boundaryState.importedIDs.isEmpty)
            #expect(boundaryState.ids.isEmpty)
        }

        @Test("Round 4 #4-2: Closing a first-time Start sheet after timeout persists pendingStart and uploaded images for idempotent Retry on reopen")
        func round4FirstSheetStartTimeoutClosePersistsPendingStartForReopenRetry() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), runID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Sheet Timeout", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 91, processRuntimeID: "rt-91",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%91", conversationID: UUID().uuidString, displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(agent.target, to: roleID)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            final class StateBox: @unchecked Sendable {
                var shouldSucceed = false
                var startRequestIDs: [UUID] = []
                var uploadedIDs: [UUID] = []
                var discardedIDs: [UUID] = []
            }
            let box = StateBox()
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition,
                     .runDefinition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    box.uploadedIDs.append(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [.init(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)]
                case let .discardAttachments(ids):
                    box.discardedIDs.append(contentsOf: ids)
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    box.startRequestIDs.append(requestID)
                    if box.shouldSucceed {
                        let run = AgentWorkflowRun(id: runID, definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                        response.run = .init(run, currentInstances: [agent])
                    } else {
                        throw URLError(.timedOut)
                    }
                default: break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local")])
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: definition.id)

            // 1. Present a real first-time Start sheet (e.g. Run again / per-Agent sheet), attach image,
            // start -> timeout -> press real Close button -> real dismiss() & onDisappear.
            let sheetState = SheetHostState()
            sheetState.showingSheet = true
            let win = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 820, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: StartSheetHostHarness(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: definition.id,
                navigation: navigation,
                instances: [agent],
                state: sheetState
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win.orderBack(nil)
            defer { win.close() }

            try await waitUntil("First Start sheet presented with Start and Close buttons") {
                win.sheets.contains { sheet in
                    sheet.contentView.flatMap(findTextView) != nil
                        && element("workflow-start-confirm", in: sheet).map(isEnabled) == true
                        && element("workflow-start-close", in: sheet) != nil
                }
            }
            let sheet1 = try #require(win.sheets.first { element("workflow-start-close", in: $0) != nil })
            let tv1 = try #require(sheet1.contentView.flatMap(findTextView))
            tv1.string = "Sheet task with image"
            tv1.didChangeText()
            tv1.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Image upload finished and Start re-enabled in first sheet") {
                box.uploadedIDs.count == 1 && element("workflow-start-confirm", in: sheet1).map(isEnabled) == true
            }

            #expect(try press(#require(element("workflow-start-confirm", in: sheet1))))
            try await waitUntil("First sheet start timed out into unconfirmed state") {
                box.startRequestIDs.count == 1
                    && element("workflow-start-unconfirmed", in: sheet1) != nil
                    && element("workflow-start-close", in: sheet1).map(isEnabled) == true
            }
            let originalRequestID = try #require(box.startRequestIDs.first)

            // Press real Close button -> runs close(), dismiss(), and real onDisappear.
            #expect(try press(#require(element("workflow-start-close", in: sheet1))))
            try await waitUntil("Close dismissed sheet, persisted unconfirmed request, and unregistered sheet") {
                !sheetState.showingSheet
                    && win.sheets.isEmpty
                    && !navigation.hasInternalSheet
                    && navigation.storedStartDraft(for: key)?.pendingStartRequestID == originalRequestID
            }

            // Both pendingStart AND importedIDs must remain intact; uploaded image must NOT be discarded.
            let persisted = try #require(navigation.storedStartDraft(for: key))
            #expect(persisted.pendingStartRequestID == originalRequestID)
            #expect(persisted.importedIDs == Set(box.uploadedIDs))
            #expect(box.discardedIDs.isEmpty)

            // 2. Reopen same configuration in a second sheet -> restores X -> Retry reuses EXACT requestID and succeeds.
            box.shouldSucceed = true
            sheetState.showingSheet = true
            try await waitUntil("Reopened sheet restored unconfirmed Retry for original requestID") {
                win.sheets.contains { sheet in
                    element("workflow-start-unconfirmed", in: sheet) != nil
                        && element("workflow-start-confirm", in: sheet).map(isEnabled) == true
                }
            }
            let sheet2 = try #require(win.sheets.first { element("workflow-start-unconfirmed", in: $0) != nil })
            #expect(try press(#require(element("workflow-start-confirm", in: sheet2))))
            try await waitUntil("Retry succeeded with exact original requestID and cleared unconfirmed store") {
                box.startRequestIDs.count == 2
                    && win.sheets.isEmpty
                    && navigation.path.last == .run(route: "local", hostID: hostID, id: runID)
                    && navigation.storedStartDraft(for: key) == nil
            }
            #expect(box.startRequestIDs == [originalRequestID, originalRequestID])
        }

        @Test("Round 4 #4-3: Unmounting embedded StartView never re-writes requestID already confirmed by a Run again sheet")
        func round4UnmountingEmbeddedStartNeverRewritesConfirmedSheetRetry() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), historyRunID = UUID(), newRunID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Split Sheet Retry", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 92, processRuntimeID: "rt-92",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%92", conversationID: UUID().uuidString, displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(agent.target, to: roleID)

            var historyRun = AgentWorkflowRun(id: historyRunID, definition: definition, instances: [agent], createdAt: Date().addingTimeInterval(-600), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            historyRun.status = .completed
            let historySummary = AgentWorkflowRunState(historyRun, currentInstances: [agent]).summary

            let newRun = AgentWorkflowRun(id: newRunID, definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let newRunState = AgentWorkflowRunState(newRun, currentInstances: [agent])

            final class SplitBox: @unchecked Sendable {
                var requestIDs: [UUID] = []
                var started = false
            }
            let box = SplitBox()

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(definition, includingAgents: true)], nextOffset: nil)
                case .definition,
                     .runDefinition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: box.started ? [newRunState.summary, historySummary] : [historySummary], nextOffset: nil)
                case .run: response.run = newRunState
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    box.requestIDs.append(requestID)
                    if box.requestIDs.count == 1 {
                        throw URLError(.timedOut)
                    }
                    box.started = true
                    response.run = newRunState
                default: break
                }
                return response
            }

            let navigation = AgentWorkflowNavigation()
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: definition.id)
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 980, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation,
                usesSplitView: true
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Split view loaded embedded Start and History Run again button") {
                element("workflow-start-confirm", in: window).map(isEnabled) == true
                    && element("workflow-rerun-\(historyRunID)", in: window) != nil
            }

            // 1. Embedded Start times out -> locks unconfirmed request X.
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Embedded start timed out into unconfirmed state X") {
                box.requestIDs.count == 1
                    && element("workflow-start-unconfirmed", in: window) != nil
                    && navigation.activeStartDraft?.hasUnconfirmedStart == true
            }
            let requestX = try #require(box.requestIDs.first)

            // 2. Click History Run again for the same config -> confirm Leave Anyway -> Sheet restores X.
            _ = try press(#require(element("workflow-rerun-\(historyRunID)", in: window)))
            try await waitUntil("Draft confirmation alert presented") {
                window.sheets.contains { element("workflow-draft-confirm-discard", in: $0) != nil }
                    || element("workflow-draft-confirm-discard", in: window) != nil
            }
            let confirmLeave = try #require(
                window.sheets.compactMap { element("workflow-draft-confirm-discard", in: $0) }.first
                    ?? element("workflow-draft-confirm-discard", in: window)
            )
            _ = press(confirmLeave)

            try await waitUntil("Run again sheet opened restoring unconfirmed X") {
                window.sheets.contains {
                    element("workflow-start-unconfirmed", in: $0) != nil
                        && element("workflow-start-confirm", in: $0).map(isEnabled) == true
                }
            }
            let rerunSheet = try #require(window.sheets.first { element("workflow-start-unconfirmed", in: $0) != nil })

            // 3. Retry X in sheet -> succeeds, dismisses sheet, navigates Split detail to newRunID
            // (unmounting the underlying embedded StartView whose onDisappear MUST NOT re-write X!).
            _ = try press(#require(element("workflow-start-confirm", in: rerunSheet)))
            try await waitUntil("Sheet Retry succeeded and navigated Split detail to new Run") {
                box.requestIDs.count == 2
                    && navigation.path.last == .run(route: "local", hostID: hostID, id: newRunID)
                    && window.sheets.isEmpty
            }
            try await Task.sleep(for: .milliseconds(80))
            #expect(box.requestIDs == [requestX, requestX])
            #expect(navigation.isStartRequestResolved(requestX))
            #expect(navigation.storedStartDraft(for: key) == nil)

            // 4. Reopen same configuration in Split detail -> clean Start button (no zombie X restored).
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            try await waitUntil("Reopened embedded StartView is clean without zombie unconfirmed X") {
                element("workflow-start-confirm", in: window).map(isEnabled) == true
                    && element("workflow-start-unconfirmed", in: window) == nil
            }
            #expect(navigation.storedStartDraft(for: key) == nil)
        }

        @Test("Round 3 #15-3: Start Auto-create sheet and Run Continue sheet block notifications until dismissed")
        func round3ActionSheetsBlockNotificationsUntilDismissed() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), pausedRunID = UUID(), notifiedRunID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Loop Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            definition.loop = .init(finalNodeID: node.id, maximumRounds: 5, entryNodeID: node.id, includesResult: true)
            let agent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 87, processRuntimeID: "rt-87",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%87", conversationID: UUID().uuidString, displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(agent.target, to: roleID)

            var pausedRun = AgentWorkflowRun(id: pausedRunID, definition: definition, instances: [agent], createdAt: Date().addingTimeInterval(-7_200), authorizationExpiresAt: Date().addingTimeInterval(-60))
            pausedRun.status = .paused
            pausedRun.round = 5
            pausedRun.issue = "Authorization expired."
            let pausedState = AgentWorkflowRunState(pausedRun, currentInstances: [agent])

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [pausedState.summary], nextOffset: nil)
                case .run: response.run = pausedState
                case .runDefinition: response.definition = definition
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                default: break
                }
                return response
            }

            let nav = AgentWorkflowNavigation()
            nav.applyNavigationImmediately(to: [.host("local"), .run(route: "local", hostID: hostID, id: pausedRunID)])
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowRunView(
                endpoint: endpoint,
                hostID: hostID,
                runID: pausedRunID,
                openAgent: { _ in },
                navigation: nav
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Paused Run view loaded with Continue button") {
                element("workflow-run-continue", in: window) != nil
            }
            _ = try press(#require(element("workflow-run-continue", in: window)))
            try await waitUntil("Continue sheet opened and registered blocking internal sheet") {
                nav.hasBlockingInternalSheet
                    && window.sheets.contains { element("workflow-cancel-renewal", in: $0) != nil }
            }

            // Notification arriving while Continue sheet is open MUST queue instead of navigating or closing sheet.
            nav.open(.init(hostID: hostID, runID: notifiedRunID, eventID: UUID()), route: "local", source: .externalNotification)
            #expect(nav.path.last == .run(route: "local", hostID: hostID, id: pausedRunID))
            #expect(nav.queuedExternalNavigation?.path == [.host("local"), .run(route: "local", hostID: hostID, id: notifiedRunID)])
            #expect(!window.sheets.isEmpty)

            // Cancelling Continue sheet unregisters blocking state and flushes queued notification.
            let continueSheet = try #require(window.sheets.first { element("workflow-cancel-renewal", in: $0) != nil })
            _ = try press(#require(element("workflow-cancel-renewal", in: continueSheet)))
            try await waitUntil("Dismissing Continue sheet flushed queued notification to target run") {
                nav.path.last == .run(route: "local", hostID: hostID, id: notifiedRunID)
                    && !nav.hasBlockingInternalSheet
            }

            // Part B: StartView Auto-create child sheet blocks notifications until closed.
            let startNav = AgentWorkflowNavigation()
            startNav.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            let startWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            startWindow.isReleasedWhenClosed = false
            startWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: definition.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: startNav,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            startWindow.orderBack(nil)
            defer { startWindow.close() }

            try await waitUntil("StartView loaded with Auto-create role button") {
                element("workflow-role-autocreate-\(roleID)", in: startWindow) != nil
            }
            _ = try press(#require(element("workflow-role-autocreate-\(roleID)", in: startWindow)))
            try await waitUntil("Auto-create sheet opened and registered blocking internal sheet") {
                startNav.hasBlockingInternalSheet
                    && startWindow.sheets.contains { element("workflow-autocreate-cancel", in: $0) != nil }
            }
            startNav.open(.init(hostID: hostID, runID: notifiedRunID, eventID: UUID()), route: "local", source: .externalNotification)
            #expect(startNav.path.last == .configuration(route: "local", hostID: hostID, id: definition.id))
            #expect(startNav.queuedExternalNavigation?.path == [.host("local"), .run(route: "local", hostID: hostID, id: notifiedRunID)])
            #expect(!startWindow.sheets.isEmpty)

            let autoSheet = try #require(startWindow.sheets.first { element("workflow-autocreate-cancel", in: $0) != nil })
            _ = try press(#require(element("workflow-autocreate-cancel", in: autoSheet)))
            try await waitUntil("Dismissing Auto-create sheet flushed queued notification") {
                startNav.path.last == .run(route: "local", hostID: hostID, id: notifiedRunID)
                    && !startNav.hasBlockingInternalSheet
            }
        }

        @Test("Round 5 #4-1a/#4-1b: Already-mounted sibling window never clears shared X on local reset and never sends a duplicate requestID Y")
        func round5DualMountedWindowsPreventDuplicateStartAndProtectUnconfirmedOnLocalReset() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), runID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(
                name: "Dual Window Feature",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                initialInput: .init(text: "Saved base task")
            )
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 95, processRuntimeID: "rt-95",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%95", conversationID: UUID().uuidString, displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(agent.target, to: roleID)

            final class DualBox: @unchecked Sendable {
                var shouldSucceed = false
                var startRequestIDs: [UUID] = []
            }
            let box = DualBox()
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    box.startRequestIDs.append(requestID)
                    if box.shouldSucceed {
                        let run = AgentWorkflowRun(id: runID, definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                        response.run = .init(run, currentInstances: [agent])
                    } else {
                        throw URLError(.timedOut)
                    }
                default: break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let sharedStore = AgentWorkflowUnconfirmedStartStore()
            let nav1 = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let nav2 = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: definition.id)
            nav1.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            nav2.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            // Mount BOTH windows simultaneously on the same configuration before either starts.
            let win1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            win1.isReleasedWhenClosed = false
            let host1 = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint, hostID: hostID, definitionID: definition.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: nav1, openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win1.contentView = host1
            win1.orderBack(nil)
            defer { win1.close() }

            let win2 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            win2.isReleasedWhenClosed = false
            let host2 = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint, hostID: hostID, definitionID: definition.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: nav2, openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win2.contentView = host2
            win2.orderBack(nil)
            defer { win2.close() }

            try await waitUntil("Both mounted windows loaded cleanly") {
                findTextView(host1) != nil
                    && findTextView(host2) != nil
                    && element("workflow-start-confirm", in: win1).map(isEnabled) == true
                    && element("workflow-start-confirm", in: win2).map(isEnabled) == true
            }

            // 1. Window 1 edits task and starts -> timeout records X in sharedStore.
            let tv1 = try #require(findTextView(host1))
            tv1.string = "Window 1 task X"
            tv1.didChangeText()
            try await waitUntil("Window 1 draft dirty") { nav1.activeStartDraft?.hasUncommittedChanges == true }
            _ = try press(#require(element("workflow-start-confirm", in: win1)))
            try await waitUntil("Window 1 timed out and stored X in shared store") {
                box.startRequestIDs.count == 1
                    && element("workflow-start-unconfirmed", in: win1) != nil
                    && sharedStore.draft(for: key)?.pendingStartRequestID == box.startRequestIDs.first
            }
            let requestX = try #require(box.startRequestIDs.first)

            // 2 (#4-1b): Window 2 edits its task and reverts back to saved base text (clean).
            // Its local storeStartDraft(nil, for:) MUST NOT delete Window 1's shared X!
            let tv2 = try #require(findTextView(host2))
            tv2.string = "Temporary edit in Window 2"
            tv2.didChangeText()
            try await waitUntil("Window 2 became dirty") { nav2.activeStartDraft?.hasUncommittedChanges == true }
            tv2.string = "Saved base task"
            tv2.didChangeText()
            try await waitUntil("Window 2 reverted cleanly") { nav2.activeStartDraft?.hasUncommittedChanges == false }
            #expect(sharedStore.draft(for: key)?.pendingStartRequestID == requestX)
            #expect(nav1.storedStartDraft(for: key)?.pendingStartRequestID == requestX)
            #expect(nav2.storedStartDraft(for: key)?.pendingStartRequestID == requestX)

            // 3 (#4-1a): Clicking Start in already-mounted Window 2 MUST NOT mint or send a second requestID Y.
            // Instead Window 2 adopts X into Retry mode with 0 new Host requests.
            _ = try press(#require(element("workflow-start-confirm", in: win2)))
            try await waitUntil("Window 2 adopted existing unconfirmed X instead of sending Y") {
                element("workflow-start-unconfirmed", in: win2) != nil
                    && findTextView(host2)?.string == "Window 1 task X"
            }
            try await Task.sleep(for: .milliseconds(60))
            #expect(box.startRequestIDs == [requestX])

            // 4 (Preserved idempotent Retry): Retrying X from Window 2 reuses the exact same requestX and succeeds.
            box.shouldSucceed = true
            _ = try press(#require(element("workflow-start-confirm", in: win2)))
            try await waitUntil("Window 2 Retry succeeded with exact requestX and cleared shared store") {
                box.startRequestIDs.count == 2
                    && nav2.path.last == .run(route: "local", hostID: hostID, id: runID)
                    && sharedStore.draft(for: key) == nil
            }
            #expect(box.startRequestIDs == [requestX, requestX])
        }

        @Test("Round 5 #4-3: Cross-entry rejected retry closed in Sheet discards draft attachments and strips dangling IDs from underlying embedded form while preserving saved attachments")
        func round5CrossEntryRejectedRetryDiscardsAttachmentsWithoutLeavingDanglingEmbeddedReferences() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), savedImgID = UUID(), historyRunID = UUID(), newRunID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(
                name: "Attachment Ownership",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                initialInput: .init(text: "Base task", attachmentIDs: [savedImgID])
            )
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 96, processRuntimeID: "rt-96",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%96", conversationID: UUID().uuidString, displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(agent.target, to: roleID)
            let savedAttachment = AgentWorkflowAttachment(id: savedImgID, name: "saved.png", mediaType: "image/png", byteCount: 64, sha256: "saved-hash")
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            var historyRun = AgentWorkflowRun(id: historyRunID, definition: definition, instances: [agent], createdAt: Date().addingTimeInterval(-600), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            historyRun.status = .completed
            let historySummary = AgentWorkflowRunState(historyRun, currentInstances: [agent]).summary

            let newRun = AgentWorkflowRun(id: newRunID, definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let newRunState = AgentWorkflowRunState(newRun, currentInstances: [agent])

            enum Phase { case timeout, rejectBusy, validateAndSucceed }
            final class Box: @unchecked Sendable {
                var phase: Phase = .timeout
                var availableAttachments: [UUID: AgentWorkflowAttachment]
                var uploadedIDs: [UUID] = []
                var discardedIDs: [UUID] = []
                var receivedStartAttachmentIDs: [[UUID]] = []
                var startRequestIDs: [UUID] = []
                init(saved: AgentWorkflowAttachment) {
                    self.availableAttachments = [saved.id: saved]
                }
            }
            let box = Box(saved: savedAttachment)

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(definition, includingAgents: true)], nextOffset: nil)
                case .definition,
                     .runDefinition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [historySummary], nextOffset: nil)
                case .run: response.run = newRunState
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .attachments(ids):
                    response.attachments = ids.compactMap { box.availableAttachments[$0] }
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    let attachment = AgentWorkflowAttachment(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)
                    box.availableAttachments[id] = attachment
                    box.uploadedIDs.append(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [attachment]
                case let .discardAttachments(ids):
                    box.discardedIDs.append(contentsOf: ids)
                    for id in ids where id != savedImgID {
                        box.availableAttachments.removeValue(forKey: id)
                    }
                case let .start(_, _, requestID, _, initialInput, _, _, _, _, _, _, _, _):
                    let submittedIDs = initialInput?.attachmentIDs ?? []
                    box.startRequestIDs.append(requestID)
                    box.receivedStartAttachmentIDs.append(submittedIDs)
                    switch box.phase {
                    case .timeout:
                        throw URLError(.timedOut)
                    case .rejectBusy:
                        response.startRejection = .init(
                            "An Agent is already reserved by another active workflow.",
                            conflicts: [.init(run: historySummary, agentNames: [agent.displayName])]
                        )
                    case .validateAndSucceed:
                        // Mirror Host AgentWorkflowStore.validateAttachments strictly!
                        guard Set(submittedIDs).isSubset(of: Set(box.availableAttachments.keys)) else {
                            throw AgentWorkflowError("A workflow supports up to 32 imported attachments. Import missing files again before saving or starting.")
                        }
                        response.run = newRunState
                    }
                default: break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 980, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation,
                usesSplitView: true
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Split view loaded embedded Start and History Run again") {
                findTextView(hosting) != nil
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
                    && element("workflow-rerun-\(historyRunID)", in: window) != nil
            }

            // 1. Upload a new draft image in embedded StartView, then start -> timeout (X).
            let tv = try #require(findTextView(hosting))
            tv.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Draft image uploaded and Start enabled") {
                box.uploadedIDs.count == 1 && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }
            let draftImgID = try #require(box.uploadedIDs.first)

            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Embedded start timed out with both saved and draft image IDs") {
                box.startRequestIDs.count == 1 && element("workflow-start-unconfirmed", in: window) != nil
            }
            #expect(box.receivedStartAttachmentIDs.first == [savedImgID, draftImgID])
            let requestX = try #require(box.startRequestIDs.first)

            // 2. Trigger History Run again -> confirm Leave Anyway -> Sheet restores X.
            _ = try press(#require(element("workflow-rerun-\(historyRunID)", in: window)))
            try await waitUntil("Leave confirmation alert appeared") {
                window.sheets.contains { element("workflow-draft-confirm-discard", in: $0) != nil }
                    || element("workflow-draft-confirm-discard", in: window) != nil
            }
            let confirmLeave = try #require(
                window.sheets.compactMap { element("workflow-draft-confirm-discard", in: $0) }.first
                    ?? element("workflow-draft-confirm-discard", in: window)
            )
            _ = press(confirmLeave)
            try await waitUntil("Run again sheet opened restoring X") {
                window.sheets.contains {
                    element("workflow-start-unconfirmed", in: $0) != nil
                        && element("workflow-start-confirm", in: $0).map(isEnabled) == true
                }
            }
            let rerunSheet = try #require(window.sheets.first { element("workflow-start-unconfirmed", in: $0) != nil })

            // 3. Retry X in Sheet -> Host definitively rejects (busy agent), then Close Sheet -> discards draftImgID on Host.
            box.phase = .rejectBusy
            _ = try press(#require(element("workflow-start-confirm", in: rerunSheet)))
            try await waitUntil("Sheet retry rejected X and unlocked") {
                box.startRequestIDs.count == 2
                    && element("workflow-start-unconfirmed", in: rerunSheet) == nil
                    && element("workflow-start-close", in: rerunSheet).map(isEnabled) == true
            }
            #expect(box.startRequestIDs[1] == requestX)

            #expect(try press(#require(element("workflow-start-close", in: rerunSheet))))
            try await waitUntil("Sheet closed and discarded draftImgID on Host") {
                window.sheets.isEmpty && box.discardedIDs.contains(draftImgID)
            }
            #expect(box.availableAttachments[draftImgID] == nil)
            #expect(box.availableAttachments[savedImgID] != nil)

            // 4. Underlying embedded form MUST NOT reference deleted draftImgID, MUST preserve savedImgID,
            // and MUST submit cleanly against Host attachment validation!
            box.phase = .validateAndSucceed
            try await waitUntil("Underlying embedded form unlocked and ready to start") {
                element("workflow-start-unconfirmed", in: window) == nil
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Underlying embedded start succeeded with savedImgID only and navigated to Run") {
                box.startRequestIDs.count == 3
                    && navigation.path.last == .run(route: "local", hostID: hostID, id: newRunID)
            }
            #expect(box.receivedStartAttachmentIDs[2] == [savedImgID])
            #expect(!box.receivedStartAttachmentIDs[2].contains(draftImgID))
        }

        @Test("Round 6 #4-1a: Conflicting shared unconfirmed start requires explicit confirmation before replacing dirty window draft or deleting its images")
        func round6DualWindowsConflictRequiresConfirmationPreservingDirtyDraftAndImages() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), devRole = UUID(), revRole = UUID(), runID = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var definition = AgentWorkflowDefinition(
                name: "Dirty Conflict Feature",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id,
                initialInput: .init(text: "Saved base task")
            )
            definition.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
            ]
            definition.usesRoles = true
            let devAgent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 101, processRuntimeID: "rt-101",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%101", conversationID: UUID().uuidString, displayName: "ctrlx · dev",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            let revAgent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "claude-code", processID: 102, processRuntimeID: "rt-102",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%102", conversationID: UUID().uuidString, displayName: "ctrlx · rev",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(devAgent.target, to: devRole)
            definition.bind(revAgent.target, to: revRole)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            final class ConflictBox: @unchecked Sendable {
                var shouldSucceed = false
                var uploadedIDs: [UUID] = []
                var discardedIDs: [UUID] = []
                var startRequestIDs: [UUID] = []
            }
            let box = ConflictBox()
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [devAgent, revAgent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    box.uploadedIDs.append(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [.init(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)]
                case let .discardAttachments(ids):
                    box.discardedIDs.append(contentsOf: ids)
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    box.startRequestIDs.append(requestID)
                    if box.shouldSucceed {
                        let run = AgentWorkflowRun(id: runID, definition: definition, instances: [devAgent, revAgent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                        response.run = .init(run, currentInstances: [devAgent, revAgent])
                    } else {
                        throw URLError(.timedOut)
                    }
                default: break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let sharedStore = AgentWorkflowUnconfirmedStartStore()
            let navA = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let navB = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: definition.id)
            navA.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            navB.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            let winA = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            winA.isReleasedWhenClosed = false
            let hostA = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint, hostID: hostID, definitionID: definition.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: navA, openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winA.contentView = hostA
            winA.orderBack(nil)
            defer { winA.close() }

            let winB = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            winB.isReleasedWhenClosed = false
            let hostB = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint, hostID: hostID, definitionID: definition.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: navB, openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB.contentView = hostB
            winB.orderBack(nil)
            defer { winB.close() }

            try await waitUntil("Both windows loaded with swap and start controls") {
                findTextView(hostA) != nil
                    && findTextView(hostB) != nil
                    && element("workflow-start-confirm", in: winA).map(isEnabled) == true
                    && element("workflow-start-confirm", in: winB).map(isEnabled) == true
                    && element("workflow-start-swap-roles", in: winB) != nil
            }

            // 1. Window A edits task, uploads imgA, and starts X -> timeout.
            let tvA = try #require(findTextView(hostA))
            tvA.string = "Window A task X"
            tvA.didChangeText()
            tvA.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Window A uploaded imgA and Start enabled") {
                box.uploadedIDs.count == 1 && element("workflow-start-confirm", in: winA).map(isEnabled) == true
            }
            let imgA = try #require(box.uploadedIDs.first)
            _ = try press(#require(element("workflow-start-confirm", in: winA)))
            try await waitUntil("Window A timed out into shared unconfirmed X") {
                box.startRequestIDs.count == 1
                    && element("workflow-start-unconfirmed", in: winA) != nil
                    && sharedStore.draft(for: key)?.pendingStartRequestID == box.startRequestIDs.first
            }
            let requestX = try #require(box.startRequestIDs.first)

            // 2. Window B edits distinct task, swaps roles, and uploads distinct imgB.
            let tvB = try #require(findTextView(hostB))
            tvB.string = "Window B independent task"
            tvB.didChangeText()
            _ = try press(#require(element("workflow-start-swap-roles", in: winB)))
            tvB.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Window B swapped roles, uploaded imgB, and Start enabled") {
                box.uploadedIDs.count == 2
                    && navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target
                    && element("workflow-start-confirm", in: winB).map(isEnabled) == true
            }
            let imgB = box.uploadedIDs[1]

            // 3. Clicking Start in dirty Window B MUST block duplicate send, preserve B's draft & imgB,
            // and present explicit confirmation instead of silently overwriting.
            _ = try press(#require(element("workflow-start-confirm", in: winB)))
            try await waitUntil("Conflict takeover confirmation alert appeared in Window B") {
                winB.sheets.contains { element("workflow-conflict-keep-editing", in: $0) != nil }
                    || element("workflow-conflict-keep-editing", in: winB) != nil
            }
            #expect(box.startRequestIDs == [requestX])
            #expect(box.discardedIDs.isEmpty)
            #expect(findTextView(hostB)?.string == "Window B independent task")
            #expect(navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target)

            // 4. Choosing Keep Editing preserves Window B's text, swapped roles, and imgB untouched.
            let keepEditing = try #require(
                winB.sheets.compactMap { element("workflow-conflict-keep-editing", in: $0) }.first
                    ?? element("workflow-conflict-keep-editing", in: winB)
            )
            _ = press(keepEditing)
            try await waitUntil("Conflict alert dismissed after Keep Editing") {
                !winB.sheets.contains { element("workflow-conflict-keep-editing", in: $0) != nil }
            }
            #expect(box.startRequestIDs == [requestX])
            #expect(box.discardedIDs.isEmpty)
            #expect(element("workflow-start-unconfirmed", in: winB) == nil)
            #expect(findTextView(hostB)?.string == "Window B independent task")
            #expect(navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target)
            #expect(navB.localStartDraft(for: key)?.importedIDs == [imgB])

            // 5. Clicking Start again and explicitly confirming Discard Draft & Load Retry discards ONLY imgB
            // (preserving imgA and X) and loads X into Retry mode.
            _ = try press(#require(element("workflow-start-confirm", in: winB)))
            try await waitUntil("Conflict takeover confirmation alert reappeared") {
                winB.sheets.contains { element("workflow-conflict-confirm-adopt", in: $0) != nil }
                    || element("workflow-conflict-confirm-adopt", in: winB) != nil
            }
            let confirmAdopt = try #require(
                winB.sheets.compactMap { element("workflow-conflict-confirm-adopt", in: $0) }.first
                    ?? element("workflow-conflict-confirm-adopt", in: winB)
            )
            _ = press(confirmAdopt)
            try await waitUntil("Confirmed takeover discarded only imgB and loaded X in Window B") {
                element("workflow-start-unconfirmed", in: winB) != nil
                    && findTextView(hostB)?.string == "Window A task X"
                    && box.discardedIDs == [imgB]
            }
            #expect(!box.discardedIDs.contains(imgA))
            #expect(box.startRequestIDs == [requestX])

            // 6. Retrying X from Window B succeeds with exact requestX.
            box.shouldSucceed = true
            _ = try press(#require(element("workflow-start-confirm", in: winB)))
            try await waitUntil("Window B Retry succeeded with exact requestX") {
                box.startRequestIDs.count == 2
                    && navB.path.last == .run(route: "local", hostID: hostID, id: runID)
            }
            #expect(box.startRequestIDs == [requestX, requestX])
        }

        @Test("Round 6 #4-1b: Confirming Discard & Switch in Window B cleans up B's local draft and images while preserving Window A's shared unconfirmed X")
        func round6LocalDraftDiscardSucceedsWhileSiblingWindowHasUnconfirmedStart() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID(), otherDefID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var defA = AgentWorkflowDefinition(
                name: "Config A",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                initialInput: .init(text: "Saved base A")
            )
            defA.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            defA.usesRoles = true
            let agent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 103, processRuntimeID: "rt-103",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%103", conversationID: UUID().uuidString, displayName: "ctrlx · codex",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            defA.bind(agent.target, to: roleID)
            var defC = AgentWorkflowDefinition(id: otherDefID, name: "Config C", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Saved C"))
            defC.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            defC.usesRoles = true
            defC.bind(agent.target, to: roleID)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            final class DiscardBox: @unchecked Sendable {
                var uploadedIDs: [UUID] = []
                var discardedIDs: [UUID] = []
                var startRequestIDs: [UUID] = []
            }
            let box = DiscardBox()
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case let .definition(id): response.definition = id == otherDefID ? defC : defA
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    box.uploadedIDs.append(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [.init(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)]
                case let .discardAttachments(ids):
                    box.discardedIDs.append(contentsOf: ids)
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    box.startRequestIDs.append(requestID)
                    throw URLError(.timedOut)
                default: break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let sharedStore = AgentWorkflowUnconfirmedStartStore()
            let navA = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let navB = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let keyA = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: defA.id)
            navA.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA.id)])
            navB.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA.id)])

            let winB = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            winB.isReleasedWhenClosed = false
            let hostB = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navB
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB.contentView = hostB
            winB.orderBack(nil)
            defer { winB.close() }

            let winA = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            winA.isReleasedWhenClosed = false
            let hostA = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navA
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winA.contentView = hostA
            winA.orderBack(nil)
            defer { winA.close() }

            try await waitUntil("Both windows loaded Config A") {
                findTextView(hostB) != nil
                    && findTextView(hostA) != nil
                    && element("workflow-start-confirm", in: winA).map(isEnabled) == true
            }

            // 1. Window B edits local draft and uploads imgB first.
            let tvB = try #require(findTextView(hostB))
            tvB.string = "Window B local draft"
            tvB.didChangeText()
            tvB.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Window B saved local draft with imgB") {
                box.uploadedIDs.count == 1 && navB.localStartDraft(for: keyA)?.importedIDs.count == 1
            }
            let imgB = try #require(box.uploadedIDs.first)

            // 2. Window A uploads imgA and starts X -> timeout into sharedStore.
            let tvA = try #require(findTextView(hostA))
            tvA.string = "Window A unconfirmed X"
            tvA.didChangeText()
            tvA.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Window A uploaded imgA and Start enabled") {
                box.uploadedIDs.count == 2 && element("workflow-start-confirm", in: winA).map(isEnabled) == true
            }
            let imgA = box.uploadedIDs[1]
            _ = try press(#require(element("workflow-start-confirm", in: winA)))
            try await waitUntil("Window A stored unconfirmed X in sharedStore") {
                box.startRequestIDs.count == 1 && sharedStore.draft(for: keyA)?.pendingStartRequestID == box.startRequestIDs.first
            }
            let requestX = try #require(box.startRequestIDs.first)

            // 3. Window B switches to Config C and confirms Discard & Switch.
            navB.requestNavigation(
                to: [.host("local"), .configuration(route: "local", hostID: hostID, id: otherDefID)],
                source: .userSelection
            )
            try await waitUntil("Discard & Switch alert presented in Window B") {
                winB.sheets.contains { element("workflow-draft-confirm-discard", in: $0) != nil }
                    || element("workflow-draft-confirm-discard", in: winB) != nil
            }
            let discardBtn = try #require(
                winB.sheets.compactMap { element("workflow-draft-confirm-discard", in: $0) }.first
                    ?? element("workflow-draft-confirm-discard", in: winB)
            )
            _ = press(discardBtn)
            try await waitUntil("Window B discarded ONLY imgB, cleared local draft, and switched to Config C") {
                navB.path.last == .configuration(route: "local", hostID: hostID, id: otherDefID)
                    && findTextView(hostB)?.string == "Saved C"
                    && box.discardedIDs == [imgB]
                    && navB.localStartDraft(for: keyA) == nil
            }
            // Shared unconfirmed X and imgA MUST remain completely intact!
            #expect(!box.discardedIDs.contains(imgA))
            #expect(sharedStore.draft(for: keyA)?.pendingStartRequestID == requestX)
            #expect(sharedStore.draft(for: keyA)?.importedIDs == [imgA])

            // 4. After X resolves, reopening Config A in Window B loads a clean form (never resurrecting B's discarded draft).
            navA.markStartRequestResolved(requestX, for: keyA)
            navB.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA.id)])
            try await waitUntil("Reopened Config A in Window B loaded clean saved base text") {
                findTextView(hostB)?.string == "Saved base A"
            }
            #expect(navB.localStartDraft(for: keyA) == nil)
        }

        @Test("Round 6 #4-3: Fixing roles inside a rejected Run again Sheet and starting navigates directly to the new Run with no queued notification")
        func round6SheetRejectedRetryFixedInSheetNavigatesDirectlyToNewRunWithoutQueuedNotification() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), devRole = UUID(), revRole = UUID(), historyRunID = UUID(), newRunID = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var definition = AgentWorkflowDefinition(
                name: "In-Sheet Fix",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id,
                initialInput: .init(text: "Base task")
            )
            definition.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
            ]
            definition.usesRoles = true
            let agent1 = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 104, processRuntimeID: "rt-104",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%104", conversationID: UUID().uuidString, displayName: "ctrlx · dev1",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            let agent2 = AgentWorkflowInstance(
                hostID: hostID, pluginID: "claude-code", processID: 105, processRuntimeID: "rt-105",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%105", conversationID: UUID().uuidString, displayName: "ctrlx · rev2",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(agent1.target, to: devRole)
            definition.bind(agent2.target, to: revRole)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            var historyRun = AgentWorkflowRun(id: historyRunID, definition: definition, instances: [agent1, agent2], createdAt: Date().addingTimeInterval(-600), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            historyRun.status = .completed
            let historySummary = AgentWorkflowRunState(historyRun, currentInstances: [agent1, agent2]).summary

            let newRun = AgentWorkflowRun(id: newRunID, definition: definition, instances: [agent1, agent2], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let newRunState = AgentWorkflowRunState(newRun, currentInstances: [agent1, agent2])

            enum Phase { case timeout, rejectX, succeedZ }
            final class Box: @unchecked Sendable {
                var phase: Phase = .timeout
                var uploadedIDs: [UUID] = []
                var startRequestIDs: [UUID] = []
                var startedDevTargets: [AgentWorkflowTarget?] = []
            }
            let box = Box()

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(definition, includingAgents: true)], nextOffset: nil)
                case .definition,
                     .runDefinition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent1, agent2], nextOffset: nil)
                case .runs: response.runs = .init(items: [historySummary], nextOffset: nil)
                case .run: response.run = newRunState
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    box.uploadedIDs.append(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [.init(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)]
                case let .start(_, _, requestID, _, _, roleBindings, _, _, _, _, _, _, _):
                    box.startRequestIDs.append(requestID)
                    box.startedDevTargets.append(roleBindings?[devRole])
                    switch box.phase {
                    case .timeout:
                        throw URLError(.timedOut)
                    case .rejectX:
                        response.startRejection = .init(
                            "An Agent is already reserved by another active workflow.",
                            conflicts: [.init(run: historySummary, agentNames: [agent1.displayName])]
                        )
                    case .succeedZ:
                        response.run = newRunState
                    }
                default: break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let navigation = AgentWorkflowNavigation()
            navigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 980, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation,
                usesSplitView: true
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent1, agent2])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Split view loaded embedded Start and History Run again") {
                findTextView(hosting) != nil
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
                    && element("workflow-rerun-\(historyRunID)", in: window) != nil
            }

            // 1. Modify task text AND upload draft image on embedded StartView, then start -> timeout (X).
            let tv = try #require(findTextView(hosting))
            tv.string = "Edited task kept on underlying embedded form"
            tv.didChangeText()
            tv.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Draft image uploaded and Start enabled") {
                box.uploadedIDs.count == 1 && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Embedded start timed out into X") {
                box.startRequestIDs.count == 1 && element("workflow-start-unconfirmed", in: window) != nil
            }
            let requestX = try #require(box.startRequestIDs.first)

            // 2. Open History Run again Sheet -> confirm Leave Anyway -> Sheet restores X.
            _ = try press(#require(element("workflow-rerun-\(historyRunID)", in: window)))
            try await waitUntil("Leave confirmation alert appeared") {
                window.sheets.contains { element("workflow-draft-confirm-discard", in: $0) != nil }
                    || element("workflow-draft-confirm-discard", in: window) != nil
            }
            let confirmLeave = try #require(
                window.sheets.compactMap { element("workflow-draft-confirm-discard", in: $0) }.first
                    ?? element("workflow-draft-confirm-discard", in: window)
            )
            _ = press(confirmLeave)
            try await waitUntil("Run again sheet opened restoring X") {
                window.sheets.contains {
                    element("workflow-start-unconfirmed", in: $0) != nil
                        && element("workflow-start-confirm", in: $0).map(isEnabled) == true
                }
            }
            let rerunSheet = try #require(window.sheets.first { element("workflow-start-unconfirmed", in: $0) != nil })

            // 3. Retry X in Sheet -> Host definitively rejects X. Allow underlying .onChange ticks to run;
            // underlying embedded StartView MUST NOT re-arm navigation.activeStartDraft while Sheet is open!
            box.phase = .rejectX
            _ = try press(#require(element("workflow-start-confirm", in: rerunSheet)))
            try await waitUntil("Sheet retry rejected X and unlocked Swap Roles") {
                box.startRequestIDs.count == 2
                    && element("workflow-start-unconfirmed", in: rerunSheet) == nil
                    && element("workflow-start-swap-roles", in: rerunSheet) != nil
            }
            try await Task.sleep(for: .milliseconds(80))
            #expect(navigation.activeStartDraft == nil)

            // 4. Directly adjust roles inside the Sheet (Swap) and start fresh request Z -> MUST navigate
            // immediately to newRunID with NO queued notification banner left behind!
            _ = try press(#require(element("workflow-start-swap-roles", in: rerunSheet)))
            try await waitUntil("Start enabled after role adjustment inside Sheet") {
                element("workflow-start-confirm", in: rerunSheet).map(isEnabled) == true
            }
            box.phase = .succeedZ
            _ = try press(#require(element("workflow-start-confirm", in: rerunSheet)))
            try await waitUntil("Sheet start Z succeeded and navigated directly to newRunID") {
                box.startRequestIDs.count == 3
                    && window.sheets.isEmpty
                    && navigation.path.last == .run(route: "local", hostID: hostID, id: newRunID)
            }
            #expect(navigation.queuedExternalNavigation == nil)
            #expect(box.startRequestIDs[2] != requestX)
            #expect(box.startedDevTargets[2] == agent2.target)
        }

        @Test("Round 7 #4-1a (#1): Keep Editing preserves local draft across Edit->Close reload and transient remount while clean windows still restore shared X")
        func round7KeepEditingSurvivesEditCloseReloadAndTransientRemountWhileSharedXExists() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), devRole = UUID(), revRole = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var definition = AgentWorkflowDefinition(
                name: "Edit Reload Preserve",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id,
                initialInput: .init(text: "Saved base task")
            )
            definition.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
            ]
            definition.usesRoles = true
            let devAgent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 111, processRuntimeID: "rt-111",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%111", conversationID: UUID().uuidString, displayName: "ctrlx · dev",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            let revAgent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "claude-code", processID: 112, processRuntimeID: "rt-112",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%112", conversationID: UUID().uuidString, displayName: "ctrlx · rev",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(devAgent.target, to: devRole)
            definition.bind(revAgent.target, to: revRole)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            final class ReloadBox: @unchecked Sendable {
                var definitionLoads = 0
                var uploadedIDs: [UUID] = []
                var discardedIDs: [UUID] = []
                var startRequestIDs: [UUID] = []
                var attachmentsByID: [UUID: AgentWorkflowAttachment] = [:]
            }
            let box = ReloadBox()
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    box.definitionLoads += 1
                    response.definition = definition
                case .catalog: response.instances = .init(items: [devAgent, revAgent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .attachments(ids):
                    response.attachments = ids.compactMap { box.attachmentsByID[$0] }
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    let item = AgentWorkflowAttachment(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)
                    box.attachmentsByID[id] = item
                    box.uploadedIDs.append(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [item]
                case let .discardAttachments(ids):
                    box.discardedIDs.append(contentsOf: ids)
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    box.startRequestIDs.append(requestID)
                    throw URLError(.timedOut)
                default: break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let sharedStore = AgentWorkflowUnconfirmedStartStore()
            let navA = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let navB = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: definition.id)
            navA.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            navB.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            let winA = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            winA.isReleasedWhenClosed = false
            let hostA = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navA
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winA.contentView = hostA
            winA.orderBack(nil)
            defer { winA.close() }

            let winB = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            winB.isReleasedWhenClosed = false
            let hostB = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navB
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB.contentView = hostB
            winB.orderBack(nil)
            defer { winB.close() }

            try await waitUntil("Windows A and B loaded with Edit and Swap buttons") {
                findTextView(hostA) != nil
                    && findTextView(hostB) != nil
                    && element("workflow-start-confirm", in: winA).map(isEnabled) == true
                    && element("workflow-edit-configuration", in: winB) != nil
                    && element("workflow-start-swap-roles", in: winB) != nil
            }

            // 1. Window A starts X with imgA -> timeout into sharedStore.
            let tvA = try #require(findTextView(hostA))
            tvA.string = "Window A task X"
            tvA.didChangeText()
            tvA.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Window A uploaded imgA and Start enabled") {
                box.uploadedIDs.count == 1 && element("workflow-start-confirm", in: winA).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: winA)))
            try await waitUntil("Window A stored unconfirmed X") {
                box.startRequestIDs.count == 1 && sharedStore.draft(for: key)?.pendingStartRequestID == box.startRequestIDs.first
            }
            let requestX = try #require(box.startRequestIDs.first)

            // 2. Window B edits independent text, swaps roles, uploads imgB, clicks Start -> Keep Editing.
            let tvB = try #require(findTextView(hostB))
            tvB.string = "Window B independent task"
            tvB.didChangeText()
            _ = try press(#require(element("workflow-start-swap-roles", in: winB)))
            tvB.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Window B ready with local draft and imgB") {
                box.uploadedIDs.count == 2
                    && navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target
                    && element("workflow-start-confirm", in: winB).map(isEnabled) == true
            }
            let imgB = box.uploadedIDs[1]

            _ = try press(#require(element("workflow-start-confirm", in: winB)))
            try await waitUntil("Conflict alert shown in Window B") {
                winB.sheets.contains { element("workflow-conflict-keep-editing", in: $0) != nil }
                    || element("workflow-conflict-keep-editing", in: winB) != nil
            }
            let keepEditing = try #require(
                winB.sheets.compactMap { element("workflow-conflict-keep-editing", in: $0) }.first
                    ?? element("workflow-conflict-keep-editing", in: winB)
            )
            _ = press(keepEditing)
            try await waitUntil("Conflict alert dismissed") {
                !winB.sheets.contains { element("workflow-conflict-keep-editing", in: $0) != nil }
            }

            // 3. Path 1: Open Edit sheet in Window B and Close it without saving (increments reloadToken -> loadInitialState).
            // Window B MUST keep its own task, swapped roles, and imgB instead of silently adopting X!
            let loadsBeforeEdit = box.definitionLoads
            _ = try press(#require(element("workflow-edit-configuration", in: winB)))
            try await waitUntil("Editor sheet opened in Window B") {
                winB.sheets.contains { element("Cancel", in: $0, attributeName: "accessibilityLabel") != nil }
            }
            let editorSheet = try #require(winB.sheets.first { element("Cancel", in: $0, attributeName: "accessibilityLabel") != nil })
            _ = try press(#require(element("Cancel", in: editorSheet, attributeName: "accessibilityLabel")))
            try await waitUntil("Editor dismissed and StartView reloaded via reloadToken") {
                winB.sheets.isEmpty && box.definitionLoads >= loadsBeforeEdit + 2
            }
            try await Task.sleep(for: .milliseconds(80))
            #expect(element("workflow-start-unconfirmed", in: winB) == nil)
            #expect(findTextView(hostB)?.string == "Window B independent task")
            #expect(navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target)
            #expect(navB.localStartDraft(for: key)?.importedIDs == [imgB])
            #expect(box.discardedIDs.isEmpty)
            #expect(sharedStore.draft(for: key)?.pendingStartRequestID == requestX)

            // 4. Path 2: Transient view unmount & remount (simulating iOS tab switch) ALSO restores Window B's local draft.
            let loadsBeforeRemount = box.definitionLoads
            winB.contentView = NSView()
            try await Task.sleep(for: .milliseconds(60))
            let remountedB = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navB
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB.contentView = remountedB
            try await waitUntil("Remounted Window B reloaded its independent local draft") {
                box.definitionLoads > loadsBeforeRemount
                    && findTextView(remountedB)?.string == "Window B independent task"
                    && element("workflow-start-confirm", in: winB).map(isEnabled) == true
            }
            #expect(element("workflow-start-unconfirmed", in: winB) == nil)
            #expect(navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target)
            #expect(navB.localStartDraft(for: key)?.importedIDs == [imgB])
            #expect(box.discardedIDs.isEmpty)
            #expect(sharedStore.draft(for: key)?.pendingStartRequestID == requestX)

            // 5. Preserved path: A fresh clean Window C (no local draft) opening the same config STILL restores shared X.
            let navC = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            navC.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            let winC = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            winC.isReleasedWhenClosed = false
            let hostC = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navC
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winC.contentView = hostC
            winC.orderBack(nil)
            defer { winC.close() }
            try await waitUntil("Clean Window C restored shared unconfirmed X") {
                element("workflow-start-unconfirmed", in: winC) != nil
                    && findTextView(hostC)?.string == "Window A task X"
            }
        }

        @Test("Round 7 #4-1a (#2): Takeover confirmation verifies original requestID across replaced-by-Z, resolved, and unchanged cases")
        func round7ConflictTakeoverValidatesOriginalRequestIDAcrossResolvedReplacedAndUnchanged() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), devRole = UUID(), revRole = UUID()
            let requestX = UUID(), requestZ = UUID(), requestW = UUID()
            let imgA = UUID(), imgZ = UUID(), imgW = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var definition = AgentWorkflowDefinition(
                name: "Takeover RequestID Guard",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id,
                initialInput: .init(text: "Saved base task")
            )
            definition.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
            ]
            definition.usesRoles = true
            let devAgent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 113, processRuntimeID: "rt-113",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%113", conversationID: UUID().uuidString, displayName: "ctrlx · dev",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            let revAgent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "claude-code", processID: 114, processRuntimeID: "rt-114",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%114", conversationID: UUID().uuidString, displayName: "ctrlx · rev",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(devAgent.target, to: devRole)
            definition.bind(revAgent.target, to: revRole)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            func makeSharedDraft(requestID: UUID, text: String, imageID: UUID) -> AgentWorkflowNavigation.StoredStartDraft {
                let attachment = AgentWorkflowAttachment(id: imageID, name: "\(text).png", mediaType: "image/png", byteCount: 64, sha256: "hash-\(imageID)")
                let input = AgentWorkflowInput(text: text, attachmentIDs: [imageID])
                let op = ManageAgentWorkflows.Operation.start(
                    definitionID: definition.id,
                    expectedRevision: definition.revision,
                    requestID: requestID,
                    authorizationExpiresAt: Date().addingTimeInterval(3_600),
                    initialInput: input,
                    roleBindings: definition.agentTargets,
                    roleLaunchSpecs: definition.agentLaunchSpecs,
                    startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
                )
                return .init(
                    input: input,
                    taskInputModified: true,
                    attachments: [imageID: attachment],
                    importedIDs: [imageID],
                    roleTargets: definition.agentTargets,
                    roleLaunchSpecs: definition.agentLaunchSpecs,
                    modifiedRoleIDs: [],
                    unfilledRoleIDs: [],
                    selectedRoomID: nil,
                    roomFillNotice: nil,
                    roomFillUnavailableEngineNotice: nil,
                    expiresAt: Date().addingTimeInterval(3_600),
                    expiresAtModified: false,
                    pendingStart: op
                )
            }

            final class GuardBox: @unchecked Sendable {
                var uploadedIDs: [UUID] = []
                var discardedIDs: [UUID] = []
                var startRequestIDs: [UUID] = []
            }
            let box = GuardBox()
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [devAgent, revAgent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    box.uploadedIDs.append(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [.init(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)]
                case let .discardAttachments(ids):
                    box.discardedIDs.append(contentsOf: ids)
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    box.startRequestIDs.append(requestID)
                    throw URLError(.timedOut)
                default: break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let sharedStore = AgentWorkflowUnconfirmedStartStore()
            let navB = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: definition.id)
            navB.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            let winB = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            winB.isReleasedWhenClosed = false
            let hostB = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint, hostID: hostID, definitionID: definition.id,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: navB, openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB.contentView = hostB
            winB.orderBack(nil)
            defer { winB.close() }

            try await waitUntil("Window B loaded") {
                findTextView(hostB) != nil
                    && element("workflow-start-confirm", in: winB).map(isEnabled) == true
                    && element("workflow-start-swap-roles", in: winB) != nil
            }

            // Prepare Window B's independent local draft + swapped roles + imgB.
            let tvB = try #require(findTextView(hostB))
            tvB.string = "Window B precious draft"
            tvB.didChangeText()
            _ = try press(#require(element("workflow-start-swap-roles", in: winB)))
            tvB.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Window B ready with imgB") {
                box.uploadedIDs.count == 1
                    && navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target
                    && element("workflow-start-confirm", in: winB).map(isEnabled) == true
            }
            let imgB = try #require(box.uploadedIDs.first)

            // Case 1: Alert opened for X, then X is resolved and replaced by Z before B clicks Confirm.
            // MUST NOT discard imgB or silently adopt Z!
            sharedStore.store(makeSharedDraft(requestID: requestX, text: "Pending X", imageID: imgA), for: key)
            _ = try press(#require(element("workflow-start-confirm", in: winB)))
            try await waitUntil("Conflict alert for X opened") {
                winB.sheets.contains { element("workflow-conflict-confirm-adopt", in: $0) != nil }
                    || element("workflow-conflict-confirm-adopt", in: winB) != nil
            }
            sharedStore.markResolved(requestID: requestX, for: key)
            sharedStore.store(makeSharedDraft(requestID: requestZ, text: "Replaced Z", imageID: imgZ), for: key)

            let confirmForReplaced = try #require(
                winB.sheets.compactMap { element("workflow-conflict-confirm-adopt", in: $0) }.first
                    ?? element("workflow-conflict-confirm-adopt", in: winB)
            )
            _ = press(confirmForReplaced)
            try await waitUntil("Alert dismissed without adopting Z") {
                !winB.sheets.contains { element("workflow-conflict-confirm-adopt", in: $0) != nil }
            }
            try await Task.sleep(for: .milliseconds(60))
            #expect(element("workflow-start-unconfirmed", in: winB) == nil)
            #expect(findTextView(hostB)?.string == "Window B precious draft")
            #expect(navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target)
            #expect(navB.localStartDraft(for: key)?.importedIDs == [imgB])
            #expect(box.discardedIDs.isEmpty)
            #expect(sharedStore.draft(for: key)?.pendingStartRequestID == requestZ)

            // Case 2: Alert opened for Z, then Z resolves completely before B clicks Confirm.
            // MUST NOT discard imgB or overwrite Window B's draft!
            _ = try press(#require(element("workflow-start-confirm", in: winB)))
            try await waitUntil("Conflict alert for Z opened") {
                winB.sheets.contains { element("workflow-conflict-confirm-adopt", in: $0) != nil }
                    || element("workflow-conflict-confirm-adopt", in: winB) != nil
            }
            sharedStore.markResolved(requestID: requestZ, for: key)

            let confirmForResolved = try #require(
                winB.sheets.compactMap { element("workflow-conflict-confirm-adopt", in: $0) }.first
                    ?? element("workflow-conflict-confirm-adopt", in: winB)
            )
            _ = press(confirmForResolved)
            try await waitUntil("Alert dismissed without overwriting draft after Z resolved") {
                !winB.sheets.contains { element("workflow-conflict-confirm-adopt", in: $0) != nil }
            }
            try await Task.sleep(for: .milliseconds(60))
            #expect(element("workflow-start-unconfirmed", in: winB) == nil)
            #expect(findTextView(hostB)?.string == "Window B precious draft")
            #expect(navB.localStartDraft(for: key)?.importedIDs == [imgB])
            #expect(box.discardedIDs.isEmpty)

            // Case 3 (Preserved): Alert opened for W, W remains unchanged -> confirming adopts W and discards ONLY imgB.
            sharedStore.store(makeSharedDraft(requestID: requestW, text: "Unchanged W", imageID: imgW), for: key)
            _ = try press(#require(element("workflow-start-confirm", in: winB)))
            try await waitUntil("Conflict alert for W opened") {
                winB.sheets.contains { element("workflow-conflict-confirm-adopt", in: $0) != nil }
                    || element("workflow-conflict-confirm-adopt", in: winB) != nil
            }
            let confirmForUnchanged = try #require(
                winB.sheets.compactMap { element("workflow-conflict-confirm-adopt", in: $0) }.first
                    ?? element("workflow-conflict-confirm-adopt", in: winB)
            )
            _ = press(confirmForUnchanged)
            try await waitUntil("Confirmed takeover for unchanged W discarded only imgB and loaded W") {
                element("workflow-start-unconfirmed", in: winB) != nil
                    && findTextView(hostB)?.string == "Unchanged W"
                    && box.discardedIDs == [imgB]
            }
            #expect(!box.discardedIDs.contains(imgW))
            #expect(box.startRequestIDs.isEmpty)
        }

        @Test("Round 8 #4-1a (#1): Delayed attachment metadata on Edit->Close reload preserves in-flight text/role edits and normal reload paths")
        func round8DelayedAttachmentMetadataNeverOverwritesInFlightEditsAndPreservesNormalReload() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), devRole = UUID(), revRole = UUID(), savedImgID = UUID(), requestX = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var definition = AgentWorkflowDefinition(
                name: "Delayed Attachments Reload",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id,
                initialInput: .init(text: "Saved base task", attachmentIDs: [savedImgID])
            )
            definition.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
            ]
            definition.usesRoles = true
            let devAgent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 121, processRuntimeID: "rt-121",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%121", conversationID: UUID().uuidString, displayName: "ctrlx · dev",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            let revAgent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "claude-code", processID: 122, processRuntimeID: "rt-122",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%122", conversationID: UUID().uuidString, displayName: "ctrlx · rev",
                workingDirectory: "/Users/dev/ctrlx", capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            definition.bind(devAgent.target, to: devRole)
            definition.bind(revAgent.target, to: revRole)
            let savedAttachment = AgentWorkflowAttachment(
                id: savedImgID,
                name: "saved.png",
                mediaType: "image/png",
                byteCount: 64,
                sha256: "saved-hash"
            )
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            final class DelayedBox: @unchecked Sendable {
                var attachmentsByID: [UUID: AgentWorkflowAttachment]
                var suspendAttachments = false
                var attachmentsContinuation: CheckedContinuation<AgentWorkflowResponse, Error>?
                var pendingAttachmentIDs: [UUID] = []
                var catalogLoads = 0
                var uploadedIDs: [UUID] = []
                var discardedIDs: [UUID] = []
                init(saved: AgentWorkflowAttachment) {
                    self.attachmentsByID = [saved.id: saved]
                }
            }
            let box = DelayedBox(saved: savedAttachment)

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog:
                    box.catalogLoads += 1
                    response.instances = .init(items: [devAgent, revAgent], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = .init(engines: [], sessions: [])
                case let .attachments(ids):
                    if box.suspendAttachments {
                        box.suspendAttachments = false
                        box.pendingAttachmentIDs = ids
                        return try await withCheckedThrowingContinuation { continuation in
                            box.attachmentsContinuation = continuation
                        }
                    }
                    response.attachments = ids.compactMap { box.attachmentsByID[$0] }
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    let item = AgentWorkflowAttachment(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)
                    box.attachmentsByID[id] = item
                    box.uploadedIDs.append(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [item]
                case let .discardAttachments(ids):
                    box.discardedIDs.append(contentsOf: ids)
                default: break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            let sharedStore = AgentWorkflowUnconfirmedStartStore()
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: definition.id)
            let pendingX = ManageAgentWorkflows.Operation.start(
                definitionID: definition.id,
                expectedRevision: definition.revision,
                requestID: requestX,
                authorizationExpiresAt: Date().addingTimeInterval(3_600),
                initialInput: .init(text: "Window A task X", attachmentIDs: [savedImgID]),
                roleBindings: definition.agentTargets,
                roleLaunchSpecs: definition.agentLaunchSpecs,
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            let navB = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            navB.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])

            let winB = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            winB.isReleasedWhenClosed = false
            let hostB = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navB
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB.contentView = hostB
            winB.orderBack(nil)
            defer { winB.close() }

            try await waitUntil("Window B loaded Config A with inherent saved image") {
                findTextView(hostB) != nil
                    && element("workflow-edit-configuration", in: winB) != nil
                    && element("workflow-start-swap-roles", in: winB) != nil
                    && element("workflow-start-confirm", in: winB).map(isEnabled) == true
            }

            // 1. Seed Window A's shared unconfirmed X, edit Window B + upload imgB, click Start -> Keep Editing.
            sharedStore.store(
                .init(
                    input: .init(text: "Window A task X", attachmentIDs: [savedImgID]),
                    taskInputModified: true,
                    attachments: [savedImgID: savedAttachment],
                    importedIDs: [],
                    roleTargets: definition.agentTargets,
                    roleLaunchSpecs: definition.agentLaunchSpecs,
                    modifiedRoleIDs: [],
                    unfilledRoleIDs: [],
                    selectedRoomID: nil,
                    roomFillNotice: nil,
                    roomFillUnavailableEngineNotice: nil,
                    expiresAt: Date().addingTimeInterval(3_600),
                    expiresAtModified: false,
                    pendingStart: pendingX
                ),
                for: key
            )
            let tvB = try #require(findTextView(hostB))
            tvB.string = "Window B before edit"
            tvB.didChangeText()
            tvB.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Window B uploaded imgB and Start enabled") {
                box.uploadedIDs.count == 1 && element("workflow-start-confirm", in: winB).map(isEnabled) == true
            }
            let imgB = try #require(box.uploadedIDs.first)

            _ = try press(#require(element("workflow-start-confirm", in: winB)))
            try await waitUntil("Conflict alert shown in Window B") {
                winB.sheets.contains { element("workflow-conflict-keep-editing", in: $0) != nil }
                    || element("workflow-conflict-keep-editing", in: winB) != nil
            }
            let keepEditing = try #require(
                winB.sheets.compactMap { element("workflow-conflict-keep-editing", in: $0) }.first
                    ?? element("workflow-conflict-keep-editing", in: winB)
            )
            _ = press(keepEditing)
            try await waitUntil("Conflict alert dismissed") {
                !winB.sheets.contains { element("workflow-conflict-keep-editing", in: $0) != nil }
            }

            // 2. Open Edit -> Close so reloadToken triggers loadInitialState(), suspending on endpoint.attachments([savedImgID]).
            _ = try press(#require(element("workflow-edit-configuration", in: winB)))
            try await waitUntil("Editor sheet opened") {
                winB.sheets.contains { element("Cancel", in: $0, attributeName: "accessibilityLabel") != nil }
            }
            box.suspendAttachments = true
            let editorSheet = try #require(winB.sheets.first { element("Cancel", in: $0, attributeName: "accessibilityLabel") != nil })
            _ = try press(#require(element("Cancel", in: editorSheet, attributeName: "accessibilityLabel")))
            try await waitUntil("Reload suspended on delayed endpoint.attachments") {
                winB.sheets.isEmpty && box.attachmentsContinuation != nil
            }
            let catalogBeforeResume = box.catalogLoads

            // 3. WHILE endpoint.attachments is still in flight, modify task text AND swap roles!
            let liveTV = try #require(findTextView(hostB))
            liveTV.string = "Window B edited during delayed attachments"
            liveTV.didChangeText()
            _ = try press(#require(element("workflow-start-swap-roles", in: winB)))
            try await waitUntil("In-flight edits applied to live form and localStartDraft") {
                navB.localStartDraft(for: key)?.input.text == "Window B edited during delayed attachments"
                    && navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target
            }

            // 4. Resume delayed attachment metadata -> MUST NOT overwrite the in-flight edits or role swap!
            var metadataResponse = AgentWorkflowResponse(hostID: hostID)
            metadataResponse.attachments = box.pendingAttachmentIDs.compactMap { box.attachmentsByID[$0] }
            let continuation = try #require(box.attachmentsContinuation)
            box.attachmentsContinuation = nil
            continuation.resume(returning: metadataResponse)

            try await waitUntil("Reload completed after delayed attachment response") {
                box.catalogLoads > catalogBeforeResume
            }
            try await Task.sleep(for: .milliseconds(80))

            #expect(element("workflow-start-unconfirmed", in: winB) == nil)
            #expect(findTextView(hostB)?.string == "Window B edited during delayed attachments")
            #expect(navB.localStartDraft(for: key)?.input.text == "Window B edited during delayed attachments")
            #expect(navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target)
            #expect(navB.localStartDraft(for: key)?.importedIDs == [imgB])
            #expect(navB.localStartDraft(for: key)?.attachments[savedImgID] == savedAttachment)
            #expect(box.discardedIDs.isEmpty)
            #expect(sharedStore.draft(for: key)?.pendingStartRequestID == requestX)

            // 5. Preserved normal path: Edit->Close with NO concurrent edits preserves latest local draft,
            // and a clean Window C still restores shared X normally.
            let catalogBeforeNormalReload = box.catalogLoads
            _ = try press(#require(element("workflow-edit-configuration", in: winB)))
            try await waitUntil("Second Editor sheet opened") {
                winB.sheets.contains { element("Cancel", in: $0, attributeName: "accessibilityLabel") != nil }
            }
            let editorSheet2 = try #require(winB.sheets.first { element("Cancel", in: $0, attributeName: "accessibilityLabel") != nil })
            _ = try press(#require(element("Cancel", in: editorSheet2, attributeName: "accessibilityLabel")))
            try await waitUntil("Normal reload without concurrent edits completed") {
                winB.sheets.isEmpty && box.catalogLoads > catalogBeforeNormalReload
            }
            #expect(findTextView(hostB)?.string == "Window B edited during delayed attachments")
            #expect(navB.localStartDraft(for: key)?.roleTargets?[devRole] == revAgent.target)
            #expect(navB.localStartDraft(for: key)?.importedIDs == [imgB])

            let navC = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            navC.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            let winC = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            winC.isReleasedWhenClosed = false
            let hostC = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navC
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [devAgent, revAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winC.contentView = hostC
            winC.orderBack(nil)
            defer { winC.close() }
            try await waitUntil("Clean Window C still restores shared unconfirmed X") {
                element("workflow-start-unconfirmed", in: winC) != nil
                    && findTextView(hostC)?.string == "Window A task X"
            }
        }

        @MainActor
        @Observable
        final class RunVisibilityBox {
            var isVisible = false
        }

        private struct RunVisibilityHarness: View {
            let visibility: RunVisibilityBox
            let endpoint: AgentWorkflowEndpoint
            let navigation: AgentWorkflowNavigation

            var body: some View {
                AgentWorkflowDetailPaneView(
                    endpoints: { [endpoint] },
                    openAgent: { _, _ in },
                    navigation: navigation
                ).environment(WorkspaceRoomStore())
                .environment(\.isWorkflowWorkspaceVisible, visibility.isVisible)
                .environment(\.scenePhase, .active)
                .dependency(\.continuousClock, TestClock())
            }
        }

        @Test("AC3 & Constraint #1/#4/#5: Hidden RunView pauses polling & notification ack, Editor modal blocks user selection, and close vs switch alert copy matches intent")
        func nonModalSheetProtectionAlertCopyAndHiddenRunVisibility() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostID = UUID()
            let runID = UUID()
            let devRole = UUID()
            let entryNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 201,
                processRuntimeID: "rt-201",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%201",
                conversationID: UUID().uuidString,
                displayName: "room-a · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            var definition = AgentWorkflowDefinition(
                name: "Feature",
                hostID: hostID,
                nodes: [entryNode],
                edges: [],
                entryNodeID: entryNode.id
            )
            definition.participants = [.init(agentInstanceID: devRole, name: "Developer")]
            definition.usesRoles = true
            definition.bind(agent.target, to: devRole)

            var run = AgentWorkflowRun(
                id: runID,
                definition: definition,
                instances: [agent],
                createdAt: Date(timeIntervalSince1970: 1_000),
                authorizationExpiresAt: Date(timeIntervalSince1970: 4_600)
            )
            run.status = .completed
            let unreadNotification = AgentWorkflowNotification(run: run, hostID: hostID, kind: .completed)

            final class RunStateBox: @unchecked Sendable {
                var runReads = 0
                var acknowledgedEvents: [UUID] = []
                var run: AgentWorkflowRun
                var notification: AgentWorkflowNotification
                init(run: AgentWorkflowRun, notification: AgentWorkflowNotification) {
                    self.run = run
                    self.notification = notification
                }
            }
            let box = RunStateBox(run: run, notification: unreadNotification)

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                response.supportsNotificationRead = true
                switch request.operation {
                case .run:
                    box.runReads += 1
                    var state = AgentWorkflowRunState(box.run, currentInstances: [agent])
                    state.notification = box.notification
                    response.run = state
                case .invocations:
                    response.invocations = .init(items: [], nextOffset: nil)
                case .definition:
                    response.definition = definition
                case .catalog:
                    response.instances = .init(items: [agent], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .acknowledgeNotification(ackedRunID, eventID):
                    if ackedRunID == runID, box.notification.target.eventID == eventID {
                        box.notification.viewedAt = Date(timeIntervalSince1970: 1_100)
                        box.acknowledgedEvents.append(eventID)
                    }
                    var state = AgentWorkflowRunState(box.run, currentInstances: [agent])
                    state.notification = box.notification
                    response.run = state
                default:
                    break
                }
                return response
            }

            let nav = AgentWorkflowNavigation()
            nav.applyNavigationImmediately(to: [.host("local"), .run(route: "local", hostID: hostID, id: runID)])
            let visibility = RunVisibilityBox()
            let window = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 560),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: RunVisibilityHarness(
                visibility: visibility,
                endpoint: endpoint,
                navigation: nav
            ))
            window.orderBack(nil)
            defer { window.close() }

            // Constraint #5: Suspended panel (isWorkflowWorkspaceVisible == false) must NOT poll
            // or consume unread completion notifications.
            try await Task.sleep(for: .milliseconds(120))
            #expect(box.runReads == 0)
            #expect(box.acknowledgedEvents.isEmpty)

            // Restoring panel visibility resumes polling and acknowledges the unread notification.
            visibility.isVisible = true
            try await waitUntil("RunView polls and acknowledges completion once visible") {
                box.runReads > 0 && box.acknowledgedEvents == [unreadNotification.target.eventID]
            }

            // Constraint #1 & #4: Real AgentWorkflowEditor sheet blocks user navigation,
            // and DraftNavigationAlert distinguishes Discard & Close vs Discard & Switch.
            let navStart = AgentWorkflowNavigation()
            let defB = UUID()
            navStart.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            let startWindow = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 640),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            startWindow.isReleasedWhenClosed = false
            startWindow.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navStart
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            startWindow.orderBack(nil)
            defer { startWindow.close() }

            try await waitUntil("Quick Start loaded enabled Edit button") {
                element("workflow-edit-configuration", in: startWindow).map(isEnabled) == true
            }

            // Open real Editor sheet -> must register as blocking internal sheet.
            _ = try press(#require(element("workflow-edit-configuration", in: startWindow)))
            try await waitUntil("Editor sheet registered as blocking") {
                navStart.hasBlockingInternalSheet && !startWindow.sheets.isEmpty
            }

            // Clicking another workflow while Editor is open keeps current view & bumps bring-to-front token.
            let tokenBefore = navStart.detailPresentationRequestToken
            navStart.requestNavigation(
                to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defB)],
                source: .userSelection
            )
            #expect(navStart.path.last == .configuration(route: "local", hostID: hostID, id: definition.id))
            #expect(navStart.pendingUserNavigation == nil)
            #expect(navStart.detailPresentationRequestToken == tokenBefore + 1)

            // Close Editor sheet -> blocking state clears.
            let editorSheet = try #require(startWindow.sheets.first { element("Cancel", in: $0, attributeName: "accessibilityLabel") != nil })
            _ = try press(#require(element("Cancel", in: editorSheet, attributeName: "accessibilityLabel")))
            try await waitUntil("Editor sheet dismissed and unregistered") {
                startWindow.sheets.isEmpty && !navStart.hasBlockingInternalSheet
            }

            // Mark draft dirty and verify close intent vs switch intent.
            navStart.activeStartDraft = .init(
                route: "local",
                hostID: hostID,
                definitionID: definition.id,
                hasUncommittedChanges: true,
                hasUnconfirmedStart: false
            )
            navStart.requestCloseDetail(hostRoute: "local")
            #expect(navStart.pendingUserNavigation?.isCloseDetail == true)
            try await waitUntil("Close alert renders Discard & Close button") {
                startWindow.sheets.contains { element("Discard & Close", in: $0, attributeName: "accessibilityLabel") != nil }
            }
            let closeKeepBtn = try #require(startWindow.sheets.compactMap { element("Keep Editing", in: $0, attributeName: "accessibilityLabel") }.first)
            _ = press(closeKeepBtn)
            try await waitUntil("Close alert dismissed") { startWindow.sheets.isEmpty && navStart.pendingUserNavigation == nil }

            navStart.requestNavigation(to: [.host("remote")], source: .userSelection)
            #expect(navStart.pendingUserNavigation?.isCloseDetail == false)
            try await waitUntil("Host switch alert renders Discard & Switch button") {
                startWindow.sheets.contains { element("Discard & Switch", in: $0, attributeName: "accessibilityLabel") != nil }
            }
            let switchKeepBtn = try #require(startWindow.sheets.compactMap { element("Keep Editing", in: $0, attributeName: "accessibilityLabel") }.first)
            _ = press(switchKeepBtn)
            try await waitUntil("Host switch alert dismissed") { startWindow.sheets.isEmpty && navStart.pendingUserNavigation == nil }
        }

        @Test("Finding #3, #4, #6: Delayed discard locks form and blocks duplicate actions, sidebar respects pending alerts and async duplicate, and iOS clean AgentPicker auto-dismisses on notification")
        func delayedDiscardLockSidebarPendingGuardAndCleanPickerNotification() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostID = UUID()
            let devRole = UUID()
            let entryNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 211,
                processRuntimeID: "rt-211",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%211",
                conversationID: UUID().uuidString,
                displayName: "room-a · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            var definition = AgentWorkflowDefinition(
                name: "Discard Lock Fixture",
                hostID: hostID,
                nodes: [entryNode],
                edges: [],
                entryNodeID: entryNode.id
            )
            definition.participants = [.init(agentInstanceID: devRole, name: "Developer")]
            definition.usesRoles = true
            definition.bind(agent.target, to: devRole)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            final class AsyncBox: @unchecked Sendable {
                var discardContinuation: CheckedContinuation<AgentWorkflowResponse, Error>?
                var definitionContinuation: CheckedContinuation<AgentWorkflowResponse, Error>?
                var suspendDiscard = false
                var suspendDefinition = false
                var discardedCount = 0
                var uploaded: [UUID: AgentWorkflowAttachment] = [:]
            }
            let box = AsyncBox()

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    response.definitions = .init(items: [.init(definition)], nextOffset: nil)
                case .definition:
                    if box.suspendDefinition {
                        box.suspendDefinition = false
                        return try await withCheckedThrowingContinuation { continuation in
                            box.definitionContinuation = continuation
                        }
                    }
                    response.definition = definition
                case .catalog:
                    response.instances = .init(items: [agent], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    let item = AgentWorkflowAttachment(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)
                    box.uploaded[id] = item
                    response.uploadedOffset = bytes.count
                    response.attachments = [item]
                case .discardAttachments:
                    box.discardedCount += 1
                    if box.suspendDiscard {
                        box.suspendDiscard = false
                        return try await withCheckedThrowingContinuation { continuation in
                            box.discardContinuation = continuation
                        }
                    }
                default:
                    break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            // 1. Finding #3: Delayed `.discardAttachments` sets isDiscardingActiveDraft, locks form controls,
            // and blocks duplicate close/navigation until cleanup finishes.
            let nav = AgentWorkflowNavigation()
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: definition.id)
            nav.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            let win = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: nav
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win.contentView = host
            win.orderBack(nil)
            defer { win.close() }

            try await waitUntil("StartView loaded for delayed discard test") {
                element("workflow-start-confirm", in: win).map(isEnabled) == true && findTextView(host) != nil
            }
            let tv = try #require(findTextView(host))
            tv.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Draft image uploaded") { !box.uploaded.isEmpty }
            tv.string = "Draft before delayed discard"
            tv.didChangeText()
            try await waitUntil("Draft registered as dirty") {
                nav.activeStartDraft?.hasUncommittedChanges == true
            }

            box.suspendDiscard = true
            nav.requestCloseDetail(hostRoute: "local")
            try await waitUntil("Discard & Close alert appeared") {
                win.sheets.contains { element("Discard & Close", in: $0, attributeName: "accessibilityLabel") != nil }
            }
            let discardBtn = try #require(win.sheets.compactMap { element("Discard & Close", in: $0, attributeName: "accessibilityLabel") }.first)
            _ = press(discardBtn)

            try await waitUntil("Discard entered in-flight state") {
                nav.isDiscardingActiveDraft && box.discardContinuation != nil
            }
            // While discard is in flight, form actions are locked and duplicate actions are blocked.
            #expect(element("workflow-start-confirm", in: win).map(isEnabled) == false)
            #expect(element("workflow-edit-configuration", in: win).map(isEnabled) == false)
            #expect(element("workflow-open-configuration-details", in: win).map(isEnabled) == false)
            #expect(nav.blocksUserSidebarActions)
            let tokenDuringDiscard = nav.detailPresentationRequestToken
            nav.requestNavigation(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: UUID())], source: .userSelection)
            #expect(nav.detailPresentationRequestToken == tokenDuringDiscard + 1)
            #expect(nav.path.last == .configuration(route: "local", hostID: hostID, id: definition.id))

            // Finish delayed discard -> cleans up and navigates cleanly to Host root.
            let discardCont = try #require(box.discardContinuation)
            box.discardContinuation = nil
            discardCont.resume(returning: AgentWorkflowResponse(hostID: hostID))
            try await waitUntil("Discard finished and returned to Host root") {
                !nav.isDiscardingActiveDraft
                    && nav.path == [.host("local")]
                    && nav.activeStartDraft == nil
                    && nav.localStartDraft(for: key) == nil
            }
            #expect(box.discardedCount == 1)

            // 2. Finding #4: Sidebar `+` and async `duplicate()` respect `pendingUserNavigation` / `blocksUserSidebarActions`.
            let navSidebar = AgentWorkflowNavigation()
            navSidebar.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            navSidebar.activeStartDraft = .init(route: "local", hostID: hostID, definitionID: definition.id, hasUncommittedChanges: true, hasUnconfirmedStart: false)
            let sidebarWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 340, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            sidebarWindow.isReleasedWhenClosed = false
            sidebarWindow.contentView = NSHostingView(rootView: AgentWorkflowSidebarListView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navSidebar
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            sidebarWindow.orderBack(nil)
            defer { sidebarWindow.close() }

            try await waitUntil("Sidebar loaded configuration row and + / Duplicate buttons") {
                element("workflow-new-button", in: sidebarWindow).map(isEnabled) == true
                    && element("workflow-duplicate-\(definition.id)", in: sidebarWindow).map(isEnabled) == true
            }

            // While pendingUserNavigation alert is active, clicking `+` must NOT open a sheet and must bump token.
            navSidebar.requestCloseDetail(hostRoute: "local")
            #expect(navSidebar.pendingUserNavigation != nil)
            let tokenBeforePlus = navSidebar.detailPresentationRequestToken
            _ = try press(#require(element("workflow-new-button", in: sidebarWindow)))
            try await Task.sleep(for: .milliseconds(80))
            #expect(sidebarWindow.sheets.isEmpty)
            #expect(navSidebar.detailPresentationRequestToken == tokenBeforePlus + 1)
            navSidebar.cancelPendingUserNavigation()

            // Async `duplicate()` that completes AFTER a blocking alert appears must NOT open Editor sheet.
            box.suspendDefinition = true
            _ = try press(#require(element("workflow-duplicate-\(definition.id)", in: sidebarWindow)))
            try await waitUntil("Duplicate definition request in flight") {
                box.definitionContinuation != nil
            }
            navSidebar.requestCloseDetail(hostRoute: "local")
            let tokenBeforeDupReturn = navSidebar.detailPresentationRequestToken
            let defCont = try #require(box.definitionContinuation)
            box.definitionContinuation = nil
            var defResp = AgentWorkflowResponse(hostID: hostID)
            defResp.definition = definition
            defCont.resume(returning: defResp)
            try await Task.sleep(for: .milliseconds(100))
            #expect(sidebarWindow.sheets.isEmpty)
            #expect(navSidebar.detailPresentationRequestToken == tokenBeforeDupReturn + 1)
            navSidebar.cancelPendingUserNavigation()

            // 3. Finding #6: Sheet-mode clean AgentPicker (iOS path) does NOT register as blocking,
            // so incoming Workflow notifications still auto-dismiss it without queueing.
            let navIOS = AgentWorkflowNavigation()
            navIOS.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: definition.id)])
            let sheetWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 620, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
            sheetWin.isReleasedWhenClosed = false
            sheetWin.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: definition.id,
                presentationStyle: .sheet,
                navigation: navIOS,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            sheetWin.orderBack(nil)
            defer { sheetWin.close() }

            try await waitUntil("Sheet-mode StartView loaded Change Agent button") {
                element("workflow-role-agent-\(devRole)", in: sheetWin).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-role-agent-\(devRole)", in: sheetWin)))
            try await waitUntil("Clean AgentPicker sheet opened") {
                sheetWin.sheets.contains { element("workflow-choose-agent-\(agent.id)", in: $0) != nil }
            }
            #expect(!navIOS.hasBlockingInternalSheet)
            let tokenBeforeNotif = navIOS.dismissInternalSheetsToken
            let incomingRun = UUID()
            navIOS.open(.init(hostID: hostID, runID: incomingRun, eventID: UUID()), route: "local", source: .externalNotification)
            #expect(navIOS.queuedExternalNavigation == nil)
            #expect(navIOS.dismissInternalSheetsToken == tokenBeforeNotif + 1)
            try await waitUntil("Incoming notification auto-dismissed clean AgentPicker sheet") {
                sheetWin.sheets.isEmpty
            }
        }

        @Test("Round 2 #3a, #3b, #2b & #6: Sheet discard locks Start before async cleanup, queued notifications flush after embedded discard, re-paired Host recovers requestID X while isolating other Hosts, and iOS embeddedTabBody stays untouched on Host removal")
        func round2SheetDiscardLockQueuedFlushRepairRecoveryAndIOSPreservation() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostA = UUID()
            let hostB = UUID()
            let devRole = UUID()
            let entryNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let agentA = AgentWorkflowInstance(
                hostID: hostA,
                pluginID: "codex",
                processID: 501,
                processRuntimeID: "r2-a",
                workspacePane: .init(serverID: "srv-a", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%501",
                conversationID: "conv-r2-a",
                displayName: "Codex A",
                workingDirectory: "/tmp/repo-a",
                capabilities: .init(maximumInputBytes: 32_768),
                readiness: .ready
            )
            let agentB = AgentWorkflowInstance(
                hostID: hostB,
                pluginID: "codex",
                processID: 502,
                processRuntimeID: "r2-b",
                workspacePane: .init(serverID: "srv-b", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%502",
                conversationID: "conv-r2-b",
                displayName: "Codex B",
                workingDirectory: "/tmp/repo-b",
                capabilities: .init(maximumInputBytes: 32_768),
                readiness: .ready
            )
            let defID = UUID()
            var defA = AgentWorkflowDefinition(
                id: defID,
                revision: 1,
                name: "Feature",
                hostID: hostA,
                nodes: [entryNode],
                edges: [],
                entryNodeID: entryNode.id
            )
            defA.participants = [.init(agentInstanceID: devRole, name: "Developer")]
            defA.usesRoles = true
            defA.bind(agentA.target, to: devRole)
            var defB = AgentWorkflowDefinition(
                id: defID,
                revision: 1,
                name: "Feature Other Host",
                hostID: hostB,
                nodes: [entryNode],
                edges: [],
                entryNodeID: entryNode.id
            )
            defB.participants = [.init(agentInstanceID: devRole, name: "Developer")]
            defB.usesRoles = true
            defB.bind(agentB.target, to: devRole)
            let sourceRunID = UUID()
            let runA = UUID()
            let runB = UUID()
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            @MainActor
            final class FixtureBox {
                var uploaded: [UUID: AgentWorkflowAttachment] = [:]
                var suspendDiscard = false
                var discardContinuation: CheckedContinuation<AgentWorkflowResponse, any Error>?
                var discardCount = 0
                var startRequestIDs: [UUID] = []
            }
            let box = FixtureBox()

            func makeEndpoint(id: String, hostID: UUID, def: AgentWorkflowDefinition, agent: AgentWorkflowInstance) -> AgentWorkflowEndpoint {
                AgentWorkflowEndpoint(id: id, name: "Host \(id)", connected: { true }, supported: { true }) { request in
                    var response = AgentWorkflowResponse(hostID: hostID)
                    switch request.operation {
                    case .definition,
                         .runDefinition:
                        response.definition = def
                    case .definitions:
                        response.definitions = .init(items: [.init(def)], nextOffset: nil)
                    case .catalog:
                        response.instances = .init(items: [agent], nextOffset: nil)
                    case .runs:
                        response.runs = .init(items: [], nextOffset: nil)
                    case .launchCatalog:
                        response.launchCatalog = .init(engines: [], sessions: [])
                    case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                        let item = AgentWorkflowAttachment(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)
                        box.uploaded[id] = item
                        response.uploadedOffset = bytes.count
                        response.attachments = [item]
                    case .discardAttachments:
                        box.discardCount += 1
                        if box.suspendDiscard {
                            box.suspendDiscard = false
                            return try await withCheckedThrowingContinuation { continuation in
                                box.discardContinuation = continuation
                            }
                        }
                    case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                        box.startRequestIDs.append(requestID)
                        let run = AgentWorkflowRun(
                            id: UUID(),
                            definition: def,
                            instances: [agent],
                            createdAt: Date(),
                            authorizationExpiresAt: Date().addingTimeInterval(3_600)
                        )
                        response.run = .init(run, currentInstances: [agent])
                    default:
                        break
                    }
                    return response
                }
            }

            let endpointA = makeEndpoint(id: "pair-old", hostID: hostA, def: defA, agent: agentA)
            let endpointARepaired = makeEndpoint(id: "pair-new", hostID: hostA, def: defA, agent: agentA)
            let endpointB = makeEndpoint(id: "pair-other", hostID: hostB, def: defB, agent: agentB)

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            // 1. Finding #3a: Run again Sheet locks Start, Close, and Banner synchronously BEFORE awaiting discard(ids).
            let navSheet = AgentWorkflowNavigation()
            navSheet.applyNavigationImmediately(to: [.host("pair-old"), .run(route: "pair-old", hostID: hostA, id: sourceRunID)])
            let sheetWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
            sheetWin.isReleasedWhenClosed = false
            let sheetHost = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpointA,
                hostID: hostA,
                definitionID: defA.id,
                sourceRunID: sourceRunID,
                presentationStyle: .sheet,
                navigation: navSheet,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostA, instances: [agentA])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            sheetWin.contentView = sheetHost
            sheetWin.orderBack(nil)
            defer { sheetWin.close() }

            try await waitUntil("Run again sheet loaded Start button and text editor") {
                element("workflow-start-confirm", in: sheetWin).map(isEnabled) == true && findTextView(sheetHost) != nil
            }
            let sheetTV = try #require(findTextView(sheetHost))
            sheetTV.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Run again sheet uploaded draft image") { !box.uploaded.isEmpty }

            // External notification arrives while Run again sheet is blocking -> banner appears.
            navSheet.requestNavigation(to: [.host("pair-old"), .run(route: "pair-old", hostID: hostA, id: runB)], source: .externalNotification)
            try await waitUntil("Queued notification banner appeared in Run again sheet") {
                element("workflow-queued-notification-open", in: sheetWin).map(isEnabled) == true
            }

            box.suspendDiscard = true
            _ = try press(#require(element("workflow-queued-notification-open", in: sheetWin)))
            try await waitUntil("Run again sheet suspended on discardAttachments") {
                box.discardContinuation != nil
            }

            // While discard is in flight in Sheet mode, Start, Close, and banner buttons MUST all be disabled
            // and clicking Start MUST send zero start requests.
            #expect(element("workflow-start-confirm", in: sheetWin).map(isEnabled) == false)
            #expect(element("workflow-start-close", in: sheetWin).map(isEnabled) == false)
            #expect(element("workflow-queued-notification-open", in: sheetWin).map(isEnabled) == false)
            #expect(element("workflow-queued-notification-dismiss", in: sheetWin).map(isEnabled) == false)
            if let startBtn = element("workflow-start-confirm", in: sheetWin) {
                _ = press(startBtn)
            }
            #expect(box.startRequestIDs.isEmpty)

            let sheetDiscardCont = try #require(box.discardContinuation)
            box.discardContinuation = nil
            sheetDiscardCont.resume(returning: AgentWorkflowResponse(hostID: hostA))
            try await waitUntil("Run again sheet finished discard and navigated to queued Run B") {
                navSheet.path == [.host("pair-old"), .run(route: "pair-old", hostID: hostA, id: runB)]
                    && navSheet.queuedExternalNavigation == nil
            }
            #expect(box.startRequestIDs.isEmpty)
            #expect(box.discardCount == 1)

            // 2. Finding #3b: External notification for Run B arriving while embedded draft discard
            // toward Run A is in flight is flushed cleanly on completion (never stranded).
            let navFlush = AgentWorkflowNavigation()
            navFlush.applyNavigationImmediately(to: [.host("pair-old"), .configuration(route: "pair-old", hostID: hostA, id: defA.id)])
            let flushWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            flushWin.isReleasedWhenClosed = false
            let flushHost = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpointA] },
                openAgent: { _, _ in },
                navigation: navFlush
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostA, instances: [agentA])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            flushWin.contentView = flushHost
            flushWin.orderBack(nil)
            defer { flushWin.close() }

            try await waitUntil("Embedded StartView loaded for #3b flush test") {
                element("workflow-start-confirm", in: flushWin).map(isEnabled) == true && findTextView(flushHost) != nil
            }
            let flushTV = try #require(findTextView(flushHost))
            flushTV.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Embedded StartView uploaded draft image for #3b") { box.uploaded.count >= 2 }
            flushTV.string = "Dirty draft before switching to Run A"
            flushTV.didChangeText()
            try await waitUntil("Embedded draft registered as dirty for #3b") {
                navFlush.activeStartDraft?.hasUncommittedChanges == true
            }

            box.suspendDiscard = true
            navFlush.requestNavigation(to: [.host("pair-old"), .run(route: "pair-old", hostID: hostA, id: runA)], source: .userSelection)
            try await waitUntil("Discard & Switch alert appeared for #3b") {
                flushWin.sheets.contains { element("Discard & Switch", in: $0, attributeName: "accessibilityLabel") != nil }
            }
            let switchBtn = try #require(flushWin.sheets.compactMap { element("Discard & Switch", in: $0, attributeName: "accessibilityLabel") }.first)
            _ = press(switchBtn)
            try await waitUntil("Embedded discard entered in-flight state for #3b") {
                navFlush.isDiscardingActiveDraft && box.discardContinuation != nil
            }

            // Notification for Run B arrives while discard is still in flight.
            navFlush.requestNavigation(to: [.host("pair-old"), .run(route: "pair-old", hostID: hostA, id: runB)], source: .externalNotification)
            #expect(navFlush.queuedExternalNavigation?.path == [.host("pair-old"), .run(route: "pair-old", hostID: hostA, id: runB)])

            let flushCont = try #require(box.discardContinuation)
            box.discardContinuation = nil
            flushCont.resume(returning: AgentWorkflowResponse(hostID: hostA))
            try await waitUntil("Queued Run B flushed after embedded discard completed") {
                !navFlush.isDiscardingActiveDraft
                    && navFlush.path == [.host("pair-old"), .run(route: "pair-old", hostID: hostA, id: runB)]
                    && navFlush.queuedExternalNavigation == nil
            }

            // 3. Finding #2b (UI): Real AgentWorkflowStartView recovers original requestID X when the same
            // Host re-pairs under a new pairId, while a different Host with the same definitionID stays isolated.
            let sharedStore = AgentWorkflowUnconfirmedStartStore()
            let originalRequestID = UUID()
            let oldKey = AgentWorkflowNavigation.StartDraftKey(route: "pair-old", hostID: hostA, definitionID: defA.id)
            let expiry = Date().addingTimeInterval(3_600)
            sharedStore.store(
                .init(
                    input: .init(text: "Unconfirmed before unpair"),
                    attachments: [:],
                    importedIDs: [],
                    roleTargets: defA.agentTargets,
                    roleLaunchSpecs: nil,
                    modifiedRoleIDs: [],
                    unfilledRoleIDs: [],
                    selectedRoomID: nil,
                    roomFillNotice: nil,
                    roomFillUnavailableEngineNotice: nil,
                    expiresAt: expiry,
                    pendingStart: .start(
                        definitionID: defA.id,
                        expectedRevision: defA.revision,
                        requestID: originalRequestID,
                        authorizationExpiresAt: expiry,
                        initialInput: .init(text: "Unconfirmed before unpair"),
                        roleBindings: defA.agentTargets,
                        startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
                    )
                ),
                for: oldKey
            )

            // Re-paired same Host under new route "pair-new" recovers originalRequestID and sends Retry with X.
            let navRepaired = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            navRepaired.applyNavigationImmediately(to: [.host("pair-new"), .configuration(route: "pair-new", hostID: hostA, id: defA.id)])
            let repairedWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            repairedWin.isReleasedWhenClosed = false
            repairedWin.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpointARepaired] },
                openAgent: { _, _ in },
                navigation: navRepaired
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostA, instances: [agentA])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            repairedWin.orderBack(nil)
            defer { repairedWin.close() }

            try await waitUntil("Re-paired Host StartView restored Retry button for original requestID X") {
                element("workflow-start-confirm", in: repairedWin).map(isEnabled) == true
                    && element("Retry", in: repairedWin, attributeName: "accessibilityLabel") != nil
            }
            // Different Host (hostB) with the SAME definitionID must NOT see hostA's unconfirmed request X.
            let navOtherHost = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            navOtherHost.applyNavigationImmediately(to: [.host("pair-other"), .configuration(route: "pair-other", hostID: hostB, id: defB.id)])
            let otherWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            otherWin.isReleasedWhenClosed = false
            otherWin.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpointB] },
                openAgent: { _, _ in },
                navigation: navOtherHost
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostB, instances: [agentB])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            otherWin.orderBack(nil)
            defer { otherWin.close() }

            try await waitUntil("Other Host StartView shows clean Start (not Retry)") {
                element("workflow-start-confirm", in: otherWin).map(isEnabled) == true
                    && element("Start", in: otherWin, attributeName: "accessibilityLabel") != nil
            }
            #expect(element("Retry", in: otherWin, attributeName: "accessibilityLabel") == nil)

            // Clicking Retry on re-paired Host transmits originalRequestID (not a duplicate UUID).
            _ = try press(#require(element("workflow-start-confirm", in: repairedWin)))
            try await waitUntil("Retry on re-paired Host sent original requestID") {
                box.startRequestIDs == [originalRequestID]
            }

            // 4. Finding #6 (AC5): iOS embeddedTabBody does NOT silently wipe localStartDraft on Host removal.
            let navIOSEmbedded = AgentWorkflowNavigation()
            navIOSEmbedded.applyNavigationImmediately(to: [.host("pair-old"), .configuration(route: "pair-old", hostID: hostA, id: defA.id)])
            navIOSEmbedded.activeStartDraft = .init(route: "pair-old", hostID: hostA, definitionID: defA.id, hasUncommittedChanges: true, hasUnconfirmedStart: false)
            navIOSEmbedded.storeStartDraft(
                .init(
                    input: .init(text: "iOS untouched draft"), attachments: [:], importedIDs: [],
                    roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                    selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                    expiresAt: expiry, pendingStart: nil
                ),
                for: oldKey
            )
            let iosWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 420, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            iosWin.isReleasedWhenClosed = false
            iosWin.contentView = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpointB] },
                openAgent: { _, _ in },
                navigation: navIOSEmbedded,
                usesSplitView: false,
                isEmbeddedTab: true
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostA, instances: [])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            iosWin.orderBack(nil)
            defer { iosWin.close() }
            try await Task.sleep(for: .milliseconds(100))
            #expect(navIOSEmbedded.localStartDraft(for: oldKey)?.input.text == "iOS untouched draft")
            #expect(navIOSEmbedded.activeStartDraft?.route == "pair-old")
        }

        @Test("Round 3 #2-2: Remote Run again Sheet preserves uncommitted edits and unconfirmed starts on Host unpair, while clean Sheet closes immediately")
        func round3RemoteRunAgainSheetPreservationOnHostUnpair() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let localHostID = UUID()
            let remoteHostID = UUID()
            let devRole = UUID()
            let entryNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let remoteAgent = AgentWorkflowInstance(
                hostID: remoteHostID,
                pluginID: "codex",
                processID: 801,
                processRuntimeID: "rt-801",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%801",
                conversationID: UUID().uuidString,
                displayName: "remote-room · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            var def = AgentWorkflowDefinition(
                name: "Remote Rerun Workflow",
                hostID: remoteHostID,
                nodes: [entryNode],
                edges: [],
                entryNodeID: entryNode.id
            )
            def.participants = [.init(agentInstanceID: devRole, name: "Developer")]
            def.usesRoles = true
            def.bind(remoteAgent.target, to: devRole)
            let sourceRunID = UUID()

            @MainActor
            final class TimeoutBox {
                var timeoutStarts = false
                var startRequestIDs: [UUID] = []
            }
            let box = TimeoutBox()
            let copied = LockIsolated<[String]>([])

            let localEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { _ in
                AgentWorkflowResponse(hostID: localHostID)
            }
            let remoteEndpoint = AgentWorkflowEndpoint(id: "remote-1", name: "Remote Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: remoteHostID)
                switch request.operation {
                case .definition,
                     .runDefinition:
                    response.definition = def
                case .catalog:
                    response.instances = .init(items: [remoteAgent], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _):
                    box.startRequestIDs.append(requestID)
                    if box.timeoutStarts {
                        throw AgentWorkflowError("Timed out waiting for Host confirmation.")
                    }
                    let run = AgentWorkflowRun(
                        id: UUID(),
                        definition: def,
                        instances: [remoteAgent],
                        createdAt: Date(),
                        authorizationExpiresAt: Date().addingTimeInterval(3_600)
                    )
                    response.run = .init(run, currentInstances: [remoteAgent])
                default:
                    break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            // 1. Uncommitted edit in remote Run again Sheet survives Host unpair and can be copied & explicitly discarded.
            let navDirty = AgentWorkflowNavigation()
            navDirty.applyNavigationImmediately(to: [.host("remote-1"), .run(route: "remote-1", hostID: remoteHostID, id: sourceRunID)])
            let dirtySheetWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
            dirtySheetWin.isReleasedWhenClosed = false
            let dirtyHost = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: remoteEndpoint,
                hostID: remoteHostID,
                definitionID: def.id,
                sourceRunID: sourceRunID,
                presentationStyle: .sheet,
                navigation: navDirty,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: remoteHostID, instances: [remoteAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            dirtySheetWin.contentView = dirtyHost
            dirtySheetWin.orderBack(nil)
            defer { dirtySheetWin.close() }

            try await waitUntil("Remote Run again sheet loaded for uncommitted edit test") {
                element("workflow-start-confirm", in: dirtySheetWin).map(isEnabled) == true && findTextView(dirtyHost) != nil
            }
            let dirtyTV = try #require(findTextView(dirtyHost))
            dirtyTV.string = "Edited remote rerun task"
            dirtyTV.didChangeText()
            try await waitUntil("Dirty Run again sheet registered preservable draft snapshot") {
                navDirty.activeSheetStartDrafts.values.contains {
                    $0.draft.route == "remote-1"
                        && $0.draft.hasUncommittedChanges
                        && !$0.draft.hasUnconfirmedStart
                        && $0.stored?.input.text == "Edited remote rerun task"
                }
            }

            let localTokenBefore = navDirty.internalSheetDismissToken(for: "local")
            let remoteTokenBefore = navDirty.internalSheetDismissToken(for: "remote-1")
            navDirty.reconcileRemovedHosts(availableRoutes: ["local"], fallbackRoute: "local")
            dirtySheetWin.contentView = nil
            #expect(navDirty.internalSheetDismissToken(for: "remote-1") == remoteTokenBefore + 1)
            #expect(navDirty.internalSheetDismissToken(for: "local") == localTokenBefore)
            #expect(navDirty.activeStartDraft?.route == "remote-1")
            #expect(navDirty.activeStartDraft?.hasUncommittedChanges == true)
            #expect(navDirty.activeStartDraft?.hasUnconfirmedStart == false)
            let promotedDirtyDraft = try #require(navDirty.activeStartDraft)
            #expect(navDirty.draft(for: promotedDirtyDraft)?.input.text == "Edited remote rerun task")

            let detailWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
            detailWin.isReleasedWhenClosed = false
            detailWin.contentView = withDependencies {
                var clipboard = ClipboardClient()
                clipboard.setString = { value in copied.withValue { $0.append(value) } }
                $0[ClipboardClient.self] = clipboard
            } operation: {
                NSHostingView(rootView: AgentWorkflowDetailPaneView(
                    endpoints: { [localEndpoint] },
                    openAgent: { _, _ in },
                    navigation: navDirty
                ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: remoteHostID, instances: [remoteAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            }
            detailWin.orderBack(nil)
            defer { detailWin.close() }

            try await waitUntil("Promoted Run again draft rendered Copy task & Discard & Close") {
                element("workflow-unavailable-host-copy-task", in: detailWin) != nil
                    && element("workflow-unavailable-host-discard", in: detailWin) != nil
            }
            _ = try press(#require(element("workflow-unavailable-host-copy-task", in: detailWin)))
            try await waitUntil("Copy task copied promoted Run again task") {
                copied.value == ["Edited remote rerun task"]
            }
            _ = try press(#require(element("workflow-unavailable-host-discard", in: detailWin)))
            try await waitUntil("Discard & Close cleared promoted Run again draft") {
                navDirty.activeStartDraft == nil
                    && navDirty.path == [.host("local")]
            }

            // 2. Unconfirmed start timeout in remote Run again Sheet survives unpair, displays notice,
            // and retains original requestID across re-pair under a new pairId.
            box.timeoutStarts = true
            let sharedStore = AgentWorkflowUnconfirmedStartStore()
            let navUnconfirmed = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            navUnconfirmed.applyNavigationImmediately(to: [.host("remote-1"), .run(route: "remote-1", hostID: remoteHostID, id: sourceRunID)])
            let timeoutWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
            timeoutWin.isReleasedWhenClosed = false
            let timeoutHost = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: remoteEndpoint,
                hostID: remoteHostID,
                definitionID: def.id,
                sourceRunID: sourceRunID,
                presentationStyle: .sheet,
                navigation: navUnconfirmed,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: remoteHostID, instances: [remoteAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            timeoutWin.contentView = timeoutHost
            timeoutWin.orderBack(nil)
            defer { timeoutWin.close() }

            try await waitUntil("Remote Run again sheet loaded for timeout unpair test") {
                element("workflow-start-confirm", in: timeoutWin).map(isEnabled) == true && findTextView(timeoutHost) != nil
            }
            let timeoutTV = try #require(findTextView(timeoutHost))
            timeoutTV.string = "Timed out remote rerun task"
            timeoutTV.didChangeText()
            try await waitUntil("Edited timeout text before starting") {
                navUnconfirmed.activeSheetStartDrafts.values.contains { $0.stored?.input.text == "Timed out remote rerun task" }
            }
            _ = try press(#require(element("workflow-start-confirm", in: timeoutWin)))
            try await waitUntil("Run again sheet start timed out and registered unconfirmed start") {
                !box.startRequestIDs.isEmpty
                    && navUnconfirmed.activeSheetStartDrafts.values.contains { $0.draft.hasUnconfirmedStart }
            }
            let originalReqID = try #require(box.startRequestIDs.first)

            navUnconfirmed.reconcileRemovedHosts(availableRoutes: ["local"], fallbackRoute: "local")
            timeoutWin.contentView = nil
            #expect(navUnconfirmed.activeStartDraft?.hasUnconfirmedStart == true)
            let promotedUnconfirmedDraft = try #require(navUnconfirmed.activeStartDraft)
            #expect(navUnconfirmed.draft(for: promotedUnconfirmedDraft)?.input.text == "Timed out remote rerun task")
            await navUnconfirmed.discardPreservedRemovedHostDraft(fallbackRoute: "local")
            #expect(navUnconfirmed.activeStartDraft == nil)
            #expect(navUnconfirmed.path == [.host("local")])
            let repairedKey = AgentWorkflowNavigation.StartDraftKey(route: "remote-2", hostID: remoteHostID, definitionID: def.id)
            #expect(sharedStore.draft(for: repairedKey)?.pendingStartRequestID == originalReqID)

            // 3. Preserved normal path: clean (unedited) remote Run again Sheet closes cleanly on unpair.
            let navClean = AgentWorkflowNavigation()
            navClean.applyNavigationImmediately(to: [.host("remote-1"), .run(route: "remote-1", hostID: remoteHostID, id: sourceRunID)])
            let cleanWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
            cleanWin.isReleasedWhenClosed = false
            cleanWin.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: remoteEndpoint,
                hostID: remoteHostID,
                definitionID: def.id,
                sourceRunID: sourceRunID,
                presentationStyle: .sheet,
                navigation: navClean,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: remoteHostID, instances: [remoteAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            cleanWin.orderBack(nil)
            defer { cleanWin.close() }

            try await waitUntil("Clean Run again sheet loaded") {
                element("workflow-start-confirm", in: cleanWin).map(isEnabled) == true
            }
            #expect(navClean.activeSheetStartDrafts.isEmpty)
            navClean.reconcileRemovedHosts(availableRoutes: ["local"], fallbackRoute: "local")
            cleanWin.contentView = nil
            #expect(navClean.activeStartDraft == nil)
            #expect(navClean.path == [.host("local")])
        }

        @Test("Round 4 #2-2b: Unmounting a clean same-configuration embedded Quick Start never deletes a promoted Run again Sheet draft, while own clean reset still clears")
        func round4SameConfigEmbeddedUnmountPreservesPromotedSheetDraft() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let localHostID = UUID()
            let remoteHostID = UUID()
            let devRole = UUID()
            let entryNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let remoteAgent = AgentWorkflowInstance(
                hostID: remoteHostID,
                pluginID: "codex",
                processID: 851,
                processRuntimeID: "rt-851",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%851",
                conversationID: UUID().uuidString,
                displayName: "remote-room · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            var defA = AgentWorkflowDefinition(
                name: "Shared Config A",
                hostID: remoteHostID,
                nodes: [entryNode],
                edges: [],
                entryNodeID: entryNode.id
            )
            defA.participants = [.init(agentInstanceID: devRole, name: "Developer")]
            defA.usesRoles = true
            defA.bind(remoteAgent.target, to: devRole)
            let sourceRunID = UUID()
            let keyA = AgentWorkflowNavigation.StartDraftKey(route: "remote-1", hostID: remoteHostID, definitionID: defA.id)

            let endpointsBox = SwitchableEndpoints()
            let copied = LockIsolated<[String]>([])

            let localEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { _ in
                AgentWorkflowResponse(hostID: localHostID)
            }
            let remoteEndpoint = AgentWorkflowEndpoint(id: "remote-1", name: "Remote Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: remoteHostID)
                switch request.operation {
                case .definition,
                     .runDefinition:
                    response.definition = defA
                case .catalog:
                    response.instances = .init(items: [remoteAgent], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                default:
                    break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            // 1. Mount BOTH clean embedded Quick Start (via AgentWorkflowDetailPaneView) AND dirty Run again Sheet
            // for the EXACT SAME config A on remote-1 sharing the same navigation.
            let nav = AgentWorkflowNavigation()
            nav.applyNavigationImmediately(to: [.host("remote-1"), .configuration(route: "remote-1", hostID: remoteHostID, id: defA.id)])

            let embeddedWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            embeddedWin.isReleasedWhenClosed = false
            let embeddedHost = withDependencies {
                var clipboard = ClipboardClient()
                clipboard.setString = { value in copied.withValue { $0.append(value) } }
                $0[ClipboardClient.self] = clipboard
            } operation: {
                NSHostingView(rootView: AgentWorkflowDetailPaneView(
                    endpoints: { endpointsBox.includeRemote ? [localEndpoint, remoteEndpoint] : [localEndpoint] },
                    openAgent: { _, _ in },
                    navigation: nav
                ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: remoteHostID, instances: [remoteAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            }
            embeddedWin.contentView = embeddedHost
            embeddedWin.orderBack(nil)
            defer { embeddedWin.close() }

            try await waitUntil("Clean embedded Quick Start for config A finished loading") {
                element("workflow-start-confirm", in: embeddedWin).map(isEnabled) == true
                    && nav.activeStartDraft?.key == keyA
                    && nav.activeStartDraft?.hasUncommittedChanges == false
            }

            // Open sidebar History Run again Sheet for the SAME config A while embedded Quick Start stays mounted.
            let sheetWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
            sheetWin.isReleasedWhenClosed = false
            let sheetHost = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: remoteEndpoint,
                hostID: remoteHostID,
                definitionID: defA.id,
                sourceRunID: sourceRunID,
                presentationStyle: .sheet,
                navigation: nav,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: remoteHostID, instances: [remoteAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            sheetWin.contentView = sheetHost
            sheetWin.orderBack(nil)
            defer { sheetWin.close() }

            try await waitUntil("Same-config Run again Sheet loaded alongside clean embedded Quick Start") {
                element("workflow-start-confirm", in: sheetWin).map(isEnabled) == true
                    && findTextView(sheetHost) != nil
            }
            let sheetTV = try #require(findTextView(sheetHost))
            sheetTV.string = "Sheet latest draft for config A"
            sheetTV.didChangeText()
            try await waitUntil("Run again Sheet registered blocking draft while embedded Quick Start stayed clean") {
                nav.hasInternalSheet
                    && nav.activeSheetStartDrafts.values.contains { $0.stored?.input.text == "Sheet latest draft for config A" }
            }

            // Unpair remote-1 while BOTH views are live: triggers reconcileRemovedHosts, flips hasInternalSheet -> false
            // on the clean embedded Quick Start, then swaps DetailPaneView -> UnavailableHostDraftView causing the clean
            // embedded Quick Start's REAL onDisappear -> persistEmbeddedDraftState() to run!
            endpointsBox.includeRemote = false
            nav.reconcileRemovedHosts(availableRoutes: ["local"], fallbackRoute: "local")
            sheetWin.contentView = nil

            try await waitUntil("Unavailable-Host view rendered with promoted Sheet Copy & Discard buttons after embedded unmount") {
                element("workflow-unavailable-host-copy-task", in: embeddedWin) != nil
                    && element("workflow-unavailable-host-discard", in: embeddedWin) != nil
            }
            let activeAfterUnmount = try #require(nav.activeStartDraft)
            #expect(activeAfterUnmount.hasUncommittedChanges == true)
            #expect(nav.draft(for: activeAfterUnmount)?.input.text == "Sheet latest draft for config A")

            _ = try press(#require(element("workflow-unavailable-host-copy-task", in: embeddedWin)))
            try await waitUntil("Copy task copied Sheet latest draft (not wiped by unmounting embedded Quick Start)") {
                copied.value == ["Sheet latest draft for config A"]
            }
            _ = try press(#require(element("workflow-unavailable-host-discard", in: embeddedWin)))
            try await waitUntil("Discard & Close cleaned up promoted Sheet draft") {
                nav.activeStartDraft == nil
                    && nav.localStartDraft(for: keyA) == nil
                    && nav.path == [.host("local")]
            }

            // 2. Preserved normal path: an embedded Quick Start owning its own draft STILL clears localStartDraft
            // when the user reverts its text back to clean.
            endpointsBox.includeRemote = true
            let navOwn = AgentWorkflowNavigation()
            navOwn.applyNavigationImmediately(to: [.host("remote-1"), .configuration(route: "remote-1", hostID: remoteHostID, id: defA.id)])
            let ownWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            ownWin.isReleasedWhenClosed = false
            let ownHost = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [localEndpoint, remoteEndpoint] },
                openAgent: { _, _ in },
                navigation: navOwn
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: remoteHostID, instances: [remoteAgent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            ownWin.contentView = ownHost
            ownWin.orderBack(nil)
            defer { ownWin.close() }

            try await waitUntil("Own embedded Quick Start loaded") {
                element("workflow-start-confirm", in: ownWin).map(isEnabled) == true
                    && findTextView(ownHost) != nil
            }
            let ownTV = try #require(findTextView(ownHost))
            ownTV.string = "Temporary local edit"
            ownTV.didChangeText()
            try await waitUntil("Own embedded draft saved") {
                navOwn.localStartDraft(for: keyA)?.input.text == "Temporary local edit"
            }
            ownTV.string = ""
            ownTV.didChangeText()
            try await waitUntil("Reverting own embedded draft back to clean cleared localStartDraft") {
                navOwn.localStartDraft(for: keyA) == nil
                    && navOwn.activeStartDraft?.hasUncommittedChanges == false
            }
        }

        @Test("Round 5 #2-2b: Embedded StartView across consecutive unmount/remount cycles persists subsequent edits, new uploaded images, and discard cleanup")
        func round5ConsecutiveEmbeddedRemountPreservesSubsequentEditsUploadsAndCleanup() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostID = UUID()
            let devRole = UUID()
            let entryNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 861,
                processRuntimeID: "rt-861",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%861",
                conversationID: UUID().uuidString,
                displayName: "room · codex",
                workingDirectory: "/Users/dev/ctrlx",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            var def = AgentWorkflowDefinition(
                name: "Remountable Workflow",
                hostID: hostID,
                nodes: [entryNode],
                edges: [],
                entryNodeID: entryNode.id
            )
            def.participants = [.init(agentInstanceID: devRole, name: "Developer")]
            def.usesRoles = true
            def.bind(agent.target, to: devRole)
            let key = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: def.id)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))

            @MainActor
            final class UploadBox {
                var uploadedIDs: [UUID] = []
                var discardedIDs: [UUID] = []
            }
            let box = UploadBox()

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = def
                case .catalog:
                    response.instances = .init(items: [agent], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    box.uploadedIDs.append(id)
                    let item = AgentWorkflowAttachment(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)
                    response.uploadedOffset = bytes.count
                    response.attachments = [item]
                case let .discardAttachments(ids):
                    box.discardedIDs.append(contentsOf: ids)
                default:
                    break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            func mountEmbedded(navigation: AgentWorkflowNavigation) -> (NSWindow, NSView) {
                let win = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
                win.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                    endpoints: { [endpoint] },
                    openAgent: { _, _ in },
                    navigation: navigation
                ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
                win.contentView = host
                win.orderBack(nil)
                return (win, host)
            }

            let nav = AgentWorkflowNavigation()
            nav.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: def.id)])

            // Cycle 1: Edit Task A, then unmount (simulating iOS Tab switch or macOS view rebuild).
            let (win1, host1) = mountEmbedded(navigation: nav)
            defer { win1.close() }
            try await waitUntil("Cycle 1 embedded StartView loaded") {
                element("workflow-start-confirm", in: win1).map(isEnabled) == true && findTextView(host1) != nil
            }
            let tv1 = try #require(findTextView(host1))
            tv1.string = "Task A"
            tv1.didChangeText()
            try await waitUntil("Cycle 1 saved Task A") {
                nav.localStartDraft(for: key)?.input.text == "Task A"
                    && nav.activeStartDraft?.hasUncommittedChanges == true
            }
            win1.contentView = nil

            // Cycle 2: Remount fresh StartView (new sheetRegistrationID), edit to Task B AND upload a new image.
            let (win2, host2) = mountEmbedded(navigation: nav)
            defer { win2.close() }
            try await waitUntil("Cycle 2 remounted and restored Task A") {
                element("workflow-start-confirm", in: win2).map(isEnabled) == true
                    && findTextView(host2)?.string == "Task A"
            }
            let tv2 = try #require(findTextView(host2))
            tv2.string = "Task B after remount"
            tv2.didChangeText()
            tv2.receive?([.image(.init(data: png, format: .png))])
            try await waitUntil("Cycle 2 persisted Task B and newly uploaded image after remount") {
                !box.uploadedIDs.isEmpty
                    && nav.localStartDraft(for: key)?.input.text == "Task B after remount"
                    && nav.localStartDraft(for: key)?.importedIDs.contains(box.uploadedIDs[0]) == true
            }
            let uploadedImageID = try #require(box.uploadedIDs.first)
            win2.contentView = nil

            // Cycle 3: Second remount restores Task B + image; confirming Discard & Switch cleans up the new image!
            let (win3, host3) = mountEmbedded(navigation: nav)
            defer { win3.close() }
            try await waitUntil("Cycle 3 remounted and restored Task B with uploaded image") {
                element("workflow-start-confirm", in: win3).map(isEnabled) == true
                    && findTextView(host3)?.string == "Task B after remount"
            }
            let otherDest = AgentWorkflowNavigation.Destination.run(route: "local", hostID: hostID, id: UUID())
            nav.requestNavigation(to: [.host("local"), otherDest], source: .userSelection)
            #expect(nav.pendingUserNavigation != nil)
            await nav.confirmPendingUserNavigation()
            #expect(box.discardedIDs == [uploadedImageID])
            #expect(nav.localStartDraft(for: key) == nil)
            #expect(nav.activeStartDraft == nil)
            #expect(nav.path == [.host("local"), otherDest])
        }

        @Test("Agent toolbar open auto-jumps to active run once, stays on list after Back, re-opens on second open, and stays on list for terminal runs", arguments: ["running", "paused", "completed"])
        func agentListAutoOpenActiveRunAndBackNavigation(status: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let inst = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 41,
                processRuntimeID: "rt-41",
                workspacePane: pane,
                paneID: "%41",
                conversationID: "conv-41",
                displayName: "ctrlx · dev",
                workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: inst.id)
            let def = AgentWorkflowDefinition(name: "Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id).resolvingAgents(in: [inst])
            var run = AgentWorkflowRun(definition: def, instances: [inst], createdAt: Date(), authorizationExpiresAt: .distantFuture)
            run.status = AgentWorkflowRunStatus(rawValue: status) ?? .running

            let clock = TestClock()
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .terminal,
                     .run:
                    response.run = .init(run, currentInstances: [inst])
                case .definitions:
                    response.definitions = .init(items: [.init(def, includingAgents: true)], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [.init(run, includingAgents: true)], nextOffset: nil)
                case .runDefinition:
                    response.definition = def
                case .invocations:
                    response.invocations = .init(items: [], nextOffset: nil)
                default:
                    break
                }
                return response
            }

            let nav = AgentWorkflowNavigation()
            nav.open(for: pane, route: "local", autoOpenActiveRun: true)
            let win = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                close: { },
                navigation: nav,
                usesSplitView: false
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [inst])).environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            win.orderBack(nil)
            defer { win.close() }

            if status == "completed" {
                try await waitUntil("Terminal run stays on Agent list and consumes auto-open token") {
                    nav.pendingAutoOpenActiveRun == nil
                        && element("workflow-agent-recent-\(run.id)", in: win) != nil
                        && element("workflow-agent-start-\(def.id)", in: win) != nil
                }
                #expect(nav.path == [.host("local"), .agent(route: "local", pane: pane)])
                return
            }

            let expectedRunDest = AgentWorkflowNavigation.Destination.run(route: "local", hostID: hostID, id: run.id)
            try await waitUntil("Active run auto-jumps directly into run detail") {
                nav.path == [.host("local"), .agent(route: "local", pane: pane), expectedRunDest]
                    && nav.pendingAutoOpenActiveRun == nil
            }

            // Simulate user clicking Back to return to Agent list.
            nav.path = [.host("local"), .agent(route: "local", pane: pane)]
            try await waitUntil("Agent list is visible after Back") {
                element("workflow-agent-start-\(def.id)", in: win) != nil
            }
            // Advance polling clock and verify Back does NOT loop back into the run.
            await clock.advance(by: .seconds(6))
            try await Task.sleep(for: .milliseconds(80))
            #expect(nav.path == [.host("local"), .agent(route: "local", pane: pane)])

            // Re-opening via toolbar button mints a fresh token and auto-opens the active run again.
            nav.open(for: pane, route: "local", autoOpenActiveRun: true)
            try await waitUntil("Second toolbar open auto-jumps to active run again") {
                nav.path == [.host("local"), .agent(route: "local", pane: pane), expectedRunDest]
                    && nav.pendingAutoOpenActiveRun == nil
            }
        }

        @Test("Delayed .terminal(pane) response never hijacks the page after user searches, opens Start, or navigates manually", arguments: ["search", "start", "all-workflows"])
        func agentListSlowRunQueryDoesNotHijackAfterUserInteraction(action: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let roomID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: roomID, windowID: UUID(), paneID: UUID())
            let inst = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 51,
                processRuntimeID: "rt-51",
                workspacePane: pane,
                paneID: "%51",
                conversationID: "conv-51",
                displayName: "ctrlx · dev",
                workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let defs: [AgentWorkflowDefinition] = (0..<5).map { idx in
                let roleID = UUID()
                let node = AgentWorkflowNode(name: "Run \(idx)", agentInstanceID: roleID)
                var def = AgentWorkflowDefinition(name: idx == 0 ? "Feature Flow" : "Workflow \(idx)", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
                def.participants = [.init(agentInstanceID: roleID, name: "Developer")]
                def.usesRoles = true
                def.tags = idx == 0 ? ["release"] : nil
                return def
            }
            var activeRun = AgentWorkflowRun(definition: defs[0], instances: [inst], createdAt: Date(), authorizationExpiresAt: .distantFuture)
            activeRun.status = .running

            final class Gate: @unchecked Sendable {
                var continuation: CheckedContinuation<Void, Never>?
                var requested = false
            }
            let gate = Gate()
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .terminal:
                    await MainActor.run { gate.requested = true }
                    await withCheckedContinuation { cont in
                        Task { @MainActor in gate.continuation = cont }
                    }
                    response.run = .init(activeRun, currentInstances: [inst])
                case .definitions:
                    response.definitions = .init(items: defs.map { .init($0, includingAgents: true) }, nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [.init(activeRun, includingAgents: true)], nextOffset: nil)
                case let .definition(id):
                    response.definition = defs.first { $0.id == id }
                case .catalog:
                    response.instances = .init(items: [inst], nextOffset: nil)
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                default:
                    break
                }
                return response
            }

            let nav = AgentWorkflowNavigation()
            nav.open(for: pane, route: "local", autoOpenActiveRun: true)
            var openedAll = false
            let win = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(
                    endpoint: endpoint,
                    pane: pane,
                    navigation: nav,
                    openAgent: { _ in },
                    createAgent: nil,
                    openAllWorkflows: { openedAll = true }
                )
            }.environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [inst])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win.orderBack(nil)
            defer {
                gate.continuation?.resume()
                win.close()
            }

            // Wait for catalog to load while .terminal(pane) is still suspended in flight.
            try await waitUntil("Catalog rendered while slow .terminal(pane) is pending") {
                gate.requested
                    && gate.continuation != nil
                    && element("workflow-agent-start-\(defs[0].id)", in: win) != nil
                    && element("workflow-agent-search", in: win) != nil
            }

            switch action {
            case "search":
                let searchField = try #require(AgentWorkflowUITestHelpers.textField("workflow-agent-search", in: win))
                searchField.stringValue = "release"
                searchField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: searchField))
                try await waitUntil("Search filtered to matching tag and cancelled auto-open") {
                    nav.pendingAutoOpenActiveRun == nil
                        && element("workflow-agent-start-\(defs[0].id)", in: win) != nil
                        && element("workflow-agent-start-\(defs[1].id)", in: win) == nil
                }
                gate.continuation?.resume()
                gate.continuation = nil
                try await waitUntil("Delayed run still updates Current run card without hijacking navigation") {
                    element("workflow-agent-run-\(activeRun.id)", in: win) != nil
                }
                #expect(nav.path == [.host("local"), .agent(route: "local", pane: pane)])
            case "start":
                _ = try press(#require(element("workflow-agent-start-\(defs[0].id)", in: win)))
                try await waitUntil("Start sheet presented and auto-open cancelled") {
                    nav.pendingAutoOpenActiveRun == nil
                        && win.sheets.contains { element("workflow-start-confirm", in: $0) != nil }
                }
                gate.continuation?.resume()
                gate.continuation = nil
                try await Task.sleep(for: .milliseconds(80))
                #expect(nav.path == [.host("local"), .agent(route: "local", pane: pane)])
                #expect(win.sheets.contains { element("workflow-start-confirm", in: $0) != nil })
            default:
                _ = try press(#require(element("workflow-agent-open-all", in: win)))
                #expect(openedAll)
                #expect(nav.pendingAutoOpenActiveRun == nil)
                gate.continuation?.resume()
                gate.continuation = nil
                try await Task.sleep(for: .milliseconds(80))
                #expect(nav.path == [.host("local"), .agent(route: "local", pane: pane)])
            }
        }

        @Test("Run query and catalog load fail independently without blocking the other section", arguments: ["run-fails", "catalog-fails", "runs-fails"])
        func agentListIndependentFailureIsolation(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let inst = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 61,
                processRuntimeID: "rt-61",
                workspacePane: pane,
                paneID: "%61",
                conversationID: "conv-61",
                displayName: "ctrlx · dev",
                workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let roleID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var def = AgentWorkflowDefinition(name: "Quick Bugfix", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            def.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            def.usesRoles = true
            var activeRun = AgentWorkflowRun(definition: def, instances: [inst], createdAt: Date(), authorizationExpiresAt: .distantFuture)
            activeRun.status = .running

            let startedBindings = LockIsolated<[UUID: AgentWorkflowTarget]?>(nil)
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .terminal:
                    if mode == "run-fails" {
                        throw AgentWorkflowError("Terminal run lookup failed")
                    }
                    response.run = mode == "runs-fails" ? nil : .init(activeRun, currentInstances: [inst])
                case .definitions:
                    if mode == "catalog-fails" {
                        throw AgentWorkflowError("Workflow catalog unavailable")
                    }
                    response.definitions = .init(items: [.init(def, includingAgents: true)], nextOffset: nil)
                case .runs:
                    if mode == "catalog-fails" || mode == "runs-fails" {
                        throw AgentWorkflowError("Run history timed out")
                    }
                    response.runs = .init(items: [], nextOffset: nil)
                case .definition:
                    response.definition = def
                case .catalog:
                    response.instances = .init(items: [inst], nextOffset: nil)
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(_, _, reqID, expiresAt, _, roleBindings, _, _, _, _, _, _, _):
                    startedBindings.setValue(roleBindings)
                    let created = AgentWorkflowRun(id: reqID, definition: def, instances: [inst], createdAt: Date(), authorizationExpiresAt: expiresAt)
                    response.run = .init(created, currentInstances: [inst])
                default:
                    break
                }
                return response
            }

            let nav = AgentWorkflowNavigation()
            nav.open(for: pane, route: "local", autoOpenActiveRun: mode == "catalog-fails")
            let win = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(endpoint: endpoint, pane: pane, navigation: nav, openAgent: { _ in }, createAgent: nil)
            }.environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [inst])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win.orderBack(nil)
            defer { win.close() }

            if mode == "run-fails" || mode == "runs-fails" {
                try await waitUntil("Workflow list renders despite run/runs failure") {
                    element("workflow-agent-start-\(def.id)", in: win).map(isEnabled) == true
                        && (mode == "runs-fails" || element("workflow-agent-run-error", in: win) != nil)
                }
                // Tapping workflow opens Start prebound to current Agent and starts cleanly!
                _ = try press(#require(element("workflow-agent-start-\(def.id)", in: win)))
                try await waitUntil("Prebound Start sheet ready despite run/runs failure") {
                    win.sheets.contains { sheet in
                        element("workflow-start-confirm", in: sheet).map(isEnabled) == true
                            && (mode != "runs-fails" || element("workflow-start-occupancy-unknown", in: sheet) != nil)
                    }
                }
                let startBtn = try #require(win.sheets.compactMap { element("workflow-start-confirm", in: $0) }.first)
                _ = press(startBtn)
                try await waitUntil("Workflow started with current Agent bound to entry role") {
                    startedBindings.value?[roleID] == inst.target && win.sheets.isEmpty
                }
            } else {
                // Catalog fails, but .terminal(pane) succeeds and STILL auto-opens active run!
                try await waitUntil("Catalog failure still allows active run auto-open and shows current run") {
                    nav.path == [.host("local"), .agent(route: "local", pane: pane), .run(route: "local", hostID: hostID, id: activeRun.id)]
                        && element("workflow-agent-catalog-error", in: win) != nil
                        && element("workflow-agent-run-\(activeRun.id)", in: win) != nil
                }
            }
        }

        @Test("Agent Start prebinding matches same-Room peer, keeps untouched sheet clean, supports Reset, handles collision, and preserves existing shared unconfirmed start")
        func agentStartPrebindingDraftProtectionCollisionAndUnconfirmedPrecedence() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let oldRoom = UUID(), curRoom = UUID()
            let oldDev = AgentWorkflowInstance(
                hostID: hostID, pluginID: "antigravity", processID: 71, processRuntimeID: "rt-71",
                workspacePane: .init(serverID: "s1", sessionID: oldRoom, windowID: UUID(), paneID: UUID()),
                paneID: "%71", conversationID: "c-71", displayName: "old · dev", workingDirectory: "/work/old",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let oldRev = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 72, processRuntimeID: "rt-72",
                workspacePane: .init(serverID: "s1", sessionID: oldRoom, windowID: UUID(), paneID: UUID()),
                paneID: "%72", conversationID: "c-72", displayName: "old · rev", workingDirectory: "/work/old",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let curDev = AgentWorkflowInstance(
                hostID: hostID, pluginID: "antigravity", processID: 73, processRuntimeID: "rt-73",
                workspacePane: .init(serverID: "s1", sessionID: curRoom, windowID: UUID(), paneID: UUID()),
                paneID: "%73", conversationID: "c-73", displayName: "ctrlx · dev", workingDirectory: "/work/ctrlx",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let curRev = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 74, processRuntimeID: "rt-74",
                workspacePane: .init(serverID: "s1", sessionID: curRoom, windowID: UUID(), paneID: UUID()),
                paneID: "%74", conversationID: "c-74", displayName: "ctrlx · rev", workingDirectory: "/work/ctrlx",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )

            let devRole = UUID(), revRole = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var multiDef = AgentWorkflowDefinition(
                name: "Shared Feature",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id
            )
            multiDef.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
            ]
            multiDef.usesRoles = true
            multiDef.bind(oldDev.target, to: devRole)
            multiDef.bind(oldRev.target, to: revRole)
            let originalSavedDef = multiDef

            var collisionDef = multiDef
            let collisionID = UUID()
            collisionDef = AgentWorkflowDefinition(
                id: collisionID,
                revision: 1,
                name: "Collision Workflow",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id
            )
            collisionDef.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
            ]
            collisionDef.usesRoles = true
            collisionDef.bind(oldDev.target, to: devRole)
            collisionDef.bind(curDev.target, to: revRole)

            let includeCurRev = LockIsolated(true)
            let lastSubmittedBindings = LockIsolated<[UUID: AgentWorkflowTarget]?>(nil)
            let lastSubmittedRequestID = LockIsolated<UUID?>(nil)
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .terminal:
                    response.run = nil
                case .definitions:
                    response.definitions = .init(items: [.init(multiDef, includingAgents: true), .init(collisionDef, includingAgents: true)], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case let .definition(id):
                    response.definition = id == collisionDef.id ? collisionDef : multiDef
                case .catalog:
                    response.instances = .init(items: includeCurRev.value ? [oldDev, oldRev, curDev, curRev] : [oldDev, curDev], nextOffset: nil)
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(id, _, reqID, expiresAt, _, roleBindings, _, _, _, _, _, _, _):
                    lastSubmittedBindings.setValue(roleBindings)
                    lastSubmittedRequestID.setValue(reqID)
                    let chosen = id == collisionDef.id ? collisionDef : multiDef
                    let started = AgentWorkflowRun(id: reqID, definition: chosen, instances: [curDev], createdAt: Date(), authorizationExpiresAt: expiresAt)
                    response.run = .init(started, currentInstances: [curDev])
                default:
                    break
                }
                return response
            }

            func findTextView(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
            }

            // 1. Prebinding binds curDev -> Developer and auto-matches curRev -> Reviewer in same Room;
            //    untouched prebound sheet does NOT falsely mark dirty draft; editing marks dirty; Start submits prebound bindings.
            let sharedStore = AgentWorkflowUnconfirmedStartStore()
            let nav1 = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            nav1.open(for: curDev.workspacePane, route: "local")
            let win1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
            win1.isReleasedWhenClosed = false
            let prebindRoomStore = AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [oldDev, oldRev, curDev, curRev])
            win1.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(endpoint: endpoint, pane: curDev.workspacePane, navigation: nav1, openAgent: { _ in }, createAgent: nil)
            }.environment(prebindRoomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win1.orderBack(nil)
            defer { win1.close() }

            try await waitUntil("Unrelated multi-role workflow appears in Agent list") {
                element("workflow-agent-start-\(multiDef.id)", in: win1) != nil
            }
            _ = try press(#require(element("workflow-agent-start-\(multiDef.id)", in: win1)))
            try await waitUntil("Prebound Start sheet loaded with Reset enabled and matched peer") {
                win1.sheets.contains { sheet in
                    element("workflow-start-confirm", in: sheet).map(isEnabled) == true
                        && element("workflow-start-reset-roles", in: sheet).map(isEnabled) == true
                        && element("workflow-start-room-fill-notice", in: sheet) != nil
                }
            }
            // Untouched prebound sheet must not spuriously block external navigation as a dirty draft.
            #expect(!nav1.hasBlockingInternalSheet)
            #expect(nav1.activeSheetStartDrafts.isEmpty)

            // Typing a task marks the sheet dirty and protects it.
            let sheet1 = try #require(win1.sheets.first { element("workflow-start-confirm", in: $0) != nil })
            let tv1 = try #require(sheet1.contentView.flatMap { findTextView($0) })
            tv1.string = "Ship quick start"
            tv1.didChangeText()
            try await waitUntil("Typing task marks prebound sheet dirty") {
                nav1.hasBlockingInternalSheet
                    && nav1.activeSheetStartDrafts.values.contains { $0.stored?.input.text == "Ship quick start" }
            }

            // Start submits overridden bindings (curDev + curRev) without mutating saved configuration.
            _ = try press(#require(element("workflow-start-confirm", in: sheet1)))
            try await waitUntil("Start submitted with prebound curDev and matched curRev") {
                lastSubmittedBindings.value?[devRole] == curDev.target
                    && lastSubmittedBindings.value?[revRole] == curRev.target
                    && win1.sheets.isEmpty
            }
            #expect(multiDef == originalSavedDef)

            // 2. Collision case (curDev was saved as Reviewer, no idle peer in curRoom):
            //    Start is blocked until Reset restores saved defaults (or user assigns Reviewer).
            includeCurRev.setValue(false)
            let nav2 = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            nav2.open(for: curDev.workspacePane, route: "local")
            let win2 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
            win2.isReleasedWhenClosed = false
            win2.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(endpoint: endpoint, pane: curDev.workspacePane, navigation: nav2, openAgent: { _ in }, createAgent: nil)
            }.environment(prebindRoomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win2.orderBack(nil)
            defer { win2.close() }

            try await waitUntil("Collision workflow appears") {
                element("workflow-agent-start-\(collisionDef.id)", in: win2) != nil
            }
            _ = try press(#require(element("workflow-agent-start-\(collisionDef.id)", in: win2)))
            try await waitUntil("Collision clears Reviewer and disables Start while offering Reset") {
                win2.sheets.contains { sheet in
                    element("workflow-start-confirm", in: sheet).map { !isEnabled($0) } == true
                        && element("workflow-start-reset-roles", in: sheet).map(isEnabled) == true
                        && element("workflow-start-room-fill-notice", in: sheet) != nil
                }
            }
            let sheet2 = try #require(win2.sheets.first { element("workflow-start-confirm", in: $0) != nil })
            // Clicking Reset restores saved defaults (`oldDev` at `/work/old` + `curDev` at `/work/ctrlx`):
            // Reset clears the modified/unfilled state while D2's directory guard keeps cross-directory Start blocked!
            _ = try press(#require(element("workflow-start-reset-roles", in: sheet2)))
            try await waitUntil("Reset restores saved defaults and shows D2 directory mismatch warning") {
                element("workflow-start-reset-roles", in: sheet2) == nil
                    && element("workflow-directory-warning", in: sheet2) != nil
                    && element("workflow-start-confirm", in: sheet2).map { !isEnabled($0) } == true
            }

            // 3. Shared unconfirmed start takes strict precedence over prebinding (preserves original requestID & task).
            let existingRequestID = UUID()
            let existingKey = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: multiDef.id)
            let pendingOp = ManageAgentWorkflows.Operation.start(
                definitionID: multiDef.id,
                expectedRevision: multiDef.revision,
                requestID: existingRequestID,
                authorizationExpiresAt: Date().addingTimeInterval(3_600),
                initialInput: .init(text: "Pending unconfirmed task"),
                roleBindings: [devRole: oldDev.target, revRole: oldRev.target],
                roleLaunchSpecs: nil,
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            let existingDraft = AgentWorkflowNavigation.StoredStartDraft(
                input: .init(text: "Pending unconfirmed task"),
                taskInputModified: true,
                attachments: [:],
                importedIDs: [],
                roleTargets: [devRole: oldDev.target, revRole: oldRev.target],
                roleLaunchSpecs: nil,
                modifiedRoleIDs: [devRole, revRole],
                unfilledRoleIDs: [],
                selectedRoomID: nil,
                roomFillNotice: nil,
                roomFillUnavailableEngineNotice: nil,
                expiresAt: Date().addingTimeInterval(3_600),
                expiresAtModified: false,
                pendingStart: pendingOp
            )
            #expect(sharedStore.claimStart(existingDraft, for: existingKey) == .claimed)

            includeCurRev.setValue(true)
            let nav3 = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            nav3.open(for: curDev.workspacePane, route: "local")
            let win3 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
            win3.isReleasedWhenClosed = false
            win3.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(endpoint: endpoint, pane: curDev.workspacePane, navigation: nav3, openAgent: { _ in }, createAgent: nil)
            }.environment(prebindRoomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win3.orderBack(nil)
            defer { win3.close() }

            try await waitUntil("Workflow appears for unconfirmed-start precedence check") {
                element("workflow-agent-start-\(multiDef.id)", in: win3) != nil
            }
            _ = try press(#require(element("workflow-agent-start-\(multiDef.id)", in: win3)))
            try await waitUntil("Shared unconfirmed start is restored instead of overwritten by prebinding") {
                win3.sheets.contains { sheet in
                    element("workflow-start-unconfirmed", in: sheet) != nil
                        && sheet.contentView.flatMap { findTextView($0)?.string } == "Pending unconfirmed task"
                }
            }
            let sheet3 = try #require(win3.sheets.first { element("workflow-start-unconfirmed", in: $0) != nil })
            _ = try press(#require(element("workflow-start-confirm", in: sheet3)))
            try await waitUntil("Retry reuses original requestID and original roleBindings") {
                lastSubmittedRequestID.value == existingRequestID
                    && lastSubmittedBindings.value?[devRole] == oldDev.target
                    && lastSubmittedBindings.value?[revRole] == oldRev.target
                    && win3.sheets.isEmpty
            }
        }

        @Test("Round 1 #1/#3/#4: Inactive-role prebind conflict blocks Start until explicit opt-in, fresh occupancy avoids occupied peer P for Q, and legacy cleared role stays Needs Agent across double swap")
        func round1PrebindConflictBlockFreshOccupancyAndLegacyClearedRole() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let oldRoom = UUID(), curRoom = UUID()
            let agentA = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 81, processRuntimeID: "rt-81",
                workspacePane: .init(serverID: "s1", sessionID: oldRoom, windowID: UUID(), paneID: UUID()),
                paneID: "%81", conversationID: "c-81", displayName: "old · dev", workingDirectory: "/work/old",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let oldRev = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 82, processRuntimeID: "rt-82",
                workspacePane: .init(serverID: "s1", sessionID: oldRoom, windowID: UUID(), paneID: UUID()),
                paneID: "%82", conversationID: "c-82", displayName: "old · saved", workingDirectory: "/work/old",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            var oldRevSameDir = oldRev
            oldRevSameDir.workingDirectory = "/work/cur"
            let agentB = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 83, processRuntimeID: "rt-83",
                workspacePane: .init(serverID: "s1", sessionID: curRoom, windowID: UUID(), paneID: UUID()),
                paneID: "%83", conversationID: "c-83", displayName: "cur · dev", workingDirectory: "/work/cur",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let peerP = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 84, processRuntimeID: "rt-84",
                workspacePane: .init(serverID: "s1", sessionID: curRoom, windowID: UUID(), paneID: UUID()),
                paneID: "%84", conversationID: "c-84", displayName: "cur · peer-p", workingDirectory: "/work/cur",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let peerQ = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 85, processRuntimeID: "rt-85",
                workspacePane: .init(serverID: "s1", sessionID: curRoom, windowID: UUID(), paneID: UUID()),
                paneID: "%85", conversationID: "c-85", displayName: "cur · peer-q", workingDirectory: "/work/cur",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )

            // 1. Finding #1: Inactive role holds agentB while active entry role holds agentA.
            let devRole = UUID(), unusedRole = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            var inactiveConflictDef = AgentWorkflowDefinition(
                name: "Inactive Conflict",
                hostID: hostID,
                nodes: [devNode],
                edges: [],
                entryNodeID: devNode.id
            )
            inactiveConflictDef.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: unusedRole, name: "Unused"),
            ]
            inactiveConflictDef.usesRoles = true
            inactiveConflictDef.bind(agentA.target, to: devRole)
            inactiveConflictDef.bind(agentB.target, to: unusedRole)

            // 2. Finding #3: Two-role workflow where list snapshot had peerP idle, then fresh `.runs` occupies peerP.
            let rDev = UUID(), rRev = UUID()
            let rDevNode = AgentWorkflowNode(name: "Implement", agentInstanceID: rDev)
            let rRevNode = AgentWorkflowNode(name: "Review", agentInstanceID: rRev)
            var occupancyDef = AgentWorkflowDefinition(
                name: "Fresh Occupancy",
                hostID: hostID,
                nodes: [rDevNode, rRevNode],
                edges: [.init(source: rDevNode.id, target: rRevNode.id)],
                entryNodeID: rDevNode.id
            )
            occupancyDef.participants = [
                .init(agentInstanceID: rDev, name: "Developer"),
                .init(agentInstanceID: rRev, name: "Reviewer"),
            ]
            occupancyDef.usesRoles = true
            occupancyDef.bind(agentA.target, to: rDev)
            occupancyDef.bind(oldRev.target, to: rRev)
            var runOccupyingP = AgentWorkflowRun(definition: occupancyDef, instances: [peerP], createdAt: Date(), authorizationExpiresAt: .distantFuture)
            runOccupyingP.status = .running

            // 3. Finding #4: Legacy `usesRoles != true` two-role workflow (`Developer = agentA, Reviewer = agentB`).
            let legDevNode = AgentWorkflowNode(name: "Developer", agentInstanceID: agentA.id)
            let legRevNode = AgentWorkflowNode(name: "Reviewer", agentInstanceID: agentB.id)
            let legacyCollisionDef = AgentWorkflowDefinition(
                name: "Legacy Collision",
                hostID: hostID,
                nodes: [legDevNode, legRevNode],
                edges: [.init(source: legDevNode.id, target: legRevNode.id)],
                entryNodeID: legDevNode.id
            )

            let failFreshRuns = LockIsolated(false)
            let includePeers = LockIsolated(true)
            let submittedStarts = LockIsolated<[[UUID: AgentWorkflowTarget]]>([])
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case let .definition(id):
                    if id == inactiveConflictDef.id {
                        response.definition = inactiveConflictDef
                    } else if id == occupancyDef.id {
                        response.definition = occupancyDef
                    } else {
                        response.definition = legacyCollisionDef
                    }
                case .catalog:
                    let activeOldRev = failFreshRuns.value ? oldRevSameDir : oldRev
                    response.instances = .init(
                        items: includePeers.value ? [agentA, activeOldRev, agentB, peerP, peerQ] : [agentA, agentB],
                        nextOffset: nil
                    )
                case .runs:
                    if failFreshRuns.value {
                        throw AgentWorkflowError("Occupancy unavailable")
                    }
                    response.runs = .init(items: [.init(runOccupyingP, includingAgents: true)], nextOffset: nil)
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(id, _, reqID, expiresAt, _, roleBindings, _, _, _, _, _, _, _):
                    submittedStarts.withValue { $0.append(roleBindings ?? [:]) }
                    let chosen = id == inactiveConflictDef.id ? inactiveConflictDef : (id == occupancyDef.id ? occupancyDef : legacyCollisionDef)
                    let started = AgentWorkflowRun(id: reqID, definition: chosen, instances: [agentA], createdAt: Date(), authorizationExpiresAt: expiresAt)
                    response.run = .init(started, currentInstances: [agentA])
                default:
                    break
                }
                return response
            }

            // Verify #1: Start is disabled on inactive-role prebind conflict; explicit "Use saved roles" unlocks it.
            let nav1 = AgentWorkflowNavigation()
            let win1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            win1.isReleasedWhenClosed = false
            win1.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: inactiveConflictDef.id,
                initialActiveRuns: [],
                preboundAgent: agentB.target,
                navigation: nav1,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, oldRev, agentB, peerP, peerQ])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win1.orderBack(nil)
            defer { win1.close() }

            try await waitUntil("#1: Inactive-role prebind conflict disables Start and shows explicit opt-in") {
                element("workflow-start-confirm", in: win1).map { !isEnabled($0) } == true
                    && element("workflow-start-use-saved-roles", in: win1).map(isEnabled) == true
            }
            #expect(submittedStarts.value.isEmpty)
            _ = try press(#require(element("workflow-start-use-saved-roles", in: win1)))
            try await waitUntil("#1: Explicit Use saved roles unlocks Start") {
                element("workflow-start-confirm", in: win1).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: win1)))
            try await waitUntil("#1: Unlocked Start submits saved role A") {
                submittedStarts.value.count == 1 && submittedStarts.value[0][devRole] == agentA.target
            }

            // Verify #3a: Stale initialActiveRuns=[] saw peerP idle, but fresh `.runs` occupies peerP -> picks peerQ!
            let nav3a = AgentWorkflowNavigation()
            let win3a = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            win3a.isReleasedWhenClosed = false
            win3a.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: occupancyDef.id,
                initialActiveRuns: [],
                preboundAgent: agentB.target,
                navigation: nav3a,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, oldRev, agentB, peerP, peerQ])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win3a.orderBack(nil)
            defer { win3a.close() }

            try await waitUntil("#3a: Prebound Start loaded with fresh occupancy") {
                element("workflow-start-confirm", in: win3a).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: win3a)))
            try await waitUntil("#3a: Submitted peerQ instead of newly-occupied peerP") {
                submittedStarts.value.count == 2
                    && submittedStarts.value[1][rDev] == agentB.target
                    && submittedStarts.value[1][rRev] == peerQ.target
            }

            // Verify #3b: Fresh `.runs` fails -> occupancy degrades to `.unknown` -> pauses peer auto-match, keeps oldRev!
            failFreshRuns.setValue(true)
            let nav3b = AgentWorkflowNavigation()
            let win3b = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            win3b.isReleasedWhenClosed = false
            win3b.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: occupancyDef.id,
                initialActiveRuns: [],
                preboundAgent: agentB.target,
                navigation: nav3b,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, oldRev, agentB, peerP, peerQ])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win3b.orderBack(nil)
            defer { win3b.close() }

            try await waitUntil("#3b: Failed fresh runs pauses peer matching with unknown occupancy") {
                element("workflow-start-confirm", in: win3b).map(isEnabled) == true
                    && element("workflow-start-occupancy-unknown", in: win3b) != nil
            }
            _ = try press(#require(element("workflow-start-confirm", in: win3b)))
            try await waitUntil("#3b: Keeps non-colliding saved oldRev instead of stale peerP") {
                submittedStarts.value.count == 3
                    && submittedStarts.value[2][rDev] == agentB.target
                    && submittedStarts.value[2][rRev] == oldRev.target
            }

            // Verify #4 UI: Legacy `usesRoles != true` collision clears Reviewer to `Needs Agent`, stays disabled across double Swap, unlocks on Reset.
            failFreshRuns.setValue(false)
            includePeers.setValue(false)
            let nav4 = AgentWorkflowNavigation()
            let win4 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            win4.isReleasedWhenClosed = false
            win4.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: legacyCollisionDef.id,
                initialActiveRuns: [],
                preboundAgent: agentB.target,
                navigation: nav4,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, oldRev, agentB, peerP, peerQ])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win4.orderBack(nil)
            defer { win4.close() }

            try await waitUntil("#4: Legacy cleared Reviewer shows Needs Agent and blocks Start") {
                element("workflow-start-confirm", in: win4).map { !isEnabled($0) } == true
                    && element("workflow-role-needs-agent-\(agentB.id)", in: win4) != nil
                    && element("workflow-start-swap-roles", in: win4).map(isEnabled) == true
            }
            // Double Swap must NOT unlock Start or revive legacy instance B!
            _ = try press(#require(element("workflow-start-swap-roles", in: win4)))
            try await waitUntil("#4: First swap moves Needs Agent to Developer") {
                element("workflow-role-needs-agent-\(agentA.id)", in: win4) != nil
                    && element("workflow-start-confirm", in: win4).map { !isEnabled($0) } == true
            }
            _ = try press(#require(element("workflow-start-swap-roles", in: win4)))
            try await waitUntil("#4: Second swap keeps Needs Agent on Reviewer and Start disabled") {
                element("workflow-role-needs-agent-\(agentB.id)", in: win4) != nil
                    && element("workflow-start-confirm", in: win4).map { !isEnabled($0) } == true
            }
            // Reset restores original saved bindings (clearing Needs Agent) while D2 keeps cross-directory Start blocked.
            _ = try press(#require(element("workflow-start-reset-roles", in: win4)))
            try await waitUntil("#4: Reset restores saved legacy bindings and shows D2 directory warning") {
                element("workflow-role-needs-agent-\(agentB.id)", in: win4) == nil
                    && element("workflow-directory-warning", in: win4) != nil
                    && element("workflow-start-confirm", in: win4).map { !isEnabled($0) } == true
            }
        }

        @Test("Round 1 #5/#6: Normal legacy Quick Start stays clean after instance resolution, and dismissing iOS Agent sheet cancels delayed auto-open without re-presenting")
        func round1LegacyQuickStartNotDirtyAndDismissingSheetNeverRePresents() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let inst = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 91, processRuntimeID: "rt-91",
                workspacePane: pane, paneID: "%91", conversationID: "c-91",
                displayName: "ctrlx · dev", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            // Legacy definition with `usesRoles == nil` and `agentTargets == nil`.
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: inst.id)
            let legacyDef = AgentWorkflowDefinition(
                name: "Legacy Quick Start",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id
            )
            #expect(legacyDef.usesRoles != true && legacyDef.agentTargets == nil)
            var activeRun = AgentWorkflowRun(definition: legacyDef.resolvingAgents(in: [inst]), instances: [inst], createdAt: Date(), authorizationExpiresAt: .distantFuture)
            activeRun.status = .running

            final class TerminalGate: @unchecked Sendable {
                var continuation: CheckedContinuation<Void, Never>?
                var requested = false
            }
            let gate = TerminalGate()
            let endpoint = AgentWorkflowEndpoint(id: "host-1", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .terminal:
                    await MainActor.run { gate.requested = true }
                    await withCheckedContinuation { cont in
                        Task { @MainActor in gate.continuation = cont }
                    }
                    response.run = .init(activeRun, currentInstances: [inst])
                case .definitions:
                    response.definitions = .init(items: [.init(legacyDef, includingAgents: true)], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .definition:
                    response.definition = legacyDef
                case .catalog:
                    response.instances = .init(items: [inst], nextOffset: nil)
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                default:
                    break
                }
                return response
            }

            // 1. Finding #5: Normal embedded Quick Start with legacy `usesRoles != true` & `agentTargets == nil`
            //    must remain clean (NOT dirty) after `refreshInstances()` resolves `agentTargets`.
            let nav5 = AgentWorkflowNavigation()
            nav5.applyNavigationImmediately(to: [.host("host-1"), .configuration(route: "host-1", hostID: hostID, id: legacyDef.id)])
            let win5 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            win5.isReleasedWhenClosed = false
            win5.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: nav5
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [inst])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win5.orderBack(nil)
            defer { win5.close() }

            try await waitUntil("#5: Legacy embedded Quick Start loaded and resolved instances") {
                element("workflow-start-confirm", in: win5).map(isEnabled) == true
                    && element("workflow-role-status-\(inst.id)", in: win5) != nil
            }
            #expect(nav5.activeStartDraft?.hasUncommittedChanges != true)
            #expect(!nav5.hasBlockingWork)
            // Switching away must happen immediately without triggering a discard confirmation dialog.
            let nextDest = AgentWorkflowNavigation.Destination.run(route: "host-1", hostID: hostID, id: activeRun.id)
            nav5.requestNavigation(to: [.host("host-1"), nextDest], source: .userSelection)
            #expect(nav5.pendingUserNavigation == nil)
            #expect(nav5.path == [.host("host-1"), nextDest])

            // 2. Finding #6: iOS single-Agent sheet dismissed (`isPresented = false`) while `.terminal(pane)` is
            //    still in flight must NEVER re-set `isPresented = true` or push `.run(...)` when response arrives.
            let sheetNav = AgentWorkflowNavigation(handoffsExternalNotificationsToParent: true)
            IOSWorkflowTabRouting.openAgentSheet(sheetNavigation: sheetNav, pane: pane, route: "host-1")
            #expect(sheetNav.isPresented)
            #expect(sheetNav.pendingAutoOpenActiveRun != nil)

            let win6 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            win6.isReleasedWhenClosed = false
            win6.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(endpoint: endpoint, pane: pane, navigation: sheetNav, openAgent: { _ in }, createAgent: nil)
            }.environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [inst])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win6.orderBack(nil)
            defer {
                gate.continuation?.resume()
                win6.close()
            }

            try await waitUntil("#6: Slow .terminal(pane) query is in flight") {
                gate.requested && gate.continuation != nil
            }

            // Simulate notification / Dashboard / deep-link dismissal BEFORE onDisappear fires.
            let interrupt = IOSWorkflowTabRouting.routeNonWorkflowInterruption(tag: "dashboard", agentSheetNavigation: sheetNav)
            #expect(interrupt == .dismissCleanAgentSheet)
            sheetNav.isPresented = false
            #expect(sheetNav.pendingAutoOpenActiveRun == nil)

            // Release delayed active-run response while the view is still mounted (before onDisappear).
            gate.continuation?.resume()
            gate.continuation = nil
            try await Task.sleep(for: .milliseconds(100))

            #expect(!sheetNav.isPresented)
            #expect(sheetNav.pendingAutoOpenActiveRun == nil)
            #expect(sheetNav.path == [.host("host-1"), .agent(route: "host-1", pane: pane)])
        }

        @Test("Round 2 #1 & #4: Re-selecting/inactive-role edits and All Rooms keep prebind conflict blocked and visible, and legacy partial fill preserves untouched role across Edit->Close, remount, and late catalog retry")
        func round2PrebindConflictReselectAllRoomsAndLegacyPartialFillReload() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let room1 = UUID(), room2 = UUID(), room3 = UUID()
            func inst(_ pid: Int32, room: UUID, name: String, dir: String) -> AgentWorkflowInstance {
                .init(
                    hostID: hostID,
                    pluginID: "codex",
                    processID: pid,
                    processRuntimeID: "rt-r2-\(pid)",
                    workspacePane: .init(serverID: "s1", sessionID: room, windowID: UUID(), paneID: UUID()),
                    paneID: "%\(pid)",
                    conversationID: "conv-r2-\(pid)",
                    displayName: name,
                    workingDirectory: dir,
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: .ready
                )
            }
            let agentA = inst(101, room: room1, name: "room-1 · dev", dir: "/work/r1")
            let agentB = inst(102, room: room2, name: "room-2 · rev", dir: "/work/r1")
            let agentC = inst(103, room: room3, name: "room-3 · spare", dir: "/work/r1")
            var agentBPartB = agentB
            agentBPartB.workingDirectory = "/work/r2"
            var agentCPartB = agentC
            agentCPartB.workingDirectory = "/work/r3"

            // Part A (#1 P1 & P2): Active role bound to A, unused/inactive role bound to B, spare C available.
            let devRole = UUID(), unusedRole = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            var conflictDef = AgentWorkflowDefinition(
                name: "Inactive Conflict R2",
                hostID: hostID,
                nodes: [devNode],
                edges: [],
                entryNodeID: devNode.id
            )
            conflictDef.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: unusedRole, name: "Unused"),
            ]
            conflictDef.usesRoles = true
            conflictDef.bind(agentA.target, to: devRole)
            conflictDef.bind(agentB.target, to: unusedRole)

            // Part B (#4 P2): Raw legacy 2-role workflow (`usesRoles == nil`, `agentTargets == nil`) across Room 1 & Room 2.
            let legDevNode = AgentWorkflowNode(name: "Developer", agentInstanceID: agentA.id)
            let legRevNode = AgentWorkflowNode(name: "Reviewer", agentInstanceID: agentB.id)
            let rawLegacyDef = AgentWorkflowDefinition(
                name: "Raw Legacy Partial Fill",
                hostID: hostID,
                nodes: [legDevNode, legRevNode],
                edges: [.init(source: legDevNode.id, target: legRevNode.id)],
                entryNodeID: legDevNode.id
            )
            #expect(rawLegacyDef.usesRoles != true && rawLegacyDef.agentTargets == nil)

            let failCatalogOnce = LockIsolated(false)
            let partBDistinctDirs = LockIsolated(false)
            let definitionReads = LockIsolated(0)
            let submittedStarts = LockIsolated<[[UUID: AgentWorkflowTarget]]>([])
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case let .definition(id):
                    definitionReads.withValue { $0 += 1 }
                    response.definition = id == conflictDef.id ? conflictDef : rawLegacyDef
                case .definitions:
                    response.definitions = .init(items: [.init(rawLegacyDef, includingAgents: true)], nextOffset: nil)
                case .catalog:
                    let shouldFail = failCatalogOnce.withValue { value -> Bool in
                        if value {
                            value = false
                            return true
                        }
                        return false
                    }
                    if shouldFail {
                        throw AgentWorkflowError("Temporary catalog failure")
                    }
                    let items = partBDistinctDirs.value ? [agentA, agentBPartB, agentCPartB] : [agentA, agentB, agentC]
                    response.instances = .init(items: items, nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(id, _, reqID, expiresAt, _, roleBindings, _, _, _, _, _, _, _):
                    submittedStarts.withValue { $0.append(roleBindings ?? [:]) }
                    let chosen = id == conflictDef.id ? conflictDef : rawLegacyDef
                    let started = AgentWorkflowRun(id: reqID, definition: chosen, instances: [agentB], createdAt: Date(), authorizationExpiresAt: expiresAt)
                    response.run = .init(started, currentInstances: [agentB])
                default:
                    break
                }
                return response
            }

            @MainActor
            final class MenuItemPicker: NSObject {
                let targetTitlePrefix: String
                var selected = false
                init(prefix: String) {
                    self.targetTitlePrefix = prefix
                }

                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    if let index = menu.items.firstIndex(where: { $0.title.hasPrefix(targetTitlePrefix) }) {
                        selected = true
                        menu.performActionForItem(at: index)
                    }
                    menu.cancelTracking()
                }
            }

            func chooseRoomMenuItem(prefix: String, in window: NSWindow) async throws {
                let picker = MenuItemPicker(prefix: prefix)
                NotificationCenter.default.addObserver(
                    picker,
                    selector: #selector(MenuItemPicker.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(picker) }
                let button = try #require(element("workflow-start-room-picker", in: window))
                _ = press(button)
                try await waitUntil("Selected room menu item '\(prefix)'") { picker.selected }
            }

            // --- Part A: #1 [P1] & #1 [P2] ---
            let navA = AgentWorkflowNavigation()
            let winA = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            winA.isReleasedWhenClosed = false
            winA.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: conflictDef.id,
                initialActiveRuns: [],
                preboundAgent: agentB.target,
                navigation: navA,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winA.orderBack(nil)
            defer { winA.close() }

            try await waitUntil("#1: Prebind conflict disables Start and shows independent conflict banner + Use saved roles") {
                element("workflow-start-confirm", in: winA).map { !isEnabled($0) } == true
                    && element("workflow-start-prebind-conflict-notice", in: winA) != nil
                    && element("workflow-start-use-saved-roles", in: winA).map(isEnabled) == true
                    && element("workflow-start-room-picker", in: winA).map(isEnabled) == true
            }

            // A1: Re-selecting agentB on unusedRole is a no-op and MUST NOT bypass prebind conflict block.
            _ = try press(#require(element("workflow-role-agent-\(unusedRole)", in: winA)))
            try await waitUntil("Picker opened for unusedRole with agentB selectable") {
                winA.sheets.contains { element("workflow-choose-agent-\(agentB.id)", in: $0) != nil }
            }
            let unusedSheet1 = try #require(winA.sheets.first { element("workflow-choose-agent-\(agentB.id)", in: $0) != nil })
            _ = try press(#require(element("workflow-choose-agent-\(agentB.id)", in: unusedSheet1)))
            try await waitUntil("Picker dismissed after re-selecting B on unusedRole") { winA.sheets.isEmpty }
            try await Task.sleep(for: .milliseconds(50))
            #expect(try !isEnabled(#require(element("workflow-start-confirm", in: winA))))
            #expect(element("workflow-start-prebind-conflict-notice", in: winA) != nil)
            #expect(try isEnabled(#require(element("workflow-start-use-saved-roles", in: winA))))

            // A2: Re-selecting agentA on active devRole is also a no-op and MUST NOT bypass prebind conflict block.
            _ = try press(#require(element("workflow-role-agent-\(devRole)", in: winA)))
            try await waitUntil("Picker opened for devRole with agentA selectable") {
                winA.sheets.contains { element("workflow-choose-agent-\(agentA.id)", in: $0) != nil }
            }
            let devSheet1 = try #require(winA.sheets.first { element("workflow-choose-agent-\(agentA.id)", in: $0) != nil })
            _ = try press(#require(element("workflow-choose-agent-\(agentA.id)", in: devSheet1)))
            try await waitUntil("Picker dismissed after re-selecting A on devRole") { winA.sheets.isEmpty }
            try await Task.sleep(for: .milliseconds(50))
            #expect(try !isEnabled(#require(element("workflow-start-confirm", in: winA))))
            #expect(element("workflow-start-prebind-conflict-notice", in: winA) != nil)

            // A3 (#1 P2): Selecting "All Folders (custom)" clears roomFillNotice but MUST keep conflict banner & Use saved roles visible.
            try await chooseRoomMenuItem(prefix: "All Folders (custom)", in: winA)
            try await Task.sleep(for: .milliseconds(50))
            #expect(element("workflow-start-prebind-conflict-notice", in: winA) != nil)
            #expect(try isEnabled(#require(element("workflow-start-use-saved-roles", in: winA))))
            #expect(try !isEnabled(#require(element("workflow-start-confirm", in: winA))))

            // A4: Changing unusedRole to agentC (while active devRole stays A) keeps Start blocked, even after clicking Reset.
            _ = try press(#require(element("workflow-role-agent-\(unusedRole)", in: winA)))
            try await waitUntil("Picker opened for unusedRole with agentC") {
                winA.sheets.contains { element("workflow-choose-agent-\(agentC.id)", in: $0) != nil }
            }
            let unusedSheet2 = try #require(winA.sheets.first { element("workflow-choose-agent-\(agentC.id)", in: $0) != nil })
            _ = try press(#require(element("workflow-choose-agent-\(agentC.id)", in: unusedSheet2)))
            try await waitUntil("unusedRole changed to C and Reset visible") {
                winA.sheets.isEmpty && element("workflow-start-reset-roles", in: winA) != nil
            }
            #expect(try !isEnabled(#require(element("workflow-start-confirm", in: winA))))
            _ = try press(#require(element("workflow-start-reset-roles", in: winA)))
            try await waitUntil("Reset hid after restoring saved roles while keeping conflict blocked") {
                element("workflow-start-reset-roles", in: winA) == nil
            }
            #expect(try !isEnabled(#require(element("workflow-start-confirm", in: winA))))
            #expect(element("workflow-start-prebind-conflict-notice", in: winA) != nil)

            // A5: Resolving the conflict by freeing B on unusedRole and assigning B to active devRole unlocks Start & runs on B.
            _ = try press(#require(element("workflow-role-agent-\(unusedRole)", in: winA)))
            try await waitUntil("Picker opened for unusedRole to free B") {
                winA.sheets.contains { element("workflow-choose-agent-\(agentC.id)", in: $0) != nil }
            }
            let unusedSheet3 = try #require(winA.sheets.first { element("workflow-choose-agent-\(agentC.id)", in: $0) != nil })
            _ = try press(#require(element("workflow-choose-agent-\(agentC.id)", in: unusedSheet3)))
            try await waitUntil("Picker dismissed after freeing B") { winA.sheets.isEmpty }

            _ = try press(#require(element("workflow-role-agent-\(devRole)", in: winA)))
            try await waitUntil("Picker opened for devRole with freed agentB") {
                winA.sheets.contains { element("workflow-choose-agent-\(agentB.id)", in: $0) != nil }
            }
            let devSheet2 = try #require(winA.sheets.first { element("workflow-choose-agent-\(agentB.id)", in: $0) != nil })
            _ = try press(#require(element("workflow-choose-agent-\(agentB.id)", in: devSheet2)))
            try await waitUntil("Assigning freed agentB to active devRole clears conflict and enables Start") {
                winA.sheets.isEmpty
                    && element("workflow-start-prebind-conflict-notice", in: winA) == nil
                    && element("workflow-start-confirm", in: winA).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: winA)))
            try await waitUntil("Start submitted with newly bound agentB on devRole") {
                submittedStarts.value.count == 1 && submittedStarts.value[0][devRole] == agentB.target
            }
            winA.close()

            // --- Part B: #4 [P2] Legacy partial fill across Edit -> Close, remount, and late catalog Retry ---
            partBDistinctDirs.setValue(true)
            let navB = AgentWorkflowNavigation()
            navB.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: rawLegacyDef.id)])
            let winB1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            winB1.isReleasedWhenClosed = false
            winB1.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navB
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB1.orderBack(nil)
            defer { winB1.close() }

            try await waitUntil("#4: Embedded legacy Quick Start loaded with Room picker and both roles bound") {
                element("workflow-start-room-picker", in: winB1).map(isEnabled) == true
                    && element("workflow-role-status-\(agentA.id)", in: winB1) != nil
                    && element("workflow-role-status-\(agentB.id)", in: winB1) != nil
                    && element("workflow-edit-configuration", in: winB1) != nil
            }

            // Partial Directory Quick-Fill with /work/r1: keeps A, clears B.
            try await chooseRoomMenuItem(prefix: "/work/r1", in: winB1)
            try await waitUntil("#4: room-1 partial fill keeps A bound and marks only B as Needs Agent") {
                element("workflow-role-status-\(agentA.id)", in: winB1) != nil
                    && element("workflow-role-needs-agent-\(agentA.id)", in: winB1) == nil
                    && element("workflow-role-needs-agent-\(agentB.id)", in: winB1) != nil
                    && element("workflow-start-confirm", in: winB1).map { !isEnabled($0) } == true
            }

            // B1: Edit -> Close reloads raw legacy definition via reloadToken; A must remain bound and only B Needs Agent.
            let readsBeforeEdit = definitionReads.value
            _ = try press(#require(element("workflow-edit-configuration", in: winB1)))
            try await waitUntil("Editor opened for legacy definition") {
                winB1.sheets.contains { element("Cancel", in: $0, attributeName: "accessibilityLabel") != nil }
            }
            let editSheet = try #require(winB1.sheets.first { element("Cancel", in: $0, attributeName: "accessibilityLabel") != nil })
            _ = try press(#require(element("Cancel", in: editSheet, attributeName: "accessibilityLabel")))
            try await waitUntil("#4 B1: Reloaded after Edit -> Close keeping A bound and only B Needs Agent") {
                winB1.sheets.isEmpty
                    && definitionReads.value >= readsBeforeEdit + 2
                    && element("workflow-role-status-\(agentA.id)", in: winB1) != nil
                    && element("workflow-role-needs-agent-\(agentA.id)", in: winB1) == nil
                    && element("workflow-role-needs-agent-\(agentB.id)", in: winB1) != nil
            }
            winB1.close()

            // B2: Full view remount (`hasLoadedInstances == false` initially) preserves A and keeps only B Needs Agent.
            let winB2 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            winB2.isReleasedWhenClosed = false
            winB2.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navB
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB2.orderBack(nil)
            defer { winB2.close() }

            try await waitUntil("#4 B2: Remounted legacy Quick Start keeps A bound and only B Needs Agent") {
                element("workflow-role-status-\(agentA.id)", in: winB2) != nil
                    && element("workflow-role-needs-agent-\(agentA.id)", in: winB2) == nil
                    && element("workflow-role-needs-agent-\(agentB.id)", in: winB2) != nil
                    && element("workflow-start-confirm", in: winB2).map { !isEnabled($0) } == true
            }
            winB2.close()

            // B3: Remount when initial .catalog fails once, then Refresh in picker succeeds -> A is backfilled while only B stays Needs Agent.
            failCatalogOnce.setValue(true)
            let winB3 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            winB3.isReleasedWhenClosed = false
            winB3.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navB
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB3.orderBack(nil)
            defer { winB3.close() }

            try await waitUntil("#4 B3: Remounted view rendered after transient catalog error") {
                element("workflow-role-needs-agent-\(agentB.id)", in: winB3) != nil
                    && element("workflow-role-agent-\(agentB.id)", in: winB3) != nil
            }
            _ = try press(#require(element("workflow-role-agent-\(agentB.id)", in: winB3)))
            try await waitUntil("Agent picker popover/sheet opened with Refresh button") {
                element("workflow-agent-picker-refresh", in: winB3) != nil
                    || NSApp.windows.contains { element("workflow-agent-picker-refresh", in: $0) != nil }
            }
            let refreshBtn = try #require(
                element("workflow-agent-picker-refresh", in: winB3)
                    ?? NSApp.windows.compactMap { element("workflow-agent-picker-refresh", in: $0) }.first
            )
            _ = press(refreshBtn)
            try await waitUntil("#4 B3: Refresh backfilled untouched legacy role A while keeping only B Needs Agent") {
                element("workflow-role-status-\(agentA.id)", in: winB3) != nil
                    && element("workflow-role-needs-agent-\(agentA.id)", in: winB3) == nil
                    && element("workflow-role-needs-agent-\(agentB.id)", in: winB3) != nil
                    && element("workflow-start-confirm", in: winB3).map { !isEnabled($0) } == true
            }
        }

        @Test("Round 3 #1 & #4: Same-Room quick-fill and non-entry active role edit keep prebind conflict blocked, and complete legacy draft refresh never self-collides while still catching real conflicts")
        func round3PrebindRoomFillNonEntryRoleAndLegacyCompleteDraftRefresh() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let room1 = UUID(), room2 = UUID(), room3 = UUID()
            func inst(_ pid: Int32, room: UUID, name: String, dir: String) -> AgentWorkflowInstance {
                .init(
                    hostID: hostID,
                    pluginID: "codex",
                    processID: pid,
                    processRuntimeID: "rt-r3-\(pid)",
                    workspacePane: .init(serverID: "s1", sessionID: room, windowID: UUID(), paneID: UUID()),
                    paneID: "%\(pid)",
                    conversationID: "conv-r3-\(pid)",
                    displayName: name,
                    workingDirectory: dir,
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: .ready
                )
            }
            // A and B share room-1; all four share /work/r1 so Directory Quick-Fill on /work/r1 keeps A while Picker allows C/D.
            let agentA = inst(201, room: room1, name: "room-1 · dev", dir: "/work/r1")
            let agentB = inst(202, room: room1, name: "room-1 · unused", dir: "/work/r1")
            let agentC = inst(203, room: room2, name: "room-2 · rev", dir: "/work/r1")
            let agentD = inst(204, room: room3, name: "room-3 · spare", dir: "/work/r1")

            // 1. Single active role (devRole = A) + unusedRole = B in same room-1.
            let singleDevRole = UUID(), singleUnusedRole = UUID()
            let singleDevNode = AgentWorkflowNode(name: "Implement", agentInstanceID: singleDevRole)
            var sameRoomConflictDef = AgentWorkflowDefinition(
                name: "Same Room Conflict R3",
                hostID: hostID,
                nodes: [singleDevNode],
                edges: [],
                entryNodeID: singleDevNode.id
            )
            sameRoomConflictDef.participants = [
                .init(agentInstanceID: singleDevRole, name: "Developer"),
                .init(agentInstanceID: singleUnusedRole, name: "Unused"),
            ]
            sameRoomConflictDef.usesRoles = true
            sameRoomConflictDef.bind(agentA.target, to: singleDevRole)
            sameRoomConflictDef.bind(agentB.target, to: singleUnusedRole)

            // 2. Two active roles (entryRole = A -> peerRole = C) + unusedRole = B.
            let twoEntryRole = UUID(), twoPeerRole = UUID(), twoUnusedRole = UUID()
            let twoEntryNode = AgentWorkflowNode(name: "Implement", agentInstanceID: twoEntryRole)
            let twoPeerNode = AgentWorkflowNode(name: "Review", agentInstanceID: twoPeerRole)
            var twoRoleConflictDef = AgentWorkflowDefinition(
                name: "Two Active Roles Conflict R3",
                hostID: hostID,
                nodes: [twoEntryNode, twoPeerNode],
                edges: [.init(source: twoEntryNode.id, target: twoPeerNode.id)],
                entryNodeID: twoEntryNode.id
            )
            twoRoleConflictDef.participants = [
                .init(agentInstanceID: twoEntryRole, name: "Developer"),
                .init(agentInstanceID: twoPeerRole, name: "Reviewer"),
                .init(agentInstanceID: twoUnusedRole, name: "Unused"),
            ]
            twoRoleConflictDef.usesRoles = true
            twoRoleConflictDef.bind(agentA.target, to: twoEntryRole)
            twoRoleConflictDef.bind(agentC.target, to: twoPeerRole)
            twoRoleConflictDef.bind(agentB.target, to: twoUnusedRole)

            // 3. Raw legacy 2-role workflow (`usesRoles == nil`, `agentTargets == nil`) with A and C.
            let legDevNode = AgentWorkflowNode(name: "Developer", agentInstanceID: agentA.id)
            let legRevNode = AgentWorkflowNode(name: "Reviewer", agentInstanceID: agentC.id)
            let rawLegacyDef = AgentWorkflowDefinition(
                name: "Raw Legacy Complete Draft",
                hostID: hostID,
                nodes: [legDevNode, legRevNode],
                edges: [.init(source: legDevNode.id, target: legRevNode.id)],
                entryNodeID: legDevNode.id
            )
            #expect(rawLegacyDef.usesRoles != true && rawLegacyDef.agentTargets == nil)

            let failCatalogOnce = LockIsolated(false)
            let submittedStarts = LockIsolated<[(UUID, [UUID: AgentWorkflowTarget])]>([])
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case let .definition(id):
                    if id == sameRoomConflictDef.id {
                        response.definition = sameRoomConflictDef
                    } else if id == twoRoleConflictDef.id {
                        response.definition = twoRoleConflictDef
                    } else {
                        response.definition = rawLegacyDef
                    }
                case .definitions:
                    response.definitions = .init(items: [.init(rawLegacyDef, includingAgents: true)], nextOffset: nil)
                case .catalog:
                    let shouldFail = failCatalogOnce.withValue { value -> Bool in
                        if value {
                            value = false
                            return true
                        }
                        return false
                    }
                    if shouldFail {
                        throw AgentWorkflowError("Temporary catalog failure")
                    }
                    response.instances = .init(items: [agentA, agentB, agentC, agentD], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(id, _, reqID, expiresAt, _, roleBindings, _, _, _, _, _, _, _):
                    submittedStarts.withValue { $0.append((id, roleBindings ?? [:])) }
                    let chosen: AgentWorkflowDefinition = if id == sameRoomConflictDef.id {
                        sameRoomConflictDef
                    } else if id == twoRoleConflictDef.id {
                        twoRoleConflictDef
                    } else {
                        rawLegacyDef
                    }
                    let started = AgentWorkflowRun(id: reqID, definition: chosen, instances: [agentA], createdAt: Date(), authorizationExpiresAt: expiresAt)
                    response.run = .init(started, currentInstances: [agentA])
                default:
                    break
                }
                return response
            }

            @MainActor
            final class RoomMenuPicker: NSObject {
                let targetPrefix: String
                var selected = false
                init(prefix: String) {
                    self.targetPrefix = prefix
                }

                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    if let index = menu.items.firstIndex(where: { $0.title.hasPrefix(targetPrefix) }) {
                        selected = true
                        menu.performActionForItem(at: index)
                    }
                    menu.cancelTracking()
                }
            }

            func chooseRoomMenuItem(prefix: String, in window: NSWindow) async throws {
                let picker = RoomMenuPicker(prefix: prefix)
                NotificationCenter.default.addObserver(
                    picker,
                    selector: #selector(RoomMenuPicker.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(picker) }
                let button = try #require(element("workflow-start-room-picker", in: window))
                _ = press(button)
                try await waitUntil("Selected room menu item '\(prefix)'") { picker.selected }
            }

            // --- Part A1 (#1 P1): Room Quick-Fill re-selecting identical entry binding A MUST keep conflict blocked ---
            let navA1 = AgentWorkflowNavigation()
            let winA1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            winA1.isReleasedWhenClosed = false
            winA1.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: sameRoomConflictDef.id,
                initialActiveRuns: [],
                preboundAgent: agentB.target,
                navigation: navA1,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC, agentD])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winA1.orderBack(nil)
            defer { winA1.close() }

            try await waitUntil("#1 A1: Prebind conflict active with room-1 selectable") {
                element("workflow-start-confirm", in: winA1).map { !isEnabled($0) } == true
                    && element("workflow-start-prebind-conflict-notice", in: winA1) != nil
                    && element("workflow-start-room-picker", in: winA1).map(isEnabled) == true
            }
            try await chooseRoomMenuItem(prefix: "/work/r1", in: winA1)
            try await waitUntil("#1 A1: Room Quick-Fill notice rendered while entry role stayed A") {
                element("workflow-start-room-fill-notice", in: winA1) != nil
            }
            #expect(element("workflow-start-prebind-conflict-notice", in: winA1) != nil)
            #expect(try isEnabled(#require(element("workflow-start-use-saved-roles", in: winA1))))
            #expect(try !isEnabled(#require(element("workflow-start-confirm", in: winA1))))

            // Explicit "Use saved roles" still unlocks cleanly.
            _ = try press(#require(element("workflow-start-use-saved-roles", in: winA1)))
            try await waitUntil("#1 A1: Explicit Use saved roles unlocks Start") {
                element("workflow-start-confirm", in: winA1).map(isEnabled) == true
            }
            winA1.close()

            // --- Part A2 (#1 P1): Editing non-entry active role C -> D keeps conflict blocked; editing entry role A -> D unlocks ---
            let navA2 = AgentWorkflowNavigation()
            let winA2 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            winA2.isReleasedWhenClosed = false
            winA2.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: twoRoleConflictDef.id,
                initialActiveRuns: [],
                preboundAgent: agentB.target,
                navigation: navA2,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC, agentD])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winA2.orderBack(nil)
            defer { winA2.close() }

            try await waitUntil("#1 A2: Two-role prebind conflict active") {
                element("workflow-start-confirm", in: winA2).map { !isEnabled($0) } == true
                    && element("workflow-start-prebind-conflict-notice", in: winA2) != nil
                    && element("workflow-role-agent-\(twoPeerRole)", in: winA2).map(isEnabled) == true
            }
            // Change non-entry active role (Reviewer C -> D): entry role is still A, so Start MUST remain disabled.
            _ = try press(#require(element("workflow-role-agent-\(twoPeerRole)", in: winA2)))
            try await waitUntil("Picker opened for non-entry peerRole with agentD") {
                winA2.sheets.contains { element("workflow-choose-agent-\(agentD.id)", in: $0) != nil }
            }
            let peerSheet = try #require(winA2.sheets.first { element("workflow-choose-agent-\(agentD.id)", in: $0) != nil })
            _ = try press(#require(element("workflow-choose-agent-\(agentD.id)", in: peerSheet)))
            try await waitUntil("Picker dismissed after editing non-entry active role") { winA2.sheets.isEmpty }
            try await Task.sleep(for: .milliseconds(50))
            #expect(element("workflow-start-prebind-conflict-notice", in: winA2) != nil)
            #expect(try !isEnabled(#require(element("workflow-start-confirm", in: winA2))))

            // Now change the entry role (Developer A -> C): entry role actually changed, so conflict unlocks and Start submits C!
            _ = try press(#require(element("workflow-role-agent-\(twoEntryRole)", in: winA2)))
            try await waitUntil("Picker opened for entry role with freed agentC") {
                winA2.sheets.contains { element("workflow-choose-agent-\(agentC.id)", in: $0) != nil }
            }
            let entrySheet = try #require(winA2.sheets.first { element("workflow-choose-agent-\(agentC.id)", in: $0) != nil })
            _ = try press(#require(element("workflow-choose-agent-\(agentC.id)", in: entrySheet)))
            try await waitUntil("#1 A2: Changing entry role clears conflict and enables Start") {
                winA2.sheets.isEmpty
                    && element("workflow-start-prebind-conflict-notice", in: winA2) == nil
                    && element("workflow-start-confirm", in: winA2).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: winA2)))
            try await waitUntil("#1 A2: Start submitted with changed entry role C and peer role D") {
                submittedStarts.value.count == 1
                    && submittedStarts.value[0].0 == twoRoleConflictDef.id
                    && submittedStarts.value[0].1[twoEntryRole] == agentC.target
                    && submittedStarts.value[0].1[twoPeerRole] == agentD.target
            }
            winA2.close()

            // --- Part B1 (#4 P2): Complete legacy draft (keep A, change C -> D, usesRoles == nil) remount + late catalog Refresh ---
            let navB1 = AgentWorkflowNavigation()
            navB1.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: rawLegacyDef.id)])
            let winB1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            winB1.isReleasedWhenClosed = false
            winB1.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navB1
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC, agentD])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB1.orderBack(nil)
            defer { winB1.close() }

            try await waitUntil("#4 B1: Embedded legacy Quick Start loaded with both roles bound") {
                element("workflow-role-status-\(agentA.id)", in: winB1) != nil
                    && element("workflow-role-status-\(agentC.id)", in: winB1) != nil
                    && element("workflow-role-agent-\(agentC.id)", in: winB1).map(isEnabled) == true
            }
            // Edit Reviewer (agentC.id) -> agentD while leaving Developer (agentA.id) untouched; all roles remain filled (`usesRoles == nil`).
            _ = try press(#require(element("workflow-role-agent-\(agentC.id)", in: winB1)))
            try await waitUntil("Visible picker popover/sheet opened with agentD") {
                NSApp.windows.filter(\.isVisible).contains { element("workflow-choose-agent-\(agentD.id)", in: $0) != nil }
            }
            let pickD = try #require(
                NSApp.windows.filter(\.isVisible).compactMap { element("workflow-choose-agent-\(agentD.id)", in: $0) }.first
            )
            _ = press(pickD)
            let draftKey = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: rawLegacyDef.id)
            try await waitUntil("#4 B1: Draft saved with modified Reviewer=D and untouched Developer=A") {
                navB1.localStartDraft(for: draftKey)?.modifiedRoleIDs == [agentC.id]
                    && navB1.localStartDraft(for: draftKey)?.unfilledRoleIDs.isEmpty == true
                    && navB1.localStartDraft(for: draftKey)?.roleTargets?[agentC.id] == agentD.target
            }
            winB1.close()

            // Remount with initial .catalog failing once, then Refresh in picker.
            failCatalogOnce.setValue(true)
            let winB2 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            winB2.isReleasedWhenClosed = false
            winB2.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navB1
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC, agentD])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB2.orderBack(nil)
            defer { winB2.close() }

            try await waitUntil("#4 B1: Remounted after transient catalog failure") {
                element("workflow-role-agent-\(agentC.id)", in: winB2) != nil
            }
            _ = try press(#require(element("workflow-role-agent-\(agentC.id)", in: winB2)))
            try await waitUntil("Picker opened with Refresh button on complete legacy draft") {
                NSApp.windows.filter(\.isVisible).contains { element("workflow-agent-picker-refresh", in: $0) != nil }
            }
            let refreshBtn1 = try #require(
                NSApp.windows.filter(\.isVisible).compactMap { element("workflow-agent-picker-refresh", in: $0) }.first
            )
            _ = press(refreshBtn1)
            try await waitUntil("#4 B1: Refresh backfills A without self-collision and keeps Start enabled") {
                element("workflow-role-status-\(agentA.id)", in: winB2) != nil
                    && element("workflow-role-needs-agent-\(agentA.id)", in: winB2) == nil
                    && element("workflow-role-needs-agent-\(agentC.id)", in: winB2) == nil
                    && element("workflow-start-confirm", in: winB2).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: winB2)))
            try await waitUntil("#4 B1: Complete legacy draft submits A and D after refresh") {
                submittedStarts.value.count == 2
                    && submittedStarts.value[1].0 == rawLegacyDef.id
                    && submittedStarts.value[1].1[agentA.id] == agentA.target
                    && submittedStarts.value[1].1[agentC.id] == agentD.target
            }
            winB2.close()

            // --- Part B2 (#4 P2 sibling): Real cross-role conflict (modified Reviewer=A colliding with untouched legacy Developer=A) on late catalog refresh ---
            let navB3 = AgentWorkflowNavigation()
            navB3.storeStartDraft(
                .init(
                    input: rawLegacyDef.initialInput,
                    taskInputModified: false,
                    attachments: [:],
                    importedIDs: [],
                    roleTargets: [agentC.id: agentA.target],
                    roleLaunchSpecs: nil,
                    modifiedRoleIDs: [agentC.id],
                    unfilledRoleIDs: [],
                    selectedRoomID: nil,
                    roomFillNotice: nil,
                    roomFillUnavailableEngineNotice: nil,
                    expiresAt: Date().addingTimeInterval(3_600),
                    expiresAtModified: false,
                    pendingStart: nil
                ),
                for: draftKey
            )
            navB3.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: rawLegacyDef.id)])
            failCatalogOnce.setValue(true)
            let winB3 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            winB3.isReleasedWhenClosed = false
            winB3.contentView = NSHostingView(rootView: AgentWorkflowDetailPaneView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navB3
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC, agentD])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB3.orderBack(nil)
            defer { winB3.close() }

            try await waitUntil("#4 B2: Conflicting legacy draft mounted after transient catalog failure") {
                element("workflow-role-agent-\(agentC.id)", in: winB3) != nil
            }
            _ = try press(#require(element("workflow-role-agent-\(agentC.id)", in: winB3)))
            try await waitUntil("Picker opened with Refresh button on conflicting legacy draft") {
                NSApp.windows.filter(\.isVisible).contains { element("workflow-agent-picker-refresh", in: $0) != nil }
            }
            let refreshBtn2 = try #require(
                NSApp.windows.filter(\.isVisible).compactMap { element("workflow-agent-picker-refresh", in: $0) }.first
            )
            _ = press(refreshBtn2)
            try await waitUntil("#4 B2: Real conflict clears modified Reviewer to Needs Agent, preserves untouched Developer A, and disables Start") {
                element("workflow-role-status-\(agentA.id)", in: winB3) != nil
                    && element("workflow-role-needs-agent-\(agentA.id)", in: winB3) == nil
                    && element("workflow-role-needs-agent-\(agentC.id)", in: winB3) != nil
                    && element("workflow-start-room-fill-notice", in: winB3) != nil
                    && element("workflow-start-confirm", in: winB3).map { !isEnabled($0) } == true
            }
        }

        @Test("Round 4 #1: Use saved roles restores modified targets, cleared Room quick-fill roles, and saved roleLaunchSpecs before submitting")
        func round4UseSavedRolesRestoresModifiedTargetsAndLaunchSpecs() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let room1 = UUID(), room2 = UUID(), room3 = UUID()
            func inst(_ pid: Int32, room: UUID, name: String, dir: String) -> AgentWorkflowInstance {
                .init(
                    hostID: hostID,
                    pluginID: "codex",
                    processID: pid,
                    processRuntimeID: "rt-r4-\(pid)",
                    workspacePane: .init(serverID: "s1", sessionID: room, windowID: UUID(), paneID: UUID()),
                    paneID: "%\(pid)",
                    conversationID: "conv-r4-\(pid)",
                    displayName: name,
                    workingDirectory: dir,
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: .ready
                )
            }
            // A and B share room-1; C and D share /work/r1 in Cases 1 & 3, and move to /work/r2, /work/r3 in Case 2 so /work/r1 quick-fill is partial.
            let agentA = inst(301, room: room1, name: "room-1 · dev", dir: "/work/r1")
            let agentB = inst(302, room: room1, name: "room-1 · unused", dir: "/work/r1")
            let agentC = inst(303, room: room2, name: "room-2 · rev", dir: "/work/r1")
            let agentD = inst(304, room: room3, name: "room-3 · spare", dir: "/work/r1")
            var agentCCase2 = agentC
            agentCCase2.workingDirectory = "/work/r2"
            var agentDCase2 = agentD
            agentDCase2.workingDirectory = "/work/r3"
            let case2OnlyABInR1 = LockIsolated(false)

            // 1. Live-target two-role workflow: Developer=A, Reviewer=C, Unused=B.
            let devRole = UUID(), revRole = UUID(), unusedRole = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var liveTwoRoleDef = AgentWorkflowDefinition(
                name: "Saved Live Roles R4",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id
            )
            liveTwoRoleDef.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
                .init(agentInstanceID: unusedRole, name: "Unused"),
            ]
            liveTwoRoleDef.usesRoles = true
            liveTwoRoleDef.bind(agentA.target, to: devRole)
            liveTwoRoleDef.bind(agentC.target, to: revRole)
            liveTwoRoleDef.bind(agentB.target, to: unusedRole)

            // 2. Auto-create launchSpec two-role workflow: Developer=A, Reviewer=Auto-create(codex), Unused=B.
            let specDevRole = UUID(), specRevRole = UUID(), specUnusedRole = UUID()
            let specDevNode = AgentWorkflowNode(name: "Implement", agentInstanceID: specDevRole)
            let specRevNode = AgentWorkflowNode(name: "Review", agentInstanceID: specRevRole)
            let savedLaunchSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                destination: .newRoom,
                workingDirectory: "/work/r1"
            )
            var specTwoRoleDef = AgentWorkflowDefinition(
                name: "Saved Auto-Create Roles R4",
                hostID: hostID,
                nodes: [specDevNode, specRevNode],
                edges: [.init(source: specDevNode.id, target: specRevNode.id)],
                entryNodeID: specDevNode.id
            )
            specTwoRoleDef.participants = [
                .init(agentInstanceID: specDevRole, name: "Developer"),
                .init(agentInstanceID: specRevRole, name: "Reviewer"),
                .init(agentInstanceID: specUnusedRole, name: "Unused"),
            ]
            specTwoRoleDef.usesRoles = true
            specTwoRoleDef.bind(agentA.target, to: specDevRole)
            specTwoRoleDef.setLaunchSpec(savedLaunchSpec, for: specRevRole)
            specTwoRoleDef.bind(agentB.target, to: specUnusedRole)

            struct SubmittedPayload: Sendable {
                let definitionID: UUID
                let roleBindings: [UUID: AgentWorkflowTarget]?
                let roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]?
            }
            let submitted = LockIsolated<[SubmittedPayload]>([])
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case let .definition(id):
                    response.definition = id == liveTwoRoleDef.id ? liveTwoRoleDef : specTwoRoleDef
                case .catalog:
                    let items = case2OnlyABInR1.value ? [agentA, agentB, agentCCase2, agentDCase2] : [agentA, agentB, agentC, agentD]
                    response.instances = .init(items: items, nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(id, _, reqID, expiresAt, _, roleBindings, roleLaunchSpecs, _, _, _, _, _, _):
                    submitted.withValue {
                        $0.append(.init(definitionID: id, roleBindings: roleBindings, roleLaunchSpecs: roleLaunchSpecs))
                    }
                    let chosen = id == liveTwoRoleDef.id ? liveTwoRoleDef : specTwoRoleDef
                    let started = AgentWorkflowRun(id: reqID, definition: chosen, instances: [agentA], createdAt: Date(), authorizationExpiresAt: expiresAt)
                    response.run = .init(started, currentInstances: [agentA])
                default:
                    break
                }
                return response
            }

            @MainActor
            final class RoomMenuPicker: NSObject {
                let targetPrefix: String
                var selected = false
                init(prefix: String) {
                    self.targetPrefix = prefix
                }

                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    if let index = menu.items.firstIndex(where: { $0.title.hasPrefix(targetPrefix) }) {
                        selected = true
                        menu.performActionForItem(at: index)
                    }
                    menu.cancelTracking()
                }
            }

            func chooseRoomMenuItem(prefix: String, in window: NSWindow) async throws {
                let picker = RoomMenuPicker(prefix: prefix)
                NotificationCenter.default.addObserver(
                    picker,
                    selector: #selector(RoomMenuPicker.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(picker) }
                let button = try #require(element("workflow-start-room-picker", in: window))
                _ = press(button)
                try await waitUntil("Selected room menu item '\(prefix)'") { picker.selected }
            }

            // 1. Modify Reviewer C -> D, then click "Use saved roles": must restore A + C (not A + D).
            let nav1 = AgentWorkflowNavigation()
            let win1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            win1.isReleasedWhenClosed = false
            win1.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: liveTwoRoleDef.id,
                initialActiveRuns: [],
                preboundAgent: agentB.target,
                navigation: nav1,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC, agentD])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win1.orderBack(nil)
            defer { win1.close() }

            try await waitUntil("#1 R4 Case 1: Prebind conflict active on live two-role workflow") {
                element("workflow-start-confirm", in: win1).map { !isEnabled($0) } == true
                    && element("workflow-start-use-saved-roles", in: win1).map(isEnabled) == true
                    && element("workflow-role-agent-\(revRole)", in: win1).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-role-agent-\(revRole)", in: win1)))
            try await waitUntil("Picker opened for revRole with agentD") {
                win1.sheets.contains { element("workflow-choose-agent-\(agentD.id)", in: $0) != nil }
            }
            let revSheet1 = try #require(win1.sheets.first { element("workflow-choose-agent-\(agentD.id)", in: $0) != nil })
            _ = try press(#require(element("workflow-choose-agent-\(agentD.id)", in: revSheet1)))
            try await waitUntil("Reviewer temporarily changed to D while conflict remains blocked") {
                win1.sheets.isEmpty
                    && element("workflow-start-reset-roles", in: win1) != nil
                    && element("workflow-start-confirm", in: win1).map { !isEnabled($0) } == true
            }
            _ = try press(#require(element("workflow-start-use-saved-roles", in: win1)))
            try await waitUntil("Use saved roles restores saved roles and unlocks Start") {
                element("workflow-start-prebind-conflict-notice", in: win1) == nil
                    && element("workflow-start-reset-roles", in: win1) == nil
                    && element("workflow-start-confirm", in: win1).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: win1)))
            try await waitUntil("Submitted exact saved live roles A + C + B") {
                submitted.value.count == 1
                    && submitted.value[0].definitionID == liveTwoRoleDef.id
                    && submitted.value[0].roleBindings == liveTwoRoleDef.agentTargets
                    && submitted.value[0].roleLaunchSpecs == nil
            }
            win1.close()

            // 2. Partial Directory Quick-Fill on /work/r1 keeps A and clears Reviewer to Needs Agent; "Use saved roles" must restore Reviewer and unlock Start.
            case2OnlyABInR1.setValue(true)
            let nav2 = AgentWorkflowNavigation()
            let win2 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            win2.isReleasedWhenClosed = false
            win2.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: liveTwoRoleDef.id,
                initialActiveRuns: [],
                preboundAgent: agentB.target,
                navigation: nav2,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC, agentD])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win2.orderBack(nil)
            defer { win2.close() }

            try await waitUntil("#1 R4 Case 2: Room picker enabled under conflict") {
                element("workflow-start-room-picker", in: win2).map(isEnabled) == true
                    && element("workflow-start-use-saved-roles", in: win2).map(isEnabled) == true
            }
            try await chooseRoomMenuItem(prefix: "/work/r1", in: win2)
            try await waitUntil("Partial Room Quick-Fill cleared Reviewer to Needs Agent while keeping conflict active") {
                element("workflow-role-needs-agent-\(revRole)", in: win2) != nil
                    && element("workflow-start-prebind-conflict-notice", in: win2) != nil
                    && element("workflow-start-confirm", in: win2).map { !isEnabled($0) } == true
            }
            _ = try press(#require(element("workflow-start-use-saved-roles", in: win2)))
            try await waitUntil("Use saved roles restores cleared Reviewer and clears conflict while D2 blocks cross-dir saved pair") {
                element("workflow-role-needs-agent-\(revRole)", in: win2) == nil
                    && element("workflow-start-prebind-conflict-notice", in: win2) == nil
                    && element("workflow-directory-warning", in: win2) != nil
                    && element("workflow-start-confirm", in: win2).map { !isEnabled($0) } == true
            }
            win2.close()

            // 3. Overwrite saved Auto-create launchSpec on Reviewer with live agentD, then click "Use saved roles": must restore saved roleLaunchSpecs.
            case2OnlyABInR1.setValue(false)
            let nav3 = AgentWorkflowNavigation()
            let win3 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            win3.isReleasedWhenClosed = false
            win3.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: specTwoRoleDef.id,
                initialActiveRuns: [],
                preboundAgent: agentB.target,
                navigation: nav3,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, agentB, agentC, agentD])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win3.orderBack(nil)
            defer { win3.close() }

            try await waitUntil("#1 R4 Case 3: Auto-create Reviewer workflow under conflict") {
                element("workflow-role-autocreate-badge-\(specRevRole)", in: win3) != nil
                    && element("workflow-start-use-saved-roles", in: win3).map(isEnabled) == true
                    && element("workflow-start-confirm", in: win3).map { !isEnabled($0) } == true
            }
            _ = try press(#require(element("workflow-role-agent-\(specRevRole)", in: win3)))
            try await waitUntil("Picker opened for auto-create revRole with agentD") {
                win3.sheets.contains { element("workflow-choose-agent-\(agentD.id)", in: $0) != nil }
            }
            let specSheet = try #require(win3.sheets.first { element("workflow-choose-agent-\(agentD.id)", in: $0) != nil })
            _ = try press(#require(element("workflow-choose-agent-\(agentD.id)", in: specSheet)))
            try await waitUntil("Auto-create Reviewer overwritten with live agentD while conflict remains blocked") {
                win3.sheets.isEmpty
                    && element("workflow-role-autocreate-badge-\(specRevRole)", in: win3) == nil
                    && element("workflow-start-confirm", in: win3).map { !isEnabled($0) } == true
            }
            _ = try press(#require(element("workflow-start-use-saved-roles", in: win3)))
            try await waitUntil("Use saved roles restores saved Auto-create badge and unlocks Start") {
                element("workflow-role-autocreate-badge-\(specRevRole)", in: win3) != nil
                    && element("workflow-start-prebind-conflict-notice", in: win3) == nil
                    && element("workflow-start-confirm", in: win3).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: win3)))
            try await waitUntil("Submitted exact saved roleBindings and roleLaunchSpecs") {
                submitted.value.count == 2
                    && submitted.value[1].definitionID == specTwoRoleDef.id
                    && submitted.value[1].roleBindings == specTwoRoleDef.agentTargets
                    && submitted.value[1].roleLaunchSpecs == specTwoRoleDef.agentLaunchSpecs
            }
        }

        @Test("Agent Start prebinds recent cross-Room partner with 0 RPCs for 2-role, bounded 1s timeout for 3-role, directory guard, and unconfirmed-start precedence")
        func agentStartPrebindsRecentSameWorkflowPartnerCrossRoomWithDirectoryGuardAndTimeoutDegradation() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let room1 = UUID(), room2 = UUID(), room3 = UUID()
            func inst(_ pid: Int32, room: UUID, name: String, pluginID: String, dir: String) -> AgentWorkflowInstance {
                .init(
                    hostID: hostID,
                    pluginID: pluginID,
                    processID: pid,
                    processRuntimeID: "rt-rec-\(pid)",
                    workspacePane: .init(serverID: "s1", sessionID: room, windowID: UUID(), paneID: UUID()),
                    paneID: "%\(pid)",
                    conversationID: "conv-rec-\(pid)",
                    displayName: name,
                    workingDirectory: dir,
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: .ready
                )
            }
            let devA = inst(401, room: room1, name: "room-1 · dev", pluginID: "codex", dir: "/work/r1")
            let sameRoomPeer = inst(402, room: room1, name: "room-1 · rev-local", pluginID: "claude-code", dir: "/work/r1")
            let recentPartner = inst(403, room: room2, name: "room-2 · rev-partner", pluginID: "claude-code", dir: "/work/r1")
            let savedRev = inst(404, room: room3, name: "room-3 · rev-saved", pluginID: "claude-code", dir: "/work/r1")
            let testerPartner = inst(405, room: room2, name: "room-2 · tester-partner", pluginID: "codex", dir: "/work/r1")
            let manualTester = inst(406, room: room3, name: "room-3 · tester-manual", pluginID: "codex", dir: "/work/r1")
            let allInstances = [devA, sameRoomPeer, recentPartner, savedRev, testerPartner, manualTester]
            let testRoomStore = AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: allInstances)

            // 1. 2-role workflow: recent cross-Room/cross-dir partner wins over sameRoomPeer with 0 `.runDefinition` RPCs.
            let devRole = UUID(), revRole = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var twoRoleDef = AgentWorkflowDefinition(
                name: "Two Role Recent",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id
            )
            twoRoleDef.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
            ]
            twoRoleDef.usesRoles = true
            twoRoleDef.template = .init(scenarioID: "feature", version: 5)
            twoRoleDef.bind(savedRev.target, to: revRole)

            // 2. 3-role workflow: 4 matching past runs -> caps `.runDefinition` at 3 and degrades on 1s timeout.
            let rDev = UUID(), rRev = UUID(), rTest = UUID()
            let nDev = AgentWorkflowNode(name: "Dev", agentInstanceID: rDev)
            let nRev = AgentWorkflowNode(name: "Rev", agentInstanceID: rRev)
            let nTest = AgentWorkflowNode(name: "Test", agentInstanceID: rTest)
            var threeRoleDef = AgentWorkflowDefinition(
                name: "Three Role Timeout",
                hostID: hostID,
                nodes: [nDev, nRev, nTest],
                edges: [.init(source: nDev.id, target: nRev.id), .init(source: nRev.id, target: nTest.id)],
                entryNodeID: nDev.id
            )
            threeRoleDef.participants = [
                .init(agentInstanceID: rDev, name: "Developer"),
                .init(agentInstanceID: rRev, name: "Reviewer"),
                .init(agentInstanceID: rTest, name: "Tester"),
            ]
            threeRoleDef.usesRoles = true
            threeRoleDef.template = .init(scenarioID: "feature", version: 5)
            threeRoleDef.bind(savedRev.target, to: rRev)
            threeRoleDef.bind(manualTester.target, to: rTest)

            var hydratedThreeRoleDef = threeRoleDef
            hydratedThreeRoleDef.bind(devA.target, to: rDev)
            hydratedThreeRoleDef.bind(recentPartner.target, to: rRev)
            hydratedThreeRoleDef.bind(testerPartner.target, to: rTest)

            let now = Date()
            func makeCompletedSummary(
                id: UUID = UUID(),
                definition: AgentWorkflowDefinition,
                runInstances: [AgentWorkflowInstance],
                createdAt: Date
            ) -> AgentWorkflowRunSummary {
                var run = AgentWorkflowRun(
                    id: id,
                    definition: definition,
                    instances: runInstances,
                    createdAt: createdAt,
                    authorizationExpiresAt: createdAt.addingTimeInterval(3_600)
                )
                run.status = .completed
                return AgentWorkflowRunSummary(run, includingAgents: true)
            }
            let twoRoleRun = makeCompletedSummary(
                definition: twoRoleDef,
                runInstances: [devA, recentPartner],
                createdAt: now.addingTimeInterval(-30)
            )
            let threeRoleRuns = (0..<4).map { idx in
                makeCompletedSummary(
                    definition: threeRoleDef,
                    runInstances: [devA, recentPartner, testerPartner],
                    createdAt: now.addingTimeInterval(TimeInterval(-idx * 30 - 10))
                )
            }

            let clock = TestClock()
            let runDefinitionCalls = LockIsolated<[UUID]>([])
            let submittedStarts = LockIsolated<[(UUID, [UUID: AgentWorkflowTarget]?)]>([])
            let (releaseSlowRunDef, slowRunDefContinuation) = AsyncStream<Void>.makeStream()
            let slowGateStarted = LockIsolated(0)

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case let .definition(id):
                    response.definition = id == twoRoleDef.id ? twoRoleDef : threeRoleDef
                case .catalog:
                    response.instances = .init(items: allInstances, nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [twoRoleRun] + threeRoleRuns, nextOffset: nil)
                case let .runDefinition(runID):
                    runDefinitionCalls.withValue { $0.append(runID) }
                    slowGateStarted.withValue { $0 += 1 }
                    for await _ in releaseSlowRunDef {
                        break
                    }
                    response.definition = hydratedThreeRoleDef
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(id, _, reqID, expiresAt, _, roleBindings, _, _, _, _, _, _, _):
                    submittedStarts.withValue { $0.append((id, roleBindings)) }
                    let def = id == twoRoleDef.id ? twoRoleDef : threeRoleDef
                    let started = AgentWorkflowRun(id: reqID, definition: def, instances: [devA], createdAt: Date(), authorizationExpiresAt: expiresAt)
                    response.run = .init(started, currentInstances: [devA])
                default:
                    break
                }
                return response
            }

            // Case 1: 2-role recent cross-session same-dir partner auto-selected with 0 `.runDefinition` calls.
            let nav1 = AgentWorkflowNavigation()
            let win1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            win1.isReleasedWhenClosed = false
            win1.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: twoRoleDef.id,
                initialActiveRuns: [],
                preboundAgent: devA.target,
                navigation: nav1,
                openAgent: { _ in }
            ).environment(testRoomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            win1.orderBack(nil)
            defer { win1.close() }

            try await waitUntil("2-role Start prebinds same-dir recent partner and enables Start") {
                element("workflow-start-room-fill-notice", in: win1) != nil
                    && element("workflow-start-confirm", in: win1).map(isEnabled) == true
            }
            #expect(runDefinitionCalls.value.isEmpty)
            _ = try press(#require(element("workflow-start-confirm", in: win1)))
            try await waitUntil("Submitted recent partner binding") {
                submittedStarts.value.count == 1
                    && submittedStarts.value[0].0 == twoRoleDef.id
                    && submittedStarts.value[0].1?[devRole] == devA.target
                    && submittedStarts.value[0].1?[revRole] == recentPartner.target
            }
            win1.close()

            // Case 2: 3-role workflow caps `.runDefinition` at 3, degrades after 1s TestClock timeout, and never overwrites user edit.
            let nav2 = AgentWorkflowNavigation()
            let win2 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            win2.isReleasedWhenClosed = false
            win2.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: threeRoleDef.id,
                initialActiveRuns: [],
                preboundAgent: devA.target,
                navigation: nav2,
                openAgent: { _ in }
            ).environment(testRoomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            win2.orderBack(nil)
            defer { win2.close() }

            try await waitUntil("3-role workflow issues exactly 3 bounded .runDefinition fetches") {
                slowGateStarted.value == 3
            }
            #expect(runDefinitionCalls.value.count == 3)
            await clock.advance(by: .seconds(1))

            try await waitUntil("3-role Start degrades cleanly on 1s timeout via co-runner fallback") {
                element("workflow-role-agent-\(rTest)", in: win2).map(isEnabled) == true
                    && element("workflow-start-confirm", in: win2).map(isEnabled) == true
            }
            // User manually overrides Tester -> manualTester BEFORE late `.runDefinition` completes.
            _ = try press(#require(element("workflow-role-agent-\(rTest)", in: win2)))
            try await waitUntil("Picker opened for Tester with manualTester") {
                win2.sheets.contains { element("workflow-choose-agent-\(manualTester.id)", in: $0) != nil }
            }
            let testSheet = try #require(win2.sheets.first { element("workflow-choose-agent-\(manualTester.id)", in: $0) != nil })
            _ = try press(#require(element("workflow-choose-agent-\(manualTester.id)", in: testSheet)))
            try await waitUntil("Picker dismissed after selecting manualTester") { win2.sheets.isEmpty }
            // Release late `.runDefinition` responses and verify user's manual selection is preserved.
            slowRunDefContinuation.finish()
            try await Task.sleep(for: .milliseconds(80))
            try await waitUntil("Start enabled on 3-role workflow") {
                element("workflow-start-confirm", in: win2).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: win2)))
            try await waitUntil("Late .runDefinition did not overwrite user's manual Tester selection") {
                submittedStarts.value.count == 2
                    && submittedStarts.value[1].0 == threeRoleDef.id
                    && submittedStarts.value[1].1?[rDev] == devA.target
                    && submittedStarts.value[1].1?[rTest] == manualTester.target
            }
            win2.close()

            // Case 3: Existing shared unconfirmed start takes precedence over recent-partner prebind.
            let nav3 = AgentWorkflowNavigation()
            let unconfirmedKey = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: twoRoleDef.id)
            let pendingID = UUID()
            _ = nav3.unconfirmedStartStore.store(
                .init(
                    input: .init(text: "Keep my unconfirmed task"),
                    taskInputModified: true,
                    attachments: [:],
                    importedIDs: [],
                    roleTargets: [devRole: devA.target, revRole: savedRev.target],
                    roleLaunchSpecs: nil,
                    modifiedRoleIDs: [devRole, revRole],
                    unfilledRoleIDs: [],
                    selectedRoomID: nil,
                    roomFillNotice: nil,
                    roomFillUnavailableEngineNotice: nil,
                    expiresAt: Date().addingTimeInterval(3_600),
                    expiresAtModified: false,
                    pendingStart: .start(
                        definitionID: twoRoleDef.id,
                        expectedRevision: twoRoleDef.revision,
                        requestID: pendingID,
                        authorizationExpiresAt: Date().addingTimeInterval(3_600),
                        initialInput: .init(text: "Keep my unconfirmed task"),
                        roleBindings: [devRole: devA.target, revRole: savedRev.target],
                        startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
                    )
                ),
                for: unconfirmedKey
            )
            let win3 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            win3.isReleasedWhenClosed = false
            win3.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: twoRoleDef.id,
                initialActiveRuns: [],
                preboundAgent: devA.target,
                navigation: nav3,
                openAgent: { _ in }
            ).environment(testRoomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            win3.orderBack(nil)
            defer { win3.close() }

            try await waitUntil("Shared unconfirmed start takes precedence over recent-partner prebind") {
                element("workflow-start-unconfirmed", in: win3) != nil
                    && element("workflow-start-room-fill-notice", in: win3) == nil
            }
            win3.close()

            // Case 4: Normal StartView (no preboundAgent) on 3-role workflow makes 0 `.runDefinition` RPCs until Change Agent Picker opens,
            // then hydrates bounded exact role bindings for the Picker so exact past Reviewer ranks above past Tester.
            var mutableNormalThreeDef = threeRoleDef
            mutableNormalThreeDef.bind(devA.target, to: rDev)
            mutableNormalThreeDef.bind(savedRev.target, to: rRev)
            mutableNormalThreeDef.bind(manualTester.target, to: rTest)
            let normalThreeDef = mutableNormalThreeDef
            let pickerRunDefCalls = LockIsolated(0)
            let normalEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = normalThreeDef
                case .catalog:
                    response.instances = .init(items: allInstances, nextOffset: nil)
                case .runs:
                    response.runs = .init(items: threeRoleRuns, nextOffset: nil)
                case .runDefinition:
                    pickerRunDefCalls.withValue { $0 += 1 }
                    response.definition = hydratedThreeRoleDef
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                default:
                    break
                }
                return response
            }
            let nav4 = AgentWorkflowNavigation()
            let win4 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            win4.isReleasedWhenClosed = false
            win4.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: normalEndpoint,
                hostID: hostID,
                definitionID: normalThreeDef.id,
                initialActiveRuns: [],
                navigation: nav4,
                openAgent: { _ in }
            ).environment(testRoomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            win4.orderBack(nil)
            defer { win4.close() }

            try await waitUntil("Normal 3-role StartView loaded without eager .runDefinition fetches") {
                element("workflow-role-agent-\(rRev)", in: win4).map(isEnabled) == true
            }
            try await Task.sleep(for: .milliseconds(60))
            #expect(pickerRunDefCalls.value == 0)

            _ = try press(#require(element("workflow-role-agent-\(rRev)", in: win4)))
            try await waitUntil("Picker opened and hydrated exact 3-role recent partners (max 3 RPCs)") {
                pickerRunDefCalls.value == 3
                    && win4.sheets.contains { sheet in
                        guard
                            let revNode = element("workflow-choose-agent-\(recentPartner.id)", in: sheet),
                            let testerNode = element("workflow-choose-agent-\(testerPartner.id)", in: sheet) else {
                            return false
                        }
                        let revLabel = (attribute("accessibilityLabel", from: revNode) as? String) ?? ""
                        let revFrame = (revNode as? NSAccessibilityElementProtocol)?.accessibilityFrame()
                            ?? (revNode.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
                        let testerFrame = (testerNode as? NSAccessibilityElementProtocol)?.accessibilityFrame()
                            ?? (testerNode.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
                        return revLabel.contains("Recent partner")
                            && (revFrame?.midY ?? 0) > (testerFrame?.midY ?? 0)
                    }
            }
        }

        @Test("Change Agent Picker renders unified priority order, reason badges, and preserves moved keyboard highlight across concurrent refresh")
        func changeAgentPickerRanksByUnifiedPriorityShowsReasonBadgesAndHandlesConcurrentRefreshAndKeyboard() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let roomA = UUID(), roomB = UUID(), roomC = UUID(), roomD = UUID(), roomE = UUID()
            func inst(_ pid: Int32, room: UUID, name: String, pluginID: String, dir: String) -> AgentWorkflowInstance {
                .init(
                    hostID: hostID,
                    pluginID: pluginID,
                    processID: pid,
                    processRuntimeID: "rt-pick-\(pid)",
                    workspacePane: .init(serverID: "s1", sessionID: room, windowID: UUID(), paneID: UUID()),
                    paneID: "%\(pid)",
                    conversationID: "conv-pick-\(pid)",
                    displayName: name,
                    workingDirectory: dir,
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: .ready
                )
            }
            let devA = inst(501, room: roomA, name: "room-a · dev", pluginID: "codex", dir: "/work/repo")
            let recentPartner = inst(502, room: roomD, name: "room-d · partner", pluginID: "codex", dir: "/work/repo")
            let newerPartner = inst(503, room: roomD, name: "room-d · newer-partner", pluginID: "codex", dir: "/work/repo")
            let sameRoomSameEngine = inst(504, room: roomA, name: "room-a · claude", pluginID: "claude-code", dir: "/work/repo")
            let savedOtherRoom = inst(505, room: roomB, name: "room-b · saved", pluginID: "claude-code", dir: "/work/repo")
            let sameDirOtherRoom = inst(506, room: roomC, name: "room-c · same-dir", pluginID: "codex", dir: "/work/repo")
            let otherAvailable = inst(507, room: roomE, name: "room-e · other", pluginID: "codex", dir: "/work/e")

            let devRole = UUID(), revRole = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var savedDef = AgentWorkflowDefinition(
                name: "Picker Priority Workflow",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id
            )
            savedDef.participants = [
                .init(agentInstanceID: devRole, name: "Developer"),
                .init(agentInstanceID: revRole, name: "Reviewer"),
            ]
            savedDef.usesRoles = true
            savedDef.bind(devA.target, to: devRole)
            savedDef.bind(savedOtherRoom.target, to: revRole)

            var workingDef = savedDef
            AgentWorkflowRoleMatcher.clearAssignment(for: revRole, in: &workingDef)

            let now = Date()
            let initialRun = AgentWorkflowRecentRun(
                runID: UUID(),
                definitionID: savedDef.id,
                createdAt: now.addingTimeInterval(-60),
                agentIDs: [devA.agentID, recentPartner.agentID]
            )
            let newerRun = AgentWorkflowRecentRun(
                runID: UUID(),
                definitionID: savedDef.id,
                createdAt: now,
                agentIDs: [devA.agentID, newerPartner.agentID]
            )

            func frameMidY(of id: String, in window: NSWindow) throws -> CGFloat {
                let node = try #require(element(id, in: window))
                let frame = try #require(
                    (node as? NSAccessibilityElementProtocol)?.accessibilityFrame()
                        ?? (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
                )
                return frame.midY
            }

            func label(of id: String, in window: NSWindow) -> String {
                guard let node = element(id, in: window) else { return "" }
                return (attribute("accessibilityLabel", from: node) as? String) ?? ""
            }

            // Part 1: Unknown -> concurrent refresh loads occupancy + recent partner; verify exact visual order, reason badges, and unmoved Return selects #1.
            let state1 = PickerHarnessState(instances: [
                otherAvailable,
                sameDirOtherRoom,
                savedOtherRoom,
                sameRoomSameEngine,
                recentPartner,
                devA,
            ])
            let win1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 580, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
            win1.isReleasedWhenClosed = false
            win1.contentView = NSHostingView(rootView: PickerHarnessView(
                savedDef: savedDef,
                workingDef: workingDef,
                revRole: revRole,
                state: state1
            ))
            win1.orderBack(nil)
            defer { win1.close() }

            try await waitUntil("Picker renders unknown-occupancy banner with no badges initially") {
                element("workflow-agent-picker-occupancy-unknown", in: win1) != nil
                    && element("workflow-choose-agent-\(recentPartner.id)", in: win1) != nil
                    && !label(of: "workflow-choose-agent-\(recentPartner.id)", in: win1).contains("Recent partner")
            }

            // Simulate concurrent occupancy + recentRuns arrival while Picker is open.
            state1.occupancy = .known([])
            state1.recentRuns = [initialRun]

            try await waitUntil("Concurrent refresh displays priority reason badges in unified order") {
                element("workflow-agent-picker-occupancy-unknown", in: win1) == nil
                    && label(of: "workflow-choose-agent-\(recentPartner.id)", in: win1).contains("Recent partner")
                    && label(of: "workflow-choose-agent-\(sameRoomSameEngine.id)", in: win1).contains("Same folder session · Same engine")
                    && label(of: "workflow-choose-agent-\(savedOtherRoom.id)", in: win1).contains("Saved")
                    && element("workflow-choose-agent-\(sameDirOtherRoom.id)", in: win1) != nil
                    && element("workflow-choose-agent-\(otherAvailable.id)", in: win1) == nil
            }

            // macOS screen coordinates increase upward, so higher list rows have larger midY.
            let yRecent = try frameMidY(of: "workflow-choose-agent-\(recentPartner.id)", in: win1)
            let ySavedOther = try frameMidY(of: "workflow-choose-agent-\(savedOtherRoom.id)", in: win1)
            let ySameRoom = try frameMidY(of: "workflow-choose-agent-\(sameRoomSameEngine.id)", in: win1)
            let ySameDirOther = try frameMidY(of: "workflow-choose-agent-\(sameDirOtherRoom.id)", in: win1)
            #expect(yRecent > ySavedOther)
            #expect(ySavedOther > ySameRoom)
            #expect(ySameRoom > ySameDirOther)

            // Focus the search field inside win1 and send Return: unmoved highlight synced to #1 (`recentPartner`).
            if let searchControl = element("workflow-agent-picker-search", in: win1) as? NSView {
                win1.makeFirstResponder(searchControl)
            }
            let returnEvent1 = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: win1.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            ))
            win1.sendEvent(returnEvent1)
            try await waitUntil("Return selects top-ranked recent partner after concurrent refresh") {
                state1.chosen?.agentID == recentPartner.agentID
            }
            win1.close()

            // Part 2: User moves highlight down with DownArrow -> concurrent refresh inserts a newer #1 partner -> highlight stays on user's chosen item.
            let state2 = PickerHarnessState(instances: [
                otherAvailable,
                sameRoomSameEngine,
                recentPartner,
                devA,
            ])
            state2.occupancy = .known([])
            state2.recentRuns = [initialRun]

            let win2 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 580, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            win2.isReleasedWhenClosed = false
            win2.contentView = NSHostingView(rootView: PickerHarnessView(
                savedDef: savedDef,
                workingDef: workingDef,
                revRole: revRole,
                state: state2
            ))
            win2.orderBack(nil)
            defer { win2.close() }

            try await waitUntil("Picker part 2 rendered with recentPartner and sameRoomSameEngine") {
                element("workflow-choose-agent-\(recentPartner.id)", in: win2) != nil
                    && element("workflow-choose-agent-\(sameRoomSameEngine.id)", in: win2) != nil
            }
            if let searchControl = element("workflow-agent-picker-search", in: win2) as? NSView {
                win2.makeFirstResponder(searchControl)
            }
            let downArrow = try String(#require(UnicodeScalar(NSDownArrowFunctionKey)))
            let downEvent = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.numericPad, .function],
                timestamp: 0,
                windowNumber: win2.windowNumber,
                context: nil,
                characters: downArrow,
                charactersIgnoringModifiers: downArrow,
                isARepeat: false,
                keyCode: 125
            ))
            win2.sendEvent(downEvent)
            try await Task.sleep(for: .milliseconds(50))

            // Concurrent refresh arrives with an even newer partner at #1.
            state2.instances.append(newerPartner)
            state2.recentRuns = [newerRun, initialRun]
            try await waitUntil("Newer partner rendered at top of Picker") {
                element("workflow-choose-agent-\(newerPartner.id)", in: win2) != nil
            }

            let returnEvent2 = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: win2.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            ))
            win2.sendEvent(returnEvent2)
            try await waitUntil("Return selects user's arrow-navigated item instead of being stolen by concurrent refresh") {
                state2.chosen?.agentID == sameRoomSameEngine.agentID
            }
        }

        @Test("Review round 1 #1/#3/#5/#6/#7: handles overlapping run pages, anchors 3-role Picker on prebound Agent, orders B > C > D, syncs highlight on readiness recovery, and updates walk-back copy")
        func reviewRound1StartAndPickerUIRegressions() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let roomA = UUID(), roomB = UUID(), roomC = UUID(), roomD = UUID()
            func inst(
                _ pid: Int32,
                room: UUID,
                paneUUID: UUID = UUID(),
                name: String,
                pluginID: String,
                dir: String,
                readiness: AgentWorkflowReadiness = .ready
            ) -> AgentWorkflowInstance {
                .init(
                    hostID: hostID,
                    pluginID: pluginID,
                    processID: pid,
                    processRuntimeID: "rt-r1-\(pid)",
                    workspacePane: .init(serverID: "s1", sessionID: room, windowID: UUID(), paneID: paneUUID),
                    paneID: "%\(pid)",
                    conversationID: "conv-r1-\(pid)",
                    displayName: name,
                    workingDirectory: dir,
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: readiness
                )
            }
            func frameMidY(of id: String, in root: Any) throws -> CGFloat {
                let node = try #require(element(id, in: root))
                let frame = try #require(
                    (node as? NSAccessibilityElementProtocol)?.accessibilityFrame()
                        ?? (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
                )
                return frame.midY
            }
            func label(of id: String, in root: Any) -> String {
                guard let node = element(id, in: root) else { return "" }
                return (attribute("accessibilityLabel", from: node) as? String) ?? ""
            }
            func makeCompletedSummary(
                id: UUID = UUID(),
                definition: AgentWorkflowDefinition,
                runInstances: [AgentWorkflowInstance],
                createdAt: Date
            ) -> AgentWorkflowRunSummary {
                var run = AgentWorkflowRun(
                    id: id,
                    definition: definition,
                    instances: runInstances,
                    createdAt: createdAt,
                    authorizationExpiresAt: createdAt.addingTimeInterval(3_600)
                )
                run.status = .completed
                return AgentWorkflowRunSummary(run, includingAgents: true)
            }

            let now = Date()

            // --- Part 1 (#1 + #7 + #3): Overlapping paged runs do not crash; walk-back copy says "from a previous run"; 3-role Picker stays anchored on A ---
            let agentA = inst(701, room: roomA, name: "room-a · a", pluginID: "codex", dir: "/work/a")
            let busyLatest = inst(702, room: roomB, name: "room-b · busy", pluginID: "claude-code", dir: "/work/a", readiness: .busy)
            let agentB = inst(703, room: roomB, name: "room-b · b", pluginID: "claude-code", dir: "/work/a")
            let agentT = inst(704, room: roomC, name: "room-c · t", pluginID: "codex", dir: "/work/a")
            let agentX = inst(705, room: roomD, name: "room-d · x", pluginID: "codex", dir: "/work/a")
            let agentY = inst(706, room: roomD, name: "room-d · y", pluginID: "claude-code", dir: "/work/a")

            let rDev = UUID(), rRev = UUID(), rTest = UUID()
            let nDev = AgentWorkflowNode(name: "Dev", agentInstanceID: rDev)
            let nRev = AgentWorkflowNode(name: "Rev", agentInstanceID: rRev)
            let nTest = AgentWorkflowNode(name: "Test", agentInstanceID: rTest)
            var mutableThreeDef = AgentWorkflowDefinition(
                name: "Three Role Anchored R1",
                hostID: hostID,
                nodes: [nDev, nRev, nTest],
                edges: [.init(source: nDev.id, target: nRev.id), .init(source: nRev.id, target: nTest.id)],
                entryNodeID: nDev.id
            )
            mutableThreeDef.participants = [
                .init(agentInstanceID: rDev, name: "Developer"),
                .init(agentInstanceID: rRev, name: "Reviewer"),
                .init(agentInstanceID: rTest, name: "Tester"),
            ]
            mutableThreeDef.usesRoles = true
            let threeDef = mutableThreeDef

            var mutableXYTDef = threeDef
            mutableXYTDef.bind(agentX.target, to: rDev)
            mutableXYTDef.bind(agentY.target, to: rRev)
            mutableXYTDef.bind(agentT.target, to: rTest)
            let xytDef = mutableXYTDef

            var mutableABTDef = threeDef
            mutableABTDef.bind(agentA.target, to: rDev)
            mutableABTDef.bind(agentB.target, to: rRev)
            mutableABTDef.bind(agentT.target, to: rTest)
            let abtDef = mutableABTDef

            let xytRunID = UUID()
            let busyRunID = UUID()
            let abtRunID = UUID()
            let xytSummary = makeCompletedSummary(id: xytRunID, definition: threeDef, runInstances: [agentX, agentY, agentT], createdAt: now)
            let busySummary = makeCompletedSummary(id: busyRunID, definition: threeDef, runInstances: [agentA, busyLatest], createdAt: now.addingTimeInterval(-30))
            let abtSummary = makeCompletedSummary(id: abtRunID, definition: threeDef, runInstances: [agentA, agentB, agentT], createdAt: now.addingTimeInterval(-60))

            let requestedRunDefs = LockIsolated<[UUID]>([])
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = threeDef
                case .catalog:
                    response.instances = .init(items: [agentA, busyLatest, agentB, agentT, agentX, agentY], nextOffset: nil)
                case let .runs(offset):
                    // Simulate concurrent run insert between pages so page 2 duplicates `busySummary` (overlapping runID).
                    if offset == 0 {
                        response.runs = .init(items: [xytSummary, busySummary], nextOffset: 2)
                    } else {
                        response.runs = .init(items: [busySummary, abtSummary], nextOffset: nil)
                    }
                case let .runDefinition(id):
                    requestedRunDefs.withValue { $0.append(id) }
                    response.definition = id == xytRunID ? xytDef : abtDef
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                default:
                    break
                }
                return response
            }

            let nav = AgentWorkflowNavigation()
            let winStart = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            winStart.isReleasedWhenClosed = false
            winStart.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: threeDef.id,
                initialActiveRuns: [],
                preboundAgent: agentA.target,
                navigation: nav,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agentA, busyLatest, agentB, agentT, agentX, agentY])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winStart.orderBack(nil)
            defer { winStart.close() }

            try await waitUntil("#1/#7: Overlapping run pages load cleanly and walk-back notice uses previous run wording") {
                guard let notice = element("workflow-start-room-fill-notice", in: winStart) else { return false }
                let text = (attribute("accessibilityValue", from: notice) as? String)
                    ?? (attribute("accessibilityTitle", from: notice) as? String)
                    ?? (attribute("accessibilityLabel", from: notice) as? String)
                    ?? ""
                return text.contains("from a previous run of this workflow")
                    && element("workflow-role-agent-\(rRev)", in: winStart).map(isEnabled) == true
            }
            #expect(!requestedRunDefs.value.contains(xytRunID))
            #expect(requestedRunDefs.value == [abtRunID])

            // Open Change Agent Picker on Reviewer: stays anchored on A (B is #1 Recent partner, Y is NOT Recent partner, xytRunID never fetched).
            _ = try press(#require(element("workflow-role-agent-\(rRev)", in: winStart)))
            try await waitUntil("#3: Reviewer Picker refreshes with duplicate run pages, stays anchored on A, and ranks B above Y") {
                winStart.sheets.contains { sheet in
                    guard
                        element("workflow-choose-agent-\(agentB.id)", in: sheet) != nil,
                        element("workflow-choose-agent-\(agentY.id)", in: sheet) != nil else { return false }
                    return label(of: "workflow-choose-agent-\(agentB.id)", in: sheet).contains("Recent partner")
                        && !label(of: "workflow-choose-agent-\(agentY.id)", in: sheet).contains("Recent partner")
                }
            }
            let revSheet = try #require(winStart.sheets.first { element("workflow-choose-agent-\(agentB.id)", in: $0) != nil })
            let yB = try frameMidY(of: "workflow-choose-agent-\(agentB.id)", in: revSheet)
            let yY = try frameMidY(of: "workflow-choose-agent-\(agentY.id)", in: revSheet)
            #expect(yB > yY)
            #expect(!requestedRunDefs.value.contains(xytRunID))
            winStart.close()

            // --- Part 2 (#5): Same-dir Room B contains saved B + ordinary D; Room C contains same-dir C -> rendered order is strictly B > C > D ---
            let pDev = UUID(), pRev = UUID()
            let pDevNode = AgentWorkflowNode(name: "Implement", agentInstanceID: pDev)
            let pRevNode = AgentWorkflowNode(name: "Review", agentInstanceID: pRev)
            let anchorA = inst(710, room: roomA, name: "room-a · dev", pluginID: "codex", dir: "/work/repo")
            let savedB = inst(711, room: roomB, name: "room-b · saved-b", pluginID: "claude-code", dir: "/work/repo")
            let ordinaryDInRoomB = inst(712, room: roomB, name: "room-b · ordinary-d", pluginID: "codex", dir: "/work/repo")
            let sameDirCInRoomC = inst(713, room: roomA, name: "room-a · same-session-c", pluginID: "codex", dir: "/work/repo")

            var savedBCD = AgentWorkflowDefinition(
                name: "BCD Order",
                hostID: hostID,
                nodes: [pDevNode, pRevNode],
                edges: [.init(source: pDevNode.id, target: pRevNode.id)],
                entryNodeID: pDevNode.id
            )
            savedBCD.participants = [.init(agentInstanceID: pDev, name: "Dev"), .init(agentInstanceID: pRev, name: "Rev")]
            savedBCD.usesRoles = true
            savedBCD.bind(anchorA.target, to: pDev)
            savedBCD.bind(savedB.target, to: pRev)

            var workingBCD = savedBCD
            AgentWorkflowRoleMatcher.clearAssignment(for: pRev, in: &workingBCD)

            let stateBCD = PickerHarnessState(instances: [ordinaryDInRoomB, sameDirCInRoomC, savedB, anchorA])
            stateBCD.occupancy = .known([])
            let winBCD = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 580, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            winBCD.isReleasedWhenClosed = false
            winBCD.contentView = NSHostingView(rootView: PickerHarnessView(
                savedDef: savedBCD,
                workingDef: workingBCD,
                revRole: pRev,
                state: stateBCD
            ))
            winBCD.orderBack(nil)
            defer { winBCD.close() }

            try await waitUntil("#5: Picker renders B, C, D") {
                element("workflow-choose-agent-\(savedB.id)", in: winBCD) != nil
                    && element("workflow-choose-agent-\(sameDirCInRoomC.id)", in: winBCD) != nil
                    && element("workflow-choose-agent-\(ordinaryDInRoomB.id)", in: winBCD) != nil
            }
            let midYB = try frameMidY(of: "workflow-choose-agent-\(savedB.id)", in: winBCD)
            let midYC = try frameMidY(of: "workflow-choose-agent-\(sameDirCInRoomC.id)", in: winBCD)
            let midYD = try frameMidY(of: "workflow-choose-agent-\(ordinaryDInRoomB.id)", in: winBCD)
            #expect(midYB > midYC)
            #expect(midYC > midYD)
            winBCD.close()

            // --- Part 3 (#6): Readiness transition (.busy -> .ready) with identical AgentIDs/occupancy/recentRuns re-syncs unmoved highlight to new #1 ---
            let partnerPaneUUID = UUID()
            let partnerBusy = inst(720, room: roomD, paneUUID: partnerPaneUUID, name: "room-d · partner", pluginID: "codex", dir: "/work/repo", readiness: .busy)
            let partnerReady = inst(720, room: roomD, paneUUID: partnerPaneUUID, name: "room-d · partner", pluginID: "codex", dir: "/work/repo", readiness: .ready)
            let ordinaryReady = inst(721, room: roomC, name: "room-c · ordinary", pluginID: "codex", dir: "/work/repo", readiness: .ready)
            let secondOrdinaryReady = inst(722, room: roomC, name: "room-c · ordinary-2", pluginID: "codex", dir: "/work/repo", readiness: .ready)

            let partnerRun = AgentWorkflowRecentRun(
                runID: UUID(),
                definitionID: savedBCD.id,
                createdAt: now,
                agentIDs: [anchorA.agentID, partnerBusy.agentID]
            )
            // Keep exact same AgentID sequence, occupancy, and recentRuns across the readiness change.
            let stateReady = PickerHarnessState(instances: [partnerBusy, ordinaryReady, anchorA])
            stateReady.occupancy = .known([])
            stateReady.recentRuns = [partnerRun]
            let winReady = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 580, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            winReady.isReleasedWhenClosed = false
            winReady.contentView = NSHostingView(rootView: PickerHarnessView(
                savedDef: savedBCD,
                workingDef: workingBCD,
                revRole: pRev,
                state: stateReady
            ))
            winReady.orderBack(nil)
            defer { winReady.close() }

            try await waitUntil("#6a: Picker renders ordinaryReady while partnerBusy is collapsed") {
                element("workflow-choose-agent-\(ordinaryReady.id)", in: winReady) != nil
                    && element("workflow-choose-agent-\(partnerBusy.id)", in: winReady) == nil
            }
            // Flip partner from .busy to .ready (same AgentID array, same occupancy, same recentRuns).
            stateReady.instances = [partnerReady, ordinaryReady, anchorA]
            try await waitUntil("#6a: Partner becomes visible at top after readiness recovery") {
                element("workflow-choose-agent-\(partnerReady.id)", in: winReady) != nil
            }
            if let searchControl = element("workflow-agent-picker-search", in: winReady) as? NSView {
                winReady.makeFirstResponder(searchControl)
            }
            let returnKey = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: winReady.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            ))
            winReady.sendEvent(returnKey)
            try await waitUntil("#6a: Return selects newly-ready top partner instead of stale old top") {
                stateReady.chosen?.agentID == partnerReady.agentID
            }
            winReady.close()

            // #6b: User-moved highlight is STILL preserved when a busy partner recovers to .ready.
            let stateMoved = PickerHarnessState(instances: [partnerBusy, ordinaryReady, secondOrdinaryReady, anchorA])
            stateMoved.occupancy = .known([])
            stateMoved.recentRuns = [partnerRun]
            let winMoved = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 580, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            winMoved.isReleasedWhenClosed = false
            winMoved.contentView = NSHostingView(rootView: PickerHarnessView(
                savedDef: savedBCD,
                workingDef: workingBCD,
                revRole: pRev,
                state: stateMoved
            ))
            winMoved.orderBack(nil)
            defer { winMoved.close() }

            try await waitUntil("#6b: Both ordinary candidates rendered") {
                element("workflow-choose-agent-\(ordinaryReady.id)", in: winMoved) != nil
                    && element("workflow-choose-agent-\(secondOrdinaryReady.id)", in: winMoved) != nil
            }
            if let searchControl = element("workflow-agent-picker-search", in: winMoved) as? NSView {
                winMoved.makeFirstResponder(searchControl)
            }
            let downArrow = try String(#require(UnicodeScalar(NSDownArrowFunctionKey)))
            let downKey = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.numericPad, .function],
                timestamp: 0,
                windowNumber: winMoved.windowNumber,
                context: nil,
                characters: downArrow,
                charactersIgnoringModifiers: downArrow,
                isARepeat: false,
                keyCode: 125
            ))
            winMoved.sendEvent(downKey)
            try await Task.sleep(for: .milliseconds(50))

            // Partner recovers to .ready and inserts at #1, but user's moved highlight stays on secondOrdinaryReady.
            stateMoved.instances = [partnerReady, ordinaryReady, secondOrdinaryReady, anchorA]
            try await waitUntil("#6b: Partner rendered at top") {
                element("workflow-choose-agent-\(partnerReady.id)", in: winMoved) != nil
            }
            let returnKey2 = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: winMoved.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            ))
            winMoved.sendEvent(returnKey2)
            try await waitUntil("#6b: Return keeps user's moved highlight across readiness recovery") {
                stateMoved.chosen?.agentID == secondOrdinaryReady.agentID
            }
        }

        @Test("Review round 2 #3: Picker refresh skips bound-peer-only runs, hydrates Run 4, ranks exact Reviewer partner B first, and Return chooses B")
        func reviewRound2PickerHydrationExcludesBoundPeersAndSelectsExactPartnerOnReturn() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let roomA = UUID(), roomB = UUID(), roomC = UUID(), roomD = UUID()
            func inst(_ pid: Int32, room: UUID, name: String, pluginID: String, dir: String, readiness: AgentWorkflowReadiness = .ready) -> AgentWorkflowInstance {
                .init(
                    hostID: hostID,
                    pluginID: pluginID,
                    processID: pid,
                    processRuntimeID: "rt-r2-\(pid)",
                    workspacePane: .init(serverID: "s1", sessionID: room, windowID: UUID(), paneID: UUID()),
                    paneID: "%\(pid)",
                    conversationID: "conv-r2-\(pid)",
                    displayName: name,
                    workingDirectory: dir,
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: readiness
                )
            }
            func frameMidY(of id: String, in root: Any) throws -> CGFloat {
                let node = try #require(element(id, in: root))
                let frame = try #require(
                    (node as? NSAccessibilityElementProtocol)?.accessibilityFrame()
                        ?? (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
                )
                return frame.midY
            }
            func label(of id: String, in root: Any) -> String {
                guard let node = element(id, in: root) else { return "" }
                return (attribute("accessibilityLabel", from: node) as? String) ?? ""
            }

            let agentA = inst(851, room: roomA, name: "room-a · a", pluginID: "codex", dir: "/work/shared")
            let busyD1 = inst(852, room: roomB, name: "room-b · d1", pluginID: "claude-code", dir: "/work/shared", readiness: .busy)
            let busyD2 = inst(853, room: roomB, name: "room-b · d2", pluginID: "claude-code", dir: "/work/shared", readiness: .busy)
            let busyD3 = inst(854, room: roomB, name: "room-b · d3", pluginID: "claude-code", dir: "/work/shared", readiness: .busy)
            let agentT = inst(855, room: roomC, name: "room-c · t", pluginID: "codex", dir: "/work/shared")
            // B (exact Reviewer in Run 4) uses "codex", whereas E (Tester in Run 4) matches Reviewer's saved engine "claude-code".
            let agentB = inst(856, room: roomD, name: "room-d · b-rev", pluginID: "codex", dir: "/work/shared")
            let agentE = inst(857, room: roomD, name: "room-d · e-test", pluginID: "claude-code", dir: "/work/shared")
            let savedRev = inst(858, room: roomB, name: "room-b · saved-rev", pluginID: "claude-code", dir: "/work/shared", readiness: .unavailable)
            let allInstances = [agentA, busyD1, busyD2, busyD3, agentT, agentB, agentE, savedRev]

            let rDev = UUID(), rRev = UUID(), rTest = UUID()
            let nDev = AgentWorkflowNode(name: "Dev", agentInstanceID: rDev)
            let nRev = AgentWorkflowNode(name: "Rev", agentInstanceID: rRev)
            let nTest = AgentWorkflowNode(name: "Test", agentInstanceID: rTest)
            var mutableDef = AgentWorkflowDefinition(
                name: "Four Run Picker Budget R2",
                hostID: hostID,
                nodes: [nDev, nRev, nTest],
                edges: [.init(source: nDev.id, target: nRev.id), .init(source: nRev.id, target: nTest.id)],
                entryNodeID: nDev.id
            )
            mutableDef.participants = [
                .init(agentInstanceID: rDev, name: "Developer"),
                .init(agentInstanceID: rRev, name: "Reviewer"),
                .init(agentInstanceID: rTest, name: "Tester"),
            ]
            mutableDef.usesRoles = true
            mutableDef.bind(savedRev.target, to: rRev)
            let def = mutableDef

            func makeRunDef(rev: AgentWorkflowInstance, test: AgentWorkflowInstance) -> AgentWorkflowDefinition {
                var copy = def
                copy.bind(agentA.target, to: rDev)
                copy.bind(rev.target, to: rRev)
                copy.bind(test.target, to: rTest)
                return copy
            }
            let run1Def = makeRunDef(rev: busyD1, test: agentT)
            let run2Def = makeRunDef(rev: busyD2, test: agentT)
            let run3Def = makeRunDef(rev: busyD3, test: agentT)
            let run4Def = makeRunDef(rev: agentB, test: agentE)

            let now = Date()
            func makeSummary(id: UUID, runInstances: [AgentWorkflowInstance], offsetSeconds: TimeInterval) -> AgentWorkflowRunSummary {
                var run = AgentWorkflowRun(
                    id: id,
                    definition: def,
                    instances: runInstances,
                    createdAt: now.addingTimeInterval(-offsetSeconds),
                    authorizationExpiresAt: now.addingTimeInterval(3_600)
                )
                run.status = .completed
                return AgentWorkflowRunSummary(run, includingAgents: true)
            }
            let run1ID = UUID(), run2ID = UUID(), run3ID = UUID(), run4ID = UUID()
            let runDefsByID: [UUID: AgentWorkflowDefinition] = [
                run1ID: run1Def,
                run2ID: run2Def,
                run3ID: run3Def,
                run4ID: run4Def,
            ]
            let summaries = [
                makeSummary(id: run1ID, runInstances: [agentA, busyD1, agentT], offsetSeconds: 10),
                makeSummary(id: run2ID, runInstances: [agentA, busyD2, agentT], offsetSeconds: 20),
                makeSummary(id: run3ID, runInstances: [agentA, busyD3, agentT], offsetSeconds: 30),
                makeSummary(id: run4ID, runInstances: [agentA, agentB, agentE], offsetSeconds: 40),
            ]

            let fetchedRunIDs = LockIsolated<[UUID]>([])
            let submittedBindings = LockIsolated<[UUID: AgentWorkflowTarget]?>(nil)
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = def
                case .catalog:
                    response.instances = .init(items: allInstances, nextOffset: nil)
                case .runs:
                    response.runs = .init(items: summaries, nextOffset: nil)
                case let .runDefinition(id):
                    fetchedRunIDs.withValue { $0.append(id) }
                    response.definition = runDefsByID[id]
                case .attachments:
                    response.attachments = []
                case .launchCatalog:
                    response.launchCatalog = .init(engines: [], sessions: [])
                case let .start(_, _, reqID, expiresAt, _, roleBindings, _, _, _, _, _, _, _):
                    submittedBindings.setValue(roleBindings)
                    let started = AgentWorkflowRun(id: reqID, definition: def, instances: [agentA], createdAt: Date(), authorizationExpiresAt: expiresAt)
                    response.run = .init(started, currentInstances: [agentA])
                default:
                    break
                }
                return response
            }

            let nav = AgentWorkflowNavigation()
            let win = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: def.id,
                initialActiveRuns: [],
                preboundAgent: agentA.target,
                navigation: nav,
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: allInstances)).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            win.orderBack(nil)
            defer { win.close() }

            try await waitUntil("Initial 3-role Start loaded with Tester bound to T and Reviewer button ready") {
                element("workflow-role-agent-\(rRev)", in: win).map(isEnabled) == true
                    && element("workflow-role-status-\(rTest)", in: win) != nil
            }
            // Clear preload fetches so we assert strictly what Picker refresh hydrates.
            fetchedRunIDs.setValue([])

            _ = try press(#require(element("workflow-role-agent-\(rRev)", in: win)))
            try await waitUntil("Picker refresh skips Run 1-3 (only bound A/T ready), hydrates Run 4, and places exact partner B above E") {
                fetchedRunIDs.value == [run4ID]
                    && win.sheets.contains { sheet in
                        guard
                            element("workflow-choose-agent-\(agentB.id)", in: sheet) != nil,
                            element("workflow-choose-agent-\(agentE.id)", in: sheet) != nil else { return false }
                        let bLabel = label(of: "workflow-choose-agent-\(agentB.id)", in: sheet)
                        let bY = (try? frameMidY(of: "workflow-choose-agent-\(agentB.id)", in: sheet)) ?? 0
                        let eY = (try? frameMidY(of: "workflow-choose-agent-\(agentE.id)", in: sheet)) ?? 0
                        return bLabel.contains("Recent partner") && bY > eY
                    }
            }

            let revSheet = try #require(win.sheets.first { element("workflow-choose-agent-\(agentB.id)", in: $0) != nil })
            if let searchControl = element("workflow-agent-picker-search", in: revSheet) as? NSView {
                revSheet.makeFirstResponder(searchControl)
            }
            let returnKey = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: revSheet.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            ))
            revSheet.sendEvent(returnKey)
            try await waitUntil("Return dismisses Picker sheet") { win.sheets.isEmpty }

            _ = try press(#require(element("workflow-start-confirm", in: win)))
            try await waitUntil("Start submits exact Reviewer partner B alongside Dev A and Tester T") {
                submittedBindings.value?[rDev] == agentA.target
                    && submittedBindings.value?[rRev] == agentB.target
                    && submittedBindings.value?[rTest] == agentT.target
            }
        }
    }
#endif
