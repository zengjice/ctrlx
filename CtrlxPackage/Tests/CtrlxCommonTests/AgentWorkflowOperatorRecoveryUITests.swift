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
    struct AgentWorkflowOperatorRecoveryUITests {
        @Test("Latest reply pagination assembles multi-page UTF-8 text and discards preview if revision, turnID, or digest changes mid-read", arguments: ["ok", "revision-changed", "turn-changed", "digest-changed", "bytes-changed"])
        func latestReplyPaginationConsistency(mode: String) async throws {
            let hostID = UUID(), runID = UUID(), callID = UUID()
            let part1 = String(repeating: "修复方案第一页。", count: 40)
            let part2 = String(repeating: "第二页完整输出。", count: 40)
            let full = part1 + part2
            let digest = SHA256.hash(data: Data(full.utf8)).map { String(format: "%02x", $0) }.joined()
            var pageCalls = 0
            let endpoint = AgentWorkflowEndpoint(id: "latest-paging", name: "Host", connected: { true }, supported: { true }) { request in
                guard case let .latestReply(run, call, offset) = request.operation else {
                    throw AgentWorkflowError("Unexpected operation")
                }
                #expect(run == runID && call == callID)
                pageCalls += 1
                var response = AgentWorkflowResponse(hostID: hostID)
                if offset == 0 {
                    response.latestReply = .init(invocationID: callID, revision: 5, turnID: "step-10", isFollowUpTurn: true, sha256: digest)
                    response.text = .init(text: part1, nextOffset: part1.utf8.count, totalBytes: full.utf8.count)
                } else {
                    #expect(offset == part1.utf8.count)
                    response.latestReply = .init(
                        invocationID: callID,
                        revision: mode == "revision-changed" ? 6 : 5,
                        turnID: mode == "turn-changed" ? "step-12" : "step-10",
                        isFollowUpTurn: true,
                        sha256: mode == "digest-changed" ? "0000" : digest
                    )
                    response.text = .init(
                        text: part2,
                        nextOffset: nil,
                        totalBytes: mode == "bytes-changed" ? full.utf8.count + 1 : full.utf8.count
                    )
                }
                return response
            }
            if mode == "ok" {
                let loaded = try await endpoint.latestReply(runID: runID, invocationID: callID, hostID: hostID)
                #expect(pageCalls == 2)
                #expect(loaded.text == full && loaded.descriptor.turnID == "step-10" && loaded.descriptor.isFollowUpTurn)
            } else {
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await endpoint.latestReply(runID: runID, invocationID: callID, hostID: hostID)
                }
                #expect(pageCalls == 2)
            }
        }

        @Test("Run Detail exposes Review latest reply and Mark for retry with two-step confirmations and audit label", arguments: ["latest", "retry"])
        func runViewLatestReplyAndMarkForRetryFlows(action: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var fixture = WorkflowContinueFixture()
            let callID = fixture.run.invocations[0].id
            let replyText = "Cross-turn fix complete."
            let digest = SHA256.hash(data: Data(replyText.utf8)).map { String(format: "%02x", $0) }.joined()
            var latestAccepts = 0, retryMarks = 0, resumes = 0
            let endpoint = AgentWorkflowEndpoint(id: "op-ui-\(action)", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: fixture.hostID)
                response.run = .init(fixture.run, currentInstances: [fixture.instance])
                let uncertain = fixture.run.invocations[0].status == .uncertain
                response.backgroundResultInvocationIDs = []
                response.recoverableUncertainInvocationIDs = uncertain ? [callID] : nil
                response.latestReplyInvocationIDs = uncertain ? [callID] : nil
                switch request.operation {
                case .terminal,
                     .run: break
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: replyText, nextOffset: nil, totalBytes: replyText.utf8.count)
                case .attachments: response.attachments = []
                case let .latestReply(run, invocation, offset):
                    #expect(run == fixture.run.id && invocation == callID && offset == 0)
                    response.latestReply = .init(invocationID: callID, revision: fixture.run.revision, turnID: "step-12", isFollowUpTurn: true, sha256: digest)
                    response.text = .init(text: replyText, nextOffset: nil, totalBytes: replyText.utf8.count)
                case let .acceptLatestReply(run, invocation, rev, turnID, sha, _):
                    #expect(run == fixture.run.id && invocation == callID && rev == fixture.run.revision && turnID == "step-12" && sha == digest)
                    latestAccepts += 1
                    fixture.run.invocations[0].status = .succeeded
                    fixture.run.invocations[0].result = .init(invocationID: callID, nativeTurnID: turnID, text: replyText, completedAt: Date(), operatorConfirmedAt: Date())
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                    response.recoverableUncertainInvocationIDs = nil
                    response.latestReplyInvocationIDs = nil
                case let .retryUncertainStep(run, invocation, rev):
                    #expect(run == fixture.run.id && invocation == callID && rev == fixture.run.revision)
                    retryMarks += 1
                    fixture.run.invocations[0].status = .failed
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                    response.recoverableUncertainInvocationIDs = nil
                    response.latestReplyInvocationIDs = nil
                case .resume:
                    resumes += 1
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }
            let view = NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: fixture.hostID, runID: fixture.run.id, openAgent: { _ in })
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 860), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let retryButton = try await waitForElement("workflow-mark-retry-\(callID)")
            let latestButton = try await waitForElement("workflow-review-latest-\(callID)")
            if action == "latest" {
                _ = press(latestButton)
                _ = try await waitForElement("workflow-latest-reply-followup-notice")
                _ = try await waitForElement("workflow-latest-reply-text")
                _ = try press(await waitForElement("workflow-latest-reply-accept"))
                #expect(latestAccepts == 0 && resumes == 0)
                _ = try press(await waitForElement("workflow-latest-reply-confirm"))
                for _ in 0..<100 where latestAccepts == 0 {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(latestAccepts == 1 && retryMarks == 0 && resumes == 0)
                #expect(fixture.run.status == .paused)
                _ = try await waitForElement("workflow-operator-confirmed-output-notice")
            } else {
                _ = press(retryButton)
                let confirmRetry = try await waitForElement("workflow-confirm-mark-retry")
                #expect(retryMarks == 0 && resumes == 0)
                _ = press(confirmRetry)
                for _ in 0..<100 where retryMarks == 0 {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(retryMarks == 1 && latestAccepts == 0 && resumes == 0)
                #expect(fixture.run.status == .paused && fixture.run.invocations[0].status == .failed)
            }
        }

        @Test("Parallel failed steps require Continue confirmation listing every retried step and stating succeeded steps will not rerun", arguments: [false, true])
        func parallelFailedStepsRequireContinueConfirmation(fromAgentList: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let agents = (0..<3).map { index in
                AgentWorkflowInstance(
                    hostID: hostID, pluginID: "antigravity", processID: Int32(10 + index), processRuntimeID: "rt-\(index)",
                    workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(index)", conversationID: "conv-\(index)", displayName: "Agent \(index)",
                    workingDirectory: "/work", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
                )
            }
            let impl = AgentWorkflowNode(name: "Implement", agentInstanceID: agents[0].id)
            let revA = AgentWorkflowNode(name: "Reviewer A", agentInstanceID: agents[1].id)
            let revB = AgentWorkflowNode(name: "Reviewer B", agentInstanceID: agents[2].id)
            let definition = AgentWorkflowDefinition(
                name: "Parallel Review",
                hostID: hostID,
                nodes: [impl, revA, revB],
                edges: [.init(source: impl.id, target: revA.id), .init(source: impl.id, target: revB.id)],
                entryNodeID: impl.id
            )
            var run = AgentWorkflowRun(definition: definition, instances: agents, createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            run.status = .paused
            func makeCall(_ node: AgentWorkflowNode, _ agent: AgentWorkflowInstance, _ status: AgentWorkflowInvocationStatus) -> AgentWorkflowInvocation {
                let id = UUID()
                var call = AgentWorkflowInvocation(
                    id: id, nodeID: node.id, round: 1,
                    delivery: .init(runID: run.id, round: 1, invocationID: id, toAgentID: agent.id, sources: [], input: .init(text: "Task")),
                    createdAt: Date()
                )
                call.instance = agent
                call.status = status
                if status == .succeeded {
                    call.result = .init(invocationID: id, nativeTurnID: "t0", text: "Done", completedAt: Date())
                }
                return call
            }
            run.invocations = [
                makeCall(impl, agents[0], .succeeded),
                makeCall(revA, agents[1], .failed),
                makeCall(revB, agents[2], .failed),
            ]
            let runState = AgentWorkflowRunState(run, currentInstances: agents)
            #expect(runState.retryableFailedStepNames == ["Reviewer A", "Reviewer B"])
            #expect(runState.succeededStepNamesInCurrentRound == ["Implement"])
            let confirmationText = try #require(runState.continueRetryConfirmationMessage)
            #expect(confirmationText.contains("Reviewer A, Reviewer B"))
            #expect(confirmationText.contains("Implement") && confirmationText.contains("will not be rerun"))

            var resumes = 0
            let endpoint = AgentWorkflowEndpoint(id: "parallel-ui", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                response.run = .init(run, currentInstances: agents)
                response.backgroundResultInvocationIDs = []
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run: break
                case .runDefinition: response.definition = run.definition
                case .invocations: response.invocations = .init(items: run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .resume:
                    resumes += 1
                    run.status = .running
                    run.revision += 1
                    response.run = .init(run, currentInstances: agents)
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }
            let view: AnyView = fromAgentList
                ? AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: agents[0].workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
                : AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: run.id, openAgent: { _ in }) })
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 860), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let controlID = fromAgentList ? "workflow-agent-control" : "workflow-run-control"
            let confirmID = fromAgentList ? "workflow-agent-confirm-continue-retry" : "workflow-confirm-continue-retry"
            _ = try press(await waitForElement(controlID))
            let confirmButton = try await waitForElement(confirmID)
            #expect(resumes == 0 && run.status == .paused)
            _ = press(confirmButton)
            for _ in 0..<100 where resumes == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(resumes == 1 && run.status == .running)
        }

        @Test("Parallel retry confirmation freezes revision and step list, refusing submission and re-prompting when another branch fails before confirm", arguments: [false, true])
        func parallelRetryConfirmationRejectsStaleRevisionAndReprompts(expiredAuthorization: Bool) async throws {
            let hostID = UUID()
            let agents = (0..<3).map { index in
                AgentWorkflowInstance(
                    hostID: hostID, pluginID: "antigravity", processID: Int32(10 + index), processRuntimeID: "rt-\(index)",
                    workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(index)", conversationID: "conv-\(index)", displayName: "Agent \(index)",
                    workingDirectory: "/work", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
                )
            }
            let impl = AgentWorkflowNode(name: "Implement", agentInstanceID: agents[0].id)
            let revA = AgentWorkflowNode(name: "Reviewer A", agentInstanceID: agents[1].id)
            let revB = AgentWorkflowNode(name: "Reviewer B", agentInstanceID: agents[2].id)
            let definition = AgentWorkflowDefinition(
                name: "Parallel Review",
                hostID: hostID,
                nodes: [impl, revA, revB],
                edges: [.init(source: impl.id, target: revA.id), .init(source: impl.id, target: revB.id)],
                entryNodeID: impl.id
            )
            var run = AgentWorkflowRun(
                definition: definition,
                instances: agents,
                createdAt: Date(),
                authorizationExpiresAt: Date().addingTimeInterval(expiredAuthorization ? -60 : 3_600)
            )
            run.status = .paused
            func makeCall(_ node: AgentWorkflowNode, _ agent: AgentWorkflowInstance, _ status: AgentWorkflowInvocationStatus) -> AgentWorkflowInvocation {
                let id = UUID()
                var call = AgentWorkflowInvocation(
                    id: id, nodeID: node.id, round: 1,
                    delivery: .init(runID: run.id, round: 1, invocationID: id, toAgentID: agent.id, sources: [], input: .init(text: "Task")),
                    createdAt: Date()
                )
                call.instance = agent
                call.status = status
                if status == .succeeded {
                    call.result = .init(invocationID: id, nativeTurnID: "t0", text: "Done", completedAt: Date())
                }
                return call
            }
            run.invocations = [
                makeCall(impl, agents[0], .succeeded),
                makeCall(revA, agents[1], .failed),
                makeCall(revB, agents[2], .running),
            ]
            let initialConfirmation = try #require(AgentWorkflowRunState(run, currentInstances: agents).retryConfirmation(hostID: hostID))
            #expect(initialConfirmation.hostID == hostID && initialConfirmation.runID == run.id)
            #expect(initialConfirmation.revision == 1 && initialConfirmation.retryStepNames == ["Reviewer A"])

            // A different run with the exact same revision (1) and failed step name ("Reviewer A") must NOT accept run A's confirmation.
            var otherRun = AgentWorkflowRun(
                definition: definition,
                instances: agents,
                createdAt: Date(),
                authorizationExpiresAt: Date().addingTimeInterval(expiredAuthorization ? -60 : 3_600)
            )
            otherRun.status = .paused
            otherRun.invocations = [
                makeCall(impl, agents[0], .succeeded),
                makeCall(revA, agents[1], .failed),
                makeCall(revB, agents[2], .running),
            ]
            var otherRunMutations: [ManageAgentWorkflows.Operation] = []
            let otherEndpoint = AgentWorkflowEndpoint(id: "parallel-other-run", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                response.backgroundResultInvocationIDs = []
                switch request.operation {
                case .run:
                    response.run = .init(otherRun, currentInstances: agents)
                case .resume,
                     .renewAndResume:
                    otherRunMutations.append(request.operation)
                    otherRun.status = .running
                    response.run = .init(otherRun, currentInstances: agents)
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }
            let renewal = expiredAuthorization ? Date().addingTimeInterval(7_200) : nil
            let crossRunAttempt = try await otherEndpoint.continueWorkflow(
                runID: otherRun.id,
                hostID: hostID,
                authorizationExpiresAt: renewal,
                confirmedRetry: initialConfirmation
            )
            #expect(otherRunMutations.isEmpty)
            #expect(crossRunAttempt.run?.retryConfirmation(hostID: hostID)?.runID == otherRun.id)
            #expect(crossRunAttempt.run?.retryConfirmation(hostID: hostID) != initialConfirmation)

            // Same runID with a mismatched hostID confirmation is also rejected.
            let wrongHostConfirmation = AgentWorkflowRetryConfirmation(
                hostID: UUID(),
                runID: otherRun.id,
                revision: otherRun.revision,
                retryStepNames: ["Reviewer A"],
                message: initialConfirmation.message
            )
            _ = try await otherEndpoint.continueWorkflow(
                runID: otherRun.id,
                hostID: hostID,
                authorizationExpiresAt: renewal,
                confirmedRetry: wrongHostConfirmation
            )
            #expect(otherRunMutations.isEmpty)

            // While the user is looking at the dialog for Reviewer A, Reviewer B also fails (revision -> 2).
            run.invocations[2].status = .failed
            run.revision = 2
            var mutations: [ManageAgentWorkflows.Operation] = []
            let endpoint = AgentWorkflowEndpoint(id: "parallel-stale", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                response.backgroundResultInvocationIDs = []
                switch request.operation {
                case .run:
                    response.run = .init(run, currentInstances: agents)
                case .resume,
                     .renewAndResume:
                    mutations.append(request.operation)
                    run.status = .running
                    run.revision += 1
                    response.run = .init(run, currentInstances: agents)
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }
            // Confirming stale (rev 1, ["Reviewer A"]) must NOT submit resume/renewAndResume; it returns fresh state so UI re-prompts.
            let staleAttempt = try await endpoint.continueWorkflow(
                runID: run.id,
                hostID: hostID,
                authorizationExpiresAt: renewal,
                confirmedRetry: initialConfirmation
            )
            #expect(mutations.isEmpty)
            let updatedConfirmation = try #require(staleAttempt.run?.retryConfirmation(hostID: hostID))
            #expect(updatedConfirmation.revision == 2 && updatedConfirmation.retryStepNames == ["Reviewer A", "Reviewer B"])

            // Confirming the updated (rev 2, ["Reviewer A", "Reviewer B"]) submits with expectedRevision == 2.
            let confirmed = try await endpoint.continueWorkflow(
                runID: run.id,
                hostID: hostID,
                authorizationExpiresAt: renewal,
                confirmedRetry: updatedConfirmation
            )
            #expect(confirmed.run?.summary.status == .running && mutations.count == 1)
            if let renewal {
                #expect(mutations[0] == .renewAndResume(run.id, expectedRevision: 2, roundLimit: nil, authorizationExpiresAt: renewal))
            } else {
                #expect(mutations[0] == .resume(run.id, expectedRevision: 2, roundLimit: nil))
            }
        }

        @Test("Workspace recovery hides Resume and denies remote resume action when canResume is false")
        func workspaceRecoveryCanResumeConsistency() {
            let blocked = WorkspacePaneRecovery(
                attemptID: UUID(),
                launchID: nil,
                name: "ctrlx / workflow dev",
                reason: "Custom Antigravity app-data directories must be resumed in the terminal. Use Shell to open a terminal and resume conversation abc manually.",
                canResume: false,
                canUseShell: true,
                keepCurrentTerminal: false,
                canRetry: false,
                blocksInput: true,
                isReady: true
            )
            #expect(!blocked.allows(.resume))
            #expect(blocked.allows(.useShell))
            let resumable = WorkspacePaneRecovery(
                attemptID: blocked.attemptID,
                launchID: nil,
                name: "ctrlx / workflow dev",
                reason: "Conversation is saved. Choose Resume to reopen it.",
                canResume: true,
                canUseShell: true,
                keepCurrentTerminal: false,
                canRetry: false,
                blocksInput: true,
                isReady: true
            )
            #expect(resumable.allows(.resume) && resumable.allows(.useShell))
        }

        @Test("R1: Latest reply review surfaces background & unrequested-completion notices and sends confirmedUnrequestedCompletion")
        func latestReplyViewDisplaysWarningsAndForwardsRiskConfirmation() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), runID = UUID(), callID = UUID()
            let text = "Follow-up reply after manual check."
            let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            var capturedConfirmation: Bool?
            let endpoint = AgentWorkflowEndpoint(id: "r1-latest-ui", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .latestReply:
                    response.latestReply = .init(
                        invocationID: callID,
                        revision: 5,
                        turnID: "turn-2",
                        isFollowUpTurn: true,
                        sha256: digest,
                        completionNotRequested: true,
                        hasBackgroundReply: true
                    )
                    response.text = .init(text: text, nextOffset: nil, totalBytes: text.utf8.count)
                case let .acceptLatestReply(_, _, rev, turnID, sha, confirmedUnrequested):
                    #expect(rev == 5 && turnID == "turn-2" && sha == digest)
                    capturedConfirmation = confirmedUnrequested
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
                AgentWorkflowLatestReplyView(endpoint: endpoint, hostID: hostID, runID: runID, invocationID: callID, accepted: { _ in acceptedCount += 1 })
            }.environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            for _ in 0..<100 where element("workflow-latest-reply-accept", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element("workflow-latest-reply-followup-notice", in: window) != nil)
            #expect(element("workflow-latest-reply-background-notice", in: window) != nil)
            #expect(element("workflow-latest-reply-unrequested-notice", in: window) != nil)
            _ = try press(#require(element("workflow-latest-reply-accept", in: window)))
            _ = try press(await waitForElement("workflow-latest-reply-confirm"))
            for _ in 0..<100 where capturedConfirmation == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(capturedConfirmation == true)
            #expect(acceptedCount == 1)
        }

        @Test("R1 (round 2): Latest reply view sends explicit confirmedUnrequestedCompletion: false when Host signals false (e.g., replyEnded after provenSuperseded T1)")
        func latestReplyViewForwardsExplicitFalseConfirmation() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), runID = UUID(), callID = UUID()
            let text = "Completed T2 follow-up after superseded T1."
            let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            var capturedConfirmation: Bool?
            var didCapture = false
            let endpoint = AgentWorkflowEndpoint(id: "r1-latest-ui-false", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .latestReply:
                    response.latestReply = .init(
                        invocationID: callID,
                        revision: 6,
                        turnID: "turn-2",
                        isFollowUpTurn: true,
                        sha256: digest,
                        completionNotRequested: false,
                        hasBackgroundReply: nil
                    )
                    response.text = .init(text: text, nextOffset: nil, totalBytes: text.utf8.count)
                case let .acceptLatestReply(_, _, rev, turnID, sha, confirmedUnrequested):
                    #expect(rev == 6 && turnID == "turn-2" && sha == digest)
                    capturedConfirmation = confirmedUnrequested
                    didCapture = true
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
            var acceptedResponses: [AgentWorkflowResponse] = []
            let host = NSHostingView(rootView: NavigationStack {
                AgentWorkflowLatestReplyView(endpoint: endpoint, hostID: hostID, runID: runID, invocationID: callID, accepted: { acceptedResponses.append($0) })
            }.environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            for _ in 0..<100 where element("workflow-latest-reply-accept", in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element("workflow-latest-reply-followup-notice", in: window) != nil)
            #expect(element("workflow-latest-reply-background-notice", in: window) == nil)
            #expect(element("workflow-latest-reply-unrequested-notice", in: window) == nil)
            _ = try press(#require(element("workflow-latest-reply-accept", in: window)))
            _ = try press(await waitForElement("workflow-latest-reply-confirm"))
            for _ in 0..<100 where !didCapture {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(capturedConfirmation == false)
            #expect(acceptedResponses.count == 1)
            #expect(acceptedResponses.first?.run?.summary.status == .paused)
        }

        @Test(
            "AgentWorkflowRunView presents control failures via Workflow control alert and survives 3s polling refresh without clearing",
            arguments: ["continue-failed", "pause-failed", "pause-review-not-ready"]
        )
        func runViewControlFailuresSurfaceInAlertAndSurvivePollingRefresh(scenario: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var fixture = WorkflowContinueFixture()
            let callID = fixture.run.invocations[0].id
            let isRunningStart = scenario != "continue-failed"
            if isRunningStart {
                fixture.run.status = .running
                fixture.run.invocations[0].status = .running
                fixture.run.invocations[0].nativeTurnID = "step-0"
            }

            let expectedError = switch scenario {
            case "continue-failed":
                "The original background task has no verified completion and its saved reply could not be verified."
            case "pause-failed":
                "Could not pause workflow right now."
            default:
                "Workflow paused. This step's saved background reply is not ready to review yet; wait for the Agent to become idle and refresh."
            }

            let clock = TestClock()
            let runReads = LockIsolated(0)
            let endpoint = AgentWorkflowEndpoint(id: "run-control-alert-\(scenario)", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: fixture.hostID)
                response.backgroundResultInvocationIDs = []
                let bgWaiting: Set<UUID> = (scenario == "pause-review-not-ready" && fixture.run.status == .running) ? [callID] : []
                response.run = .init(fixture.run, currentInstances: [fixture.instance], backgroundWaitingInvocationIDs: bgWaiting)
                switch request.operation {
                case .terminal,
                     .run:
                    runReads.withValue { $0 += 1 }
                case .runDefinition:
                    response.definition = fixture.run.definition
                case .invocations:
                    response.invocations = .init(items: fixture.run.invocations.map {
                        AgentWorkflowInvocationSummary($0, waitingForBackgroundWork: bgWaiting.contains($0.id))
                    }, nextOffset: nil)
                case .resume:
                    throw AgentWorkflowError(expectedError)
                case .pause:
                    if scenario == "pause-failed" {
                        throw AgentWorkflowError(expectedError)
                    }
                    fixture.run.status = .paused
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                    response.backgroundResultInvocationIDs = []
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }

            let view = NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: fixture.hostID, runID: fixture.run.id, openAgent: { _ in })
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 860), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            window.orderBack(nil)
            defer { window.close() }

            let buttonID = switch scenario {
            case "continue-failed": "workflow-run-continue"
            case "pause-failed": "workflow-pause"
            default: "workflow-pause-review-background-\(callID)"
            }
            var actionButton: NSObject?
            for _ in 0..<100 {
                if let found = element(buttonID, in: window) {
                    actionButton = found
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try press(#require(actionButton, "Missing \(buttonID)"))

            // Alert sheet must present immediately with the control error text.
            var presentedAlert = false
            for _ in 0..<100 {
                if !window.sheets.isEmpty, containsText(expectedError, in: window.sheets) {
                    presentedAlert = true
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(presentedAlert, "Expected Workflow control alert with '\(expectedError)'")

            // Advance past at least one 3-second polling refresh and confirm polling ran without clearing the alert.
            await waitForClockSuspension(clock)
            let readsBeforePoll = runReads.value
            await clock.advance(by: .seconds(3))
            for _ in 0..<100 where runReads.value <= readsBeforePoll {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(runReads.value > readsBeforePoll)
            #expect(!window.sheets.isEmpty && containsText(expectedError, in: window.sheets))

            // Dismissing via OK clears the alert cleanly.
            let okButton = try #require(
                window.sheets.compactMap { element("workflow-control-notice-ok", in: $0) }.first
                    ?? element("workflow-control-notice-ok", in: window)
            )
            _ = press(okButton)
            for _ in 0..<100 where !window.sheets.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(window.sheets.isEmpty)
        }

        @Test("AgentWorkflowRunView refresh load error still renders in list and clears once polling recovers")
        func runViewRefreshLoadErrorStillClearsOnRecovery() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let fixture = WorkflowContinueFixture()
            let clock = TestClock()
            let shouldFail = LockIsolated(true)
            let reads = LockIsolated(0)
            let loadError = "Temporary Host read timeout"
            let endpoint = AgentWorkflowEndpoint(id: "run-load-error", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: fixture.hostID)
                response.backgroundResultInvocationIDs = []
                switch request.operation {
                case .run:
                    reads.withValue { $0 += 1 }
                    if shouldFail.value {
                        throw AgentWorkflowError(loadError)
                    }
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition:
                    response.definition = fixture.run.definition
                case .invocations:
                    response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }
            let view = NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: fixture.hostID, runID: fixture.run.id, openAgent: { _ in })
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 860), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            window.orderBack(nil)
            defer { window.close() }

            // Initial refresh failure shows load error inline (NOT a Workflow control alert).
            var sawLoadError = false
            for _ in 0..<100 {
                if containsText(loadError, in: [window]) {
                    sawLoadError = true
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(sawLoadError && window.sheets.isEmpty)

            // Once Host recovers on the next 3s poll, load error clears automatically.
            await waitForClockSuspension(clock)
            let beforeRecover = reads.value
            shouldFail.setValue(false)
            await clock.advance(by: .seconds(3))
            for _ in 0..<100 where reads.value <= beforeRecover || containsText(loadError, in: [window]) {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(reads.value > beforeRecover)
            #expect(!containsText(loadError, in: [window]))
        }

        @Test("Restart recovering run displays Recovering with Pause/End instead of Continue and hides attention prompts")
        func recoveringRunShowsRecoveringStatusAndPauseEndControlsWithoutContinue() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var fixture = WorkflowContinueFixture()
            fixture.run.restartRecoveryPending = true
            fixture.run.issue = "Host restarted. Recovering workflow…"
            let callID = fixture.run.invocations[0].id

            let summary = AgentWorkflowRunSummary(fixture.run)
            #expect(summary.isRestartRecovering == true)
            let state = AgentWorkflowRunState(fixture.run, currentInstances: [fixture.instance])
            #expect(state.progressTitle == "Recovering")
            #expect(WorkflowToolbarBadge(run: state, viewedCompletion: false) == .running)

            let paneStatus = AgentWorkflowPaneStatus(run: fixture.run, hostID: fixture.hostID, needsAttention: true)
            #expect(paneStatus.isRestartRecovering == true)
            #expect(paneStatus.needsAttention == false)
            #expect(paneStatus.canContinueInterruptedStep == nil)
            #expect(paneStatus.title == "Recovering")
            #expect(WorkflowPaneStatusLabel.badge(for: paneStatus) == .running)
            #expect(WorkflowPaneStatusLabel.displayText(for: paneStatus).contains("Recovering"))
            #expect(!AgentWorkflowContinuationBanner.shouldDisplay(for: paneStatus))

            // Older Host payload omitting `isRestartRecovering` decodes cleanly as `nil`.
            let summaryData = try JSONEncoder().encode(summary)
            var rawObject = try #require(JSONSerialization.jsonObject(with: summaryData) as? [String: Any])
            #expect(rawObject["isRestartRecovering"] as? Bool == true)
            rawObject.removeValue(forKey: "isRestartRecovering")
            let legacyData = try JSONSerialization.data(withJSONObject: rawObject)
            let decodedLegacy = try JSONDecoder().decode(AgentWorkflowRunSummary.self, from: legacyData)
            #expect(decodedLegacy.isRestartRecovering == nil)
            #expect(decodedLegacy.status == .paused)

            var pausedCalls = 0
            var endedCalls = 0
            var resumedCalls = 0
            let endpoint = AgentWorkflowEndpoint(id: "recovering-ui", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: fixture.hostID)
                response.run = .init(fixture.run, currentInstances: [fixture.instance])
                response.recoverableUncertainInvocationIDs = [callID]
                response.latestReplyInvocationIDs = [callID]
                switch request.operation {
                case .terminal, .run: break
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: "Task", nextOffset: nil, totalBytes: 4)
                case .attachments: response.attachments = []
                case let .pause(run, rev):
                    #expect(run == fixture.run.id && rev == fixture.run.revision)
                    pausedCalls += 1
                    fixture.run.restartRecoveryPending = nil
                    fixture.run.issue = "Paused by operator."
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case let .end(run, rev):
                    #expect(run == fixture.run.id && rev == fixture.run.revision)
                    endedCalls += 1
                    fixture.run.status = .ended
                    fixture.run.restartRecoveryPending = nil
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .resume:
                    resumedCalls += 1
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }
            let view = NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: fixture.hostID, runID: fixture.run.id, openAgent: { _ in })
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 860), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let pauseButton = try await waitForElement("workflow-pause")
            #expect(visibleElement("workflow-run-continue") == nil)
            #expect(visibleElement("workflow-mark-retry-\(callID)") == nil)
            #expect(visibleElement("workflow-review-latest-\(callID)") == nil)
            #expect(containsText("Recovering", in: [window]))

            _ = press(pauseButton)
            for _ in 0..<100 where pausedCalls == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(pausedCalls == 1 && resumedCalls == 0)
            // After operator Pause completes, the run transitions out of Recovering and exposes Continue (and clears `changing`).
            _ = try await waitForElement("workflow-run-continue")

            let endButton = try await waitForElement("workflow-end")
            _ = press(endButton)
            let confirmEnd = try await waitForElement("workflow-confirm-end")
            _ = press(confirmEnd)
            for _ in 0..<100 where endedCalls == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(endedCalls == 1 && resumedCalls == 0)
        }

        @Test("R1: Clicking Pause from Agent List during Recovering sends .pause while preserving regular paused idempotency")
        func agentListPauseDuringRecoveringSendsPauseAndPreservesIdempotency() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var fixture = WorkflowContinueFixture()
            fixture.run.restartRecoveryPending = true
            fixture.run.issue = "Host restarted. Recovering workflow…"
            var pauseCalls = 0
            var resumeCalls = 0
            let endpoint = AgentWorkflowEndpoint(id: "r1-agent-list", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: fixture.hostID)
                response.run = .init(fixture.run, currentInstances: [fixture.instance])
                response.backgroundResultInvocationIDs = []
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(fixture.run, includingAgents: true)], nextOffset: nil)
                case .terminal, .run: break
                case let .pause(run, rev):
                    #expect(run == fixture.run.id && rev == fixture.run.revision)
                    pauseCalls += 1
                    fixture.run.restartRecoveryPending = nil
                    fixture.run.issue = "Paused by a workflow operator."
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .resume:
                    resumeCalls += 1
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }

            // Direct endpoint contract: setWorkflowPaused(false) on Recovering must NOT send .resume.
            let noopResume = try await endpoint.setWorkflowPaused(false, runID: fixture.run.id, hostID: fixture.hostID)
            #expect(noopResume.summary.isRestartRecovering == true && resumeCalls == 0 && pauseCalls == 0)

            let view = NavigationStack {
                AgentWorkflowAgentListView(endpoint: endpoint, pane: fixture.instance.workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil)
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 860), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let control = try await waitForElement("workflow-agent-control")
            _ = press(control)
            for _ in 0..<100 where pauseCalls == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(pauseCalls == 1 && resumeCalls == 0)
            #expect(fixture.run.restartRecoveryPending == nil)

            // Preserved path: calling setWorkflowPaused(true) again on a regular paused run stays idempotent (no duplicate .pause).
            let idempotent = try await endpoint.setWorkflowPaused(true, runID: fixture.run.id, hostID: fixture.hostID)
            #expect(idempotent.summary.status == .paused && idempotent.summary.isRestartRecovering == nil)
            #expect(pauseCalls == 1 && resumeCalls == 0)
        }

        private func waitForClockSuspension(_ clock: TestClock<Duration>) async {
            for _ in 0..<50 {
                do {
                    try await clock.checkSuspension()
                    try? await Task.sleep(for: .milliseconds(20))
                } catch {
                    return
                }
            }
        }

        private func containsText(_ needle: String, in roots: [Any]) -> Bool {
            var visited: Set<ObjectIdentifier> = []
            func search(_ node: Any) -> Bool {
                guard let object = node as? NSObject else { return false }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return false }
                for name in ["accessibilityValue", "accessibilityTitle", "accessibilityLabel"] {
                    let selector = NSSelectorFromString(name)
                    if object.responds(to: selector), let text = object.perform(selector)?.takeUnretainedValue() as? String, text.contains(needle) {
                        return true
                    }
                }
                if let textField = object as? NSTextField, textField.stringValue.contains(needle) {
                    return true
                }
                let children = NSSelectorFromString("accessibilityChildren")
                if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
                    if values.contains(where: search) { return true }
                }
                if let view = object as? NSView, view.subviews.contains(where: search) {
                    return true
                }
                if let win = object as? NSWindow {
                    if let content = win.contentView, search(content) { return true }
                    if win.sheets.contains(where: search) { return true }
                }
                return false
            }
            return roots.contains(where: search)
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
