#if os(macOS)
    import AppKit
    import Clocks
    import CtrlxNetworking
    import Dependencies
    import Observation
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor @Suite(.serialized)
    struct AgentWorkflowRunLoadingTests {
        @Test("A notification waits for capabilities, loads immediately and retains content across reconnects", arguments: [false, true])
        func notificationLoading(supported: Bool) async throws {
            let transport = Transport(supported: supported)
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 750, height: 1_400), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowRunView(endpoint: transport.endpoint, hostID: transport.run.definition.hostID, runID: transport.run.id, openAgent: { _ in })
            }.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            try await wait { contains("Connecting to Host…", in: window) }
            #expect(transport.requests.isEmpty)
            #expect(!contains("Update the Host Mac", in: window))
            #expect(!contains("Retry loading initial task", in: window))

            transport.connected = true
            try await wait { contains("Waiting for Host information…", in: window) }
            #expect(transport.requests.isEmpty, "A successful handshake does not supply Workflow capabilities")
            #expect(!contains("Update the Host Mac", in: window))
            #expect(!contains("Retry loading initial task", in: window))

            transport.ready = true
            if !supported {
                try await wait { contains("Update the Host Mac", in: window) }
                #expect(transport.requests.isEmpty, "Confirmed old Hosts must still be rejected")
                return
            }
            try await wait { contains("Frozen initial task", in: window) && contains("Saved result", in: window) }
            #expect(!contains("Waiting for Host information…", in: window))
            #expect(!contains("Update the Host Mac", in: window))
            #expect(!contains("Retry loading", in: window))
            let reads = transport.requests.filter { $0 == .runDefinition(transport.run.id) }.count

            transport.connected = false
            transport.ready = false
            try await wait { contains("Connecting to Host…", in: window) }
            #expect(contains("Frozen initial task", in: window) && contains("Saved result", in: window))
            let count = transport.requests.count
            transport.connected = true
            try await wait { contains("Waiting for Host information…", in: window) }
            #expect(transport.requests.count == count)
            transport.ready = true
            try await wait { transport.requests.count > count }
            #expect(contains("Frozen initial task", in: window) && contains("Saved result", in: window))
            #expect(transport.requests.filter { $0 == .runDefinition(transport.run.id) }.count == reads)
            #expect(!contains("Retry loading", in: window))
        }

        @MainActor @Observable
        final class Transport {
            var connected = false
            var ready = false
            let supported: Bool
            let run: AgentWorkflowRun
            @ObservationIgnored var requests: [ManageAgentWorkflows.Operation] = []

            init(supported: Bool) {
                self.supported = supported
                let node = AgentWorkflowNode(name: "Commit", content: .init(text: "Fixture"))
                let definition = AgentWorkflowDefinition(name: "Notification run", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Frozen initial task"))
                var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                let id = UUID()
                let delivery = AgentWorkflowDelivery(runID: run.id, round: 1, invocationID: id, toAgentID: nil, sources: [], input: .init(text: "Fixture"))
                var invocation = AgentWorkflowInvocation(id: id, nodeID: node.id, round: 1, delivery: delivery, createdAt: Date())
                invocation.status = .succeeded
                invocation.result = .init(invocationID: id, nativeTurnID: "fixture", text: "Saved result", completedAt: Date())
                run.status = .completed
                run.invocations = [invocation]
                self.run = run
            }

            var endpoint: AgentWorkflowEndpoint {
                .init(id: "loading-fixture", name: "Host", connected: { self.connected }, supported: { self.supported }, ready: { self.ready }) { command in
                    #expect(self.connected && self.ready && self.supported)
                    #expect(command.expectedHostID == self.run.definition.hostID)
                    self.requests.append(command.operation)
                    var response = AgentWorkflowResponse(hostID: self.run.definition.hostID)
                    switch command.operation {
                    case .run: response.run = .init(self.run, currentInstances: [])
                    case .runDefinition: response.definition = self.run.definition
                    case .invocations: response.invocations = .init(items: self.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                    case .text: response.text = .init(text: "Saved result", nextOffset: nil, totalBytes: 12)
                    default: Issue.record("Viewing a notification must only read its saved run")
                    }
                    return response
                }
            }
        }

        private func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(condition(), "Workflow loading did not update")
        }

        private func contains(_ text: String, in root: NSObject) -> Bool {
            var queue = [root], seen: Set<ObjectIdentifier> = []
            while !queue.isEmpty {
                let item = queue.removeFirst()
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                for name in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] {
                    let selector = NSSelectorFromString(name)
                    if item.responds(to: selector), let value = item.perform(selector)?.takeUnretainedValue() as? String, value.contains(text) {
                        return true
                    }
                }
                let selector = NSSelectorFromString("accessibilityChildren")
                if item.responds(to: selector) {
                    queue += item.perform(selector)?.takeUnretainedValue() as? [NSObject] ?? []
                }
                queue += (item as? NSView)?.subviews ?? []
                if let window = item as? NSWindow, let content = window.contentView {
                    queue.append(content)
                }
            }
            return false
        }
    }
#endif
