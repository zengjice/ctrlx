import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
struct WorkflowContinueFixture {
    let hostID = UUID()
    let instance: AgentWorkflowInstance
    var run: AgentWorkflowRun

    init(expired: Bool = false) {
        self.instance = .init(
            hostID: hostID, pluginID: "antigravity", processID: 42, processRuntimeID: "42:start",
            workspacePane: .init(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%42", conversationID: "original", displayName: "Developer", workingDirectory: "/work",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instance.id)
        let definition = AgentWorkflowDefinition(name: "Saved reply", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
        self.run = .init(definition: definition, instances: [instance], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(expired ? -60 : 3_600))
        let id = UUID()
        var call = AgentWorkflowInvocation(id: id, nodeID: node.id, round: run.round, delivery: .init(
            runID: run.id, round: run.round, invocationID: id, toAgentID: instance.id, sources: [], input: .init(text: "Original task")
        ), createdAt: Date())
        call.status = .uncertain
        run.invocations = [call]
        run.status = .paused
    }

    var response: AgentWorkflowResponse {
        var response = AgentWorkflowResponse(hostID: hostID)
        response.run = .init(run, currentInstances: [instance])
        response.backgroundResultInvocationIDs = run.invocations.filter { $0.status == .uncertain }.map(\.id)
        return response
    }
}

@MainActor
struct AgentWorkflowContinueTests {
    @Test(arguments: ["active:uncertain", "active:running", "expired:uncertain", "expired:running"], [false, true])
    func reviewPrecedesResumeAndAuthorizationRenewal(mode: String, renewal: Bool) async throws {
        let parts = mode.split(separator: ":").map(String.init)
        let expired = parts[0] == "expired"
        let callStatus: AgentWorkflowInvocationStatus = parts[1] == "running" ? .running : .uncertain
        var fixture = WorkflowContinueFixture(expired: expired)
        fixture.run.invocations[0].status = callStatus
        var requests: [ManageAgentWorkflows.Operation] = []
        let endpoint = AgentWorkflowEndpoint(id: "pair", name: "Host", connected: { true }, supported: { true }) { command in
            #expect(command.expectedHostID == fixture.hostID)
            requests.append(command.operation)
            var response = fixture.response
            response.backgroundResultInvocationIDs = [fixture.run.invocations[0].id]
            return response
        }
        let result = try await endpoint.continueWorkflow(
            runID: fixture.run.id, hostID: fixture.hostID, roundLimit: 100,
            authorizationExpiresAt: renewal ? Date().addingTimeInterval(7_200) : nil
        )
        #expect(result.backgroundResultInvocation?.id == fixture.run.invocations[0].id)
        #expect(requests == [.run(fixture.run.id)])
    }

    @Test(arguments: ["resume", "expired", "renew", "running", "legacy", "failure", "race", "unadvertised", "wrong-call"])
    func ordinaryContinueAndLateBackgroundRecovery(mode: String) async throws {
        var fixture = WorkflowContinueFixture(expired: mode == "expired" || mode == "renew")
        if mode == "running" {
            fixture.run.status = .running
        }
        let revision = fixture.run.revision
        let renewal = mode == "renew" ? Date().addingTimeInterval(3_600) : nil
        var requests: [ManageAgentWorkflows.Operation] = []
        var blocked = false
        let endpoint = AgentWorkflowEndpoint(id: "pair", name: "Host", connected: { true }, supported: { true }) { command in
            requests.append(command.operation)
            var response = fixture.response
            response.backgroundResultInvocationIDs = blocked ? response.backgroundResultInvocationIDs : mode == "wrong-call" ? [UUID()] : nil
            if mode == "unadvertised" {
                response.backgroundResultInvocationIDs = []
            }
            switch command.operation {
            case .run: return response
            case .resume,
                 .renewAndResume:
                if mode == "failure" || mode == "race" {
                    blocked = mode == "race"
                    throw AgentWorkflowError("Resume rejected")
                }
                response.run = .init(fixture.run, currentInstances: [fixture.instance])
                return response
            default: throw AgentWorkflowError("Unexpected operation")
            }
        }
        if mode == "failure" {
            do {
                _ = try await endpoint.continueWorkflow(runID: fixture.run.id, hostID: fixture.hostID)
                Issue.record("An unrelated resume failure must remain visible")
            } catch { #expect(error.localizedDescription == "Resume rejected") }
        } else {
            let result = try await endpoint.continueWorkflow(runID: fixture.run.id, hostID: fixture.hostID, roundLimit: 100, authorizationExpiresAt: renewal)
            #expect((result.backgroundResultInvocation != nil) == (mode == "race"))
        }
        let noMutation = mode == "expired" || mode == "running"
        #expect(requests.count == (noMutation ? 1 : mode == "race" || mode == "failure" ? 3 : 2))
        if !noMutation {
            if let renewal {
                #expect(requests[1] == .renewAndResume(fixture.run.id, expectedRevision: revision, roundLimit: 100, authorizationExpiresAt: renewal))
            } else if mode != "failure" {
                #expect(requests[1] == .resume(fixture.run.id, expectedRevision: revision, roundLimit: 100))
            }
        }
    }
}
