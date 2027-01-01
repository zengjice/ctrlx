import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
struct AgentWorkflowNavigationTests {
    @MainActor
    final private class Fixture {
        let hostID = UUID()
        var instance: AgentWorkflowInstance
        var startContinuation: CheckedContinuation<AgentWorkflowResponse, any Error>?
        var startRequests: [ManageAgentWorkflows.Operation] = []

        init() {
            self.instance = .init(
                hostID: hostID, pluginID: "codex", processID: 123, processRuntimeID: "123:start",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%1", conversationID: "native", displayName: "work · Developer", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }

        func makeRun(status: AgentWorkflowRunStatus = .running) -> AgentWorkflowRun {
            let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instance.id)
            let definition = AgentWorkflowDefinition(name: "Work", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [instance], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            run.status = status
            return run
        }

        var endpoint: AgentWorkflowEndpoint {
            .init(id: "pair", name: "Host", connected: { true }, supported: { true }) { request in
                #expect(request.expectedHostID == nil || request.expectedHostID == self.hostID)
                var response = AgentWorkflowResponse(hostID: self.hostID)
                switch request.operation {
                case .start:
                    self.startRequests.append(request.operation)
                    return try await withCheckedThrowingContinuation { self.startContinuation = $0 }
                default: Issue.record("Unexpected workflow navigation request")
                }
                return response
            }
        }
    }

    @Test
    func workflowNotificationSelectsExactHostAndRunWithoutAnAgentLookup() {
        let target = AgentWorkflowNotificationTarget(hostID: UUID(), runID: UUID(), eventID: UUID())
        let navigation = AgentWorkflowNavigation()
        navigation.path = [.host("other")]
        navigation.open(target, route: "office")
        #expect(navigation.isPresented)
        #expect(navigation.path == [.host("office"), .run(route: "office", hostID: target.hostID, id: target.runID)])
    }

    @Test(arguments: ["local", "office", "hk"])
    func hostToolbarReplacesPreviousDestinationAndKeepsHostPickerReachable(route: String) {
        let navigation = AgentWorkflowNavigation()
        navigation.open(.init(hostID: UUID(), runID: UUID(), eventID: UUID()), route: "previous-host")
        navigation.openHost(route: route)
        #expect(navigation.isPresented)
        #expect(navigation.path == [.host(route)])

        navigation.path.removeLast()
        #expect(navigation.path.isEmpty)
        navigation.path.append(.host("chosen-by-user"))
        #expect(navigation.path == [.host("chosen-by-user")])
        navigation.isPresented = false
        navigation.openHost(route: route)
        #expect(navigation.isPresented && navigation.path == [.host(route)])
    }

    @Test(arguments: ["rejected", "missing", "timeout", "accepted"])
    func startDistinguishesHostRefusalFromUnconfirmedOutcome(outcome: String) async throws {
        let fixture = Fixture(), navigation = AgentWorkflowNavigation()
        let run = fixture.makeRun()
        navigation.path = [.host("pair")]
        let rejection = AgentWorkflowStartRejection("Occupied", conflicts: [.init(run: .init(run), agentNames: [fixture.instance.displayName])])
        let endpoint = AgentWorkflowEndpoint(id: "pair", name: "Host", connected: { true }, supported: { true }) { _ in
            if outcome == "timeout" {
                throw URLError(.timedOut)
            }
            var response = AgentWorkflowResponse(hostID: fixture.hostID)
            if outcome != "missing" {
                response.startRejection = rejection
            }
            if outcome == "accepted" {
                response.run = .init(run, currentInstances: [fixture.instance])
            }
            return response
        }
        let attempt = ManageAgentWorkflows.Operation.start(definitionID: run.definition.id, expectedRevision: 1, requestID: run.id, authorizationExpiresAt: run.authorizationExpiresAt, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        do {
            let state = try await navigation.startRun(attempt, endpoint: endpoint, hostID: fixture.hostID, configurationID: run.definition.id)
            #expect(outcome == "accepted" && state.summary.id == run.id)
            #expect(navigation.path.last == .run(route: "pair", hostID: fixture.hostID, id: run.id))
        } catch {
            #expect(outcome != "accepted")
            #expect((error as? AgentWorkflowStartRejection) == (outcome == "rejected" ? rejection : nil))
            #expect(navigation.path == [.host("pair")])
        }
    }

    @Test(arguments: ["host", "configuration", "agent"], ["stay", "back", "switch-host", "other-configuration", "other-agent", "already-away", "cancelled"])
    func delayedStartOnlyNavigatesFromItsOriginalEntry(source: String, scenario: String) async throws {
        let fixture = Fixture(), navigation = AgentWorkflowNavigation()
        let run = fixture.makeRun()
        var originalPath: [AgentWorkflowNavigation.Destination] = [.host("pair")]
        if source == "configuration" {
            originalPath.append(.configuration(route: "pair", hostID: fixture.hostID, id: run.definition.id))
        } else if source == "agent" {
            originalPath.append(.agent(route: "pair", pane: fixture.instance.workspacePane))
        }
        navigation.path = scenario == "already-away" ? [.host("another-pair")] : originalPath
        let attempt = ManageAgentWorkflows.Operation.start(
            definitionID: run.definition.id, expectedRevision: run.definition.revision,
            requestID: run.id, authorizationExpiresAt: run.authorizationExpiresAt,
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let task = Task {
            try await navigation.startRun(attempt, endpoint: fixture.endpoint, hostID: fixture.hostID, configurationID: run.definition.id)
        }
        for _ in 0..<100 where fixture.startContinuation == nil {
            await Task.yield()
        }
        let continuation = try #require(fixture.startContinuation)
        switch scenario {
        case "back": navigation.path = source == "host" ? [] : [.host("pair")]
        case "switch-host": navigation.path = [.host("another-pair")]
        case "other-configuration": navigation.path = [.host("pair"), .configuration(route: "pair", hostID: fixture.hostID, id: UUID())]
        case "other-agent":
            var other = fixture.instance.workspacePane
            other.paneID = UUID()
            navigation.open(for: other, route: "pair")
        case "cancelled": task.cancel()
        default: break
        }
        let pathBeforeConfirmation = navigation.path
        var response = AgentWorkflowResponse(hostID: fixture.hostID)
        response.run = .init(run, currentInstances: [fixture.instance])
        continuation.resume(returning: response)
        let confirmed = try await task.value
        #expect(confirmed.summary.id == run.id && confirmed.summary.status == .running)
        #expect(fixture.startRequests == [attempt])
        #expect(navigation.path == (scenario == "stay"
                ? originalPath + [.run(route: "pair", hostID: fixture.hostID, id: run.id)] : pathBeforeConfirmation))
    }

    @Test
    func agentToolbarOpensItsListWithoutLookingUpOrRememberingARun() {
        let fixture = Fixture(), navigation = AgentWorkflowNavigation()
        let old = fixture.makeRun(status: .completed)
        navigation.open(.init(hostID: fixture.hostID, runID: old.id, eventID: UUID()), route: "another-pair")
        navigation.open(for: fixture.instance.workspacePane, route: "pair")
        #expect(navigation.path == [.host("pair"), .agent(route: "pair", pane: fixture.instance.workspacePane)])
        #expect(navigation.isPresented)
        var replacement = fixture.instance.workspacePane
        replacement.paneID = UUID()
        navigation.open(for: replacement, route: "pair")
        #expect(navigation.path.last == .agent(route: "pair", pane: replacement))
    }

    @Test
    func preferredHostRouteSkipsPickerOnlyWhenHostChoiceIsUnambiguous() {
        #expect(AgentWorkflowNavigation.preferredHostRoute(hosts: []) == nil)
        #expect(AgentWorkflowNavigation.preferredHostRoute(hosts: [("solo-offline", false)]) == "solo-offline")
        #expect(AgentWorkflowNavigation.preferredHostRoute(hosts: [("solo-online", true)]) == "solo-online")
        #expect(AgentWorkflowNavigation.preferredHostRoute(hosts: [("office", false), ("home", true)]) == "home")
        #expect(AgentWorkflowNavigation.preferredHostRoute(hosts: [("office", true), ("home", true)]) == nil)
        #expect(AgentWorkflowNavigation.preferredHostRoute(hosts: [("office", false), ("home", false)]) == nil)

        let navigation = AgentWorkflowNavigation()
        navigation.openPreferredHost(hosts: [("office", false), ("home", true)])
        #expect(navigation.isPresented && navigation.path == [.host("home")])
        navigation.openPreferredHost(hosts: [("office", true), ("home", true)])
        #expect(navigation.isPresented && navigation.path.isEmpty)
    }

    @Test
    func workflowEntrySummaryDeduplicatesPanesAndPrioritizesAttention() {
        let hostA = UUID(), hostB = UUID()
        let fixture = Fixture()
        var running = fixture.makeRun(status: .running)
        var pausedAttention = fixture.makeRun(status: .paused)
        var completed = fixture.makeRun(status: .completed)
        let runningStatus1 = AgentWorkflowPaneStatus(run: running, hostID: hostA, needsAttention: false)
        let runningStatus2 = AgentWorkflowPaneStatus(run: running, hostID: hostA, needsAttention: false)
        let attentionStatus = AgentWorkflowPaneStatus(run: pausedAttention, hostID: hostB, needsAttention: true)
        let completedStatus = AgentWorkflowPaneStatus(run: completed, hostID: hostA, needsAttention: true)

        let summary = WorkflowEntrySummary(statuses: [runningStatus1, runningStatus2, attentionStatus, completedStatus])
        #expect(summary.activeCount == 2)
        #expect(summary.attentionCount == 1)
        #expect(summary.hasAttention && summary.hasActive && summary.badgeCount == 1)
        #expect(summary.accessibilityValue == "1 need attention, 2 active")

        let runningOnly = WorkflowEntrySummary(statuses: [runningStatus1, runningStatus2, completedStatus])
        #expect(runningOnly.activeCount == 1 && runningOnly.attentionCount == 0 && !runningOnly.hasAttention && runningOnly.badgeCount == 1)
        #expect(runningOnly.accessibilityValue == "1 active")

        let idle = WorkflowEntrySummary(statuses: [completedStatus])
        #expect(idle.activeCount == 0 && idle.attentionCount == 0 && !idle.hasActive && idle.badgeCount == 0)
        #expect(idle.accessibilityValue == "No active workflows")
        _ = (running, pausedAttention, completed)
    }

    @Test
    func startRunFromTerminalRunReplacesSourceRunDestination() async throws {
        let fixture = Fixture(), navigation = AgentWorkflowNavigation()
        let oldRun = fixture.makeRun(status: .completed)
        let newRun = fixture.makeRun(status: .running)
        navigation.path = [.host("pair"), .run(route: "pair", hostID: fixture.hostID, id: oldRun.id)]
        let endpoint = AgentWorkflowEndpoint(id: "pair", name: "Host", connected: { true }, supported: { true }) { _ in
            var response = AgentWorkflowResponse(hostID: fixture.hostID)
            response.run = .init(newRun, currentInstances: [fixture.instance])
            return response
        }
        let attempt = ManageAgentWorkflows.Operation.start(
            definitionID: newRun.definition.id, expectedRevision: 1,
            requestID: newRun.id, authorizationExpiresAt: newRun.authorizationExpiresAt,
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let started = try await navigation.startRun(
            attempt, endpoint: endpoint, hostID: fixture.hostID,
            configurationID: newRun.definition.id, sourceRunID: oldRun.id
        )
        #expect(started.summary.id == newRun.id)
        #expect(navigation.path == [.host("pair"), .run(route: "pair", hostID: fixture.hostID, id: newRun.id)])
    }

    @Test
    func prebindingFirstRoleBindsExistingTemplateRoleOrCreatesDefaultRole() throws {
        let hostID = UUID()
        let target = AgentWorkflowTarget(hostID: hostID, windowID: UUID(), paneID: UUID())

        let template = try AgentWorkflowScenario.bugfix.definition(hostID: hostID)
        let boundTemplate = template.prebindingFirstRole(to: target)
        #expect(boundTemplate.agents.count == template.agents.count)
        let firstTemplateRole = try #require(boundTemplate.agents.first)
        #expect(boundTemplate.agentTargets?[firstTemplateRole.id] == target)

        let blank = AgentWorkflowDefinition(name: "", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID())
        let boundBlank = blank.prebindingFirstRole(to: target)
        #expect(boundBlank.agents.count == 1)
        let firstBlankRole = try #require(boundBlank.agents.first)
        #expect(boundBlank.agentTargets?[firstBlankRole.id] == target)
    }

    @Test
    func explicitPathNavigationPreservesTargetWhilePreferredHostResetsStaleDetail() {
        let hostID = UUID(), runID = UUID(), configID = UUID()
        let navigation = AgentWorkflowNavigation()

        let runPath: [AgentWorkflowNavigation.Destination] = [.host("office"), .run(route: "office", hostID: hostID, id: runID)]
        navigation.open(path: runPath)
        #expect(navigation.isPresented && navigation.path == runPath)

        let configPath: [AgentWorkflowNavigation.Destination] = [.host("office"), .configuration(route: "office", hostID: hostID, id: configID)]
        navigation.open(path: configPath)
        #expect(navigation.isPresented && navigation.path == configPath)

        // Generic entry resets any previously opened detail for both single-host and multi-host setups.
        navigation.openPreferredHost(hosts: [("office", true)])
        #expect(navigation.isPresented && navigation.path == [.host("office")])

        navigation.open(path: runPath)
        navigation.openPreferredHost(hosts: [("office", true), ("home", true)])
        #expect(navigation.isPresented && navigation.path.isEmpty)
    }

    @Test(arguments: ["empty", "host", "other-run", "other-config", "switched-away"])
    func splitSidebarStartOpensNewRunUnlessUserSwitchedSelection(scenario: String) async throws {
        let fixture = Fixture(), navigation = AgentWorkflowNavigation()
        let oldRun = fixture.makeRun(status: .completed)
        let newRun = fixture.makeRun(status: .running)
        switch scenario {
        case "empty": navigation.path = []
        case "host": navigation.path = [.host("pair")]
        case "other-run": navigation.path = [.host("pair"), .run(route: "pair", hostID: fixture.hostID, id: oldRun.id)]
        case "other-config": navigation.path = [.host("pair"), .configuration(route: "pair", hostID: fixture.hostID, id: UUID())]
        case "switched-away": navigation.path = [.host("pair"), .run(route: "pair", hostID: fixture.hostID, id: oldRun.id)]
        default: break
        }
        let attempt = ManageAgentWorkflows.Operation.start(
            definitionID: newRun.definition.id, expectedRevision: 1,
            requestID: newRun.id, authorizationExpiresAt: newRun.authorizationExpiresAt,
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let task = Task {
            try await navigation.startRun(
                attempt,
                endpoint: fixture.endpoint,
                hostID: fixture.hostID,
                configurationID: newRun.definition.id,
                fromSplitSidebar: true
            )
        }
        for _ in 0..<100 where fixture.startContinuation == nil {
            await Task.yield()
        }
        let continuation = try #require(fixture.startContinuation)
        let switchedPath: [AgentWorkflowNavigation.Destination] = [.host("pair"), .run(route: "pair", hostID: fixture.hostID, id: UUID())]
        if scenario == "switched-away" {
            navigation.path = switchedPath
        }
        var response = AgentWorkflowResponse(hostID: fixture.hostID)
        response.run = .init(newRun, currentInstances: [fixture.instance])
        continuation.resume(returning: response)
        _ = try await task.value
        let expected: [AgentWorkflowNavigation.Destination] = scenario == "switched-away"
            ? switchedPath
            : [.host("pair"), .run(route: "pair", hostID: fixture.hostID, id: newRun.id)]
        #expect(navigation.path == expected)
    }
}
