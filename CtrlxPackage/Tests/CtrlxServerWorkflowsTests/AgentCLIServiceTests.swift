@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentCLIServiceTests {
    private actor Calls {
        var forks: [ForkAgentSession] = []
        var receipt: AgentMessage?
        func fork(_ request: ForkAgentSession) -> String {
            forks.append(request)
            return "%20"
        }

        func setReceipt(_ message: AgentMessage) {
            receipt = message
        }

        func message(_ id: UUID) -> AgentMessage? {
            receipt?.id == id ? receipt : nil
        }
    }

    private struct Fixture: Sendable {
        let source: AgentForkSource
        let instance: AgentWorkflowInstance
        let peer: PluginIngressPeer
        let calls = Calls()

        init() throws {
            let identity = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let conversation = UUID().uuidString
            self.source = try #require(AgentForkSource(pane: .init(paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo", agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: conversation, workspaceIdentity: identity)))
            self.instance = .init(hostID: UUID(), pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0", workspacePane: identity, paneID: "%1", conversationID: conversation, displayName: "Developer", workingDirectory: "/repo", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
            self.peer = try #require(PluginIngressPeer.capture(peerPID: 11, userID: 501) { pid in
                switch pid {
                case 11: .init(processID: 11, parentProcessID: 10, userID: 501, startSeconds: 101, startMicroseconds: 0)
                case 10: .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
                default: nil
                }
            })
        }

        func service(instances: [AgentWorkflowInstance]? = nil, source: AgentForkSource? = nil) -> AgentCLIService {
            let current = source ?? self.source
            return .init(instances: { instances ?? [instance] }, source: { _ in current }, prepare: { source in .init(source: source, worktree: nil) }, fork: { try $0.validateName()
                return await calls.fork($0)
            }, message: { await calls.message($0) })
        }

        func request(_ method: String, _ p: [String: JSONValue] = [:]) -> JSONRPCRequest {
            .init(id: "test", method: method, params: p)
        }

        var forkParams: [String: JSONValue] {
            ["request_id": .string(UUID().uuidString), "conversation_id": .string(source.sessionID), "name": .string("new-agent")]
        }
    }

    @Test
    func currentAndPreviewRequireTheAuthenticatedSource() async throws {
        let f = try Fixture(), service = f.service()
        #expect(await service.handle(f.request("agent.current"), peer: f.peer).ok)
        #expect(await service.handle(f.request("agent.fork.prepare"), peer: f.peer).ok)
        #expect(await service.handle(f.request("agent.current"), peer: nil).error?.code == "agent_denied")
        #expect(await service.handle(f.request("agent.current", ["pane_id": .string("%2")]), peer: f.peer).error?.code == "invalid_params")
        var replaced = f.instance
        replaced.conversationID = UUID().uuidString
        #expect(await f.service(instances: [replaced]).handle(f.request("agent.current"), peer: f.peer).error?.code == "agent_denied")
        #expect(await f.service(instances: [f.instance, f.instance]).handle(f.request("agent.current"), peer: f.peer).error?.code == "agent_denied")
    }

    @Test(arguments: ["native", "context", "handoff"])
    func forkModesReachTheExistingForkContract(_ mode: String) async throws {
        let f = try Fixture()
        var p = f.forkParams
        p["context"] = .bool(mode == "context")
        if mode == "handoff" {
            p["target_agent"] = .string("claude-code")
        }
        let response = await f.service().handle(f.request("agent.fork", p), peer: f.peer)
        #expect(response.ok, "\(response.error?.message ?? "")")
        let request = try #require(await f.calls.forks.first)
        #expect(request.isCrossAgentHandoff == (mode != "native"))
        #expect(request.inheritsSourceConfiguration == (mode == "native"))
        #expect(request.source == f.source && request.requestID == UUID(uuidString: p["request_id"]?.stringValue ?? ""))
    }

    @Test
    func staleSourceAndInvalidWorktreeNeverLaunch() async throws {
        let f = try Fixture(), service = f.service()
        for extra: [String: JSONValue] in [["conversation_id": .string(UUID().uuidString)], ["worktree": .string("new")], ["context": .bool(true), "target_agent": .string("claude-code")], ["allow_uncommitted": .bool(true)], ["pane_id": .string("%2")]] {
            #expect(await service.handle(f.request("agent.fork", f.forkParams.merging(extra) { _, value in value }), peer: f.peer).ok == false)
        }
        #expect(await f.calls.forks.isEmpty)
    }

    @Test
    func receiptsCannotReadAnotherConversation() async throws {
        let f = try Fixture(), id = UUID()
        var receipt = AgentMessage(id: id, instance: f.instance, text: "Task")
        let retryID = UUID()
        receipt.recovery = .init(retryMessageID: retryID, phase: .completed)
        await f.calls.setReceipt(receipt)
        let service = f.service(), request = f.request("agent.receipt", ["message_id": .string(id.uuidString)])
        let response = await service.handle(request, peer: f.peer)
        #expect(response.ok && response.result?["recovery_retry_id"] == .string(retryID.uuidString))
        receipt.instance.conversationID = UUID().uuidString
        await f.calls.setReceipt(receipt)
        #expect(await service.handle(request, peer: f.peer).error?.code == "agent_denied")
    }
}
