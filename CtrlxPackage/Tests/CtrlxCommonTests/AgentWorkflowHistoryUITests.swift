#if os(macOS)
    import AppKit
    import Clocks
    import CryptoKit
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    @Suite(.serialized)
    struct AgentWorkflowHistoryUITests {
        @Test(arguments: ["available", "running", "paused", "finishing", "shared-agent", "rebound", "legacy"])
        func agentWorkflowListFiltersMembershipAndKeepsRunReservations(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), clock = TestClock(), navigation = AgentWorkflowNavigation()
            func instance(_ pid: Int32) -> AgentWorkflowInstance {
                .init(
                    hostID: hostID,
                    pluginID: "codex",
                    processID: pid,
                    processRuntimeID: "runtime-\(pid)",
                    workspacePane: .init(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(pid)",
                    conversationID: "native-\(pid)",
                    displayName: "Agent \(pid)",
                    workingDirectory: "/work",
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: .ready
                )
            }
            let a = instance(1), b = instance(2), instances = [a, b]
            func definition(_ name: String, agents: [AgentWorkflowInstance]) -> AgentWorkflowDefinition {
                let nodes = agents.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id) }
                return AgentWorkflowDefinition(
                    name: name,
                    hostID: hostID,
                    nodes: nodes,
                    edges: zip(nodes, nodes.dropFirst()).map { .init(source: $0.0.id, target: $0.1.id) },
                    entryNodeID: nodes[0].id
                )
                .resolvingAgents(in: agents)
            }
            let primary = definition("Primary workflow", agents: [a])
            let secondary = definition("Second workflow", agents: mode == "shared-agent" ? [a, b] : [a])
            let unrelated = definition("Other Agent workflow", agents: [b])
            var foreign = definition("Other Host workflow", agents: [a])
            foreign.agentTargets = [a.id: .init(hostID: UUID(), windowID: a.workspacePane.windowID, paneID: a.workspacePane.paneID)]
            let definitions = [primary, secondary, unrelated, foreign]
            var active = AgentWorkflowRun(
                definition: mode == "shared-agent" ? unrelated : primary,
                instances: mode == "shared-agent" || mode == "rebound" ? [b] : [a],
                createdAt: Date(),
                authorizationExpiresAt: Date().addingTimeInterval(3_600)
            )
            active.status = mode == "paused" ? .paused : mode == "finishing" ? .finishing : mode == "available" || mode == "legacy" ? .completed : .running
            var runs = [active]
            var reads = 0, starts = 0, saves = 0
            let endpoint = AgentWorkflowEndpoint(id: "agent-list", name: "Private Host", connected: { true }, supported: { true }) { request in
                #expect(request.expectedHostID == nil || request.expectedHostID == hostID)
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .terminal:
                    let matches = runs.reversed().filter { $0.instances.contains { $0.workspacePane.isSamePane(as: a.workspacePane) } }
                    if let selected = matches.first(where: { !$0.status.isTerminal }) ?? matches.first {
                        response.run = .init(selected, currentInstances: instances)
                    }
                case .definitions:
                    reads += 1
                    response.definitions = .init(items: definitions.map { .init($0, includingAgents: mode != "legacy") }, nextOffset: nil)
                case .runs: response.runs = .init(items: runs.map { .init($0, includingAgents: mode != "legacy") }, nextOffset: nil)
                case let .run(id):
                    guard let found = runs.first(where: { $0.id == id }) else {
                        Issue.record("Unexpected run lookup: \(id)")
                        return response
                    }
                    response.run = .init(found, currentInstances: instances)
                case let .definition(id):
                    #expect(id == primary.id || id == unrelated.id)
                    response.definition = id == unrelated.id ? unrelated : primary
                case .catalog: response.instances = .init(items: instances, nextOffset: nil)
                case .roomCatalog, .launchCatalog: break
                case let .save(definition, expectedRevision, _):
                    #expect(definition.id == primary.id && expectedRevision == primary.revision)
                    saves += 1
                    response.definition = definition
                case let .start(id, _, _, _, _, _, _, _, _, _, _, _, _):
                    #expect(id == primary.id)
                    starts += 1
                    let started = AgentWorkflowRun(definition: primary, instances: [a], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                    runs.append(started)
                    active = started
                    response.run = .init(started, currentInstances: instances)
                default: Issue.record("Listing workflows must not read full configurations or start work without a click")
                }
                return response
            }
            navigation.open(for: a.workspacePane, route: endpoint.id)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(endpoint: endpoint, pane: a.workspacePane, navigation: navigation, openAgent: { _ in }, createAgent: nil)
            }.environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: instances)).environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            let primaryID = "workflow-agent-start-\(primary.id)", secondaryID = "workflow-agent-start-\(secondary.id)", unrelatedID = "workflow-agent-start-\(unrelated.id)"
            try await waitUntil {
                element(primaryID, in: window) != nil
                    && element(secondaryID, in: window) != nil
                    && element(unrelatedID, in: window) != nil
            }
            if mode == "legacy" {
                // Legacy Hosts omit `agentIDs` on list items, but `.terminal(pane)` still resolves
                // the current run and all Host workflows remain available to start.
                #expect(element("workflow-agent-recent-\(active.id)", in: window) != nil)
                #expect(try isEnabled(#require(element(primaryID, in: window))))
                #expect(try isEnabled(#require(element(unrelatedID, in: window))))
                #expect(starts == 0)
                return
            }
            hosting.layoutSubtreeIfNeeded()
            func buttonFrame(_ identifier: String) throws -> CGRect {
                let button = try #require(element(identifier, in: window))
                let selector = NSSelectorFromString("accessibilityFrame")
                let implementation = try #require(button.method(for: selector))
                return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(button, selector)
            }
            let primaryFrame = try buttonFrame(primaryID), secondaryFrame = try buttonFrame(secondaryID), unrelatedFrame = try buttonFrame(unrelatedID)
            let primaryEditFrame = try buttonFrame("workflow-agent-edit-\(primary.id)"), secondaryEditFrame = try buttonFrame("workflow-agent-edit-\(secondary.id)")
            #expect(primaryEditFrame.height >= 44 && secondaryEditFrame.height >= 44)
            #expect(!primaryEditFrame.intersects(secondaryEditFrame), "Adjacent workflow rows must fully contain their edit buttons")
            // Assigned workflows appear before unrelated Host workflows.
            #expect(primaryFrame.minY > unrelatedFrame.minY || primaryFrame.maxY > unrelatedFrame.maxY)
            let occupied = ["running", "paused", "finishing"].contains(mode)
            // Start row stays enabled across all active-run modes, showing non-blocking status hints.
            #expect(try isEnabled(#require(element(primaryID, in: window))))
            #expect(try isEnabled(#require(element(secondaryID, in: window))))
            #expect(try isEnabled(#require(element(unrelatedID, in: window))))
            #expect(!containsText("Start unavailable", in: window))
            let primaryRow = try #require(element(primaryID, in: window))
            let secondaryRow = try #require(element(secondaryID, in: window))
            let unrelatedRow = try #require(element(unrelatedID, in: window))
            let foreignRow = try #require(element("workflow-agent-start-\(foreign.id)", in: window))
            #expect(containsText("Assigned", in: primaryRow))
            #expect(containsText("Assigned", in: secondaryRow))
            #expect(!containsText("Assigned", in: unrelatedRow))
            #expect(!containsText("Assigned", in: foreignRow))
            if occupied {
                #expect(containsText("Active run · \(active.status.title)", in: primaryRow))
                #expect(containsText("Default Agent in use by Primary workflow · \(active.status.title)", in: secondaryRow))
            } else if mode == "shared-agent" {
                #expect(containsText("1 steps", in: primaryRow))
                #expect(!containsText("Default Agent in use", in: primaryRow))
                #expect(containsText("Default Agent in use by Other Agent workflow · Running", in: secondaryRow))
                #expect(containsText("Active run · Running", in: unrelatedRow))
            } else if mode == "rebound" {
                #expect(containsText("Active run · Running", in: primaryRow))
                #expect(!containsText("Default Agent in use", in: primaryRow))
                #expect(containsText("1 steps", in: secondaryRow))
            } else {
                #expect(containsText("1 steps", in: primaryRow))
                #expect(!containsText("in use", in: primaryRow))
                #expect(!containsText("Active run", in: primaryRow))
            }
            #expect(starts == 0)
            if mode == "available" || mode == "paused" {
                let edit = try #require(element("workflow-agent-edit-\(primary.id)", in: window))
                #expect(isEnabled(edit))
                _ = press(edit)
                let save = try await waitForElement("workflow-editor-save")
                #expect(starts == 0)
                _ = press(save)
                try await waitUntil { saves == 1 && window.sheets.isEmpty }
                #expect(starts == 0)
            }
            if ["available", "paused", "running"].contains(mode), let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"] {
                hosting.layoutSubtreeIfNeeded()
                let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("agent-workflows-\(mode).png"))
            }
            if occupied {
                let current = try #require(element("workflow-agent-run-\(active.id)", in: window))
                #expect(isEnabled(current))
                _ = press(current)
                #expect(navigation.path.last == .run(route: endpoint.id, hostID: hostID, id: active.id))
            } else {
                #expect(element("workflow-agent-run-\(active.id)", in: window) == nil)
                if mode == "available" {
                    #expect(element("workflow-agent-recent-\(active.id)", in: window) != nil)
                    #expect(element("workflow-agent-control", in: window) == nil)
                }
            }
            if mode == "available" || mode == "rebound" {
                let priorRunID = active.id
                _ = try press(#require(element(primaryID, in: window)))
                let confirm = try await waitForElement("workflow-start-confirm")
                try await waitUntil("Prebound start enabled") { isEnabled(confirm) }
                #expect(starts == 0)
                _ = press(confirm)
                try await waitUntil { starts == 1 && window.sheets.isEmpty }
                #expect(active.id != priorRunID)
                #expect(runs.map(\.id) == [priorRunID, active.id])
                #expect(navigation.path.last == .run(route: endpoint.id, hostID: hostID, id: active.id))
            } else {
                runs[0].status = .ended
                active.status = .ended
                let previous = reads
                await #expect(throws: (any Error).self) { try await clock.checkSuspension() }
                await clock.advance(by: .seconds(5))
                try await waitUntil {
                    reads > previous
                        && element(primaryID, in: window).map(isEnabled) == true
                        && element(secondaryID, in: window).map(isEnabled) == true
                        && !containsText("Default Agent in use", in: window)
                        && !containsText("Active run", in: window)
                }
            }
        }

        @Test
        func agentWorkflowListConcurrentStartRebindingClearsRejectionAndPreservesRunOwnership() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), clock = TestClock(), navigation = AgentWorkflowNavigation()
            func instance(_ pid: Int32) -> AgentWorkflowInstance {
                .init(
                    hostID: hostID,
                    pluginID: "codex",
                    processID: pid,
                    processRuntimeID: "runtime-\(pid)",
                    workspacePane: .init(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(pid)",
                    conversationID: "native-\(pid)",
                    displayName: "Agent \(pid)",
                    workingDirectory: "/work",
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: .ready
                )
            }
            let a = instance(1), b = instance(2), c = instance(3)
            let instances = [a, b, c]
            let roleID = UUID()
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var primary = AgentWorkflowDefinition(
                name: "Main Feature",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                participants: [.init(agentInstanceID: roleID, name: "Developer")]
            )
            primary.usesRoles = true
            primary.bind(a.target, to: roleID)
            primary = primary.resolvingAgents(in: instances)
            let savedPrimary = primary

            // D1: Seed TWO active runs of `primary` — a newer rebound run on Agent C and an older run reserving
            // default Agent A. Default-Agent reservation must win priority over same-definition active run.
            let reservingRun = AgentWorkflowRun(
                definition: primary,
                instances: [a],
                createdAt: Date(timeIntervalSince1970: 1_000),
                authorizationExpiresAt: Date().addingTimeInterval(3_600)
            )
            var reboundDefinition = primary
            reboundDefinition.bind(c.target, to: roleID)
            let reboundRun = AgentWorkflowRun(
                definition: reboundDefinition,
                instances: [c],
                createdAt: Date(timeIntervalSince1970: 2_000),
                authorizationExpiresAt: Date().addingTimeInterval(3_600)
            )
            var runs: [AgentWorkflowRun] = [reservingRun, reboundRun]
            var startRequests = 0
            var createdRunID: UUID?
            let endpoint = AgentWorkflowEndpoint(id: "concurrent-agent-list", name: "Office", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .terminal:
                    let matches = runs.reversed().filter { $0.instances.contains { $0.workspacePane.isSamePane(as: a.workspacePane) } }
                    if let selected = matches.first(where: { !$0.status.isTerminal }) ?? matches.first {
                        response.run = .init(selected, currentInstances: instances)
                    }
                case .definitions:
                    response.definitions = .init(items: [.init(primary, includingAgents: true)], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: runs.map { .init($0, includingAgents: true) }, nextOffset: nil)
                case let .run(id):
                    guard let found = runs.first(where: { $0.id == id }) else { throw AgentWorkflowError("Run not found") }
                    response.run = .init(found, currentInstances: instances)
                case let .definition(id):
                    #expect(id == primary.id)
                    response.definition = primary
                case .catalog:
                    response.instances = .init(items: instances, nextOffset: nil)
                case let .roomCatalog(requestedRoomID):
                    response.roomCatalog = .init(roomID: requestedRoomID, instances: instances, hosts: [])
                case let .start(id, expectedRevision, requestID, expiresAt, initialInput, roleBindings, roleLaunchSpecs, _, _, _, _, _, _):
                    #expect(id == primary.id && expectedRevision == primary.revision)
                    startRequests += 1
                    var effective = primary
                    if let initialInput {
                        effective.initialInput = initialInput
                    }
                    effective = try effective.applyingRoleOverrides(bindings: roleBindings, launchSpecs: roleLaunchSpecs)
                    effective = effective.resolvingAgents(in: instances)
                    let bound = effective.agents.compactMap { effective.instance(for: $0.id, in: instances) }
                    let conflicts = runs.compactMap { existing -> AgentWorkflowStartRejection.Conflict? in
                        guard !existing.status.isTerminal else { return nil }
                        let overlapping = existing.instances.filter { live in bound.contains(where: { $0.agentID == live.agentID }) }
                        guard !overlapping.isEmpty else { return nil }
                        return .init(run: .init(existing, includingAgents: false, includingInitialTask: false), agentNames: overlapping.map(\.displayName))
                    }
                    if !conflicts.isEmpty {
                        response.startRejection = AgentWorkflowStartRejection("These Agents already belong to an unfinished workflow.", conflicts: conflicts)
                    } else {
                        let started = AgentWorkflowRun(
                            id: requestID,
                            definition: effective,
                            instances: bound,
                            createdAt: Date(timeIntervalSince1970: 3_000),
                            authorizationExpiresAt: expiresAt
                        )
                        runs.append(started)
                        createdRunID = started.id
                        response.run = .init(started, currentInstances: instances)
                    }
                case .launchCatalog:
                    break
                default:
                    Issue.record("Unexpected operation: \(request.operation)")
                }
                return response
            }

            navigation.open(for: a.workspacePane, route: endpoint.id)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 960), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(endpoint: endpoint, pane: a.workspacePane, navigation: navigation, openAgent: { _ in }, createAgent: nil)
            }.environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: instances)).environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            window.orderBack(nil)
            defer { window.close() }

            let startButtonID = "workflow-agent-start-\(primary.id)"
            try await waitUntil("Agent list loads with enabled Start and active-run notice") {
                element(startButtonID, in: window).map(isEnabled) == true
                    && element("workflow-agent-run-\(reservingRun.id)", in: window) != nil
            }
            let primaryRow = try #require(element(startButtonID, in: window))
            #expect(containsText("Active run · Running", in: primaryRow))
            #expect(!containsText("Start unavailable", in: window))

            // Open Start sheet from Agent workflows popover while `primary` already has active runs.
            _ = try press(#require(element(startButtonID, in: window)))
            let confirm = try await waitForElement("workflow-start-confirm")
            try await waitUntil("Role displays occupied status") {
                window.sheets.contains { containsText("In use · Running", in: $0) }
            }

            // 1. Submitting without rebinding must reject with conflict link and preserve existing runs.
            _ = press(confirm)
            try await waitUntil("Rejection and conflict link appear") {
                startRequests == 1
                    && window.sheets.contains { element("workflow-start-rejection", in: $0) != nil }
                    && window.sheets.contains { element("workflow-start-conflict-\(reservingRun.id)", in: $0) != nil }
            }
            #expect(runs.count == 2)
            #expect(createdRunID == nil)

            // 2. D2: Re-selecting the SAME occupied Agent A must NOT clear the rejection banner.
            let chooseButton = try await waitForElement("workflow-role-agent-\(roleID)")
            _ = press(chooseButton)
            let showUnavailable = try await waitForElement("workflow-agent-picker-toggle-unavailable")
            _ = press(showUnavailable)
            let sameAgentOption = try await waitForElement("workflow-choose-agent-\(a.id)")
            _ = press(sameAgentOption)
            try await Task.sleep(for: .milliseconds(80))
            #expect(window.sheets.contains { element("workflow-start-rejection", in: $0) != nil })

            // 3. D2: Rebinding to FREE Agent B immediately clears the stale rejection banner.
            _ = try press(await waitForElement("workflow-role-agent-\(roleID)"))
            let freeAgentOption = try await waitForElement("workflow-choose-agent-\(b.id)")
            _ = press(freeAgentOption)
            try await waitUntil("Rebinding to another Agent clears stale rejection") {
                !window.sheets.contains { element("workflow-start-rejection", in: $0) != nil }
            }

            // 4. D4: Submitting starts a new concurrent run on Agent B while preserving old runs & saved config.
            _ = try press(await waitForElement("workflow-start-confirm"))
            try await waitUntil("New concurrent run starts and sheet dismisses") {
                startRequests == 2 && createdRunID != nil && window.sheets.isEmpty
            }
            let newRunID = try #require(createdRunID)
            #expect(newRunID != reservingRun.id && newRunID != reboundRun.id)
            #expect(runs.map(\.id) == [reservingRun.id, reboundRun.id, newRunID])
            #expect(runs.allSatisfy { $0.status == .running })
            #expect(primary == savedPrimary)
            #expect(navigation.path.last == .run(route: endpoint.id, hostID: hostID, id: newRunID))

            // 5. D4: Agent A's own Current run remains `reservingRun` after refresh (not hijacked by `newRunID` on Agent B).
            try await waitUntil("Agent A still displays its own active run") {
                element("workflow-agent-run-\(reservingRun.id)", in: window) != nil
                    && element("workflow-agent-run-\(newRunID)", in: window) == nil
            }
        }

        @Test
        func agentPanelIgnoresARefreshThatArrivesAfterPause() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), pane = WorkspacePaneIdentity(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let instance = workflowInstance(hostID: hostID, pane: pane)
            let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instance.id)
            let definition = AgentWorkflowDefinition(name: "Pause fixture", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [instance], createdAt: Date(), authorizationExpiresAt: .distantFuture)
            var reads = 0
            var pending: CheckedContinuation<Void, Never>?
            let endpoint = AgentWorkflowEndpoint(id: "refresh-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run:
                    reads += 1
                    response.run = .init(run, currentInstances: [instance])
                    if reads == 2 {
                        await withCheckedContinuation { pending = $0 }
                    }
                case let .pause(id, revision):
                    #expect(id == run.id && revision == run.revision)
                    run.status = .paused
                    run.revision += 1
                    response.run = .init(run, currentInstances: [instance])
                default: Issue.record("Unexpected panel request")
                }
                return response
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 600), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(endpoint: endpoint, pane: pane, navigation: .init(), openAgent: { _ in }, createAgent: nil)
            }.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { pending?.resume()
                window.close()
            }
            try await waitUntil {
                element("workflow-agent-control", in: window) != nil
                    && element("workflow-agent-refresh", in: window).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-agent-refresh", in: window)))
            try await waitUntil { pending != nil }
            _ = try press(#require(element("workflow-agent-control", in: window)))
            try await waitUntil { run.status == .paused }
            pending?.resume()
            pending = nil
            try await waitUntil { element("workflow-agent-refresh", in: window).map(isEnabled) == true }
            #expect(try attribute("accessibilityValue", from: #require(element("workflow-agent-control", in: window))) as? String == "Paused")
            #expect(reads == 3)
        }

        @Test(arguments: [false, true], ["idle", "running", "paused", "completed", "ended"])
        func terminalToolbarAlwaysOpensWorkflowList(customAction: Bool, status: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), pane = WorkspacePaneIdentity(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let navigation = AgentWorkflowNavigation()
            let node = AgentWorkflowNode(name: "Review", content: .init(text: "Task"))
            let definition = AgentWorkflowDefinition(name: "Fixture", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            run.status = AgentWorkflowRunStatus(rawValue: status) ?? .running
            var opened = false
            let endpoint = AgentWorkflowEndpoint(id: "toolbar", name: "Host", connected: { true }, supported: { true }) { request in
                #expect(request.operation == .terminal(pane))
                var response = AgentWorkflowResponse(hostID: hostID)
                response.run = status == "idle" ? nil : .init(run, currentInstances: [])
                return response
            }
            let callback: (() -> Void)? = customAction ? { opened = true } : nil
            let view = AgentWorkflowControlButton(endpoint: endpoint, pane: pane, openWorkflows: callback)
                .environment(\.agentWorkflowNavigation, customAction ? nil : navigation).environment(\.scenePhase, .active)
                .dependency(\.continuousClock, TestClock())
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 480, height: 200), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.orderBack(nil)
            defer { window.close() }
            try await waitUntil { element("workflow-terminal-list", in: window) != nil }
            let button = try #require(element("workflow-terminal-list", in: window))
            #expect(element("workflow-terminal-status", in: window) == nil)
            #expect(element("workflow-terminal-control", in: window) == nil)
            #expect(isEnabled(button))
            _ = press(button)
            #expect(customAction ? opened : navigation.path == [.host(endpoint.id), .agent(route: endpoint.id, pane: pane)])
        }

        private struct PopoverFixture: View {
            let endpoint: AgentWorkflowEndpoint
            let pane: WorkspacePaneIdentity
            var toolbar = false
            @State private var navigation = AgentWorkflowNavigation()
            @State private var showing = false

            var body: some View {
                if toolbar {
                    NavigationStack { Color.clear }
                        .toolbar {
                            ToolbarItemGroup(placement: .primaryAction) {
                                button
                                Button { } label: { Symbols.noteText.image }
                                Button { } label: { Symbols.plus.image }
                            }
                        }
                } else {
                    button.padding(30)
                }
            }

            private var button: some View {
                AgentWorkflowControlButton(endpoint: endpoint, pane: pane) {
                    if !showing {
                        navigation.open(for: pane, route: endpoint.id)
                    }
                    showing.toggle()
                }
                .popover(isPresented: $showing, arrowEdge: .bottom) {
                    AgentWorkflowsView(endpoints: { [endpoint] }, openAgent: { _, _ in }, close: { showing = false }, navigation: navigation)
                        .frame(minWidth: 560, minHeight: 480)
                        .frame(width: 560, height: 600)
                }
            }
        }

        @Test(arguments: [false, true], [AgentWorkflowRunStatus.running, .paused, .completed])
        func agentPopoverRowsFitTheirContent(toolbar: Bool, status: AgentWorkflowRunStatus) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), pane = WorkspacePaneIdentity(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let instance = workflowInstance(hostID: hostID, pane: pane)
            let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instance.id)
            let definition = AgentWorkflowDefinition(name: "Agent workflow row fixture", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id).resolvingAgents(in: [instance])
            var run = AgentWorkflowRun(definition: definition, instances: [instance], createdAt: Date(), authorizationExpiresAt: .distantFuture)
            run.status = status
            var retry: AgentWorkflowRetryStatus?
            if status == .paused {
                run.issue = #"generating and executing: request failed: Post "https://api.example.org/v1internal:streamGenerateContent?alt=sse": EOF"#
                retry = toolbar ? .init("Automatic retry 1/3", notBefore: Date().addingTimeInterval(10))
                    : .init("The matching retry rule is disabled for this Agent on the Host.")
            }
            let endpoint = AgentWorkflowEndpoint(id: "row-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .terminal,
                     .run: response.run = .init(run, currentInstances: [instance], automaticRetry: retry)
                case .definitions:
                    try await Task.sleep(for: .milliseconds(150))
                    response.definitions = .init(items: [.init(definition, includingAgents: true)], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(run, includingAgents: true)], nextOffset: nil)
                default: Issue.record("Unexpected row fixture request")
                }
                return response
            }
            let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 700, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: PopoverFixture(endpoint: endpoint, pane: pane, toolbar: toolbar)
                .environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }
            _ = try press(#require(element("workflow-terminal-list", in: window)))
            let editID = "workflow-agent-edit-\(definition.id)"
            _ = try await waitForElement(editID)
            let popover = try #require(NSApp.windows.first { $0.isVisible && element(editID, in: $0) != nil })
            let content = try #require(popover.contentView)
            content.layoutSubtreeIfNeeded()
            if let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"], let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("agent-rows-\(toolbar)-\(status.rawValue).png"))
            }
            func table(in view: NSView) -> NSTableView? {
                (view as? NSTableView) ?? view.subviews.lazy.compactMap { table(in: $0) }.first
            }
            let list = try #require(table(in: content))
            let runID = "workflow-agent-\(status.isTerminal ? "recent" : "run")-\(run.id)"
            for identifier in [runID, editID] {
                let row = try #require((0..<list.numberOfRows).first { index in
                    list.rowView(atRow: index, makeIfNecessary: true).map { element(identifier, in: $0) != nil } == true
                })
                #expect(list.rect(ofRow: row).height >= 56, "The actual list row must contain its multiline label and control: \(identifier)")
                if identifier == runID, let retry {
                    let button = try #require(element(runID, in: content))
                    let label = try #require(attribute("accessibilityLabel", from: button) as? String)
                    #expect(label.contains(retry.message) && label.contains("request failed"))
                }
            }
        }

        @Test
        func workflowPopoverReopensAndKeepsEditingSeparateFromStarting() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), pane = WorkspacePaneIdentity(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let instance = workflowInstance(hostID: hostID, pane: pane)
            let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instance.id)
            let definition = AgentWorkflowDefinition(name: "Popover workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id).resolvingAgents(in: [instance])
            var saves = 0
            let endpoint = AgentWorkflowEndpoint(id: "popover", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .terminal: break
                case .definitions: response.definitions = .init(items: [.init(definition, includingAgents: true)], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [instance], nextOffset: nil)
                case let .save(value, _, _):
                    saves += 1
                    response.definition = value
                default: Issue.record("Editing in the popover must not start a workflow")
                }
                return response
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 600, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: PopoverFixture(endpoint: endpoint, pane: pane).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }
            for iteration in 1...2 {
                _ = try press(#require(element("workflow-terminal-list", in: window)))
                let edit = try await waitForElement("workflow-agent-edit-\(definition.id)")
                if let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"], let source = NSApp.windows.first(where: { $0.isVisible && element("workflow-agent-edit-\(definition.id)", in: $0) != nil })?.contentView, let bitmap = source.bitmapImageRepForCachingDisplay(in: source.bounds) {
                    source.cacheDisplay(in: source.bounds, to: bitmap)
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("native-popover.png"))
                }
                _ = press(edit)
                let save = try await waitForElement("workflow-editor-save")
                _ = press(save)
                try await waitUntil { saves == iteration }
                _ = try press(#require(element("workflow-terminal-list", in: window)))
                try await waitUntil {
                    !NSApp.windows.contains { $0.isVisible && element("workflow-agent-edit-\(definition.id)", in: $0) != nil }
                }
            }
        }

        private func workflowInstance(hostID: UUID, pane: WorkspacePaneIdentity) -> AgentWorkflowInstance {
            .init(hostID: hostID, pluginID: "codex", processID: 42, processRuntimeID: "42:start", workspacePane: pane, paneID: "%1", conversationID: "native", displayName: "Developer", workingDirectory: "/work", capabilities: .init(maximumInputBytes: 1_000), readiness: .ready)
        }

        private func isEnabled(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            guard let implementation = node.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        @Test(arguments: ["agents", "content", "legacy"], [false, true])
        func runListShowsAgentsWithoutFetchingEachRun(mode: String, completed: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let instances = ["Workspace · Developer", "Workspace · Reviewer"].enumerated().map { index, name in
                AgentWorkflowInstance(
                    hostID: hostID, pluginID: "codex", processID: Int32(100 + index), processRuntimeID: "runtime-\(index)",
                    workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(index)", conversationID: "native-\(index)", displayName: name, workingDirectory: "/work",
                    capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
                )
            }
            let nodes = mode == "agents"
                ? instances.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id) }
                : [AgentWorkflowNode(name: "Brief", content: .init(text: "Task"))]
            let edges = zip(nodes, nodes.dropFirst()).map { AgentWorkflowEdge(source: $0.0.id, target: $0.1.id) }
            let task = mode == "content" ? "" : "# Improve the Workflow Runs list.\n- Keep the original task and line breaks.\n" + String(repeating: "保留任务原文；右侧显示多行，放不下的内容用省略号截断。", count: 30)
            let definition = AgentWorkflowDefinition(name: "Run agents fixture", hostID: hostID, nodes: nodes, edges: edges, entryNodeID: nodes[0].id, initialInput: .init(text: task))
            try definition.validate()
            var run = AgentWorkflowRun(definition: definition, instances: mode == "agents" ? instances : [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            run.status = completed ? .completed : .running
            var summary = AgentWorkflowRunSummary(run)
            if mode == "legacy" {
                var encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(summary)) as? [String: Any])
                encoded.removeValue(forKey: "agentNames")
                encoded.removeValue(forKey: "initialTaskPreview")
                summary = try JSONDecoder().decode(AgentWorkflowRunSummary.self, from: JSONSerialization.data(withJSONObject: encoded))
            }
            let endpoint = AgentWorkflowEndpoint(id: "run-agents-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [summary], nextOffset: nil)
                default: Issue.record("Showing Run agents must use the list summary")
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            navigation.path = [.host(endpoint.id)]
            let hosting = NSHostingView(rootView: AgentWorkflowsView(endpoints: { [endpoint] }, openAgent: { _, _ in }, navigation: navigation)
                .environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            let rowID = "workflow-open-run-\(run.id)"
            let expected = mode == "agents" ? "Agents: Workspace · Developer · Workspace · Reviewer" : mode == "content" ? "Content only" : "Agents unavailable"
            try await waitUntil("Run Agent names") {
                guard let row = element(rowID, in: window) else { return false }
                return containsText(expected, in: row)
            }
            if mode == "agents" {
                let expectedTask = try #require(summary.initialTaskPreview)
                for width in [CGFloat(700), 420] {
                    window.setContentSize(.init(width: width, height: 900))
                    await Task.megaYield()
                    hosting.layoutSubtreeIfNeeded()
                    let row = try #require(element(rowID, in: window))
                    #expect(containsText(expectedTask, in: row))
                    let selector = NSSelectorFromString("accessibilityFrame")
                    let implementation = try #require(row.method(for: selector))
                    let frame = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(row, selector)
                    #expect(frame.height > 0 && frame.height <= 110, "Long initial tasks must not grow the Run row without a line limit")
                    if completed, let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"] {
                        let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                        try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("workflow-runs-task-\(Int(width)).png"))
                    }
                }
            } else {
                let row = try #require(element(rowID, in: window))
                #expect(!containsText("Improve the Workflow Runs list.", in: row))
            }
            #expect(navigation.path == [.host(endpoint.id)])
        }

        private func containsText(_ text: String, in root: Any) -> Bool {
            guard let node = root as? NSObject else { return false }
            if ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"].contains(where: { (attribute($0, from: node) as? String)?.contains(text) == true }) {
                return true
            }
            let children = (attribute("accessibilityChildren", from: node) as? [Any] ?? []) + ((node as? NSView)?.subviews ?? [])
            return children.contains { containsText(text, in: $0) }
        }

        @Test(arguments: [false, true], [false, true])
        func refreshHistoryKeepsNewerResults(newerFirst: Bool, addsRecord: Bool) async throws {
            let clock = TestClock()
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let node = AgentWorkflowNode(name: "Task", content: .init(text: "Fixture task"))
            let definition = AgentWorkflowDefinition(name: "History fixture", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id)
            var older = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let invocationID = UUID()
            let delivery = AgentWorkflowDelivery(runID: older.id, round: 1, invocationID: invocationID, toAgentID: nil, sources: [], input: .init(text: "Fixture task"))
            var call = AgentWorkflowInvocation(id: invocationID, nodeID: node.id, round: 1, delivery: delivery, createdAt: Date())
            call.status = .running
            older.invocations = addsRecord ? [] : [call]
            var newer = older
            newer.revision += 1
            call.status = .succeeded
            call.result = .init(invocationID: call.id, nativeTurnID: "fixture", text: "Succeeded", completedAt: Date())
            newer.invocations = [call]
            let oldHistory = older.invocations.map(AgentWorkflowInvocationSummary.init)
            let newHistory = newer.invocations.map(AgentWorkflowInvocationSummary.init)
            var servedRun = older
            var holdHistory = false
            var waiting: [CheckedContinuation<[AgentWorkflowInvocationSummary], Never>?] = []
            var returned: Set<Int> = []
            defer {
                for continuation in waiting {
                    continuation?.resume(returning: [])
                }
            }
            let endpoint = AgentWorkflowEndpoint(id: "history-order-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: definition.hostID)
                switch request.operation {
                case .run: response.run = .init(servedRun, currentInstances: [])
                case .runDefinition: response.definition = definition
                case let .text(_, _, part, _):
                    #expect(part == .result)
                    response.text = .init(text: "Succeeded", nextOffset: nil, totalBytes: 9)
                case .invocations:
                    var history = servedRun.invocations.map(AgentWorkflowInvocationSummary.init)
                    if holdHistory {
                        let index = waiting.count
                        history = await withCheckedContinuation { waiting.append($0) }
                        returned.insert(index)
                    }
                    response.invocations = .init(items: history, nextOffset: nil)
                default: Issue.record("Refreshing history must not control the workflow")
                }
                return response
            }
            let hosting = NSHostingView(rootView: NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: definition.hostID, runID: older.id, openAgent: { _ in })
            }.environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_400), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            let oldIdentifier = "workflow-history-\(call.id)-running"
            let newIdentifier = "workflow-history-\(call.id)-succeeded"
            try await waitUntil("Initial history") {
                addsRecord
                    ? element("No tasks have been sent yet.", in: window, attributeName: "accessibilityValue") != nil
                    : element(oldIdentifier, in: window) != nil
            }
            holdHistory = true
            await #expect(throws: (any Error).self) { try await clock.checkSuspension() }
            await clock.advance(by: .seconds(3))
            try await waitUntil("Older history request") { waiting.count == 1 }
            func release(_ index: Int, history: [AgentWorkflowInvocationSummary]) {
                let continuation = waiting[index]
                waiting[index] = nil
                continuation?.resume(returning: history)
            }
            if !newerFirst {
                release(0, history: oldHistory)
                try await waitUntil("Older history returned") { returned.contains(0) }
            }
            servedRun = newer
            _ = try press(#require(element("workflow-run-refresh", in: window)))
            try await waitUntil("Newer history request") { waiting.count == 2 }
            // Keep waiting[0] held for the late-arrival check while allowing any follow-up
            // revision-consistency `.invocations` read for `newer` to complete immediately.
            holdHistory = false
            release(1, history: newHistory)
            try await waitUntil("Newer history displayed") { element(newIdentifier, in: window) != nil }
            if newerFirst {
                release(0, history: oldHistory)
                try await waitUntil("Late history returned") { returned.contains(0) }
                await Task.yield()
                hosting.layoutSubtreeIfNeeded()
            }
            #expect(element(newIdentifier, in: window) != nil)
            #expect(element(oldIdentifier, in: window) == nil)
        }

        @Test(arguments: ["completed", "paused", "text-error", "attachment-error", "empty"])
        func runShowsTheLatestArchivedOutputWithPagingAndRetry(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let clock = TestClock(), hostID = UUID()
            let review = AgentWorkflowNode(name: "Review", content: .init(text: "Review task"))
            let merge = AgentWorkflowNode(name: "Merge", content: .init(text: "Merge task"))
            let definition = AgentWorkflowDefinition(name: "Latest output fixture", hostID: hostID, nodes: [merge, review], edges: [.init(source: review.id, target: merge.id)], entryNodeID: review.id)
            var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let attachment = AgentWorkflowAttachment(name: "result.md", mediaType: "text/markdown", byteCount: 120, sha256: String(repeating: "a", count: 64))
            let hasAttachment = mode == "attachment-error" || mode == "empty"
            let first = mode == "empty" ? "" : String(repeating: "完整答复🙂\n", count: 40)
            let last = mode == "empty" ? "" : "Final node output, not the loop approval reason."
            let output = first + last
            func invocation(_ node: AgentWorkflowNode, result: String, completed: Double) -> AgentWorkflowInvocation {
                let id = UUID()
                let delivery = AgentWorkflowDelivery(runID: run.id, round: 1, invocationID: id, toAgentID: nil, sources: [], input: .init(text: node.input.text))
                var value = AgentWorkflowInvocation(id: id, nodeID: node.id, round: 1, delivery: delivery, createdAt: Date(timeIntervalSince1970: completed - 100))
                value.status = .succeeded
                value.result = .init(invocationID: id, nativeTurnID: nil, text: result, attachmentIDs: node.id == merge.id && hasAttachment ? [attachment.id] : [], completedAt: Date(timeIntervalSince1970: completed))
                return value
            }
            let old = invocation(review, result: "Earlier review output", completed: 1_000)
            let latest = invocation(merge, result: output, completed: 2_000)
            // Results can complete in a different order from the recorded submissions.
            run.invocations = [latest, old]
            run.status = mode == "paused" ? .paused : .completed
            run.loopExitRequest = .init(invocationID: old.id, reason: "Review approved", requestedAt: Date())
            var textReads = 0, attachmentReads = 0, historyReads = 0
            let endpoint = AgentWorkflowEndpoint(id: "latest-output", name: "Private Host", connected: { true }, supported: { true }) { request in
                #expect(request.expectedHostID == hostID)
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .run: response.run = .init(run, currentInstances: [])
                case .runDefinition: response.definition = definition
                case .invocations:
                    historyReads += 1
                    response.invocations = .init(items: run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case let .text(id, call, part, offset):
                    #expect(id == run.id && call == latest.id && part == .result)
                    textReads += 1
                    if mode == "text-error", textReads == 1 {
                        throw AgentWorkflowError("Output temporarily unavailable")
                    }
                    #expect(offset == 0 || offset == first.utf8.count)
                    response.text = .init(text: offset == 0 ? first : last, nextOffset: offset == 0 && !last.isEmpty ? first.utf8.count : nil, totalBytes: output.utf8.count)
                case let .attachments(ids):
                    #expect(ids == [attachment.id])
                    attachmentReads += 1
                    if mode == "attachment-error", attachmentReads == 1 {
                        throw AgentWorkflowError("Output attachment temporarily unavailable")
                    }
                    response.attachments = [attachment]
                default: Issue.record("Showing output must only read archived results")
                }
                return response
            }
            let hosting = NSHostingView(rootView: NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: run.id, openAgent: { _ in })
            }.environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 1_300), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            if mode.hasSuffix("error") {
                try await waitUntil("Output retry") { element("workflow-run-retry-output", in: window) != nil }
                if mode == "attachment-error" {
                    #expect(element(output, in: window, attributeName: "accessibilityValue") != nil)
                }
                _ = try press(#require(element("workflow-run-retry-output", in: window)))
            }
            try await waitUntil("Latest output displayed") {
                element(mode == "empty" ? "This step returned no text." : output, in: window, attributeName: "accessibilityValue") != nil
            }
            #expect(element("Merge · Round 1", in: window, attributeName: "accessibilityValue") != nil)
            #expect(element("Earlier review output", in: window, attributeName: "accessibilityValue") == nil)
            if hasAttachment {
                try await waitUntil("Output attachment displayed") { element(attachment.name, in: window, attributeName: "accessibilityValue") != nil }
            }
            let reads = textReads, previousHistory = historyReads
            _ = try press(#require(element("workflow-run-refresh", in: window)))
            try await waitUntil("History refreshed") { historyReads > previousHistory }
            #expect(textReads == reads)
            #expect(element("workflow-run-retry-output", in: window) == nil)
            if mode == "completed", let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"] {
                hosting.layoutSubtreeIfNeeded()
                let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("run-latest-output.png"))
            }
        }

        @Test(arguments: ["paused", "completed", "history-pending", "retry", "new-event", "unsupported", "approval"])
        func visibleRunAcknowledgesItsNotificationWithoutClearingTheFailure(scenario: String) async throws {
            let clock = TestClock()
            try await withDependencies {
                $0.continuousClock = clock
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let node = AgentWorkflowNode(name: "Task", content: .init(text: "Task"))
                let definition = AgentWorkflowDefinition(name: "Read fixture", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id)
                var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                run.status = scenario == "completed" ? .completed : .paused
                run.issue = "Fixture failure"
                var event = AgentWorkflowNotification(run: run, hostID: definition.hostID, kind: scenario == "completed" ? .completed : .attention)
                if scenario == "approval" {
                    event.approvalRequestID = "approval"
                }
                var acknowledgements: [UUID] = [], runReads = 0
                var allowRead = false
                var waitingReads: [CheckedContinuation<Void, Never>] = []
                let history = AsyncStream<Void>.makeStream()
                defer {
                    history.continuation.finish()
                    for continuation in waitingReads {
                        continuation.resume()
                    }
                }
                let endpoint = AgentWorkflowEndpoint(id: "read-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                    #expect(request.expectedHostID == definition.hostID)
                    var response = AgentWorkflowResponse(hostID: definition.hostID)
                    response.supportsNotificationRead = scenario == "unsupported" ? nil : true
                    switch request.operation {
                    case .run:
                        runReads += 1
                        response.run = .init(run, currentInstances: [])
                        response.run?.notification = event
                    case .runDefinition: response.definition = definition
                    case .invocations:
                        if scenario == "history-pending" {
                            for await _ in history.stream {
                                break
                            }
                        }
                        response.invocations = .init(items: [], nextOffset: nil)
                    case let .acknowledgeNotification(runID, eventID):
                        #expect(scenario != "unsupported" && scenario != "approval")
                        #expect(runID == run.id && eventID == event.id)
                        if scenario == "retry", !allowRead {
                            await withCheckedContinuation { waitingReads.append($0) }
                        }
                        try Task.checkCancellation()
                        acknowledgements.append(eventID)
                        if scenario == "retry", acknowledgements.count == 1 {
                            throw AgentWorkflowError("Temporary connection failure")
                        }
                        event.viewedAt = Date()
                        response.run = .init(run, currentInstances: [])
                        response.run?.notification = event
                    default: Issue.record("Viewing must not control the workflow")
                    }
                    return response
                }
                let preferencesName = "ctrlx-workflow-read-ui-\(UUID())"
                let preferences = try #require(UserDefaults(suiteName: preferencesName))
                defer { preferences.removePersistentDomain(forName: preferencesName) }
                let hosting = NSHostingView(rootView: NavigationStack {
                    AgentWorkflowRunView(endpoint: endpoint, hostID: definition.hostID, runID: run.id, openAgent: { _ in })
                }.environment(\.scenePhase, .active).dependency(\.continuousClock, clock).defaultAppStorage(preferences))
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_400), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                window.orderBack(nil)
                defer { window.close() }
                try await waitUntil("Notification title") { runReads > 0 && element(event.title, in: window, attributeName: "accessibilityValue") != nil }
                if scenario == "unsupported" || scenario == "approval" {
                    #expect(acknowledgements.isEmpty && event.viewedAt == nil)
                    return
                }
                if scenario == "retry" {
                    allowRead = true
                    for continuation in waitingReads {
                        continuation.resume()
                    }
                    waitingReads.removeAll()
                    try await waitUntil("Read retry feedback") { element("workflow-notification-read-error", in: window) != nil }
                    await #expect(throws: (any Error).self) { try await clock.checkSuspension() }
                    await clock.advance(by: .seconds(3))
                }
                try await waitUntil("Read acknowledgement") { event.viewedAt != nil && element("workflow-notification-viewed", in: window) != nil }
                #expect(acknowledgements.count == (scenario == "retry" ? 2 : 1))
                #expect(run.status == (scenario == "completed" ? .completed : .paused) && run.issue == "Fixture failure")
                if scenario == "new-event" {
                    let first = event.id
                    run.issue = "New failure"
                    run.revision += 1
                    event = .init(run: run, hostID: definition.hostID, kind: .attention)
                    #expect(event.id != first && event.needsAttention)
                    _ = try press(#require(element("workflow-run-refresh", in: window)))
                    try await waitUntil { event.viewedAt != nil && acknowledgements == [first, event.id] }
                }
            }
        }

        private func element(_ identifier: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            guard let node = root as? NSObject else { return nil }
            if attribute(attributeName, from: node) as? String == identifier {
                return node
            }
            for child in attribute("accessibilityChildren", from: node) as? [Any] ?? [] {
                if let match = element(identifier, in: child, attributeName: attributeName) {
                    return match
                }
            }
            if let view = node as? NSView {
                for child in view.subviews {
                    if let match = element(identifier, in: child, attributeName: attributeName) {
                        return match
                    }
                }
            }
            return nil
        }

        private func attribute(_ name: String, from node: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard node.responds(to: selector) else { return nil }
            return node.perform(selector)?.takeUnretainedValue()
        }

        private func press(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let implementation = node.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        private func waitForElement(_ identifier: String) async throws -> NSObject {
            for _ in 0..<100 {
                for window in NSApplication.shared.windows where window.isVisible {
                    if let found = element(identifier, in: window) {
                        return found
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw UIError.missing(identifier)
        }

        private enum UIError: Error { case missing(String) }

        @Test(arguments: ["local", "office"])
        func hostToolbarOpensSelectedHostAndAllowsBackToAnotherHost(route: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let navigation = AgentWorkflowNavigation()
            var reads: [String: Int] = [:]
            var definitions: [String: AgentWorkflowDefinition] = [:]
            let endpoints = ["local", "office"].map { id in
                let hostID = UUID()
                let node = AgentWorkflowNode(name: "Brief", content: .init(text: "Fixture task"))
                let definition = AgentWorkflowDefinition(name: "\(id) workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
                definitions[id] = definition
                return AgentWorkflowEndpoint(id: id, name: id, connected: { true }, supported: { true }) { request in
                    #expect(request.expectedHostID == nil || request.expectedHostID == hostID)
                    var response = AgentWorkflowResponse(hostID: hostID)
                    switch request.operation {
                    case .definitions:
                        reads[id, default: 0] += 1
                        response.definitions = .init(items: [.init(definition)], nextOffset: nil)
                    case .runs: response.runs = .init(items: [], nextOffset: nil)
                    default: Issue.record("Opening a Host must only list its workflows")
                    }
                    return response
                }
            }
            navigation.openHost(route: route)
            let hosting = NSHostingView(rootView: AgentWorkflowsView(endpoints: { endpoints }, openAgent: { _, _ in }, navigation: navigation)
                .environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            let selected = try #require(definitions[route])
            let otherRoute = route == "local" ? "office" : "local"
            let other = try #require(definitions[otherRoute])
            try await waitUntil("Initial Host \(route)") { element("workflow-open-configuration-\(selected.id)", in: window) != nil }
            #expect(reads[route, default: 0] > 0 && reads[otherRoute] == nil)
            #expect(navigation.path == [.host(route)])

            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { navigation.path.removeLast() }
            try await waitUntil("Host picker after \(route)") { element("workflow-open-host-\(otherRoute)", in: window) != nil }
            #expect(navigation.path.isEmpty)
            try #require(press(#require(element("workflow-open-host-\(otherRoute)", in: window))))
            try await waitUntil("Manual switch to \(otherRoute)") {
                navigation.path == [.host(otherRoute)] && element("workflow-open-configuration-\(other.id)", in: window) != nil
            }
            #expect(reads[otherRoute, default: 0] > 0)

            navigation.openHost(route: route)
            try await waitUntil("Reopen Host \(route)") { element("workflow-open-configuration-\(selected.id)", in: window) != nil }
            #expect(navigation.path == [.host(route)])
        }

        @Test(arguments: ["host", "configuration", "run"])
        func listRowsCanBeOpenedAgainAfterGoingBack(destination: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Brief", content: .init(text: "Fixture task"))
            let definition = AgentWorkflowDefinition(name: "Reopen workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            run.status = .completed
            var reads = 0
            let endpoint = AgentWorkflowEndpoint(id: "reopen-fixture", name: "Private Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    if destination == "host" {
                        reads += 1
                    }
                    response.definitions = .init(items: [.init(definition)], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(run)], nextOffset: nil)
                case .definition:
                    reads += 1
                    response.definition = definition
                case .run:
                    reads += 1
                    response.run = .init(run, currentInstances: [])
                case .runDefinition: response.definition = definition
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                default: Issue.record("Unexpected request while reopening a workflow")
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            let originalPath: [AgentWorkflowNavigation.Destination] = destination == "host" ? [] : [.host(endpoint.id)]
            navigation.path = originalPath
            let hosting = NSHostingView(rootView: AgentWorkflowsView(endpoints: { [endpoint] }, openAgent: { _, _ in }, navigation: navigation)
                .environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            let rowID: String
            let target: AgentWorkflowNavigation.Destination
            switch destination {
            case "host":
                rowID = "workflow-open-host-\(endpoint.id)"
                target = .host(endpoint.id)
            case "configuration":
                rowID = "workflow-open-configuration-\(definition.id)"
                target = .configuration(route: endpoint.id, hostID: hostID, id: definition.id)
            default:
                rowID = "workflow-open-run-\(run.id)"
                target = .run(route: endpoint.id, hostID: hostID, id: run.id)
            }
            for attempt in 0..<3 {
                try await waitUntil { element(rowID, in: window) != nil }
                hosting.layoutSubtreeIfNeeded()
                let previousReads = reads
                let entry = try #require(element(rowID, in: window))
                try #require(press(entry))
                if destination != "host" {
                    _ = press(entry)
                }
                do {
                    try await waitUntil { navigation.path == originalPath + [target] && reads > previousReads }
                } catch {
                    Issue.record("Open \(destination), attempt \(attempt + 1): path \(navigation.path), reads \(reads), previously \(previousReads)")
                    throw error
                }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { navigation.path.removeLast() }
                try await waitUntil { navigation.path == originalPath && element(rowID, in: window) != nil }
            }
        }

        private func waitUntil(_ description: String = "Workflow state", _ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw UIError.missing(description)
        }

        @Test(arguments: ["text", "images-only", "empty", "task-error", "attachment-error"])
        func runDetailsShowTheFrozenInitialTaskAndRetryIncompleteReads(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let imageData = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            let image = AgentWorkflowAttachment(id: UUID(), name: "original-task.png", mediaType: "image/png", byteCount: Int64(imageData.count), sha256: SHA256.hash(data: imageData).map { String(format: "%02x", $0) }.joined())
            let node = AgentWorkflowNode(name: "Review", content: .init(text: "Step instructions", attachmentIDs: [UUID()]))
            let text = mode == "images-only" || mode == "empty" ? "" : "Fix the workflow task display.\n$review-changes\nKeep <repo:README.md> literal."
            let input = AgentWorkflowInput(text: text, attachmentIDs: mode == "empty" ? [] : [image.id])
            let definition = AgentWorkflowDefinition(name: "Reusable configuration", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: input)
            var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            run.status = .completed
            var taskReads = 0, attachmentReads = 0, historyReads = 0
            let endpoint = AgentWorkflowEndpoint(id: "run-task-fixture", name: "Private Host", connected: { true }, supported: { true }) { request in
                #expect(request.expectedHostID == hostID)
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case let .runDefinition(id):
                    #expect(id == run.id)
                    taskReads += 1
                    if mode == "task-error", taskReads == 1 {
                        throw AgentWorkflowError("Initial task temporarily unavailable")
                    }
                    response.definition = run.definition
                case let .attachments(ids):
                    #expect(ids == input.attachmentIDs)
                    attachmentReads += 1
                    if mode == "attachment-error", attachmentReads == 1 {
                        throw AgentWorkflowError("Initial image temporarily unavailable")
                    }
                    response.attachments = [image]
                    response.supportsAttachmentReading = true
                case let .attachmentChunk(id, offset):
                    #expect(id == image.id && offset == 0)
                    response.attachmentChunk = .init(id: id, offset: offset, data: imageData)
                case .run: response.run = .init(run, currentInstances: [])
                case .invocations:
                    historyReads += 1
                    response.invocations = .init(items: [], nextOffset: nil)
                default: Issue.record("Run details must use the frozen run snapshot, not the current configuration")
                }
                return response
            }
            let hosting = NSHostingView(rootView: NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: run.id, openAgent: { _ in })
            }.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 700, height: 1_000), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            if mode.hasSuffix("error") {
                try await waitUntil { element("workflow-run-retry-task", in: window) != nil }
                if mode == "attachment-error" {
                    #expect(element(text, in: window, attributeName: "accessibilityValue") != nil)
                }
                _ = try press(#require(element("workflow-run-retry-task", in: window)))
            }
            let expected = mode == "empty" ? "No initial task was provided for this run." : image.name
            try await waitUntil {
                element(expected, in: window, attributeName: "accessibilityValue") != nil
                    && element("workflow-run-refresh", in: window) != nil
                    && historyReads > 0
            }
            if !text.isEmpty {
                #expect(element(text, in: window, attributeName: "accessibilityValue") != nil)
            }
            #expect(element("workflow-run-retry-task", in: window) == nil)
            if mode != "empty" {
                try await waitUntil { element("workflow-run-image-\(image.id)", in: window) != nil }
                let button = try #require(element("workflow-run-image-\(image.id)", in: window))
                let selector = NSSelectorFromString("accessibilityFrame")
                let implementation = try #require(button.method(for: selector))
                let frame = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(button, selector)
                #expect(frame.width > 40 && frame.height > 40)
            }
            try await waitUntil { element("workflow-diagram", in: window) != nil }
            #expect(element("workflow-diagram-step-\(node.id)", in: window) != nil)
            let reads = (taskReads, attachmentReads)
            let previousHistory = historyReads
            _ = try press(#require(element("workflow-run-refresh", in: window)))
            try await waitUntil { historyReads > previousHistory }
            #expect(taskReads == reads.0 && attachmentReads == reads.1)
            #expect(taskReads == (mode == "task-error" ? 2 : 1))
            #expect(attachmentReads == (mode == "empty" ? 0 : mode == "attachment-error" ? 3 : 2))
            if mode == "text", let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"] {
                hosting.layoutSubtreeIfNeeded()
                let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("run-initial-task.png"))
            }
        }

        @Test(arguments: [false, true])
        func configurationDuplicationOpensAFreshDraftBeforeSaving(failsFirstRead: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Brief", content: .init(text: "Saved preset", attachmentIDs: [UUID()]))
            let original = AgentWorkflowDefinition(revision: 4, name: "Original", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Old task", attachmentIDs: [UUID()]))
            var definitions = [original], saves = 0, reads = 0
            let endpoint = AgentWorkflowEndpoint(id: "duplicate-fixture", name: "Private Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: definitions.map(AgentWorkflowDefinitionSummary.init), nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case let .definition(id):
                    #expect(id == original.id && request.expectedHostID == hostID)
                    reads += 1
                    if failsFirstRead && reads == 1 {
                        throw AgentWorkflowError("Fixture read failed")
                    }
                    response.definition = original
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case let .save(copy, revision, _):
                    saves += 1
                    #expect(revision == nil && request.expectedHostID == hostID)
                    #expect(copy.id != original.id && copy.revision == 1)
                    #expect(copy.name == "Copy of Original" && copy.nodes.first?.input.text == "Saved preset")
                    #expect(copy.initialInput == .init() && copy.attachmentIDs.isEmpty && copy.agents.isEmpty)
                    definitions.append(copy)
                    response.definition = copy
                default: Issue.record("Duplicating must only read and save configurations")
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            navigation.path = [.host(endpoint.id)]
            let hosting = NSHostingView(rootView: AgentWorkflowsView(endpoints: { [endpoint] }, openAgent: { _, _ in }, navigation: navigation)
                .environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            let entryID = "workflow-duplicate-\(original.id)"
            try await waitUntil { element(entryID, in: window) != nil }
            _ = try press(#require(element(entryID, in: window)))
            if failsFirstRead {
                try await waitUntil { reads == 1 && element("Fixture read failed", in: window, attributeName: "accessibilityValue") != nil }
                #expect(definitions == [original])
                _ = try press(#require(element(entryID, in: window)))
            }
            func saveButton() -> NSObject? {
                window.sheets.lazy.compactMap { element("workflow-editor-save", in: $0) }.first
            }
            try await waitUntil { saveButton() != nil }
            let save = try #require(saveButton())
            #expect(saves == 0 && definitions == [original])
            _ = press(save)
            try await waitUntil { definitions.count == 2 }
            let copy = try #require(definitions.last)
            try await waitUntil { element("workflow-duplicate-\(copy.id)", in: window) != nil }
            #expect(definitions.first == original)
            #expect(saves == 1 && reads == (failsFirstRead ? 2 : 1))
            #expect(navigation.path == [.host(endpoint.id)])
        }

        @Test(arguments: [false, true])
        func expiredContinueRequiresConfirmation(fromTerminal: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), pane = WorkspacePaneIdentity(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let instance = workflowInstance(hostID: hostID, pane: pane)
            let node = AgentWorkflowNode(name: "Brief", agentInstanceID: instance.id)
            let definition = AgentWorkflowDefinition(name: "Expired", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [instance], createdAt: Date().addingTimeInterval(-120), authorizationExpiresAt: Date().addingTimeInterval(-60))
            run.status = .paused
            var renewals = 0
            let endpoint = AgentWorkflowEndpoint(id: "renewal-fixture", name: "Private Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run: response.run = .init(run, currentInstances: [])
                case .runDefinition: response.definition = run.definition
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case let .renewAndResume(id, revision, _, expiresAt):
                    #expect(id == run.id && revision == run.revision && expiresAt > Date() && request.expectedHostID == hostID)
                    renewals += 1
                    run.authorizationExpiresAt = expiresAt
                    run.status = .running
                    run.revision += 1
                    response.run = .init(run, currentInstances: [])
                default: Issue.record("Expired Continue must only renew after confirmation")
                }
                return response
            }
            let view: AnyView = fromTerminal
                ? AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: pane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
                : AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: run.id, openAgent: { _ in }) })
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 700, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }
            let identifier = fromTerminal ? "workflow-agent-control" : "workflow-run-control"
            try await waitUntil { element(identifier, in: window) != nil }
            _ = try press(#require(element(identifier, in: window)))
            let cancel = try await waitForElement("workflow-cancel-renewal")
            #expect(renewals == 0 && run.status == .paused)
            _ = press(cancel)
            try await waitUntil { window.sheets.isEmpty }
            _ = try press(#require(element(identifier, in: window)))
            let confirm = try await waitForElement("workflow-confirm-renewal")
            #expect(renewals == 0)
            _ = press(confirm)
            try await waitUntil { renewals == 1 }
            #expect(run.status == .running)
        }

        @Test(arguments: [AgentWorkflowRunStatus.running, .paused, .finishing])
        func toolbarStopRequiresConfirmationAndEndsTheSelectedRun(status: AgentWorkflowRunStatus) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Brief", content: .init(text: "Task"))
            let definition = AgentWorkflowDefinition(name: "Stop fixture", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            run.status = status
            run.revision = 7
            var endings = 0
            let endpoint = AgentWorkflowEndpoint(id: "stop-fixture", name: "Private Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(definition)], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(run)], nextOffset: nil)
                case .run: response.run = .init(run, currentInstances: [])
                case .runDefinition: response.definition = run.definition
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case let .end(id, revision):
                    #expect(request.expectedHostID == hostID && id == run.id && revision == 7)
                    endings += 1
                    run.status = .ended
                    run.revision += 1
                    response.run = .init(run, currentInstances: [])
                default: Issue.record("Unexpected operation while stopping")
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            navigation.path = [.host(endpoint.id), .run(route: endpoint.id, hostID: hostID, id: run.id)]
            let path = navigation.path
            var closes = 0
            let hosting = NSHostingView(rootView: AgentWorkflowsView(endpoints: { [endpoint] }, openAgent: { _, _ in }, close: { closes += 1 }, navigation: navigation)
                .environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 700, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await waitUntil { element("workflow-run-stop", in: window) != nil }
            _ = try press(#require(element("workflow-run-stop", in: window)))
            let confirmation = try await waitForElement("workflow-confirm-end")
            #expect(endings == 0 && run.status == status)
            _ = press(confirmation)
            try await waitUntil { endings == 1 && element("workflow-run-stop", in: window) == nil }
            #expect(run.status == .ended && run.definition == definition)
            #expect(navigation.path == path && closes == 0)
            #expect(element("workflow-run-control", in: window) == nil)
            #expect(element("workflow-close", in: window) != nil)
        }

        @Test
        func agentPanelPausesAndContinuesWithoutControlOwnership() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let instance = workflowInstance(hostID: hostID, pane: pane)
            let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instance.id)
            let definition = AgentWorkflowDefinition(name: "Control fixture", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [instance], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            var mutations: [ManageAgentWorkflows.Operation] = []
            let endpoint = AgentWorkflowEndpoint(id: "control-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(run, includingAgents: true)], nextOffset: nil)
                case .terminal: break
                case let .run(id): #expect(id == run.id)
                case let .pause(id, revision):
                    #expect(id == run.id && revision == run.revision)
                    mutations.append(request.operation)
                    run.status = .paused
                    run.revision += 1
                case let .resume(id, revision, _):
                    #expect(id == run.id && revision == run.revision)
                    mutations.append(request.operation)
                    run.status = .running
                    run.revision += 1
                default: Issue.record("Unexpected terminal workflow control request")
                }
                response.run = .init(run, currentInstances: [])
                return response
            }
            let hosting = NSHostingView(rootView: NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: pane, navigation: .init(), openAgent: { _ in }, createAgent: nil) }.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 560, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 {
                if element("workflow-agent-control", in: window) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            for (title, expected) in [("Pause workflow", AgentWorkflowRunStatus.paused), ("Continue workflow", .running)] {
                let button = try #require(element("workflow-agent-control", in: window))
                #expect(attribute("accessibilityLabel", from: button) as? String == title)
                #expect(attribute("accessibilityValue", from: button) as? String == run.status.title)
                #expect(press(button))
                for _ in 0..<100 {
                    if run.status == expected {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(run.status == expected)
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(mutations.count == 2)
        }

        @Test
        func quickStartChangesTheRolesAgentWithoutEditingTheSavedConfiguration() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            func instance(_ name: String, pid: Int32) -> AgentWorkflowInstance {
                .init(
                    hostID: hostID,
                    pluginID: "codex",
                    processID: pid,
                    processRuntimeID: "\(pid):start",
                    workspacePane: .init(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(pid)",
                    conversationID: "native-\(pid)",
                    displayName: name,
                    workingDirectory: "/work",
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: .ready
                )
            }
            let original = instance("Original Agent", pid: 1), replacement = instance("Replacement Agent", pid: 2)
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var saved = AgentWorkflowDefinition(name: "Role bindings", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            saved.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            saved.usesRoles = true
            saved.bind(original.target, to: roleID)
            var started: AgentWorkflowDefinition?
            let navigation = AgentWorkflowNavigation()
            let endpoint = AgentWorkflowEndpoint(id: "roles-start", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = saved
                case .catalog: response.instances = .init(items: [original, replacement], nextOffset: nil)
                case .roomCatalog, .launchCatalog: break
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case let .start(_, revision, id, expires, _, bindings, _, _, _, _, _, _, _):
                    #expect(revision == saved.revision)
                    #expect(bindings == [roleID: replacement.target])
                    let effective = try saved.applyingRoleBindings(bindings)
                    #expect(effective.nodes == saved.nodes && effective.agents == saved.agents)
                    started = effective
                    response.run = .init(.init(id: id, definition: effective, instances: [replacement], createdAt: Date(), authorizationExpiresAt: expires), currentInstances: [replacement])
                default: Issue.record("Changing a role before starting must not save the configuration")
                }
                return response
            }
            let hosting = NSHostingView(rootView: AgentWorkflowStartView(endpoint: endpoint, hostID: hostID, definitionID: saved.id, navigation: navigation, openAgent: { _ in }).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [original, replacement])))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            _ = try press(await waitForElement("workflow-role-agent-\(roleID)"))
            _ = try press(await waitForElement("workflow-choose-agent-\(replacement.id)"))
            try await waitUntil { window.sheets.isEmpty }
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil { started != nil }
            #expect(saved.agentTargets == [roleID: original.target])
        }

        @Test(arguments: [false, true])
        func quickStartEditsTheTaskAndUploadsNativeImagesWithoutSavingConfiguration(failFirstUpload: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Developer", agentInstanceID: UUID())
            let saved = AgentWorkflowDefinition(name: "Reusable review", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Saved default task"))
            let navigation = AgentWorkflowNavigation()
            navigation.path = [.host("quick-start-fixture")]
            var uploaded = 0, started: AgentWorkflowInput?, failedOnce = false
            let endpoint = AgentWorkflowEndpoint(id: "quick-start-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = saved
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .roomCatalog, .launchCatalog: break
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case let .uploadAttachment(.image(id, name, mediaType, bytes, hash)):
                    if failFirstUpload && !failedOnce {
                        failedOnce = true
                        throw AgentWorkflowError("Fixture temporary image upload failure.")
                    }
                    #expect(request.expectedHostID == hostID && mediaType == "image/png" && !bytes.isEmpty)
                    response.uploadedOffset = bytes.count
                    response.attachments = [.init(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: hash)]
                    uploaded += 1
                case .uploadAttachment(.cancel),
                     .discardAttachments: break
                case let .start(_, revision, id, expires, input, _, _, _, _, _, _, _, _):
                    #expect(revision == saved.revision)
                    started = input
                    var definition = saved
                    definition.initialInput = try #require(input)
                    let run = AgentWorkflowRun(id: id, definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: expires)
                    response.run = .init(run, currentInstances: [])
                default: Issue.record("Quick start unexpectedly edited a saved configuration")
                }
                return response
            }
            let hosting = NSHostingView(rootView: AgentWorkflowStartView(endpoint: endpoint, hostID: hostID, definitionID: saved.id, navigation: navigation, openAgent: { _ in }).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID)))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 640, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            func editor(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { editor($0) }.first
            }
            for _ in 0..<100 where editor(hosting) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let input = try #require(editor(hosting))
            #expect(input.string == saved.initialInput.text)
            input.string = "This run only: implement the attached drawing"
            input.delegate?.textDidChange?(Notification(name: NSText.didChangeNotification, object: input))
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            input.receive?([.image(.init(data: png, format: .png))])
            input.receive?([.image(.init(data: png, format: .png))])
            if failFirstUpload {
                for _ in 0..<100 where element("workflow-image-retry", in: window) == nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let retry = try #require(element("workflow-image-retry", in: window))
                // A new paste must not silently replace the two failed images.
                input.receive?([.image(.init(data: png, format: .png))])
                _ = press(retry)
            }
            for _ in 0..<100 where uploaded < 2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(uploaded == 2)
            try await Task.sleep(for: .milliseconds(100))
            if let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"] {
                hosting.layoutSubtreeIfNeeded()
                let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("quick-start.png"))
            }
            let button = try #require(element("workflow-start-confirm", in: window))
            // AppKit toolbar proxies may return false after scheduling the action.
            // Verify the actual Host request and navigation below.
            _ = press(button)
            for _ in 0..<100 where started == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(started?.text == "This run only: implement the attached drawing")
            #expect(started?.attachmentIDs.count == 2)
            #expect(saved.initialInput.text == "Saved default task" && saved.initialInput.attachmentIDs.isEmpty)
            #expect(navigation.path.count == 2)
        }

        @Test(arguments: ["rejected-edit", "rejected-close", "rejected-not-ready", "timeout", "missing", "old-host"])
        func quickStartKeepsDraftsAndDistinguishesRefusalFromUnconfirmedStart(outcome: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), navigation = AgentWorkflowNavigation()
            navigation.path = [.host("start-refusal")]
            let node = AgentWorkflowNode(name: "Developer", agentInstanceID: UUID())
            let saved = AgentWorkflowDefinition(name: "New task", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Draft with image"))
            var existing = saved
            existing.name = "Existing review"
            var occupied = AgentWorkflowRun(definition: existing, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            occupied.status = .paused
            let rejection = outcome == "rejected-not-ready"
                ? AgentWorkflowStartRejection("global · dev: This Agent has not confirmed its workflow hook. Update its CtrlX plugin, then restart the Agent or submit a normal prompt before starting a workflow.")
                : AgentWorkflowStartRejection("These Agents already belong to an unfinished workflow.", conflicts: [.init(run: .init(occupied), agentNames: ["global · dev"])])
            let rejected = outcome.hasPrefix("rejected")
            var opened = false
            var attempts: [ManageAgentWorkflows.Operation] = [], uploaded: [UUID] = [], discarded: [UUID] = []
            let endpoint = AgentWorkflowEndpoint(id: "start-refusal", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = saved
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .roomCatalog, .launchCatalog: break
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case let .run(id):
                    #expect(id == occupied.id)
                    opened = true
                    response.run = .init(occupied, currentInstances: [])
                case .runDefinition: response.definition = occupied.definition
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case let .uploadAttachment(.image(id, name, mediaType, bytes, hash)):
                    uploaded.append(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [.init(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: hash)]
                case let .discardAttachments(ids): discarded += ids
                case .start:
                    attempts.append(request.operation)
                    if rejected {
                        response.startRejection = rejection
                    } else if outcome == "timeout" {
                        throw URLError(.timedOut)
                    } else if outcome == "old-host" {
                        throw AgentWorkflowError("An Agent is already reserved by another active workflow.")
                    }
                default: Issue.record("Unexpected start-refusal operation")
                }
                return response
            }
            let hosting = NSHostingView(rootView: AgentWorkflowStartView(endpoint: endpoint, hostID: hostID, definitionID: saved.id, navigation: navigation, openAgent: { _ in }).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID)).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 640, height: 820), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            func editor(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { editor($0) }.first
            }
            func wait(_ condition: () -> Bool) async throws {
                for _ in 0..<100 {
                    if condition() {
                        return
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw UIError.missing("Start-refusal state")
            }
            try await wait { editor(hosting) != nil }
            var input = try #require(editor(hosting))
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            input.receive?([.image(.init(data: png, format: .png))])
            try await wait { uploaded.count == 1 }
            try await Task.sleep(for: .milliseconds(100))
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await wait { attempts.count == 1 }
            try await Task.sleep(for: .milliseconds(100))
            #expect(input.string == "Draft with image")
            #expect(input.isEditable == rejected)
            #expect(input.isSelectable)
            hosting.layoutSubtreeIfNeeded()
            let point = try #require(hosting.superview).convert(NSPoint(x: 10, y: 12), from: input)
            #expect(hosting.hitTest(point) === input, "A locked task must still receive selection clicks")
            try #require(window.makeFirstResponder(input))
            input.setSelectedRange(NSRange(location: 0, length: (input.string as NSString).length))
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            #expect(input.writeSelection(to: pasteboard, types: input.writablePasteboardTypes))
            #expect(pasteboard.string(forType: .string) == "Draft with image")
            #expect(discarded.isEmpty)
            let confirm = try #require(element("workflow-start-confirm", in: window))
            #expect(attribute("accessibilityLabel", from: confirm) as? String == (rejected ? "Start" : "Retry"))
            #expect((element("workflow-start-unconfirmed", in: window) == nil) == rejected)
            #expect((element("workflow-start-rejection", in: window) != nil) == rejected)
            #expect((element("workflow-start-conflict-\(occupied.id)", in: window) != nil) == (rejected && !rejection.conflicts.isEmpty))
            #expect(navigation.path == [.host("start-refusal")])
            if rejected, let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"] {
                hosting.layoutSubtreeIfNeeded()
                let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("start-refusal-\(outcome).png"))
            }
            if outcome == "rejected-edit" {
                _ = try press(#require(element("workflow-start-conflict-\(occupied.id)", in: window)))
                try await wait { opened }
                try await Task.sleep(for: .milliseconds(100))
                let back = try #require(element("Back", in: window, attributeName: "accessibilityLabel"))
                _ = press(back)
                try await wait { editor(hosting) != nil }
                input = try #require(editor(hosting))
                #expect(input.string == "Draft with image" && input.isEditable)
                #expect(discarded.isEmpty && navigation.path == [.host("start-refusal")])
            }
            if outcome != "rejected-close" {
                if rejected {
                    input.string = "Edited task with the same image"
                    input.delegate?.textDidChange?(Notification(name: NSText.didChangeNotification, object: input))
                    try await Task.sleep(for: .milliseconds(50))
                }
                _ = try press(#require(element("workflow-start-confirm", in: window)))
                try await wait { attempts.count == 2 }
                if rejected {
                    guard
                        case let .start(_, _, firstID, _, firstInput, _, _, _, _, _, _, _, _) = attempts[0],
                        case let .start(_, _, nextID, _, nextInput, _, _, _, _, _, _, _, _) = attempts[1] else {
                        Issue.record("Expected start operations")
                        return
                    }
                    #expect(firstID != nextID)
                    #expect(firstInput?.text == "Draft with image")
                    #expect(nextInput?.text == "Edited task with the same image")
                    #expect(firstInput?.attachmentIDs == uploaded && nextInput?.attachmentIDs == uploaded)
                } else {
                    #expect(attempts[0] == attempts[1])
                }
            }
            try await Task.sleep(for: .milliseconds(100))
            _ = try press(#require(element("workflow-start-close", in: window)))
            if rejected {
                try await wait { discarded == uploaded }
            } else {
                try await Task.sleep(for: .milliseconds(100))
                #expect(discarded.isEmpty)
            }
        }

        @Test(arguments: [false, true])
        func quickStartBatchesUnusedImagesAfterReplacingImports(startsRun: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), navigation = AgentWorkflowNavigation()
            navigation.path = [.host("cleanup-fixture")]
            let node = AgentWorkflowNode(name: "Developer", agentInstanceID: UUID())
            let saved = AgentWorkflowDefinition(name: "Cleanup fixture", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Task"))
            var uploaded: [UUID] = [], remaining: Set<UUID> = [], owned: Set<UUID> = [], batches: [[UUID]] = []
            let endpoint = AgentWorkflowEndpoint(id: "cleanup-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                #expect(request.expectedHostID == hostID)
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = saved
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .roomCatalog, .launchCatalog: break
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case let .uploadAttachment(.image(id, name, mediaType, bytes, hash)):
                    uploaded.append(id)
                    remaining.insert(id)
                    response.uploadedOffset = bytes.count
                    response.attachments = [.init(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: hash)]
                case let .discardAttachments(ids):
                    batches.append(ids)
                    guard ids.count <= AgentWorkflowWire.maximumAttachments, owned.isDisjoint(with: ids) else {
                        throw AgentWorkflowError("The Host refuses oversized cleanup or removal of run-owned images.")
                    }
                    remaining.subtract(ids)
                case let .start(_, _, id, expires, input, _, _, _, _, _, _, _, _):
                    var definition = saved
                    definition.initialInput = try #require(input)
                    owned = Set(definition.initialInput.attachmentIDs)
                    response.run = .init(.init(id: id, definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: expires), currentInstances: [])
                default: Issue.record("Unexpected quick-start cleanup operation")
                }
                return response
            }
            let hosting = NSHostingView(rootView: AgentWorkflowStartView(endpoint: endpoint, hostID: hostID, definitionID: saved.id, navigation: navigation, openAgent: { _ in }).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID)))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 640, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            func editor(_ view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { editor($0) }.first
            }
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            func add(_ count: Int, total: Int) async throws {
                for _ in 0..<100 where editor(hosting) == nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let input = try #require(editor(hosting))
                input.receive?(Array(repeating: .image(.init(data: png, format: .png)), count: count))
                for _ in 0..<500 where uploaded.count < total {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(uploaded.count == total)
                try await Task.sleep(for: .milliseconds(100))
            }
            func remove(_ ids: [UUID]) async throws {
                for id in ids {
                    let identifier = "workflow-remove-attachment-\(id)"
                    let button = try #require(element(identifier, in: window))
                    _ = press(button)
                    for _ in 0..<100 {
                        guard element(identifier, in: window) != nil else { break }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    try #require(element(identifier, in: window) == nil)
                }
            }
            try await add(32, total: 32)
            if startsRun {
                try await remove(uploaded)
                try await add(32, total: 64)
            }
            try await remove([#require(uploaded.suffix(32).first)])
            try await add(1, total: startsRun ? 65 : 33)
            let action = try #require(element(startsRun ? "workflow-start-confirm" : "workflow-start-close", in: window))
            _ = press(action)
            for _ in 0..<100 where batches.count < 2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(batches.map(\.count) == [32, 1])
            #expect(Set(batches.flatMap { $0 }) == Set(uploaded).subtracting(owned))
            #expect(owned.count == (startsRun ? 32 : 0))
            #expect(remaining == owned)
            #expect(navigation.path.count == (startsRun ? 2 : 1))
        }

        @Test(arguments: [AgentWorkflowRunStatus.completed, .ended])
        func terminalHistoryRequiresConfirmationAndPreservesConfigurationAndNavigation(status: AgentWorkflowRunStatus) async throws {
            _ = NSApplication.shared
            NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Brief", content: .init(text: "Task"))
            let definition = AgentWorkflowDefinition(name: "Fixture", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            func run(_ status: AgentWorkflowRunStatus) -> AgentWorkflowRun {
                var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                run.status = status
                run.revision = 7
                return run
            }
            let target = run(status), active = run(.running), paused = run(.paused)
            var runs = [target, active, paused]
            var deletions: [ManageAgentWorkflows] = []
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Private Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    response.definitions = .init(items: [.init(definition)], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: runs.map(AgentWorkflowRunSummary.init), nextOffset: nil)
                case let .deleteRun(id, expectedRevision):
                    #expect(request.expectedHostID == hostID)
                    #expect(id == target.id && expectedRevision == target.revision)
                    deletions.append(request)
                    runs.removeAll { $0.id == id }
                default: Issue.record("Unexpected operation")
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            navigation.path = [.host(endpoint.id)]
            let view = AgentWorkflowsView(endpoints: { [endpoint] }, openAgent: { _, _ in }, navigation: navigation)
                .environment(\.scenePhase, .active)
                .dependency(\.continuousClock, TestClock())
            let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 640, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: view)
            hosting.sizingOptions = []
            window.contentView = hosting
            NSApplication.shared.setActivationPolicy(.accessory)
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
            defer { window.close() }
            let entryID = "workflow-delete-run-\(target.id)"
            let entry = try await waitForElement(entryID)
            #expect(element("workflow-delete-run-\(active.id)", in: window) == nil)
            #expect(element("workflow-delete-run-\(paused.id)", in: window) == nil)
            #expect(press(entry))
            let confirm = try await waitForElement("workflow-confirm-delete-run")
            #expect(deletions.isEmpty)
            #expect(navigation.path == [.host(endpoint.id)])
            // The confirmation dismisses this accessibility node synchronously.
            // Verify its effect rather than the node's press return value.
            _ = press(confirm)
            for _ in 0..<100 where deletions.isEmpty || element(entryID, in: window) != nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(deletions.count == 1)
            #expect(element(entryID, in: window) == nil)
            #expect(runs.map(\.id) == [active.id, paused.id])
            #expect(navigation.path == [.host(endpoint.id)])
        }
    }
#endif
