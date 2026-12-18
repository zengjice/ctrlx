import CryptoKit
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct AgentChatTextTests {
    @Test(arguments: ["complete", "offset", "cursor", "short", "digest", "epoch", "cancelled"])
    func readsVerifiedUTF8ChunksAndRejectsIncompleteOrStaleText(mode: String) async throws {
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "fixture", workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "thread", displayName: "dev", workingDirectory: "/fixture", capabilities: nil, readiness: .ready)
        let original = String(repeating: "中文🧪\"\\\n", count: 3_000) + "最后一行"
        let source = Data(original.utf8)
        let reference = AgentChatTextReference(messageID: UUID(), part: .answer, byteCount: source.count, sha256: SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined())
        var epoch = UUID(), offsets: [Int] = []
        let endpoint = AgentChatEndpoint(id: "host", title: "dev", target: .init(workspacePane: instance.workspacePane, pluginID: instance.pluginID, conversationID: instance.conversationID), connected: { true }, supported: { true }, generation: { epoch }) { request in
            guard case let .text(requested, offset) = request.operation else { throw AgentWorkflowError("Expected text read") }
            #expect(requested == reference && request.expectedInstance?.matchesBinding(instance) == true)
            offsets.append(offset)
            var chunk = Data(source.dropFirst(offset).prefix(AgentChatWire.textChunkBytes))
            while String(data: chunk, encoding: .utf8) == nil {
                chunk.removeLast()
            }
            let next = offset + chunk.count
            if mode == "epoch" {
                epoch = UUID()
            }
            if mode == "cancelled" {
                throw CancellationError()
            }
            var response = AgentChatResponse(hostID: instance.hostID)
            response.text = .init(reference: reference, offset: mode == "offset" ? offset + 1 : offset, text: mode == "digest" ? String(repeating: "x", count: chunk.count) : String(decoding: chunk, as: UTF8.self), nextOffset: mode == "short" ? nil : mode == "cursor" ? offset : next < source.count ? next : nil)
            return response
        }
        if mode == "complete" {
            #expect(try await endpoint.text(reference, instance: instance) == original)
            #expect(offsets.count > 3 && offsets.first == 0 && offsets.dropFirst().allSatisfy { $0 > 0 })
        } else {
            await #expect(throws: (any Error).self) { try await endpoint.text(reference, instance: instance) }
        }
    }
}
