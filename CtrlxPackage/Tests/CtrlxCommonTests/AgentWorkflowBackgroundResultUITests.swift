#if os(macOS)
    import AppKit
    import Clocks
    import CryptoKit
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import Testing
    @testable import CtrlxCommon

    @MainActor
    @Suite(.serialized)
    struct AgentWorkflowBackgroundResultUITests {
        @Test(arguments: ["agent", "detail", "popover"], ["ready", "expired", "race", "unverified"])
        func continueOpensReviewWithoutAdoptingOrResuming(source: String, mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var fixture = WorkflowContinueFixture(expired: mode == "expired")
            let fromTerminal = source != "detail"
            let callID = fixture.run.invocations[0].id
            let text = "原任务的实现已完成。核验后仍需单独点击 Continue。"
            var resumes = 0, confirmations = 0, reviews = 0
            var advertised = mode != "race"
            let endpoint = AgentWorkflowEndpoint(id: "continue-review", name: "Host", connected: { true }, supported: { true }) { request in
                #expect(request.expectedHostID == nil || request.expectedHostID == fixture.hostID)
                var response = fixture.response
                if !advertised {
                    response.backgroundResultInvocationIDs = nil
                }
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(fixture.run, includingAgents: true)], nextOffset: nil)
                case .run: break
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: text, nextOffset: nil, totalBytes: text.utf8.count)
                case let .backgroundResult(run, invocation, offset):
                    #expect(run == fixture.run.id && invocation == callID && offset == 0)
                    reviews += 1
                    if mode == "unverified" {
                        throw AgentWorkflowError("The original task's reply could not be verified.")
                    }
                    response.backgroundResult = .init(invocationID: callID, revision: fixture.run.revision, sha256: SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
                    response.text = .init(text: text, nextOffset: nil, totalBytes: text.utf8.count)
                case let .acceptBackgroundResult(run, invocation, revision, _):
                    #expect(run == fixture.run.id && invocation == callID && revision == fixture.run.revision)
                    confirmations += 1
                    fixture.run.invocations[0].status = .succeeded
                    fixture.run.revision += 1
                    response = fixture.response
                case .resume:
                    resumes += 1
                    if mode == "race", !advertised {
                        advertised = true
                        throw AgentWorkflowError("A background reply now needs review")
                    }
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response = fixture.response
                default: Issue.record("Continue review must not renew, adopt or deliver work automatically")
                }
                return response
            }
            let view: AnyView = fromTerminal
                ? AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: fixture.instance.workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
                : AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: fixture.hostID, runID: fixture.run.id, openAgent: { _ in }) })
            let host = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 850), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            let popover = NSPopover()
            if source == "popover" {
                let anchor = NSView(frame: .init(x: 0, y: 0, width: 700, height: 850))
                window.contentView = anchor
                popover.contentViewController = NSHostingController(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
                popover.contentSize = .init(width: 700, height: 850)
                popover.show(relativeTo: .init(x: 10, y: 10, width: 20, height: 20), of: anchor, preferredEdge: .maxY)
            }
            defer {
                popover.close()
                window.close()
            }
            let control = fromTerminal ? "workflow-agent-control" : "workflow-run-control"
            let button = try await waitForElement(control)
            _ = press(button)
            for _ in 0..<100 where reviews == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(reviews == 1, "Continue must request the review before it can be displayed")
            let target = mode == "unverified" ? "workflow-background-error" : "workflow-background-accept"
            _ = try await waitForElement(target)
            #expect(reviews == 1 && confirmations == 0 && fixture.run.status == .paused)
            #expect(resumes == (mode == "race" ? 1 : 0))
            #expect((visibleElement("workflow-background-accept") != nil) == (mode != "unverified"))
            if mode == "ready" {
                if let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"], let view = NSApp.windows.flatMap(\.sheets).first?.contentView {
                    view.layoutSubtreeIfNeeded()
                    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("continue-review-\(source).png"))
                }
                _ = try press(await waitForElement("workflow-background-accept"))
                _ = try press(await waitForElement("workflow-background-confirm"))
                for _ in 0..<100 where confirmations == 0 || visibleElement("workflow-background-accept") != nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(confirmations == 1 && resumes == 0 && fixture.run.status == .paused)
                _ = try press(await waitForElement(control))
                for _ in 0..<100 where resumes == 0 {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(resumes == 1 && fixture.run.status == .running)
            }
        }

        @Test(arguments: ["reply", "unverified"])
        func reviewRendersOnlyVerifiedReplyAndNeverConfirmsAutomatically(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), runID = UUID(), callID = UUID()
            let text = "原任务的实现已完成。\n请核对这份回复后，再决定是否交接下游。"
            var reads = 0, mutations = 0
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                guard case .backgroundResult = request.operation else {
                    mutations += 1
                    throw AgentWorkflowError("Unexpected automatic confirmation")
                }
                reads += 1
                if mode == "unverified" {
                    throw AgentWorkflowError("The original task's reply could not be verified.")
                }
                var response = AgentWorkflowResponse(hostID: hostID)
                response.backgroundResult = .init(invocationID: callID, revision: 7, sha256: SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
                response.text = .init(text: text, nextOffset: nil, totalBytes: text.utf8.count)
                return response
            }
            let host = NSHostingView(rootView: NavigationStack {
                AgentWorkflowBackgroundResultView(endpoint: endpoint, hostID: hostID, runID: runID, invocationID: callID, openAgent: { }, accepted: { _ in Issue.record("Review alone must not confirm a result") })
            }.environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            let target = mode == "reply" ? "workflow-background-accept" : "workflow-background-error"
            for _ in 0..<100 where element(target, in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element(target, in: window) != nil)
            #expect((element("workflow-background-reply", in: window) != nil) == (mode == "reply"))
            #expect((element("workflow-background-accept", in: window) != nil) == (mode == "reply"))
            #expect(reads == 1 && mutations == 0)
            if let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"] {
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("background-review-\(mode).png"))
            }
        }

        private func element(_ id: String, in root: Any) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            return element(id, in: root, visited: &visited)
        }

        private func element(_ id: String, in root: Any, visited: inout Set<ObjectIdentifier>) -> NSObject? {
            guard let object = root as? NSObject else { return nil }
            guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
            let selector = NSSelectorFromString("accessibilityIdentifier")
            if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == id {
                return object
            }
            let children = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
                for child in values {
                    if let found = element(id, in: child, visited: &visited) {
                        return found
                    }
                }
            }
            if let view = object as? NSView {
                for child in view.subviews {
                    if let found = element(id, in: child, visited: &visited) {
                        return found
                    }
                }
            }
            return nil
        }

        private func visibleElement(_ id: String) -> NSObject? {
            NSApp.windows.reversed().filter(\.isVisible).lazy.compactMap { element(id, in: $0) }.first
        }

        private func waitForElement(_ id: String) async throws -> NSObject {
            for _ in 0..<100 {
                if let found = visibleElement(id) {
                    return found
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return try #require(visibleElement(id), "Missing \(id)")
        }

        private func press(_ object: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard object.responds(to: selector), let implementation = object.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }
    }
#endif
