import CodexPluginCore
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

struct CodexNativeChatRuntimeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CTRLX_NATIVE_CHAT_FIXTURE"] != nil))
    func verifiesThePrivateNativeWriterAndRecoveryInvocation() async throws {
        struct Fixture: Decodable {
            let processID: Int32
            let runtimeID: String
            let conversationID: String
            let transcriptPath: String
        }
        let file = try #require(ProcessInfo.processInfo.environment["CTRLX_NATIVE_CHAT_FIXTURE"])
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        let binding = try #require(CodexNativeChatBinding.read(processID: fixture.processID, runtimeID: fixture.runtimeID))
        #expect(binding.serverPID != fixture.processID && binding.conversationID == fixture.conversationID)
        let peer = try #require(PluginIngressPeerClient.liveValue.captureProcess(binding.serverPID))
        #expect(peer.contains(processID: fixture.processID, runtimeID: fixture.runtimeID))
        let system = SimulatorSystemClient.liveValue
        #expect(try system.nativeTUIParent(system.inspect(binding.serverPID))?.pid == fixture.processID)
        let reader = CodexProcessSessionReader()
        let pid = String(fixture.processID)
        #expect(await reader.sessionID(processID: pid, runtimeID: fixture.runtimeID) == fixture.conversationID)
        #expect(await reader.transcriptPath(processID: pid, runtimeID: fixture.runtimeID, conversationID: fixture.conversationID) == fixture.transcriptPath)
        #expect(await reader.ownsSession(processID: pid, runtimeID: "reused", conversationID: fixture.conversationID) == false)
        #expect(await reader.ownsSession(processID: pid, runtimeID: fixture.runtimeID, conversationID: UUID().uuidString) == false)
        let invocation = try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
            $0.continuousClock = ContinuousClock()
        } operation: {
            try await WorkspaceAgentProcessClient.liveValue.invocation(pid, fixture.runtimeID)
        }
        #expect(!invocation.arguments.contains("--remote"))
        #expect(!invocation.arguments.contains(where: { $0.contains(binding.socketPath) }))
        #expect(invocation.arguments.contains("--dangerously-bypass-hook-trust"))
        let header = try Data(contentsOf: URL(fileURLWithPath: fixture.transcriptPath)).split(separator: 10).first.map(Data.init)
        #expect(try CodexProcessSessionReader.sessionID(header: #require(header), path: fixture.transcriptPath) == nil)
        #expect(try CodexProcessSessionReader.sessionID(header: #require(header), path: fixture.transcriptPath, allowsNativeChat: true) == fixture.conversationID)

        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("Swift native Chat fixture".utf8).write(to: input)
        defer { try? FileManager.default.removeItem(at: input) }
        let instance = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "codex", processID: fixture.processID, processRuntimeID: fixture.runtimeID,
            workspacePane: .init(serverID: "isolated", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%fixture", conversationID: fixture.conversationID,
            displayName: "Isolated native fixture", workingDirectory: "/unused", capabilities: nil, readiness: .ready
        )
        let receipt = try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
            $0.continuousClock = ContinuousClock()
        } operation: {
            try await CodexNativeChatClient.liveValue.submit(instance, UUID(), input) { launch in try launch() }
        }
        #expect(receipt.state == .accepted && receipt.turnID?.isEmpty == false)
    }
}
