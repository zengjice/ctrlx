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
                case .terminal,
                     .run: break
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
                case let .acceptBackgroundResult(run, invocation, revision, _, _, _, _, _):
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
                AgentWorkflowBackgroundResultView(endpoint: endpoint, hostID: hostID, runID: runID, invocationID: callID, accepted: { _ in Issue.record("Review alone must not confirm a result") })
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

        @Test("Elevated background review displays live/later-turn/unrequested warnings and sends audited confirmation fields")
        func elevatedBackgroundReviewShowsWarningsAndSendsAuditedFields() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), runID = UUID(), callID = UUID()
            let text = "Saved background reply from live process."
            let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            var captured: (turnID: String?, live: Bool?, later: Bool?, unrequested: Bool?)?
            let endpoint = AgentWorkflowEndpoint(id: "elevated", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .backgroundResult:
                    response.backgroundResult = .init(
                        invocationID: callID,
                        revision: 9,
                        sha256: digest,
                        turnID: "turn-1",
                        originalProcessStillRunning: true,
                        hasLaterConversationTurns: true,
                        completionNotRequested: true
                    )
                    response.text = .init(text: text, nextOffset: nil, totalBytes: text.utf8.count)
                case let .acceptBackgroundResult(_, _, rev, sha, turnID, live, later, unrequested):
                    #expect(rev == 9 && sha == digest)
                    captured = (turnID, live, later, unrequested)
                    let node = AgentWorkflowNode(name: "Implement", content: .init(text: "Task"))
                    var run = AgentWorkflowRun(
                        id: runID,
                        definition: .init(name: "Flow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
                        instances: [], createdAt: Date(), authorizationExpiresAt: .distantFuture
                    )
                    run.status = .paused
                    response.run = AgentWorkflowRunState(run, currentInstances: [])
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }
            var acceptedCount = 0
            let host = NSHostingView(rootView: NavigationStack {
                AgentWorkflowBackgroundResultView(endpoint: endpoint, hostID: hostID, runID: runID, invocationID: callID, accepted: { _ in acceptedCount += 1 })
            }.environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            for _ in 0..<100 where element("workflow-background-accept", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element("workflow-background-live-warning", in: window) != nil)
            #expect(element("workflow-background-later-turns-warning", in: window) != nil)
            #expect(element("workflow-background-unrequested-warning", in: window) != nil)
            _ = try press(#require(element("workflow-background-accept", in: window)))
            _ = try press(await waitForElement("workflow-background-confirm"))
            for _ in 0..<100 where captured == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let sent = try #require(captured)
            #expect(sent.turnID == "turn-1")
            #expect(sent.live == true)
            #expect(sent.later == true)
            #expect(sent.unrequested == true)
            #expect(acceptedCount == 1)
        }

        @Test("Running background-wait view offers Pause & review saved reply and hides Check progress when completion or finish is requested")
        func runningBackgroundWaitOffersPauseAndReviewAndDisablesCheckProgressAfterCompletionRequest() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var fixture = WorkflowContinueFixture(expired: false)
            fixture.run.status = .running
            fixture.run.invocations[0].status = .running
            fixture.run.invocations[0].nativeTurnID = "turn-bg"
            var turn = AgentWorkflowStepTurn(id: "turn-bg", transcriptPath: "/mock", prompt: "Original task")
            turn.completionRequested = true
            fixture.run.invocations[0].stepTurn = turn
            let callID = fixture.run.invocations[0].id
            let text = "Saved background reply"
            let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            var paused = false
            var reviewed = 0
            let endpoint = AgentWorkflowEndpoint(id: "bg-pause-review", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: fixture.hostID)
                switch request.operation {
                case .run:
                    response.run = AgentWorkflowRunState(
                        fixture.run,
                        currentInstances: [fixture.instance],
                        backgroundWaitingInvocationIDs: paused ? [] : [callID]
                    )
                    response.backgroundResultInvocationIDs = paused ? [callID] : nil
                case .runDefinition:
                    response.definition = fixture.run.definition
                case .invocations:
                    response.invocations = .init(items: fixture.run.invocations.map {
                        AgentWorkflowInvocationSummary($0, waitingForBackgroundWork: !paused)
                    }, nextOffset: nil)
                case .pause:
                    paused = true
                    fixture.run.status = .paused
                    fixture.run.revision += 1
                    response.run = AgentWorkflowRunState(fixture.run, currentInstances: [fixture.instance])
                    response.backgroundResultInvocationIDs = [callID]
                case .backgroundResult:
                    reviewed += 1
                    response.backgroundResult = .init(
                        invocationID: callID,
                        revision: fixture.run.revision,
                        sha256: digest,
                        turnID: "turn-bg",
                        originalProcessStillRunning: true
                    )
                    response.text = .init(text: text, nextOffset: nil, totalBytes: text.utf8.count)
                default:
                    throw AgentWorkflowError("Unexpected operation: \(request.operation)")
                }
                return response
            }
            let host = NSHostingView(rootView: NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: fixture.hostID, runID: fixture.run.id, openAgent: { _ in })
            }.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 850), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            let pauseReviewButton = try await waitForElement("workflow-pause-review-background-\(callID)")
            // S3: completionRequested == true must hide row Check progress button.
            #expect(element("workflow-row-check-in-\(callID)", in: window) == nil)
            _ = press(pauseReviewButton)
            for _ in 0..<100 where reviewed == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(paused && reviewed == 1)
            _ = try await waitForElement("workflow-background-accept")
        }

        @Test("R5: Clicking Pause & review saved reply on parallel step A never falls back to opening step B's review sheet")
        func parallelPauseAndReviewNeverFallsBackToOtherBranch() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let paneA = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let paneB = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let devA = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 21, processRuntimeID: "r21",
                workspacePane: paneA, paneID: "%1", conversationID: "cA", displayName: "Dev A", workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let devB = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 22, processRuntimeID: "r22",
                workspacePane: paneB, paneID: "%2", conversationID: "cB", displayName: "Dev B", workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let rootNode = AgentWorkflowNode(name: "Start", content: .init(text: "Kickoff"))
            let nodeA = AgentWorkflowNode(name: "Branch A", agentInstanceID: devA.id, completion: .explicit)
            let nodeB = AgentWorkflowNode(name: "Branch B", agentInstanceID: devB.id, completion: .explicit)
            var run = AgentWorkflowRun(
                definition: .init(
                    name: "Parallel BG",
                    hostID: hostID,
                    nodes: [rootNode, nodeA, nodeB],
                    edges: [.init(source: rootNode.id, target: nodeA.id), .init(source: rootNode.id, target: nodeB.id)],
                    entryNodeID: rootNode.id
                ),
                instances: [devA, devB], createdAt: Date(), authorizationExpiresAt: .distantFuture
            )
            let callAID = UUID()
            let callBID = UUID()
            var callA = AgentWorkflowInvocation(
                id: callAID, nodeID: nodeA.id, round: 1,
                delivery: .init(runID: run.id, round: 1, invocationID: callAID, toAgentID: devA.id, sources: [], input: .init()),
                createdAt: Date()
            )
            callA.instance = devA
            callA.status = .running
            callA.nativeTurnID = "tA"
            var callB = AgentWorkflowInvocation(
                id: callBID, nodeID: nodeB.id, round: 1,
                delivery: .init(runID: run.id, round: 1, invocationID: callBID, toAgentID: devB.id, sources: [], input: .init()),
                createdAt: Date()
            )
            callB.instance = devB
            callB.status = .running
            callB.nativeTurnID = "tB"
            run.invocations = [callA, callB]

            var paused = false
            var reviewedIDs: [UUID] = []
            let endpoint = AgentWorkflowEndpoint(id: "parallel-bg-r5", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .run:
                    response.run = AgentWorkflowRunState(
                        run, currentInstances: [devA, devB],
                        backgroundWaitingInvocationIDs: paused ? [] : [callAID, callBID]
                    )
                    response.backgroundResultInvocationIDs = paused ? [callBID] : nil
                case .runDefinition:
                    response.definition = run.definition
                case .invocations:
                    response.invocations = .init(items: run.invocations.map {
                        AgentWorkflowInvocationSummary($0, waitingForBackgroundWork: !paused)
                    }, nextOffset: nil)
                case .pause:
                    paused = true
                    run.status = .paused
                    run.revision += 1
                    response.run = AgentWorkflowRunState(run, currentInstances: [devA, devB])
                    // Only branch B is reviewable; branch A is not ready yet!
                    response.backgroundResultInvocationIDs = [callBID]
                case let .backgroundResult(_, invocationID, _):
                    reviewedIDs.append(invocationID)
                    throw AgentWorkflowError("Must not open branch B when clicking branch A")
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }
            let host = NSHostingView(rootView: NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: run.id, openAgent: { _ in })
            }.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 850), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            let buttonA = try await waitForElement("workflow-pause-review-background-\(callAID)")
            _ = press(buttonA)
            for _ in 0..<100 where !paused {
                try await Task.sleep(for: .milliseconds(20))
            }
            // Give SwiftUI a brief moment to settle any sheet presentation if it were erroneously triggered.
            try await Task.sleep(for: .milliseconds(150))
            #expect(paused)
            #expect(reviewedIDs.isEmpty)
            #expect(visibleElement("workflow-background-accept") == nil)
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
