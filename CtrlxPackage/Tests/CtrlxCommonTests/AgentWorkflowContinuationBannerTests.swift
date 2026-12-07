#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon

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
    }
#endif
