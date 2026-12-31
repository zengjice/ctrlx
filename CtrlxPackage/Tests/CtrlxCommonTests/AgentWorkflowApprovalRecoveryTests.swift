import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

#if os(macOS)
    import AppKit
    import SwiftUI
#endif

@MainActor
@Suite("Workflow approval lost-receipt recovery")
struct AgentWorkflowApprovalRecoveryTests {
    @Test("Real remote commandFailed and local AgentWorkflowError stay rejected while transport and invalid receipts enter uncertain state")
    func classifiesPostSendErrorsAccurately() async throws {
        // Explicit remote Host rejection arrives via ViewerRelayClientError.commandFailed.
        let remoteRejection = ViewerRelayClientError.commandFailed("Revision conflict.")
        #expect(AgentWorkflowApprovalRecovery.classifyPostSendError(remoteRejection) == .hostRejected)

        // Explicit local Mac Host rejection arrives via AgentWorkflowError from service.handle.
        let localRejection = AgentWorkflowError("Approval expired.")
        #expect(AgentWorkflowApprovalRecovery.classifyPostSendError(localRejection) == .hostRejected)

        // Transport ambiguity and local relay send failures enter uncertain state.
        #expect(AgentWorkflowApprovalRecovery.classifyPostSendError(ViewerRelayClientError.timeout) == .outcomeUncertain)
        #expect(AgentWorkflowApprovalRecovery.classifyPostSendError(ViewerRelayClientError.notConnected) == .outcomeUncertain)
        #expect(AgentWorkflowApprovalRecovery.classifyPostSendError(ViewerRelayClientError.transportFailed("Unable to send relay message")) == .outcomeUncertain)

        // Post-send protocol/host mismatch or missing workflow payload must NOT reopen approval as a clean rejection.
        #expect(AgentWorkflowApprovalRecovery.classifyPostSendError(AgentWorkflowEndpoint.UncertainResponseError.protocolOrHostMismatch) == .outcomeUncertain)
        #expect(AgentWorkflowApprovalRecovery.classifyPostSendError(AgentWorkflowEndpoint.UncertainResponseError.missingWorkflowData(nil)) == .outcomeUncertain)

        // Verify sendPreparedCommand throws UncertainResponseError on Host identity mismatch while request() keeps AgentWorkflowError.
        let expectedHostID = UUID()
        let endpoint = AgentWorkflowEndpoint(id: "mismatch", name: "Host", connected: { true }, supported: { true }) { _ in
            AgentWorkflowResponse(hostID: UUID())
        }
        let prepared = try endpoint.prepareCommand(
            .decideApproval(runID: UUID(), invocationID: UUID(), expectedRevision: 1, approve: true),
            hostID: expectedHostID
        )
        do {
            _ = try await endpoint.sendPreparedCommand(prepared, hostID: expectedHostID)
            Issue.record("Expected UncertainResponseError on mismatched hostID")
        } catch {
            #expect(AgentWorkflowApprovalRecovery.classifyPostSendError(error) == .outcomeUncertain)
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await endpoint.request(.runs(offset: 0), hostID: expectedHostID)
        }
    }

    @Test("Authoritative refresh distinguishes still-pending approval from decided or revision-advanced run")
    func detectsStillPendingVsResolvedRun() {
        let fixture = makePendingApprovalFixture()
        let stillPending = AgentWorkflowRunState(fixture.run, currentInstances: [fixture.instance])
        #expect(AgentWorkflowApprovalRecovery.isStillPendingSameApproval(
            stillPending,
            expectedInvocationID: fixture.invocationID,
            expectedRevision: 3
        ))

        var decidedRun = fixture.run
        decidedRun.revision = 4
        decidedRun.invocations[0].status = .succeeded
        decidedRun.invocations[0].approval?.approved = true
        decidedRun.invocations[0].approval?.decidedAt = fixture.now
        let resolvedState = AgentWorkflowRunState(decidedRun, currentInstances: [fixture.instance])
        #expect(!AgentWorkflowApprovalRecovery.isStillPendingSameApproval(
            resolvedState,
            expectedInvocationID: fixture.invocationID,
            expectedRevision: 3
        ))

        // Even if revision had not changed yet, a decided approval record must not re-enable submission.
        var decidedSameRevision = fixture.run
        decidedSameRevision.invocations[0].approval?.approved = true
        decidedSameRevision.invocations[0].approval?.decidedAt = fixture.now
        let decidedSameRevState = AgentWorkflowRunState(decidedSameRevision, currentInstances: [fixture.instance])
        #expect(!AgentWorkflowApprovalRecovery.isStillPendingSameApproval(
            decidedSameRevState,
            expectedInvocationID: fixture.invocationID,
            expectedRevision: 3
        ))
    }

    #if os(macOS)
        @Test("Refresh failure while outcomeUncertain surfaces visible error text instead of being hidden")
        func uncertainRefreshFailureRemainsVisible() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let fixture = makePendingApprovalFixture()
            let state = AgentWorkflowRunState(fixture.run, currentInstances: [fixture.instance])
            let approval = try #require(state.approvals?[fixture.invocationID])
            var refreshAttempts = 0
            let endpoint = AgentWorkflowEndpoint(id: "uncertain-ui", name: "Host", connected: { true }, supported: { true }) { request in
                switch request.operation {
                case .text:
                    var response = AgentWorkflowResponse(hostID: fixture.hostID)
                    response.text = .init(text: "Deploy release", nextOffset: nil, totalBytes: 14)
                    return response
                case .decideApproval:
                    throw ViewerRelayClientError.timeout
                case .run:
                    refreshAttempts += 1
                    throw ViewerRelayClientError.notConnected
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
            }
            let view = AgentWorkflowApprovalView(
                endpoint: endpoint,
                hostID: fixture.hostID,
                summary: state.summary,
                invocationID: fixture.invocationID,
                approval: approval,
                decided: { _ in }
            )
            let window = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 860),
                styleMask: .titled,
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.orderBack(nil)
            defer { window.close() }

            // Trigger reject directly (does not open confirmation dialog), causing post-send timeout -> outcomeUncertain.
            let rejectButton = try await waitForElement("workflow-approval-reject", in: window)
            #expect(press(rejectButton))
            let refreshButton = try await waitForElement("workflow-approval-refresh-status", in: window)
            #expect(press(refreshButton))
            for _ in 0..<100 where refreshAttempts == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(refreshAttempts == 1)
            _ = try await waitForElement("workflow-approval-refresh-error", in: window)
        }

        private func waitForElement(_ id: String, in window: NSWindow) async throws -> NSObject {
            for _ in 0..<100 {
                if
                    let found = find(in: window, matching: { object in
                        let selector = NSSelectorFromString("accessibilityIdentifier")
                        return object.responds(to: selector) && object.perform(selector)?.takeUnretainedValue() as? String == id
                    }) {
                    return found
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return try #require(nil, "Missing accessibility identifier \(id)")
        }

        private func find(in root: Any, matching predicate: (NSObject) -> Bool) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            return find(in: root, visited: &visited, matching: predicate)
        }

        private func find(in root: Any, visited: inout Set<ObjectIdentifier>, matching predicate: (NSObject) -> Bool) -> NSObject? {
            guard let object = root as? NSObject else { return nil }
            guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
            if predicate(object) {
                return object
            }
            let children = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
                for child in values {
                    if let found = find(in: child, visited: &visited, matching: predicate) {
                        return found
                    }
                }
            }
            if let view = object as? NSView {
                for child in view.subviews {
                    if let found = find(in: child, visited: &visited, matching: predicate) {
                        return found
                    }
                }
            }
            return nil
        }

        private func press(_ object: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard object.responds(to: selector), let implementation = object.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }
    #endif

    private func makePendingApprovalFixture() -> (hostID: UUID, now: Date, invocationID: UUID, instance: AgentWorkflowInstance, run: AgentWorkflowRun) {
        let hostID = UUID()
        let now = Date()
        let instance = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "rt-1",
            workspacePane: .init(serverID: "local", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "conv-1",
            displayName: "Codex",
            workingDirectory: "/tmp",
            capabilities: nil,
            readiness: .ready
        )
        let actionNode = AgentWorkflowNode(name: "Release", agentInstanceID: instance.id, input: .init(text: "Deploy"))
        let approvalNode = AgentWorkflowNode(name: "Approve Release", approval: "Check release manifest")
        let definition = AgentWorkflowDefinition(
            name: "Release",
            hostID: hostID,
            nodes: [approvalNode, actionNode],
            edges: [.init(source: approvalNode.id, target: actionNode.id)],
            entryNodeID: approvalNode.id
        )
        var run = AgentWorkflowRun(
            definition: definition,
            instances: [instance],
            createdAt: now,
            authorizationExpiresAt: now.addingTimeInterval(600)
        )
        run.revision = 3
        let invocationID = UUID()
        var call = AgentWorkflowInvocation(
            id: invocationID,
            nodeID: approvalNode.id,
            round: 1,
            delivery: .init(
                runID: run.id,
                round: 1,
                invocationID: invocationID,
                toAgentID: nil,
                sources: [],
                input: .init(text: "Proposal")
            ),
            createdAt: now
        )
        call.status = .pending
        call.approval = AgentWorkflowApproval(
            actionID: actionNode.id,
            target: instance,
            expiresAt: now.addingTimeInterval(300)
        )
        run.invocations = [call]
        return (hostID, now, invocationID, instance, run)
    }
}
