import Clocks
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import Foundation
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
#if os(macOS)
    import AppKit
#endif

@MainActor
@Suite(.serialized)
struct AgentWorkflowRoundLimitContinueTests {
    // MARK: - Pure Validation & State Machine Tests

    @Test("Round limit input strictly validates integer format, lower bound, upper bound, and quick increments")
    func roundLimitInputValidationAndIncrements() {
        #expect(AgentWorkflowRoundLimitInput.validate("", minimum: 6) == .invalidFormat)
        #expect(AgentWorkflowRoundLimitInput.validate("   ", minimum: 6) == .invalidFormat)
        #expect(AgentWorkflowRoundLimitInput.validate("-1", minimum: 6) == .invalidFormat)
        #expect(AgentWorkflowRoundLimitInput.validate("+6", minimum: 6) == .invalidFormat)
        #expect(AgentWorkflowRoundLimitInput.validate("6.5", minimum: 6) == .invalidFormat)
        #expect(AgentWorkflowRoundLimitInput.validate("6a", minimum: 6) == .invalidFormat)
        #expect(AgentWorkflowRoundLimitInput.validate("1,000", minimum: 6) == .invalidFormat)
        #expect(AgentWorkflowRoundLimitInput.validate("6\n7", minimum: 6) == .invalidFormat)
        #expect(AgentWorkflowRoundLimitInput.validate("99999999999999999999999", minimum: 6) == .tooLarge(maximum: AgentWorkflowRoundLimitInput.maximumAllowed))
        #expect(AgentWorkflowRoundLimitInput.validate("\(Int(Int32.max) + 1)", minimum: 6) == .tooLarge(maximum: AgentWorkflowRoundLimitInput.maximumAllowed))

        let tooSmallIncrease = AgentWorkflowRoundLimitInput.validate("5", minimum: 6)
        #expect(tooSmallIncrease == .tooSmall(minimum: 6))
        #expect(tooSmallIncrease.errorMessage(requiresIncrease: true) == "Enter a round limit of at least 6.")

        let tooSmallKeep = AgentWorkflowRoundLimitInput.validate("4", minimum: 5)
        #expect(tooSmallKeep == .tooSmall(minimum: 5))
        #expect(tooSmallKeep.errorMessage(requiresIncrease: false) == "Round limit cannot be less than 5.")

        #expect(AgentWorkflowRoundLimitInput.validate("6", minimum: 6) == .valid(6))
        #expect(AgentWorkflowRoundLimitInput.validate(" 10 ", minimum: 6) == .valid(10))
        #expect(AgentWorkflowRoundLimitInput.validate("\(Int(Int32.max))", minimum: 6) == .valid(Int(Int32.max)))

        #expect(AgentWorkflowRoundLimitInput.incremented(5, by: 1) == 6)
        #expect(AgentWorkflowRoundLimitInput.incremented(5, by: 3) == 8)
        #expect(AgentWorkflowRoundLimitInput.incremented(5, by: 5) == 10)
        #expect(AgentWorkflowRoundLimitInput.incremented(Int(Int32.max), by: 1) == nil)
    }

    @Test("Round-limit detection matches server resume rules across full, partial, host-restarted, and excluded states")
    func roundLimitDetectionMatchesServerRules() {
        let hostID = UUID()
        // 1. Full-round (5/5) paused with after-loop node + pre-loop skipped node.
        let fullNormal = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5, issue: "Round limit reached. Increase the limit to continue, or end this workflow.")
        let fullNormalState = AgentWorkflowRunState(fullNormal.run, currentInstances: [fullNormal.instance])
        #expect(fullNormalState.currentRoundSucceeded)
        #expect(fullNormalState.requiresRoundLimitIncreaseToContinue)
        #expect(fullNormalState.minimumRoundLimitToContinue == 6)
        #expect(fullNormalState.needsHigherRoundLimit(for: nil))
        #expect(fullNormalState.needsHigherRoundLimit(for: 5))
        #expect(!fullNormalState.needsHigherRoundLimit(for: 6))

        // 2. Full-round (5/5) where Host restart overwrote `issue`.
        let fullRestarted = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5, issue: "Host restarted. Verify Agent identities and pending tasks before continuing.")
        let fullRestartedState = AgentWorkflowRunState(fullRestarted.run, currentInstances: [fullRestarted.instance])
        #expect(fullRestartedState.requiresRoundLimitIncreaseToContinue)

        // 3. Not at round limit yet (2/5).
        let midRun = makeLoopFixture(hostID: hostID, round: 2, roundLimit: 5)
        #expect(!AgentWorkflowRunState(midRun.run, currentInstances: [midRun.instance]).requiresRoundLimitIncreaseToContinue)

        // 4. Round 5/5 but a loop step failed, is running/interrupted, or is uncertain -> NOT round-limit-reached.
        for status: AgentWorkflowInvocationStatus in [.failed, .running, .uncertain, .pending] {
            let partial = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5, reviewStatus: status)
            let state = AgentWorkflowRunState(partial.run, currentInstances: [partial.instance])
            #expect(!state.currentRoundSucceeded)
            #expect(!state.requiresRoundLimitIncreaseToContinue)
        }

        // 5. Pending approval -> requiresActionReview blocks round-limit prompt.
        var approvalFixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5)
        let approvalCallID = UUID()
        var pendingApprovalCall = AgentWorkflowInvocation(
            id: approvalCallID,
            nodeID: approvalFixture.run.definition.nodes[3].id,
            round: 5,
            delivery: .init(runID: approvalFixture.run.id, round: 5, invocationID: approvalCallID, toAgentID: approvalFixture.instance.id, sources: [], input: .init(text: "Approve")),
            createdAt: Date()
        )
        pendingApprovalCall.status = .pending
        pendingApprovalCall.approval = AgentWorkflowApproval(
            actionID: UUID(),
            target: approvalFixture.instance,
            expiresAt: Date().addingTimeInterval(3_600)
        )
        approvalFixture.run.invocations.append(pendingApprovalCall)
        let approvalState = AgentWorkflowRunState(approvalFixture.run, currentInstances: [approvalFixture.instance])
        #expect(approvalState.summary.requiresActionReview)
        #expect(!approvalState.requiresRoundLimitIncreaseToContinue)

        // 6. Exited loop -> isLooping == false.
        var exitedFixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5)
        exitedFixture.run.loopExitRequest = .init(
            invocationID: exitedFixture.run.invocations[1].id,
            reason: "Approved",
            requestedAt: Date()
        )
        #expect(!AgentWorkflowRunState(exitedFixture.run, currentInstances: [exitedFixture.instance]).requiresRoundLimitIncreaseToContinue)

        // 7. Finish requested -> finishRequest != nil.
        var finishingFixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5)
        finishingFixture.run.finishRequest = .init(
            invocationID: finishingFixture.run.invocations[1].id,
            reason: "Done",
            requestedAt: Date()
        )
        #expect(!AgentWorkflowRunState(finishingFixture.run, currentInstances: [finishingFixture.instance]).requiresRoundLimitIncreaseToContinue)

        // 8. Non-looping workflow -> isLooping == false.
        var nonLoop = makeLoopFixture(hostID: hostID, round: 1, roundLimit: 1)
        nonLoop.run.definition.loop = nil
        #expect(!AgentWorkflowRunState(nonLoop.run, currentInstances: [nonLoop.instance]).requiresRoundLimitIncreaseToContinue)
    }

    @Test("continueWorkflow preflight intercepts full-round, concurrent revision change, and partial authorization renewal")
    func endpointPreflightAndPartialRenewalHandling() async throws {
        let hostID = UUID()
        var fixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5, expired: true)
        var operations: [ManageAgentWorkflows.Operation] = []
        var failResumeAfterRenewal = false
        var bumpRevisionBeforeResume = false

        let endpoint = AgentWorkflowEndpoint(id: "preflight-test", name: "Host", connected: { true }, supported: { true }) { request in
            operations.append(request.operation)
            var response = AgentWorkflowResponse(hostID: hostID)
            switch request.operation {
            case .run:
                response.run = .init(fixture.run, currentInstances: [fixture.instance])
            case let .renewAndResume(id, expectedRevision, roundLimit, expiresAt):
                #expect(id == fixture.run.id)
                if bumpRevisionBeforeResume {
                    fixture.run.revision += 2
                    fixture.run.issue = "Paused on another device"
                    throw AgentWorkflowError("The workflow changed. Reload before continuing.")
                }
                #expect(expectedRevision == fixture.run.revision)
                fixture.run.authorizationExpiresAt = expiresAt
                fixture.run.revision += 1
                if failResumeAfterRenewal {
                    throw AgentWorkflowError("Developer is not ready.")
                }
                if let roundLimit {
                    fixture.run.roundLimit = roundLimit
                }
                fixture.run.status = .running
                fixture.run.revision += 1
                response.run = .init(fixture.run, currentInstances: [fixture.instance])
            case let .resume(id, expectedRevision, roundLimit):
                #expect(id == fixture.run.id && expectedRevision == fixture.run.revision)
                if let roundLimit {
                    fixture.run.roundLimit = roundLimit
                }
                fixture.run.status = .running
                fixture.run.revision += 1
                response.run = .init(fixture.run, currentInstances: [fixture.instance])
            default:
                Issue.record("Unexpected operation: \(request.operation)")
            }
            return response
        }

        // 1. Preflight intercepts full-round + expired without issuing any mutation.
        let intercepted = try await endpoint.continueWorkflow(runID: fixture.run.id, hostID: hostID)
        #expect(operations == [.run(fixture.run.id)])
        let interceptedRun = try #require(intercepted.run)
        let prompt = try #require(AgentWorkflowContinuePrompt.make(from: interceptedRun, hostID: hostID))
        #expect(prompt.requiresRoundLimitIncrease && prompt.requiresAuthorizationRenewal)
        #expect(prompt.defaultRoundLimit == 6 && prompt.minimumRoundLimit == 6)

        // 2. Stale expectedRevision during preflight refuses mutation and returns fresh state.
        operations.removeAll()
        let staleResponse = try await endpoint.continueWorkflow(
            runID: fixture.run.id,
            hostID: hostID,
            expectedRevision: fixture.run.revision - 1,
            roundLimit: 8,
            authorizationExpiresAt: Date().addingTimeInterval(3_600)
        )
        #expect(operations == [.run(fixture.run.id)])
        #expect(staleResponse.run?.summary.revision == fixture.run.revision)

        // 3. Concurrent change between preflight and RPC throws `.workflowChanged` with fresh state.
        operations.removeAll()
        bumpRevisionBeforeResume = true
        let changedExpiry = Date().addingTimeInterval(3_600)
        do {
            _ = try await endpoint.continueWorkflow(
                runID: fixture.run.id,
                hostID: hostID,
                expectedRevision: fixture.run.revision,
                roundLimit: 8,
                authorizationExpiresAt: changedExpiry
            )
            Issue.record("Expected workflowChanged error")
        } catch let error as AgentWorkflowContinueError {
            guard case let .workflowChanged(latest, _) = error else {
                Issue.record("Expected .workflowChanged, got \(error)")
                return
            }
            #expect(latest.run?.summary.revision == fixture.run.revision)
            #expect(latest.run?.summary.status == .paused)
        }
        bumpRevisionBeforeResume = false

        // 4. Partial authorization renewal (renewal persists, then resume fails) throws `.authorizationRenewedButResumeFailed`.
        operations.removeAll()
        failResumeAfterRenewal = true
        let renewedExpiry = Date().addingTimeInterval(7_200)
        let revBeforeRenewal = fixture.run.revision
        do {
            _ = try await endpoint.continueWorkflow(
                runID: fixture.run.id,
                hostID: hostID,
                expectedRevision: revBeforeRenewal,
                roundLimit: 8,
                authorizationExpiresAt: renewedExpiry
            )
            Issue.record("Expected authorizationRenewedButResumeFailed error")
        } catch let error as AgentWorkflowContinueError {
            guard case let .authorizationRenewedButResumeFailed(latest, message) = error else {
                Issue.record("Expected .authorizationRenewedButResumeFailed, got \(error)")
                return
            }
            #expect(message == "Developer is not ready.")
            let latestRun = try #require(latest.run)
            #expect(latestRun.summary.revision == revBeforeRenewal + 1)
            #expect(latestRun.summary.authorizationExpiresAt > Date())
            let updatedPrompt = try #require(prompt.afterAuthorizationRenewed(latestRun, keptRoundLimit: 8, message: message))
            #expect(!updatedPrompt.requiresAuthorizationRenewal)
            #expect(updatedPrompt.expectedRevision == latestRun.summary.revision)
            #expect(updatedPrompt.defaultRoundLimit == 8)
            #expect(updatedPrompt.authorizationUpdatedNotice != nil)
        }

        // 5. Retrying resume with the updated prompt sends ONLY `.resume` (not `.renewAndResume`) and succeeds.
        operations.removeAll()
        failResumeAfterRenewal = false
        let resumed = try await endpoint.continueWorkflow(
            runID: fixture.run.id,
            hostID: hostID,
            expectedRevision: fixture.run.revision,
            roundLimit: 8,
            authorizationExpiresAt: nil
        )
        #expect(resumed.run?.summary.status == .running)
        #expect(resumed.run?.summary.roundLimit == 8)
        #expect(operations == [.run(fixture.run.id), .resume(fixture.run.id, expectedRevision: revBeforeRenewal + 1, roundLimit: 8)])
    }

    @Test("Preflight rejects decreasing round limit when another device already raised it")
    func preflightRejectsRoundLimitLowerThanLatestHostLimit() async throws {
        let hostID = UUID()
        let fixture = makeLoopFixture(hostID: hostID, round: 6, roundLimit: 10)
        var mutations = 0
        let endpoint = AgentWorkflowEndpoint(id: "lower-limit", name: "Host", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: hostID)
            switch request.operation {
            case .run:
                response.run = .init(fixture.run, currentInstances: [fixture.instance])
            default:
                mutations += 1
            }
            return response
        }
        do {
            _ = try await endpoint.continueWorkflow(runID: fixture.run.id, hostID: hostID, roundLimit: 8)
            Issue.record("Expected workflowChanged when requested roundLimit < host roundLimit")
        } catch let error as AgentWorkflowContinueError {
            guard case let .workflowChanged(latest, message) = error else {
                Issue.record("Expected .workflowChanged, got \(error)")
                return
            }
            #expect(latest.run?.summary.roundLimit == 10)
            #expect(message.contains("10"))
            #expect(mutations == 0)
        }
    }

    @Test("Findings #3/#4: preflight evaluates now() after .run read and afterAuthorizationRenewed refreshes or invalidates confirmedRetry")
    func postPreflightClockAndConfirmedRetryRenewal() async throws {
        let hostID = UUID()
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let currentNow = LockIsolated(baseNow)
        var fixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5)
        fixture.run.authorizationExpiresAt = baseNow.addingTimeInterval(30)
        var operations: [ManageAgentWorkflows.Operation] = []

        let endpoint = AgentWorkflowEndpoint(id: "clock-boundary", name: "Host", connected: { true }, supported: { true }) { request in
            operations.append(request.operation)
            var response = AgentWorkflowResponse(hostID: hostID)
            switch request.operation {
            case .run:
                // Authorization expires while `.run` preflight is in flight.
                currentNow.setValue(baseNow.addingTimeInterval(60))
                response.run = .init(fixture.run, currentInstances: [fixture.instance])
            default:
                Issue.record("Expired authorization after preflight must not mutate: \(request.operation)")
            }
            return response
        }

        let response = try await endpoint.continueWorkflow(
            runID: fixture.run.id,
            hostID: hostID,
            expectedRevision: fixture.run.revision,
            roundLimit: 8,
            now: { currentNow.value }
        )
        #expect(operations == [.run(fixture.run.id)])
        let returnedRun = try #require(response.run)
        #expect(returnedRun.requiresAuthorizationRenewal(now: currentNow.value))

        // Finding #4: `afterAuthorizationRenewed` refreshes `confirmedRetry` to the latest revision when
        // failed steps match, and returns `nil` if failed steps changed.
        var retryFixture = makeLoopFixture(hostID: hostID, round: 3, roundLimit: 5, reviewStatus: .failed, expired: true)
        retryFixture.run.authorizationExpiresAt = baseNow.addingTimeInterval(-120)
        let initialState = AgentWorkflowRunState(retryFixture.run, currentInstances: [retryFixture.instance])
        let initialRetry = try #require(initialState.retryConfirmation(hostID: hostID))
        let initialPrompt = try #require(AgentWorkflowContinuePrompt.make(
            from: initialState,
            hostID: hostID,
            confirmedRetry: initialRetry,
            now: baseNow
        ))

        retryFixture.run.authorizationExpiresAt = baseNow.addingTimeInterval(3_600)
        retryFixture.run.revision += 1
        let renewedState = AgentWorkflowRunState(retryFixture.run, currentInstances: [retryFixture.instance])
        let refreshedPrompt = try #require(initialPrompt.afterAuthorizationRenewed(renewedState, keptRoundLimit: nil, message: "Scan failed"))
        #expect(refreshedPrompt.expectedRevision == renewedState.summary.revision)
        #expect(refreshedPrompt.confirmedRetry?.revision == renewedState.summary.revision)
        #expect(refreshedPrompt.confirmedRetry?.retryStepNames == ["Review"])
        #expect(!refreshedPrompt.requiresAuthorizationRenewal)

        // When the same step name fails again with a new invocation ID (retry actually ran & failed after
        // a lost response), `afterAuthorizationRenewed` returns `nil` and `continueWorkflow` classifies it
        // as `.workflowChanged` rather than `.authorizationRenewedButResumeFailed`.
        var sameNameNewFailure = retryFixture
        let newInvocationID = UUID()
        var newFailedCall = AgentWorkflowInvocation(
            id: newInvocationID,
            nodeID: sameNameNewFailure.run.definition.nodes[2].id,
            round: 3,
            delivery: .init(
                runID: sameNameNewFailure.run.id,
                round: 3,
                invocationID: newInvocationID,
                toAgentID: sameNameNewFailure.instance.id,
                sources: [],
                input: .init(text: "Retry task")
            ),
            createdAt: baseNow.addingTimeInterval(5)
        )
        newFailedCall.instance = sameNameNewFailure.instance
        newFailedCall.status = .failed
        sameNameNewFailure.run.invocations.append(newFailedCall)
        sameNameNewFailure.run.revision += 2
        let newFailureState = AgentWorkflowRunState(sameNameNewFailure.run, currentInstances: [sameNameNewFailure.instance])
        #expect(newFailureState.retryableFailedStepNames == ["Review"])
        #expect(initialPrompt.afterAuthorizationRenewed(newFailureState, keptRoundLimit: nil, message: "Lost response") == nil)

        var lostResponseRun = makeLoopFixture(hostID: hostID, round: 3, roundLimit: 5, reviewStatus: .failed, expired: true)
        lostResponseRun.run.authorizationExpiresAt = baseNow.addingTimeInterval(-120)
        let lostResponseRetry = try #require(AgentWorkflowRunState(lostResponseRun.run, currentInstances: [lostResponseRun.instance]).retryConfirmation(hostID: hostID))
        let lostResponseExpiry = baseNow.addingTimeInterval(3_600)
        let lostResponseEndpoint = AgentWorkflowEndpoint(id: "lost-retry-response", name: "Host", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: hostID)
            switch request.operation {
            case .run:
                response.run = .init(lostResponseRun.run, currentInstances: [lostResponseRun.instance])
            case let .renewAndResume(_, _, _, expiresAt):
                // Host persisted renewal AND ran a new Review attempt that failed before response was lost.
                lostResponseRun.run.authorizationExpiresAt = expiresAt
                let retriedID = UUID()
                var retriedCall = AgentWorkflowInvocation(
                    id: retriedID,
                    nodeID: lostResponseRun.run.definition.nodes[2].id,
                    round: 3,
                    delivery: .init(
                        runID: lostResponseRun.run.id,
                        round: 3,
                        invocationID: retriedID,
                        toAgentID: lostResponseRun.instance.id,
                        sources: [],
                        input: .init(text: "Retried task")
                    ),
                    createdAt: baseNow.addingTimeInterval(10)
                )
                retriedCall.instance = lostResponseRun.instance
                retriedCall.status = .failed
                lostResponseRun.run.invocations.append(retriedCall)
                lostResponseRun.run.revision += 3
                throw AgentWorkflowError("Connection reset while waiting for reply.")
            default:
                Issue.record("Unexpected operation: \(request.operation)")
            }
            return response
        }
        do {
            _ = try await lostResponseEndpoint.continueWorkflow(
                runID: lostResponseRun.run.id,
                hostID: hostID,
                expectedRevision: lostResponseRun.run.revision,
                authorizationExpiresAt: lostResponseExpiry,
                confirmedRetry: lostResponseRetry,
                now: { baseNow }
            )
            Issue.record("Expected workflowChanged when a new failed invocation replaced the confirmed failure")
        } catch let error as AgentWorkflowContinueError {
            guard case let .workflowChanged(latest, _) = error else {
                Issue.record("Expected .workflowChanged for new failed invocation, got \(error)")
                return
            }
            #expect(latest.run?.retryableFailedStepNames == ["Review"])
            #expect(latest.run?.retryableFailedSteps != lostResponseRetry.retryTargets)
        }

        // When failed steps change, `afterAuthorizationRenewed` returns `nil` so the user must re-confirm.
        retryFixture.run.invocations[0].status = .failed
        retryFixture.run.revision += 1
        let changedFailedState = AgentWorkflowRunState(retryFixture.run, currentInstances: [retryFixture.instance])
        #expect(initialPrompt.afterAuthorizationRenewed(changedFailedState, keptRoundLimit: nil, message: "Scan failed") == nil)
    }

    // MARK: - macOS UI & Popover Regression Tests

    #if os(macOS)
        @Test(
            "AC1/AC2/AC5: Full-round Continue opens sheet with +1/+3/+5 chips, validates input, supports cancel, and resumes with new limit",
            arguments: ["agent-list", "agent-popover", "run-detail-toolbar", "run-detail-button"],
            ["round-limit", "host-restarted"]
        )
        func fullRoundContinueSheetFlowAcrossEntryPoints(entry: String, issueKind: String) async throws {
            prepareAppKit()
            let hostID = UUID()
            let issue = issueKind == "host-restarted"
                ? "Host restarted. Verify Agent identities and pending tasks before continuing."
                : "Round limit reached. Increase the limit to continue, or end this workflow."
            var fixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5, issue: issue)
            var resumes: [(Int, Int?)] = []
            let endpoint = AgentWorkflowEndpoint(id: "ui-full-\(entry)-\(issueKind)", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(fixture.run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run: response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                case let .resume(id, expectedRevision, roundLimit):
                    #expect(id == fixture.run.id && expectedRevision == fixture.run.revision)
                    resumes.append((expectedRevision, roundLimit))
                    try await Task.sleep(for: .milliseconds(40))
                    if let roundLimit {
                        fixture.run.roundLimit = roundLimit
                    }
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                default:
                    Issue.record("Unexpected operation: \(request.operation)")
                }
                return response
            }

            let isAgentList = entry.hasPrefix("agent-")
            let view: AnyView = isAgentList
                ? AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: fixture.instance.workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
                : AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in }) })

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 680), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let popover = NSPopover()
            if entry == "agent-popover" {
                let anchor = NSView(frame: .init(x: 0, y: 0, width: 520, height: 680))
                window.contentView = anchor
                window.orderBack(nil)
                popover.contentViewController = NSHostingController(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
                popover.contentSize = .init(width: 460, height: 620)
                popover.show(relativeTo: .init(x: 10, y: 10, width: 20, height: 20), of: anchor, preferredEdge: .maxY)
            } else {
                window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
                window.orderBack(nil)
            }
            defer {
                popover.close()
                window.close()
            }

            let roots: () -> [Any] = {
                [window, popover.contentViewController?.view.window].compactMap { $0 }
            }
            let controlID = switch entry {
            case "run-detail-button": "workflow-run-continue"
            case "run-detail-toolbar": "workflow-run-control"
            default: "workflow-agent-control"
            }
            let trigger = try await waitForElement(controlID, in: roots)
            _ = press(trigger)

            // Sheet opens with default 6 (current + 1) and zero mutations.
            let field = try await waitForTextField("workflow-continue-round-limit-field", in: roots)
            #expect(resumes.isEmpty)
            #expect(field.stringValue == "6")

            // Quick increment chips +3 -> 8, +5 -> 10, +1 -> 6.
            _ = try press(await waitForElement("workflow-continue-round-limit-plus-3", in: roots))
            try await waitUntil { field.stringValue == "8" }
            _ = try press(await waitForElement("workflow-continue-round-limit-plus-5", in: roots))
            try await waitUntil { field.stringValue == "10" }
            _ = try press(await waitForElement("workflow-continue-round-limit-plus-1", in: roots))
            try await waitUntil { field.stringValue == "6" }

            // Invalid input disables confirmation and displays validation error.
            setText("5", on: field)
            _ = try await waitForElement("workflow-continue-round-limit-error", in: roots)
            let confirm = try await waitForElement("workflow-confirm-renewal", in: roots)
            #expect(isEnabled(confirm) == false)

            setText("abc", on: field)
            try await waitUntil { isEnabled(confirm) == false }

            // Cancel closes sheet without any mutation.
            _ = try press(await waitForElement("workflow-cancel-renewal", in: roots))
            try await waitUntil { findTextField("workflow-continue-round-limit-field", in: roots()) == nil }
            #expect(resumes.isEmpty && fixture.run.status == .paused)

            // Reopen, pick +3 (8), and press Confirm twice rapidly -> only ONE resume mutation with roundLimit == 8.
            _ = try press(await waitForElement(controlID, in: roots))
            let reopenedField = try await waitForTextField("workflow-continue-round-limit-field", in: roots)
            _ = try press(await waitForElement("workflow-continue-round-limit-plus-3", in: roots))
            try await waitUntil { reopenedField.stringValue == "8" }
            let confirmAgain = try await waitForElement("workflow-confirm-renewal", in: roots)
            try await waitUntil { isEnabled(confirmAgain) }
            _ = press(confirmAgain)
            _ = press(confirmAgain)
            try await waitUntil { resumes.count == 1 && fixture.run.status == .running && findTextField("workflow-continue-round-limit-field", in: roots()) == nil }
            #expect(resumes.count == 1)
            #expect(resumes[0].1 == 8)
            #expect(fixture.run.roundLimit == 8)
        }

        @Test("AC2/P2: Run detail inline round limit validates strictly, survives polling, and submits directly when increased")
        func runDetailInlineRoundLimitValidationPollingAndDirectSubmit() async throws {
            prepareAppKit()
            let hostID = UUID()
            var fixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5)
            let clock = TestClock()
            var runReads = 0
            var resumes: [Int?] = []
            let endpoint = AgentWorkflowEndpoint(id: "inline-round-limit", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .run:
                    runReads += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition:
                    response.definition = fixture.run.definition
                case .invocations:
                    response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text:
                    response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                case let .resume(id, expectedRevision, roundLimit):
                    #expect(id == fixture.run.id && expectedRevision == fixture.run.revision)
                    resumes.append(roundLimit)
                    if let roundLimit {
                        fixture.run.roundLimit = roundLimit
                    }
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                default:
                    Issue.record("Unexpected operation: \(request.operation)")
                }
                return response
            }

            let view = NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in })
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 760), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, clock))
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            let inlineField = try await waitForTextField("workflow-inline-round-limit-field", in: roots)
            try await waitUntil { inlineField.stringValue == "5" }

            // 1. Finding #2 / AC2: On full-round (5/5), invalid or <= currentRound inline input shows inline
            // validation error AND clicking Continue / toolbar opens the shared Continue sheet defaulting to 6.
            for invalidInput in ["4", "", "abc"] {
                setText(invalidInput, on: inlineField)
                _ = try await waitForElement("workflow-inline-round-limit-error", in: roots)
                _ = try press(await waitForElement(invalidInput == "4" ? "workflow-run-control" : "workflow-run-continue", in: roots))
                let sheetField = try await waitForTextField("workflow-continue-round-limit-field", in: roots)
                #expect(sheetField.stringValue == "6")
                #expect(resumes.isEmpty)
                _ = try press(await waitForElement("workflow-cancel-renewal", in: roots))
                try await waitUntil { findTextField("workflow-continue-round-limit-field", in: roots()) == nil }
            }

            // 2. Valid increased inline value survives background polling ticks.
            setText("9", on: inlineField)
            try await waitUntil { inlineField.stringValue == "9" && findElement("workflow-inline-round-limit-error", in: roots()) == nil }
            let readsBeforePoll = runReads
            await clock.advance(by: .seconds(3))
            try await waitUntil { runReads > readsBeforePoll }
            #expect(inlineField.stringValue == "9")

            // 3. Clicking Continue submits `.resume(..., roundLimit: 9)` directly without opening the sheet.
            _ = try press(await waitForElement("workflow-run-continue", in: roots))
            try await waitUntil { resumes.count == 1 && fixture.run.status == .running }
            #expect(resumes == [9])
            #expect(findTextField("workflow-continue-round-limit-field", in: roots()) == nil)
        }

        @Test("Finding #2 preserved path: Non-full-round pause (2/5) still blocks invalid inline round limit without opening sheet")
        func nonFullRoundInlineInvalidInputBlocksSubmission() async throws {
            prepareAppKit()
            let hostID = UUID()
            let fixture = makeLoopFixture(hostID: hostID, round: 2, roundLimit: 5, issue: "Paused by user")
            var resumes = 0
            let endpoint = AgentWorkflowEndpoint(id: "non-full-inline", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .run: response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                default:
                    resumes += 1
                    Issue.record("Invalid non-full-round inline limit must not mutate: \(request.operation)")
                }
                return response
            }

            let view = NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in })
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 760), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            let inlineField = try await waitForTextField("workflow-inline-round-limit-field", in: roots)
            try await waitUntil { inlineField.stringValue == "5" }

            setText("4", on: inlineField)
            _ = try await waitForElement("workflow-inline-round-limit-error", in: roots)
            _ = try press(await waitForElement("workflow-run-continue", in: roots))
            _ = try await waitForElement(titled: "OK", in: roots)
            #expect(resumes == 0 && findTextField("workflow-continue-round-limit-field", in: roots()) == nil)
        }

        @Test(
            "Finding #1 [P1]: Initial full-round Continue refuses to resume when another device already raised limit and re-paused at 6/8",
            arguments: ["agent-list", "run-detail-toolbar", "run-detail-inline-increased"]
        )
        func initialFullRoundPreflightRefusesToResumeStalePauseFromAnotherDevice(entry: String) async throws {
            prepareAppKit()
            let hostID = UUID()
            var fixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5)
            var mutations: [ManageAgentWorkflows.Operation] = []
            let endpoint = AgentWorkflowEndpoint(id: "initial-stale-\(entry)", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(fixture.run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run: response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                case let .resume(id, expectedRevision, roundLimit):
                    mutations.append(request.operation)
                    #expect(id == fixture.run.id && expectedRevision == fixture.run.revision)
                    if let roundLimit {
                        fixture.run.roundLimit = roundLimit
                    }
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                default:
                    mutations.append(request.operation)
                    Issue.record("Unexpected operation: \(request.operation)")
                }
                return response
            }

            let isAgentList = entry == "agent-list"
            let view: AnyView = isAgentList
                ? AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: fixture.instance.workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
                : AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in }) })
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 760), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            let controlID = isAgentList ? "workflow-agent-control" : "workflow-run-control"
            _ = try await waitForElement(controlID, in: roots)
            if entry == "run-detail-inline-increased" {
                let inlineField = try await waitForTextField("workflow-inline-round-limit-field", in: roots)
                setText("7", on: inlineField)
                try await waitUntil { inlineField.stringValue == "7" }
            }

            // Before this UI polls, another device raises limit to 8, advances to round 6, and pauses at 6/8.
            var updated = makeLoopFixture(hostID: hostID, round: 6, roundLimit: 8, reviewStatus: .running, issue: "Paused on another Mac.")
            updated.run.revision = 8
            fixture.run.revision = updated.run.revision
            fixture.run.round = updated.run.round
            fixture.run.roundLimit = updated.run.roundLimit
            fixture.run.issue = updated.run.issue
            fixture.run.invocations = updated.run.invocations

            // First click MUST NOT resume 6/8; it refreshes, stays paused, and notifies the user.
            _ = try press(await waitForElement(controlID, in: roots))
            let ok = try await waitForElement(titled: "OK", in: roots)
            #expect(mutations.isEmpty && fixture.run.status == .paused)
            #expect(findTextField("workflow-continue-round-limit-field", in: roots()) == nil)
            _ = press(ok)
            try await waitUntil { window.sheets.isEmpty }

            // Second explicit click after reviewing 6/8 now resumes 6/8 cleanly.
            _ = try press(await waitForElement(controlID, in: roots))
            try await waitUntil { mutations.count == 1 && fixture.run.status == .running }
            #expect(mutations == [.resume(fixture.run.id, expectedRevision: 8, roundLimit: nil)])
        }

        @Test("Finding #1 [P2]: Post-preflight concurrent conflict on inline Continue syncs Host round limit so next Continue succeeds")
        func postPreflightConflictOnInlineContinueSyncsLatestRoundLimit() async throws {
            prepareAppKit()
            let hostID = UUID()
            var fixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5)
            var conflictOnFirstResume = true
            var mutations: [ManageAgentWorkflows.Operation] = []

            let endpoint = AgentWorkflowEndpoint(id: "post-preflight-conflict", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .run:
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition:
                    response.definition = fixture.run.definition
                case .invocations:
                    response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text:
                    response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                case let .resume(id, expectedRevision, roundLimit):
                    mutations.append(request.operation)
                    #expect(id == fixture.run.id)
                    if conflictOnFirstResume {
                        #expect(expectedRevision == 5 && roundLimit == 7)
                        conflictOnFirstResume = false
                        // After preflight passed at 5/5, another device raised limit to 8 and re-paused at 6/8.
                        let updated = makeLoopFixture(hostID: hostID, round: 6, roundLimit: 8, reviewStatus: .running, issue: "Paused on another Mac.")
                        fixture.run.revision = 8
                        fixture.run.round = updated.run.round
                        fixture.run.roundLimit = updated.run.roundLimit
                        fixture.run.issue = updated.run.issue
                        fixture.run.invocations = updated.run.invocations
                        throw AgentWorkflowError("The workflow changed. Reload before continuing.")
                    }
                    #expect(expectedRevision == 8 && roundLimit == nil)
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                default:
                    Issue.record("Unexpected operation: \(request.operation)")
                }
                return response
            }

            let view = NavigationStack {
                AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in })
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 760), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            let inlineField = try await waitForTextField("workflow-inline-round-limit-field", in: roots)
            try await waitUntil { inlineField.stringValue == "5" }
            setText("7", on: inlineField)
            try await waitUntil { inlineField.stringValue == "7" }

            // Preflight passes at 5/5 -> RPC conflicts with 6/8 -> `.workflowChanged` syncs inline field to "8".
            _ = try press(await waitForElement("workflow-run-continue", in: roots))
            let ok = try await waitForElement(titled: "OK", in: roots)
            try await waitUntil { inlineField.stringValue == "8" && findElement("workflow-inline-round-limit-error", in: roots()) == nil }
            #expect(fixture.run.status == .paused)
            _ = press(ok)
            try await waitUntil { window.sheets.isEmpty }

            // Second Continue click is NOT blocked by stale "7" and resumes 6/8 cleanly.
            _ = try press(await waitForElement("workflow-run-continue", in: roots))
            try await waitUntil { mutations.count == 2 && fixture.run.status == .running }
            #expect(mutations == [
                .resume(fixture.run.id, expectedRevision: 5, roundLimit: 7),
                .resume(fixture.run.id, expectedRevision: 8, roundLimit: nil),
            ])
        }

        @Test(
            "Finding #3 [P2]: Authorization expiring while sheet is open upgrades in place without false concurrent-change alert and preserves round limit",
            arguments: ["agent-list", "run-detail", "banner"]
        )
        func authorizationExpiringWhileSheetOpenUpgradesInPlaceKeepingRoundLimit(entry: String) async throws {
            prepareAppKit()
            let hostID = UUID()
            let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
            let currentNow = LockIsolated(baseNow)
            var fixture = makeLoopFixture(
                hostID: hostID,
                round: 5,
                roundLimit: 5,
                reviewStatus: entry == "banner" ? .running : .succeeded
            )
            fixture.run.authorizationExpiresAt = baseNow.addingTimeInterval(30)
            if entry == "banner" {
                fixture.run.invocations[1].interruptedTurnID = "turn-5"
            }
            let bannerStatus = AgentWorkflowPaneStatus(run: fixture.run, hostID: hostID, paneID: fixture.instance.workspacePane.paneID)
            if entry == "banner" {
                fixture.run.invocations[1].status = .succeeded
                fixture.run.invocations[1].interruptedTurnID = nil
            }

            var mutations: [ManageAgentWorkflows.Operation] = []
            let endpoint = AgentWorkflowEndpoint(id: "expire-in-sheet-\(entry)", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(fixture.run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run: response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                case let .renewAndResume(id, expectedRevision, roundLimit, expiresAt):
                    mutations.append(request.operation)
                    #expect(id == fixture.run.id && expectedRevision == fixture.run.revision && roundLimit == 8 && expiresAt > currentNow.value)
                    fixture.run.authorizationExpiresAt = expiresAt
                    fixture.run.roundLimit = 8
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                default:
                    mutations.append(request.operation)
                    Issue.record("Unexpected operation: \(request.operation)")
                }
                return response
            }

            let view = switch entry {
            case "agent-list":
                AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: fixture.instance.workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
            case "run-detail":
                AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in }) })
            default:
                AnyView(AgentWorkflowContinuationBanner(status: bannerStatus, endpoint: endpoint))
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(
                rootView: view
                    .environment(\.scenePhase, .active)
                    .environment(\.agentWorkflowNow) { currentNow.value }
                    .dependency(\.continuousClock, TestClock())
            )
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            let controlID = switch entry {
            case "agent-list": "workflow-agent-control"
            case "run-detail": "workflow-run-control"
            default: "workflow-continue-interrupted-step"
            }
            _ = try press(await waitForElement(controlID, in: roots))
            let field = try await waitForTextField("workflow-continue-round-limit-field", in: roots)
            _ = try press(await waitForElement("workflow-continue-round-limit-plus-3", in: roots))
            try await waitUntil { field.stringValue == "8" }
            let initialConfirm = try await waitForElement("workflow-confirm-renewal", in: roots)
            #expect(title(of: initialConfirm) == "Continue")

            // Authorization expires naturally while sheet stays open (same revision!).
            currentNow.setValue(baseNow.addingTimeInterval(120))
            _ = press(initialConfirm)

            // Sheet stays open, keeps "8", displays expired notice + DatePicker, switches confirm to Authorize & continue.
            _ = try await waitForElement("workflow-continue-auth-expired-notice", in: roots)
            _ = try await waitForElement("workflow-continue-expiration-picker", in: roots)
            let keptField = try await waitForTextField("workflow-continue-round-limit-field", in: roots)
            #expect(keptField.stringValue == "8")
            #expect(mutations.isEmpty && fixture.run.status == .paused)
            let renewConfirm = try await waitForElement("workflow-confirm-renewal", in: roots)
            try await waitUntil { title(of: renewConfirm) == "Authorize & continue" && isEnabled(renewConfirm) }

            _ = press(renewConfirm)
            try await waitUntil { fixture.run.status == .running && findTextField("workflow-continue-round-limit-field", in: roots()) == nil }
            #expect(mutations.count == 1)
            #expect(fixture.run.roundLimit == 8)
        }

        @Test(
            "Finding #4 [P2]: Failed-step retry + partial authorization renewal refreshes retry confirmation and succeeds on next Continue",
            arguments: ["agent-list", "run-detail"]
        )
        func failedStepRetryWithPartialAuthorizationRenewalSucceedsOnRetry(entry: String) async throws {
            prepareAppKit()
            let hostID = UUID()
            var fixture = makeLoopFixture(hostID: hostID, round: 3, roundLimit: 5, reviewStatus: .failed, expired: true, issue: "Review failed")
            var failFirstResume = true
            var mutations: [ManageAgentWorkflows.Operation] = []

            let endpoint = AgentWorkflowEndpoint(id: "retry-partial-\(entry)", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(fixture.run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run: response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                case let .renewAndResume(id, expectedRevision, _, expiresAt):
                    mutations.append(request.operation)
                    #expect(id == fixture.run.id && expectedRevision == fixture.run.revision)
                    fixture.run.authorizationExpiresAt = expiresAt
                    fixture.run.revision += 1
                    if failFirstResume {
                        failFirstResume = false
                        throw AgentWorkflowError("Agent scan temporarily failed.")
                    }
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case let .resume(id, expectedRevision, _):
                    mutations.append(request.operation)
                    #expect(id == fixture.run.id && expectedRevision == fixture.run.revision)
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                default:
                    Issue.record("Unexpected operation: \(request.operation)")
                }
                return response
            }

            let view: AnyView = entry == "agent-list"
                ? AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: fixture.instance.workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
                : AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in }) })
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            let controlID = entry == "agent-list" ? "workflow-agent-control" : "workflow-run-control"
            _ = try press(await waitForElement(controlID, in: roots))

            // 1. Confirm failed-step retry dialog -> opens authorization sheet.
            let retryConfirmID = entry == "agent-list" ? "workflow-agent-confirm-continue-retry" : "workflow-confirm-continue-retry"
            _ = try press(await waitForElement(retryConfirmID, in: roots))
            let authConfirm = try await waitForElement("workflow-confirm-renewal", in: roots)
            #expect(title(of: authConfirm) == "Authorize & continue")

            // 2. Submit renewal -> renewal persists (rev 5 -> 6), resume fails -> sheet stays open with refreshed retry confirmation.
            _ = press(authConfirm)
            _ = try await waitForElement("workflow-continue-auth-updated-notice", in: roots)
            _ = try await waitForElement("workflow-continue-error", in: roots)
            let retryOnlyConfirm = try await waitForElement("workflow-confirm-renewal", in: roots)
            try await waitUntil { title(of: retryOnlyConfirm) == "Continue" && isEnabled(retryOnlyConfirm) }

            // 3. Clicking Continue sends `.resume` with refreshed revision 6 and succeeds (not rejected as stale!).
            _ = press(retryOnlyConfirm)
            try await waitUntil { fixture.run.status == .running && findElement("workflow-confirm-renewal", in: roots()) == nil }
            #expect(mutations.count == 2)
            guard case .renewAndResume(_, 5, nil, _) = mutations[0] else {
                Issue.record("Expected renewAndResume at revision 5, got \(mutations[0])")
                return
            }
            guard case .resume(_, 6, nil) = mutations[1] else {
                Issue.record("Expected resume at refreshed revision 6, got \(mutations[1])")
                return
            }
        }

        @Test(
            "Finding #4 [P2]: Lost renewal/retry response where same step failed again with new invocation ID requires fresh retry confirmation",
            arguments: ["agent-list", "run-detail"]
        )
        func lostRetryResponseWithNewFailedInvocationForcesFreshConfirmation(entry: String) async throws {
            prepareAppKit()
            let hostID = UUID()
            var fixture = makeLoopFixture(hostID: hostID, round: 3, roundLimit: 5, reviewStatus: .failed, expired: true, issue: "Review failed")
            let originalInvocationID = fixture.run.invocations[1].id
            var mutations: [ManageAgentWorkflows.Operation] = []

            let endpoint = AgentWorkflowEndpoint(id: "retry-new-inv-\(entry)", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(fixture.run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run: response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                case let .renewAndResume(id, expectedRevision, _, expiresAt):
                    mutations.append(request.operation)
                    #expect(id == fixture.run.id && expectedRevision == 5)
                    fixture.run.authorizationExpiresAt = expiresAt
                    let retriedID = UUID()
                    var retriedCall = AgentWorkflowInvocation(
                        id: retriedID,
                        nodeID: fixture.run.definition.nodes[2].id,
                        round: 3,
                        delivery: .init(
                            runID: fixture.run.id,
                            round: 3,
                            invocationID: retriedID,
                            toAgentID: fixture.instance.id,
                            sources: [],
                            input: .init(text: "Retry 2")
                        ),
                        createdAt: Date()
                    )
                    retriedCall.instance = fixture.instance
                    retriedCall.status = .failed
                    fixture.run.invocations.append(retriedCall)
                    fixture.run.revision = 8
                    throw AgentWorkflowError("Connection reset before receiving reply.")
                case let .resume(id, expectedRevision, roundLimit):
                    mutations.append(request.operation)
                    #expect(id == fixture.run.id && expectedRevision == 8 && roundLimit == nil)
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                default:
                    Issue.record("Unexpected operation: \(request.operation)")
                }
                return response
            }

            let view: AnyView = entry == "agent-list"
                ? AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: fixture.instance.workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
                : AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in }) })
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            let controlID = entry == "agent-list" ? "workflow-agent-control" : "workflow-run-control"
            let retryConfirmID = entry == "agent-list" ? "workflow-agent-confirm-continue-retry" : "workflow-confirm-continue-retry"

            // 1. Confirm first retry + submit renewal -> response lost after Host ran new failed invocation.
            _ = try press(await waitForElement(controlID, in: roots))
            _ = try press(await waitForElement(retryConfirmID, in: roots))
            _ = try press(await waitForElement("workflow-confirm-renewal", in: roots))

            // 2. Old sheet closes (NOT treated as partial renewal with stale retry confirmation); alert notifies change.
            try await waitUntil { findElement("workflow-confirm-renewal", in: roots()) == nil }
            let ok = try await waitForElement(titled: "OK", in: roots)
            #expect(fixture.run.invocations.last?.id != originalInvocationID)
            #expect(mutations.count == 1 && fixture.run.status == .paused)
            _ = press(ok)
            try await waitUntil { window.sheets.isEmpty }

            // 3. Clicking Continue again requires a FRESH retry confirmation before sending `.resume(..., rev: 8)`.
            _ = try press(await waitForElement(controlID, in: roots))
            let freshRetryConfirm = try await waitForElement(retryConfirmID, in: roots)
            #expect(mutations.count == 1)
            _ = press(freshRetryConfirm)
            try await waitUntil { mutations.count == 2 && fixture.run.status == .running }
            guard case .resume(_, 8, nil) = mutations[1] else {
                Issue.record("Expected resume at revision 8 after fresh confirmation, got \(mutations[1])")
                return
            }
        }

        @Test(
            "Finding #5 [P2]: Slow submission disables Cancel and blocks Esc dismissal until request finishes",
            arguments: ["agent-list", "run-detail", "banner"]
        )
        func slowContinueSubmissionBlocksDismissalUntilFinished(entry: String) async throws {
            prepareAppKit()
            let hostID = UUID()
            var fixture = makeLoopFixture(
                hostID: hostID,
                round: 5,
                roundLimit: 5,
                reviewStatus: entry == "banner" ? .running : .succeeded
            )
            if entry == "banner" {
                fixture.run.invocations[1].interruptedTurnID = "turn-5"
            }
            let bannerStatus = AgentWorkflowPaneStatus(run: fixture.run, hostID: hostID, paneID: fixture.instance.workspacePane.paneID)
            if entry == "banner" {
                fixture.run.invocations[1].status = .succeeded
                fixture.run.invocations[1].interruptedTurnID = nil
            }

            let gateStarted = LockIsolated(false)
            let releaseContinuation = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
            var resumes = 0
            let endpoint = AgentWorkflowEndpoint(id: "slow-submit-\(entry)", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(fixture.run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run: response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                case let .resume(_, _, roundLimit):
                    resumes += 1
                    gateStarted.setValue(true)
                    await withCheckedContinuation { continuation in
                        releaseContinuation.setValue(continuation)
                    }
                    if let roundLimit {
                        fixture.run.roundLimit = roundLimit
                    }
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                default:
                    Issue.record("Unexpected operation: \(request.operation)")
                }
                return response
            }

            let view = switch entry {
            case "agent-list":
                AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: fixture.instance.workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
            case "run-detail":
                AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in }) })
            default:
                AnyView(AgentWorkflowContinuationBanner(status: bannerStatus, endpoint: endpoint))
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer {
                releaseContinuation.value?.resume()
                releaseContinuation.setValue(nil)
                window.close()
            }

            let roots: () -> [Any] = { [window] }
            let controlID = switch entry {
            case "agent-list": "workflow-agent-control"
            case "run-detail": "workflow-run-control"
            default: "workflow-continue-interrupted-step"
            }
            _ = try press(await waitForElement(controlID, in: roots))
            _ = try await waitForTextField("workflow-continue-round-limit-field", in: roots)
            let confirm = try await waitForElement("workflow-confirm-renewal", in: roots)
            let cancel = try await waitForElement("workflow-cancel-renewal", in: roots)
            _ = press(confirm)

            try await waitUntil { gateStarted.value }
            try await waitUntil { !isEnabled(cancel) && !isEnabled(confirm) }

            // Attempt interactive cancel/Esc dismissal on the sheet while submitting -> sheet stays open.
            window.sheets.first?.cancelOperation(nil)
            try await Task.sleep(for: .milliseconds(60))
            #expect(findTextField("workflow-continue-round-limit-field", in: roots()) != nil)

            releaseContinuation.value?.resume()
            releaseContinuation.setValue(nil)
            try await waitUntil { fixture.run.status == .running && findTextField("workflow-continue-round-limit-field", in: roots()) == nil }
            #expect(resumes == 1)
        }

        @Test(
            "AC3/P2: Full-round + expired authorization uses one combined sheet and preserves round limit when renewal succeeds but resume fails",
            arguments: ["agent-list", "run-detail"]
        )
        func combinedRenewalAndPartialFailurePreservesRoundLimit(entry: String) async throws {
            prepareAppKit()
            let hostID = UUID()
            var fixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5, expired: true)
            var operations: [ManageAgentWorkflows.Operation] = []
            var failFirstResume = true

            let endpoint = AgentWorkflowEndpoint(id: "combined-\(entry)", name: "Host", connected: { true }, supported: { true }) { request in
                operations.append(request.operation)
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(fixture.run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run: response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                case let .renewAndResume(id, expectedRevision, roundLimit, expiresAt):
                    #expect(id == fixture.run.id && expectedRevision == fixture.run.revision)
                    #expect(roundLimit == 8)
                    fixture.run.authorizationExpiresAt = expiresAt
                    fixture.run.revision += 1
                    if failFirstResume {
                        failFirstResume = false
                        throw AgentWorkflowError("Agent is temporarily unavailable.")
                    }
                    fixture.run.roundLimit = roundLimit ?? fixture.run.roundLimit
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case let .resume(id, expectedRevision, roundLimit):
                    #expect(id == fixture.run.id && expectedRevision == fixture.run.revision)
                    #expect(roundLimit == 8)
                    fixture.run.roundLimit = roundLimit ?? fixture.run.roundLimit
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                default:
                    Issue.record("Unexpected operation: \(request.operation)")
                }
                return response
            }

            let view: AnyView = entry == "agent-list"
                ? AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: fixture.instance.workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
                : AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in }) })
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            let controlID = entry == "agent-list" ? "workflow-agent-control" : "workflow-run-control"
            _ = try press(await waitForElement(controlID, in: roots))

            // Single sheet appears with round limit input + Authorize & continue button.
            let field = try await waitForTextField("workflow-continue-round-limit-field", in: roots)
            _ = try press(await waitForElement("workflow-continue-round-limit-plus-3", in: roots))
            try await waitUntil { field.stringValue == "8" }
            let confirm = try await waitForElement("workflow-confirm-renewal", in: roots)
            #expect(title(of: confirm) == "Authorize & continue")
            _ = press(confirm)

            // Renewal persisted, resume failed -> sheet stays open, keeps "8", shows auth-updated notice, switches to retry-only Continue.
            _ = try await waitForElement("workflow-continue-auth-updated-notice", in: roots)
            _ = try await waitForElement("workflow-continue-error", in: roots)
            let keptField = try await waitForTextField("workflow-continue-round-limit-field", in: roots)
            #expect(keptField.stringValue == "8")
            let retryConfirm = try await waitForElement("workflow-confirm-renewal", in: roots)
            try await waitUntil { title(of: retryConfirm) == "Continue" && isEnabled(retryConfirm) }

            // Retry submits `.resume` (not `.renewAndResume`) with kept limit 8 and succeeds.
            _ = press(retryConfirm)
            try await waitUntil { fixture.run.status == .running && findTextField("workflow-continue-round-limit-field", in: roots()) == nil }
            let mutationOps = operations.filter(\.isMutation)
            #expect(mutationOps.count == 2)
            guard case .renewAndResume(_, _, 8, _) = mutationOps[0] else {
                Issue.record("First mutation must be renewAndResume with roundLimit 8, got \(mutationOps[0])")
                return
            }
            guard case .resume(_, _, 8) = mutationOps[1] else {
                Issue.record("Second mutation must be resume-only with roundLimit 8, got \(mutationOps[1])")
                return
            }
            #expect(fixture.run.roundLimit == 8)
        }

        @Test(
            "P1: Concurrent change while Continue sheet is open closes sheet, refreshes state, and keeps workflow paused without mutating",
            arguments: ["agent-list", "run-detail"]
        )
        func concurrentChangeWhileSheetOpenRefreshesAndKeepsPaused(entry: String) async throws {
            prepareAppKit()
            let hostID = UUID()
            var fixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5)
            var mutations = 0
            let endpoint = AgentWorkflowEndpoint(id: "stale-sheet-\(entry)", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(fixture.run, includingAgents: true)], nextOffset: nil)
                case .terminal,
                     .run: response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case .runDefinition: response.definition = fixture.run.definition
                case .invocations: response.invocations = .init(items: fixture.run.invocations.map(AgentWorkflowInvocationSummary.init), nextOffset: nil)
                case .text: response.text = .init(text: "Done", nextOffset: nil, totalBytes: 4)
                default:
                    mutations += 1
                    Issue.record("Stale confirmation must not send mutation \(request.operation)")
                }
                return response
            }

            let view: AnyView = entry == "agent-list"
                ? AnyView(NavigationStack { AgentWorkflowAgentListView(endpoint: endpoint, pane: fixture.instance.workspacePane, navigation: .init(), openAgent: { _ in }, createAgent: nil) })
                : AnyView(NavigationStack { AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: fixture.run.id, openAgent: { _ in }) })
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            let controlID = entry == "agent-list" ? "workflow-agent-control" : "workflow-run-control"
            _ = try press(await waitForElement(controlID, in: roots))
            _ = try await waitForTextField("workflow-continue-round-limit-field", in: roots)

            // Another operator modifies and re-pauses the workflow while the sheet is open.
            fixture.run.revision += 2
            fixture.run.round = 6
            fixture.run.roundLimit = 6
            fixture.run.issue = "Paused after round 6 on another Mac."

            _ = try press(await waitForElement("workflow-confirm-renewal", in: roots))
            try await waitUntil { findTextField("workflow-continue-round-limit-field", in: roots()) == nil }
            // Workflow stays paused with zero mutations and shows a clear notice.
            #expect(mutations == 0 && fixture.run.status == .paused)
            _ = try await waitForElement(titled: "OK", in: roots)
        }

        @Test("P2: Interruption banner uses shared preflight when run reached max rounds before click")
        func continuationBannerRoutesFullRoundRaceThroughSharedSheet() async throws {
            prepareAppKit()
            let hostID = UUID()
            var fixture = makeLoopFixture(hostID: hostID, round: 5, roundLimit: 5, reviewStatus: .running)
            fixture.run.invocations[1].interruptedTurnID = "turn-5"
            let bannerStatus = AgentWorkflowPaneStatus(run: fixture.run, hostID: hostID, paneID: fixture.instance.workspacePane.paneID)
            #expect(bannerStatus.canContinueInterruptedStep == true)

            // Before the user taps the banner, round 5 finishes and pauses at 5/5.
            fixture.run.invocations[1].status = .succeeded
            fixture.run.invocations[1].interruptedTurnID = nil
            fixture.run.revision += 1

            var operations: [ManageAgentWorkflows.Operation] = []
            let endpoint = AgentWorkflowEndpoint(id: "banner-race", name: "Host", connected: { true }, supported: { true }) { request in
                operations.append(request.operation)
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .run:
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                case let .resume(id, expectedRevision, roundLimit):
                    #expect(id == fixture.run.id && expectedRevision == fixture.run.revision && roundLimit == 6)
                    fixture.run.roundLimit = 6
                    fixture.run.status = .running
                    fixture.run.revision += 1
                    response.run = .init(fixture.run, currentInstances: [fixture.instance])
                default:
                    Issue.record("Unexpected banner operation: \(request.operation)")
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 220), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowContinuationBanner(status: bannerStatus, endpoint: endpoint).environment(\.scenePhase, .active))
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            _ = try press(await waitForElement("workflow-continue-interrupted-step", in: roots))
            let field = try await waitForTextField("workflow-continue-round-limit-field", in: roots)
            #expect(operations == [.run(fixture.run.id)])
            #expect(field.stringValue == "6")
            _ = try press(await waitForElement("workflow-confirm-renewal", in: roots))
            try await waitUntil { fixture.run.status == .running && findTextField("workflow-continue-round-limit-field", in: roots()) == nil }
            #expect(fixture.run.roundLimit == 6)
        }

        @Test(
            "AC5/AC6/Finding #6: Continue sheet fits 375pt combined/keyboard-height layouts without clipping and disables submit while offline",
            arguments: [
                (375, 320, true, false, false),
                (375, 360, true, true, true),
                (375, 520, true, true, true),
                (420, 420, true, true, false),
                (375, 320, false, false, false),
            ]
        )
        func continueSheetNarrowLayoutAndOfflineState(width: Int, height: Int, online: Bool, combinedRenewal: Bool, asSheet: Bool) async throws {
            prepareAppKit()
            let prompt = AgentWorkflowContinuePrompt(
                hostID: UUID(),
                runID: UUID(),
                runName: "hearlo feature",
                expectedRevision: 3,
                currentRound: 5,
                currentRoundLimit: 5,
                requiresRoundLimitIncrease: true,
                requiresAuthorizationRenewal: combinedRenewal,
                initialRoundLimit: nil,
                confirmedRetry: nil,
                authorizationUpdatedNotice: nil,
                authorizationExpiredNotice: nil,
                errorMessage: nil
            )
            var confirmedCalls: [(roundLimit: Int?, expiresAt: Date?)] = []
            let sheet = AgentWorkflowContinueSheet(
                prompt: prompt,
                canSubmit: online,
                submitting: false,
                cancel: { },
                confirm: { roundLimit, expiresAt in
                    confirmedCalls.append((roundLimit, expiresAt))
                }
            )
            let window: NSWindow
            if asSheet {
                let container = Text("Host")
                    .frame(width: CGFloat(width), height: CGFloat(height))
                    .sheet(isPresented: .constant(true)) {
                        sheet.frame(width: CGFloat(width), height: CGFloat(height))
                    }
                window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: width, height: height), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: container)
            } else {
                window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: width, height: height), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let hosting = NSHostingView(rootView: sheet)
                window.contentView = hosting
                window.setContentSize(.init(width: width, height: height))
                hosting.layoutSubtreeIfNeeded()
            }
            window.orderBack(nil)
            defer { window.close() }

            let roots: () -> [Any] = { [window] }
            let field = try await waitForTextField("workflow-continue-round-limit-field", in: roots)
            let stepper = try await waitForElement("workflow-continue-round-limit-stepper", in: roots)
            let plus1 = try await waitForElement("workflow-continue-round-limit-plus-1", in: roots)
            let plus3 = try await waitForElement("workflow-continue-round-limit-plus-3", in: roots)
            let plus5 = try await waitForElement("workflow-continue-round-limit-plus-5", in: roots)
            let cancel = try await waitForElement("workflow-cancel-renewal", in: roots)
            let confirm = try await waitForElement("workflow-confirm-renewal", in: roots)

            #expect(isEnabled(confirm) == online)
            #expect(isEnabled(cancel) == true)

            let targetWindow = (asSheet ? window.sheets.first : nil) ?? window
            let containerFrame = targetWindow.frame
            #expect(containerFrame.width <= CGFloat(width) + 2)
            if asSheet {
                #expect(containerFrame.height <= CGFloat(height) + 70)
            } else {
                #expect(targetWindow.contentLayoutRect.height <= CGFloat(height) + 2)
            }

            // Action buttons (Cancel / Confirm) must always be strictly visible both horizontally and vertically.
            let fCancel = try #require(axFrame(of: cancel))
            let fConfirm = try #require(axFrame(of: confirm))
            for actionFrame in [fCancel, fConfirm] {
                #expect(actionFrame.width > 0 && actionFrame.height > 0)
                #expect(actionFrame.minX >= containerFrame.minX - 2 && actionFrame.maxX <= containerFrame.maxX + 2)
                #expect(actionFrame.minY >= containerFrame.minY - 2 && actionFrame.maxY <= containerFrame.maxY + 2)
            }
            #expect(!fCancel.intersects(fConfirm))

            // Verify form controls do not overlap each other and are vertically reachable (directly or via scroll).
            let fFieldInitial = try #require(axFrame(of: field))
            let f1 = try #require(axFrame(of: plus1))
            let f3 = try #require(axFrame(of: plus3))
            let f5 = try #require(axFrame(of: plus5))
            #expect(!f1.intersects(f3) && !f3.intersects(f5))
            #expect(!fFieldInitial.intersects(f1))

            var contentControls: [NSObject] = [field as NSObject, stepper, plus1, plus3, plus5]
            if combinedRenewal {
                let picker = try await waitForElement("workflow-continue-expiration-picker", in: roots)
                let fPickerInitial = try #require(axFrame(of: picker))
                #expect(!fFieldInitial.intersects(fPickerInitial))
                contentControls.append(picker)
            }

            let scrollView = findScrollView(in: targetWindow.contentView)
            let viewport: CGRect = if let scrollView, let clipRect = scrollViewportScreenFrame(of: scrollView) {
                clipRect.intersection(containerFrame)
            } else {
                containerFrame
            }

            for control in contentControls {
                var frame = try #require(axFrame(of: control))
                #expect(frame.width > 0 && frame.height > 0)
                #expect(frame.minX >= containerFrame.minX - 2 && frame.maxX <= containerFrame.maxX + 2)
                let verticallyVisible = frame.minY >= viewport.minY - 2 && frame.maxY <= viewport.maxY + 2
                if !verticallyVisible {
                    let hostingScroll = try #require(scrollView, "Off-screen control must live inside a scrollable Form")
                    let documentView = try #require(hostingScroll.documentView)
                    let inWindow = targetWindow.convertFromScreen(frame)
                    let inDocument = documentView.convert(inWindow, from: nil)
                    documentView.scrollToVisible(inDocument.insetBy(dx: 0, dy: -8))
                    hostingScroll.reflectScrolledClipView(hostingScroll.contentView)
                    targetWindow.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(25))
                    frame = try #require(axFrame(of: control))
                }
                #expect(frame.minX >= viewport.minX - 2 && frame.maxX <= viewport.maxX + 2)
                #expect(frame.minY >= viewport.minY - 2 && frame.maxY <= viewport.maxY + 2)
                #expect(!frame.intersects(fCancel) && !frame.intersects(fConfirm))
            }

            // Verify Confirm remains operable in constrained narrow/combined layouts when online.
            if online {
                _ = press(confirm)
                try await waitUntil { confirmedCalls.count == 1 }
                #expect(confirmedCalls[0].roundLimit == 6)
                #expect((confirmedCalls[0].expiresAt != nil) == combinedRenewal)
            } else {
                #expect(confirmedCalls.isEmpty)
            }
        }
    #endif

    // MARK: - Fixtures & AppKit Helpers

    private struct LoopFixture {
        let instance: AgentWorkflowInstance
        var run: AgentWorkflowRun
    }

    private func makeLoopFixture(
        hostID: UUID,
        round: Int,
        roundLimit: Int,
        reviewStatus: AgentWorkflowInvocationStatus = .succeeded,
        expired: Bool = false,
        issue: String? = "Round limit reached. Increase the limit to continue, or end this workflow."
    ) -> LoopFixture {
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "rt-42",
            workspacePane: pane,
            paneID: "%1",
            conversationID: "conv-1",
            displayName: "Developer",
            workingDirectory: "/work",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let plan = AgentWorkflowNode(name: "Plan", agentInstanceID: instance.id)
        let impl = AgentWorkflowNode(name: "Implement", agentInstanceID: instance.id)
        let review = AgentWorkflowNode(name: "Review", agentInstanceID: instance.id)
        let commit = AgentWorkflowNode(name: "Commit", agentInstanceID: instance.id)
        let definition = AgentWorkflowDefinition(
            name: "hearlo feature",
            hostID: hostID,
            nodes: [plan, impl, review, commit],
            edges: [
                .init(source: plan.id, target: impl.id),
                .init(source: impl.id, target: review.id),
                .init(source: review.id, target: commit.id),
            ],
            entryNodeID: plan.id,
            loop: .init(finalNodeID: review.id, maximumRounds: roundLimit, entryNodeID: impl.id, includesResult: true, exitNodeID: commit.id)
        )
        var run = AgentWorkflowRun(
            definition: definition,
            instances: [instance],
            createdAt: Date().addingTimeInterval(-3_600),
            authorizationExpiresAt: Date().addingTimeInterval(expired ? -120 : 3_600)
        )
        run.status = .paused
        run.round = round
        run.roundLimit = roundLimit
        run.revision = 5
        run.issue = issue

        func call(for node: AgentWorkflowNode, status: AgentWorkflowInvocationStatus) -> AgentWorkflowInvocation {
            let id = UUID()
            var inv = AgentWorkflowInvocation(
                id: id,
                nodeID: node.id,
                round: round,
                delivery: .init(runID: run.id, round: round, invocationID: id, toAgentID: instance.id, sources: [], input: .init(text: "Task")),
                createdAt: Date()
            )
            inv.instance = instance
            inv.status = status
            if status == .succeeded {
                inv.result = .init(invocationID: id, nativeTurnID: "turn-\(node.name)", text: "Done", completedAt: Date())
            }
            return inv
        }

        if round == 1 {
            run.invocations = [
                call(for: plan, status: .succeeded),
                call(for: impl, status: .succeeded),
                call(for: review, status: reviewStatus),
            ]
        } else {
            run.invocations = [
                call(for: impl, status: .succeeded),
                call(for: review, status: reviewStatus),
            ]
        }
        return LoopFixture(instance: instance, run: run)
    }

    #if os(macOS)
        private func prepareAppKit() {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        }

        private func findElement(_ id: String, in roots: [Any]) -> NSObject? {
            for root in roots {
                if let match = element(id, in: root) {
                    return match
                }
            }
            return nil
        }

        private func findElement(titled title: String, in roots: [Any]) -> NSObject? {
            for root in roots {
                if let match = element(titled: title, in: root) {
                    return match
                }
            }
            return nil
        }

        private func findTextField(_ id: String, in roots: [Any]) -> NSTextField? {
            for root in roots {
                if let field = AgentWorkflowUITestHelpers.textField(id, in: root) {
                    return field
                }
            }
            return nil
        }

        private func waitForElement(_ id: String, in roots: () -> [Any]) async throws -> NSObject {
            for _ in 0..<150 {
                if let match = findElement(id, in: roots()) {
                    return match
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return try #require(findElement(id, in: roots()), "Timed out waiting for element \(id)")
        }

        private func waitForElement(titled title: String, in roots: () -> [Any]) async throws -> NSObject {
            for _ in 0..<150 {
                if let match = findElement(titled: title, in: roots()) {
                    return match
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return try #require(findElement(titled: title, in: roots()), "Timed out waiting for titled element \(title)")
        }

        private func waitForTextField(_ id: String, in roots: () -> [Any]) async throws -> NSTextField {
            for _ in 0..<150 {
                if let field = findTextField(id, in: roots()) {
                    return field
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return try #require(findTextField(id, in: roots()), "Timed out waiting for text field \(id)")
        }

        private func setText(_ value: String, on field: NSTextField) {
            field.stringValue = value
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        }

        private func waitUntil(_ condition: @escaping () -> Bool) async throws {
            for _ in 0..<150 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(condition())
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
            if let children = attribute("accessibilityChildren", from: object) as? [Any] {
                for child in children {
                    if let match = element(id, in: child, visited: &visited) {
                        return match
                    }
                }
            }
            if let window = object as? NSWindow {
                for sheet in window.sheets {
                    if let match = element(id, in: sheet, visited: &visited) {
                        return match
                    }
                }
                if let content = window.contentView, let match = element(id, in: content, visited: &visited) {
                    return match
                }
            }
            if let view = object as? NSView {
                for child in view.subviews {
                    if let match = element(id, in: child, visited: &visited) {
                        return match
                    }
                }
            }
            return nil
        }

        private func element(titled title: String, in root: Any) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            return element(titled: title, in: root, visited: &visited)
        }

        private func element(titled title: String, in root: Any, visited: inout Set<ObjectIdentifier>) -> NSObject? {
            guard let object = root as? NSObject else { return nil }
            guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
            if self.title(of: object) == title {
                return object
            }
            if let children = attribute("accessibilityChildren", from: object) as? [Any] {
                for child in children {
                    if let match = element(titled: title, in: child, visited: &visited) {
                        return match
                    }
                }
            }
            if let window = object as? NSWindow {
                for sheet in window.sheets {
                    if let match = element(titled: title, in: sheet, visited: &visited) {
                        return match
                    }
                }
                if let content = window.contentView, let match = element(titled: title, in: content, visited: &visited) {
                    return match
                }
            }
            if let view = object as? NSView {
                for child in view.subviews {
                    if let match = element(titled: title, in: child, visited: &visited) {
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

        private func isEnabled(_ object: NSObject) -> Bool {
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }

        private func title(of object: NSObject) -> String? {
            (attribute("accessibilityTitle", from: object) as? String)
                ?? (attribute("accessibilityLabel", from: object) as? String)
        }

        private func axFrame(of object: NSObject) -> CGRect? {
            if let view = object as? NSView, let window = view.window {
                let inWindow = view.convert(view.bounds, to: nil)
                return window.convertToScreen(inWindow)
            }
            let selector = NSSelectorFromString("accessibilityFrame")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return nil }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(object, selector)
        }

        private func findScrollView(in view: NSView?) -> NSScrollView? {
            guard let view else { return nil }
            if let scrollView = view as? NSScrollView {
                return scrollView
            }
            for child in view.subviews {
                if let match = findScrollView(in: child) {
                    return match
                }
            }
            return nil
        }

        private func scrollViewportScreenFrame(of scrollView: NSScrollView) -> CGRect? {
            guard let window = scrollView.window else { return nil }
            let clip = scrollView.contentView
            let inWindow = clip.convert(clip.bounds, to: nil)
            return window.convertToScreen(inWindow)
        }

        private func press(_ object: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }
    #endif
}
