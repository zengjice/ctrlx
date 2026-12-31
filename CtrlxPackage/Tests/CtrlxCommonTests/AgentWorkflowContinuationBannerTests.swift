#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    @Suite(.serialized)
    struct AgentWorkflowContinuationBannerTests {
        private func element(_ id: String, in root: Any) -> NSObject? {
            guard let object = root as? NSObject else { return nil }
            let selector = NSSelectorFromString("accessibilityIdentifier")
            if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == id {
                return object
            }
            let children = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
                for child in values {
                    if let match = element(id, in: child) {
                        return match
                    }
                }
            }
            if let view = object as? NSView {
                for child in view.subviews {
                    if let match = element(id, in: child) {
                        return match
                    }
                }
            }
            return nil
        }

        private func action(_ name: String, on object: NSObject) throws -> Bool {
            let selector = NSSelectorFromString(name)
            let method = try #require(object.method(for: selector))
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }

        @Test(arguments: [false, true], [390, 900])
        func interruptionBannerUsesFreshRevisionAndDisablesOffline(offline: Bool, width: Int) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let agent = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 42, processRuntimeID: "fixture", workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "session", displayName: "Developer", workingDirectory: "/fixture", capabilities: .init(maximumInputBytes: 10_000), readiness: .ready)
            let node = AgentWorkflowNode(name: "Develop", agentInstanceID: agent.id)
            let definition = AgentWorkflowDefinition(name: "Fixture", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let id = UUID()
            var call = AgentWorkflowInvocation(id: id, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: id, toAgentID: agent.id, sources: [], input: .init(text: "Task")), createdAt: Date())
            call.instance = agent
            call.status = .running
            call.interruptedTurnID = "turn"
            run.invocations = [call]
            run.status = .paused
            let status = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: agent.workspacePane.paneID)
            #expect(status.canContinueInterruptedStep == true)
            run.revision += 10
            var operations: [ManageAgentWorkflows.Operation] = []
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { !offline }, supported: { true }) { request in
                #expect(request.expectedHostID == hostID)
                operations.append(request.operation)
                switch request.operation {
                case .run:
                    try await Task.sleep(for: .milliseconds(40))
                case .resume:
                    run.status = .running
                default: Issue.record("Unexpected request")
                }
                var response = AgentWorkflowResponse(hostID: hostID)
                response.run = .init(run, currentInstances: [agent])
                return response
            }
            let host = NSHostingView(rootView: AgentWorkflowContinuationBanner(status: status, endpoint: endpoint).environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: width, height: 180), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.setContentSize(.init(width: width, height: 180))
            host.layoutSubtreeIfNeeded()
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 where element("workflow-continue-interrupted-step", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let button = try #require(element("workflow-continue-interrupted-step", in: window))
            #expect(try action("isAccessibilityEnabled", on: button) == !offline)
            if !offline {
                #expect(try action("accessibilityPerformPress", on: button))
                _ = try action("accessibilityPerformPress", on: button)
                for _ in 0..<100 where operations.count < 2 {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(operations == [.run(run.id), .resume(run.id, expectedRevision: run.revision, roundLimit: nil)])
            } else {
                #expect(operations.isEmpty)
            }
        }

        @Test(arguments: [false, true])
        func awaitingStepCompletionBannerRemindsMatchingInvocationAndOpensRun(offline: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let paneA = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let paneB = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let agentA = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "a", workspacePane: paneA, paneID: "%1", conversationID: "s1", displayName: "Dev A", workingDirectory: "/a", capabilities: .init(maximumInputBytes: 10_000), readiness: .ready)
            let agentB = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 2, processRuntimeID: "b", workspacePane: paneB, paneID: "%2", conversationID: "s2", displayName: "Dev B", workingDirectory: "/b", capabilities: .init(maximumInputBytes: 10_000), readiness: .ready)
            let nodeA = AgentWorkflowNode(name: "Step A", agentInstanceID: agentA.id, completion: .explicit)
            let nodeB = AgentWorkflowNode(name: "Step B", agentInstanceID: agentB.id, completion: .explicit)
            let definition = AgentWorkflowDefinition(name: "Multi-turn", hostID: hostID, nodes: [nodeA, nodeB], edges: [], entryNodeID: nodeA.id)
            var run = AgentWorkflowRun(definition: definition, instances: [agentA, agentB], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let callAID = UUID(), callBID = UUID()
            var callA = AgentWorkflowInvocation(id: callAID, nodeID: nodeA.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: callAID, toAgentID: agentA.id, sources: [], input: .init(text: "A")), createdAt: Date())
            callA.instance = agentA
            callA.status = .running
            var stepA = AgentWorkflowStepTurn(id: "turn-a", transcriptPath: "/tmp/a", prompt: "A")
            stepA.stopped = true
            callA.stepTurn = stepA
            var callB = AgentWorkflowInvocation(id: callBID, nodeID: nodeB.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: callBID, toAgentID: agentB.id, sources: [], input: .init(text: "B")), createdAt: Date())
            callB.instance = agentB
            callB.status = .running
            var stepB = AgentWorkflowStepTurn(id: "turn-b", transcriptPath: "/tmp/b", prompt: "B")
            stepB.stopped = true
            callB.stepTurn = stepB
            run.invocations = [callA, callB]
            run.revision = 4
            let status = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: paneB.paneID)
            #expect(status.awaitingStepCompletion == true && AgentWorkflowContinuationBanner.shouldDisplay(for: status))
            var operations: [ManageAgentWorkflows.Operation] = []
            var openedRun = false
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { !offline }, supported: { true }) { request in
                operations.append(request.operation)
                var response = AgentWorkflowResponse(hostID: hostID)
                response.run = .init(run, currentInstances: [agentA, agentB])
                return response
            }
            let host = NSHostingView(rootView: AgentWorkflowContinuationBanner(status: status, endpoint: endpoint, paneID: paneB.paneID, openRun: { openedRun = true }).environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 180), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 where element("workflow-banner-remind", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element("workflow-awaiting-completion-banner", in: window) != nil)
            let remind = try #require(element("workflow-banner-remind", in: window))
            #expect(try action("isAccessibilityEnabled", on: remind) == !offline)
            if !offline {
                #expect(try action("accessibilityPerformPress", on: remind))
                for _ in 0..<100 where operations.count < 2 {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(operations == [.run(run.id), .remindStep(runID: run.id, invocationID: callBID, expectedRevision: 4)])
            }
            let openButton = try #require(element("workflow-banner-open-run", in: window))
            #expect(try action("accessibilityPerformPress", on: openButton))
            #expect(openedRun)
        }

        @Test
        func pausedAttentionBannerOpensWorkflowRun() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let agent = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "a", workspacePane: pane, paneID: "%1", conversationID: "s1", displayName: "Dev", workingDirectory: "/a", capabilities: .init(maximumInputBytes: 10_000), readiness: .ready)
            let node = AgentWorkflowNode(name: "Release", agentInstanceID: agent.id)
            let definition = AgentWorkflowDefinition(name: "Release workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            run.status = .paused
            let status = AgentWorkflowPaneStatus(run: run, hostID: hostID, needsAttention: true, paneID: pane.paneID)
            #expect(AgentWorkflowContinuationBanner.shouldDisplay(for: status))
            let navigation = AgentWorkflowNavigation()
            let endpoint = AgentWorkflowEndpoint(id: "host-route", name: "Host", connected: { true }, supported: { true }) { _ in
                AgentWorkflowResponse(hostID: hostID)
            }
            let host = NSHostingView(rootView: AgentWorkflowContinuationBanner(status: status, endpoint: endpoint)
                .environment(\.agentWorkflowNavigation, navigation)
                .environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 180), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 where element("workflow-attention-banner", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let button = try #require(element("workflow-banner-open-run", in: window))
            #expect(try action("accessibilityPerformPress", on: button))
            #expect(navigation.isPresented && navigation.path == [.host("host-route"), .run(route: "host-route", hostID: hostID, id: run.id)])
        }

        @Test
        func staleAwaitingBannerNeverRemindsAnotherWaitingPane() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let paneA = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let paneB = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let agentA = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "a", workspacePane: paneA, paneID: "%1", conversationID: "s1", displayName: "Dev A", workingDirectory: "/a", capabilities: .init(maximumInputBytes: 10_000), readiness: .ready)
            let agentB = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 2, processRuntimeID: "b", workspacePane: paneB, paneID: "%2", conversationID: "s2", displayName: "Dev B", workingDirectory: "/b", capabilities: .init(maximumInputBytes: 10_000), readiness: .ready)
            let nodeA = AgentWorkflowNode(name: "Step A", agentInstanceID: agentA.id, completion: .explicit)
            let nodeB = AgentWorkflowNode(name: "Step B", agentInstanceID: agentB.id, completion: .explicit)
            let definition = AgentWorkflowDefinition(name: "Multi-turn", hostID: hostID, nodes: [nodeA, nodeB], edges: [], entryNodeID: nodeA.id)
            var initialRun = AgentWorkflowRun(definition: definition, instances: [agentA, agentB], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let callAID = UUID(), callBID = UUID()
            var callA = AgentWorkflowInvocation(id: callAID, nodeID: nodeA.id, round: 1, delivery: .init(runID: initialRun.id, round: 1, invocationID: callAID, toAgentID: agentA.id, sources: [], input: .init(text: "A")), createdAt: Date())
            callA.instance = agentA
            callA.status = .running
            var stepA = AgentWorkflowStepTurn(id: "turn-a", transcriptPath: "/tmp/a", prompt: "A")
            stepA.stopped = true
            callA.stepTurn = stepA
            var callB = AgentWorkflowInvocation(id: callBID, nodeID: nodeB.id, round: 1, delivery: .init(runID: initialRun.id, round: 1, invocationID: callBID, toAgentID: agentB.id, sources: [], input: .init(text: "B")), createdAt: Date())
            callB.instance = agentB
            callB.status = .running
            var stepB = AgentWorkflowStepTurn(id: "turn-b", transcriptPath: "/tmp/b", prompt: "B")
            stepB.stopped = true
            callB.stepTurn = stepB
            initialRun.invocations = [callA, callB]
            let staleStatusB = AgentWorkflowPaneStatus(run: initialRun, hostID: hostID, paneID: paneB.paneID)

            // By the time B's banner refreshes, B has already succeeded while A is still waiting.
            var freshRun = initialRun
            freshRun.revision += 1
            callB.status = .succeeded
            callB.stepTurn?.completionRequested = true
            freshRun.invocations = [callA, callB]

            var operations: [ManageAgentWorkflows.Operation] = []
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                operations.append(request.operation)
                var response = AgentWorkflowResponse(hostID: hostID)
                response.run = .init(freshRun, currentInstances: [agentA, agentB])
                return response
            }
            let host = NSHostingView(rootView: AgentWorkflowContinuationBanner(status: staleStatusB, endpoint: endpoint, paneID: paneB.paneID, openRun: { }).environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 180), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 where element("workflow-banner-remind", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let remind = try #require(element("workflow-banner-remind", in: window))
            #expect(try action("accessibilityPerformPress", on: remind))
            for _ in 0..<100 where operations.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(operations == [.run(initialRun.id)])
        }

        @Test
        func awaitingBannerWithoutPaneIdentityOmitsInlineRemindButton() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let agent = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "a", workspacePane: pane, paneID: "%1", conversationID: "s1", displayName: "Dev", workingDirectory: "/a", capabilities: .init(maximumInputBytes: 10_000), readiness: .ready)
            let node = AgentWorkflowNode(name: "Step", agentInstanceID: agent.id, completion: .explicit)
            let definition = AgentWorkflowDefinition(name: "Multi-turn", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let callID = UUID()
            var call = AgentWorkflowInvocation(id: callID, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: agent.id, sources: [], input: .init(text: "Task")), createdAt: Date())
            call.instance = agent
            call.status = .running
            var step = AgentWorkflowStepTurn(id: "turn", transcriptPath: "/tmp/t", prompt: "Task")
            step.stopped = true
            call.stepTurn = step
            run.invocations = [call]
            let status = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: nil)
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { _ in
                Issue.record("Banner without pane identity must not issue remind requests")
                return AgentWorkflowResponse(hostID: hostID)
            }
            let host = NSHostingView(rootView: AgentWorkflowContinuationBanner(status: status, endpoint: endpoint, paneID: nil, openRun: { }).environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 180), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 where element("workflow-awaiting-completion-banner", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element("workflow-banner-remind", in: window) == nil)
            #expect(element("workflow-banner-open-run", in: window) != nil)
        }

        @Test(arguments: [false, true])
        func stalledStepBannerChecksProgressWithFreshRevisionAndOpensRun(offline: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let agent = AgentWorkflowInstance(hostID: hostID, pluginID: "antigravity", processID: 1, processRuntimeID: "a", workspacePane: pane, paneID: "%1", conversationID: "s1", displayName: "Dev", workingDirectory: "/a", capabilities: .init(maximumInputBytes: 10_000), readiness: .busy)
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, completion: .explicit)
            let definition = AgentWorkflowDefinition(name: "Stall test", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let callID = UUID()
            var call = AgentWorkflowInvocation(id: callID, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: agent.id, sources: [], input: .init(text: "Task")), createdAt: Date())
            call.instance = agent
            call.status = .running
            call.nativeTurnID = "turn-1"
            call.stalledSince = Date().addingTimeInterval(-300)
            call.stallReason = "No progress for 5m."
            run.invocations = [call]
            run.revision = 7
            let status = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: pane.paneID)
            #expect(status.stalled == true && AgentWorkflowContinuationBanner.shouldDisplay(for: status))
            var operations: [ManageAgentWorkflows.Operation] = []
            var openedRun = false
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { !offline }, supported: { true }) { request in
                operations.append(request.operation)
                var response = AgentWorkflowResponse(hostID: hostID)
                response.run = .init(run, currentInstances: [agent])
                return response
            }
            let host = NSHostingView(rootView: AgentWorkflowContinuationBanner(status: status, endpoint: endpoint, paneID: pane.paneID, openRun: { openedRun = true }).environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 180), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 where element("workflow-banner-check-in", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element("workflow-stalled-banner", in: window) != nil)
            let checkIn = try #require(element("workflow-banner-check-in", in: window))
            #expect(try action("isAccessibilityEnabled", on: checkIn) == !offline)
            if !offline {
                #expect(try action("accessibilityPerformPress", on: checkIn))
                for _ in 0..<100 where operations.count < 2 {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(operations == [.run(run.id), .checkInStep(runID: run.id, invocationID: callID, expectedRevision: 7)])
            }
            let openButton = try #require(element("workflow-banner-open-run", in: window))
            #expect(try action("accessibilityPerformPress", on: openButton))
            #expect(openedRun)
        }

        @Test
        func protectedStalledBannerOmitsCheckProgressButton() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let agent = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "a", workspacePane: pane, paneID: "%1", conversationID: "s1", displayName: "Publisher", workingDirectory: "/a", capabilities: .init(maximumInputBytes: 10_000), readiness: .busy)
            let action = AgentWorkflowNode(name: "Publish", agentInstanceID: agent.id, input: .init(text: "Publish"), completion: .replyEnded)
            var definition = AgentWorkflowDefinition(name: "Release", hostID: hostID, nodes: [action], edges: [], entryNodeID: action.id)
            try definition.insertApproval(before: action.id)
            var run = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let callID = UUID()
            var call = AgentWorkflowInvocation(id: callID, nodeID: action.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: agent.id, sources: [], input: .init(text: "Publish")), createdAt: Date())
            call.instance = agent
            call.status = .running
            call.nativeTurnID = "turn-1"
            call.stalledSince = Date().addingTimeInterval(-600)
            call.stallReason = "No progress for 10m on this approved action."
            run.invocations = [call]
            let status = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: pane.paneID)
            #expect(status.stalled == true && status.requiresApproval == true)
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { _ in
                Issue.record("Protected stalled banner must not send check-in requests")
                return AgentWorkflowResponse(hostID: hostID)
            }
            let host = NSHostingView(rootView: AgentWorkflowContinuationBanner(status: status, endpoint: endpoint, paneID: pane.paneID, openRun: { }).environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 180), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 where element("workflow-stalled-banner", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element("workflow-banner-check-in", in: window) == nil)
            #expect(element("workflow-banner-open-run", in: window) != nil)
        }

        @Test(
            "R6 (round 2): Stalled banner hides Check progress after complete-step or exit-loop while preserving May be stuck reminder and legacy ordinary stalled check-in",
            arguments: ["complete-step", "exit-loop"]
        )
        func completionOrLoopExitRequestedStalledBannerOmitsCheckProgressButton(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let agent = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "a", workspacePane: pane, paneID: "%1", conversationID: "s1", displayName: "Dev", workingDirectory: "/a", capabilities: .init(maximumInputBytes: 10_000), readiness: .busy)
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, completion: .explicit)
            let definition = AgentWorkflowDefinition(name: "Background wait", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var run = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let callID = UUID()
            var call = AgentWorkflowInvocation(id: callID, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: agent.id, sources: [], input: .init(text: "Task")), createdAt: Date())
            call.instance = agent
            call.status = .running
            call.nativeTurnID = "turn-1"
            var turn = AgentWorkflowStepTurn(id: "turn-1", transcriptPath: "/tmp/t", prompt: "Task")
            if mode == "complete-step" {
                turn.completionRequested = true
            }
            call.stepTurn = turn
            call.stalledSince = Date().addingTimeInterval(-300)
            call.stallReason = "No progress for 5m while waiting on background work after a completion request."
            run.invocations = [call]
            if mode == "exit-loop" {
                run.loopExitRequest = .init(invocationID: callID, reason: "Approved", requestedAt: Date())
            }
            let status = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: pane.paneID)
            #expect(status.status == .running && status.stalled == true && status.canCheckStalledProgress == false)
            #expect(AgentWorkflowContinuationBanner.shouldDisplay(for: status))
            let endpoint = AgentWorkflowEndpoint(id: "fixture-r6", name: "Host", connected: { true }, supported: { true }) { _ in
                Issue.record("Stalled banner after \(mode) must not send check-in requests")
                return AgentWorkflowResponse(hostID: hostID)
            }
            var openedRun = false
            let host = NSHostingView(rootView: AgentWorkflowContinuationBanner(status: status, endpoint: endpoint, paneID: pane.paneID, openRun: { openedRun = true }).environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 180), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 where element("workflow-stalled-banner", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element("workflow-banner-check-in", in: window) == nil)
            let openButton = try #require(element("workflow-banner-open-run", in: window))
            #expect(try action("accessibilityPerformPress", on: openButton))
            #expect(openedRun)

            // Contrast: legacy Host payload omitting `canCheckStalledProgress` on an ordinary stalled step still shows Check progress.
            var ordinaryRun = run
            ordinaryRun.loopExitRequest = nil
            ordinaryRun.invocations[0].stepTurn?.completionRequested = false
            ordinaryRun.revision = 9
            let legacyJSON = """
            {"hostID":"\(hostID.uuidString)","runID":"\(ordinaryRun.id.uuidString)","name":"Background wait","status":"running","round":1,"verifying":false,"needsAttention":true,"stalled":true}
            """
            let legacyStatus = try JSONDecoder().decode(AgentWorkflowPaneStatus.self, from: Data(legacyJSON.utf8))
            #expect(legacyStatus.canCheckStalledProgress == nil)
            var operations: [ManageAgentWorkflows.Operation] = []
            let ordinaryEndpoint = AgentWorkflowEndpoint(id: "fixture-r6-legacy", name: "Host", connected: { true }, supported: { true }) { request in
                operations.append(request.operation)
                var response = AgentWorkflowResponse(hostID: hostID)
                response.run = .init(ordinaryRun, currentInstances: [agent])
                return response
            }
            let legacyHost = NSHostingView(rootView: AgentWorkflowContinuationBanner(status: legacyStatus, endpoint: ordinaryEndpoint, paneID: pane.paneID, openRun: { }).environment(\.scenePhase, .active))
            let legacyWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 180), styleMask: .titled, backing: .buffered, defer: false)
            legacyWindow.isReleasedWhenClosed = false
            legacyWindow.contentView = legacyHost
            legacyWindow.orderBack(nil)
            defer { legacyWindow.close() }
            for _ in 0..<100 where element("workflow-banner-check-in", in: legacyWindow) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let checkIn = try #require(element("workflow-banner-check-in", in: legacyWindow))
            #expect(try action("accessibilityPerformPress", on: checkIn))
            for _ in 0..<100 where operations.count < 2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(operations == [.run(ordinaryRun.id), .checkInStep(runID: ordinaryRun.id, invocationID: callID, expectedRevision: 9)])
        }
    }
#endif
