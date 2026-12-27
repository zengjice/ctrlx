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
