import ConcurrencyExtras
import CryptoKit
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerFeature

struct AgentChatHistoryTests {
    private func instance() -> AgentWorkflowInstance {
        .init(hostID: UUID(), pluginID: "codex", processID: 123, processRuntimeID: "runtime", workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: UUID().uuidString, displayName: "dev", workingDirectory: "/repo", capabilities: .init(maximumInputBytes: 32_000), readiness: .ready)
    }

    @Test
    func nativeHistoryGroupsPublicMessagesAndKeepsStableIdentity() {
        let source = instance()
        let input = AgentHandoffItem(id: "user", sequence: 1, kind: .userMessage, role: .user, text: "Existing terminal message")
        let update = AgentHandoffItem(id: "reply", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Original answer")
        let command = AgentHandoffItem(id: "command", sequence: 3, kind: .commandExecution, role: .assistant, text: "Command: swift test\nExit code: 0")
        let first = AgentChatHistory.messages([input, update], instance: source)
        let next = AgentChatHistory.messages([input, update, command], instance: source)
        #expect(next.count == 1 && next.first?.id == first.first?.id)
        #expect(next.first?.text == input.text && next.first?.answer == update.text)
        #expect(next.first?.activity == [command.text])
        #expect(next.first?.activityIDs == ["command"])
    }

    @Test
    func longEscapedUnicodeTextLoadsExactlyAcrossUTF8Pages() throws {
        let source = instance()
        let original = String(repeating: "中文🧪\"\\\n", count: 7_000)
        let message = RichChatMessage(id: UUID(), text: "Task", answer: original, source: .init(source))
        let bounded = AgentChatHistory.bounded([message])
        let reference = try #require(bounded.references.first)
        #expect(bounded.messages.first?.answer?.utf8.count ?? 0 <= AgentChatWire.previewBytes)
        var received = "", offset = 0
        repeat {
            let page = try AgentChatHistory.text(reference, offset: offset, messages: [message])
            #expect(page.text.utf8.count <= AgentChatWire.textChunkBytes)
            received += page.text
            guard let next = page.nextOffset else { break }
            #expect(next == received.utf8.count && next > offset)
            offset = next
        } while
            true
        #expect(received == original)
        let changed = RichChatMessage(id: message.id, text: "Task", answer: original + "changed")
        #expect(throws: AgentWorkflowError.self) {
            try AgentChatHistory.text(reference, offset: 0, messages: [changed])
        }
    }

    @Test
    func largeToolHistoryHasBoundedPreviewAndNoDroppedOriginalText() throws {
        let activities = (0..<80).map { "Command \($0)\n" + String(repeating: "\"\\\n", count: 3_000) }
        let message = RichChatMessage(id: UUID(), text: "Task", answer: "Done", activity: activities, activityIDs: activities.indices.map(String.init))
        let bounded = AgentChatHistory.bounded([message])
        #expect(bounded.messages.first?.activity.count == 19)
        let rest = try #require(bounded.references.first { $0.activityID == "__remaining__" })
        let page = try AgentChatHistory.text(rest, offset: 0, messages: [message])
        #expect(activities.dropFirst(18).joined(separator: "\n\n").hasPrefix(page.text))
        var response = AgentChatResponse(hostID: UUID())
        var state = AgentChatSnapshot(hostID: response.hostID, instance: instance())
        state.messages = bounded.messages
        state.textReferences = bounded.references
        response.snapshot = state
        let bytes = try RelayPayloadLimits.encryptedFrameBytes(.commandResponse(.init(commandId: UUID(), success: true, agentChat: response)), senderKeyID: UUID().uuidString)
        #expect(bytes < RelayPayloadLimits.maxWebSocketFrameBytes)
    }

    @Test
    func nativeBusyStateAndCompletionBelongOnlyToTheirOwnTurn() {
        var source = instance()
        let items = [AgentHandoffItem(id: "user", sequence: 1, kind: .userMessage, role: .user, text: "Work", nativeTurnID: "turn"), AgentHandoffItem(id: "reply", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Answer", nativeTurnID: "turn")]
        source.readiness = .busy
        #expect(AgentChatHistory.messages(items, instance: source).last?.pending == true)
        source.readiness = .ready
        #expect(AgentChatHistory.messages(items, instance: source, completion: .init(nativeTurnID: "another", transcriptPath: "/test")).last?.completionTurn == nil)
        #expect(AgentChatHistory.messages(items, instance: source, completion: .init(nativeTurnID: "turn", transcriptPath: "/test")).last?.completionTurn?.nativeTurnID == "turn")
        let compacted = AgentHandoffItem(id: "summary", sequence: 3, kind: .summary, role: .assistant, text: "Native summary")
        #expect(AgentChatHistory.messages([compacted], instance: source).first?.answer?.contains("Native compacted context") == true)
    }

    @Test
    func historyCacheCoalescesReadsAndSeparatesHostAndProcessIncarnations() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agent-chat-cache-\(UUID())")
        try Data("history".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let source = instance(), history = AgentChatHistory(), calls = LockIsolated(0)
        let load: @Sendable () async throws -> AgentHandoffExport = {
            calls.withValue { $0 += 1 }
            try await Task.sleep(for: .milliseconds(30))
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            return .init(pluginID: source.pluginID, conversationID: source.conversationID, items: [], evidence: .init(path: file.path, byteCount: (attributes[.size] as? NSNumber)?.uint64Value ?? 0, modifiedAt: attributes[.modificationDate] as? Date, contentSHA256: "fixture", cursor: nil))
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask { _ = try await history.items(for: source, load: load) }
            }
            try await group.waitForAll()
        }
        #expect(calls.value == 1)
        _ = try await history.items(for: source, load: load)
        #expect(calls.value == 1)
        let restarted = AgentWorkflowInstance(hostID: source.hostID, pluginID: source.pluginID, processID: source.processID, processRuntimeID: "restarted", workspacePane: source.workspacePane, paneID: source.paneID, conversationID: source.conversationID, displayName: source.displayName, workingDirectory: source.workingDirectory, capabilities: source.capabilities, readiness: source.readiness)
        _ = try await history.items(for: restarted, load: load)
        #expect(calls.value == 2)
        try Data("appended original native history".utf8).write(to: file)
        try await Task.sleep(for: .milliseconds(1_050))
        _ = try await history.items(for: source, load: load)
        #expect(calls.value == 3)
        var other = source
        other.conversationID = "another conversation"
        await #expect(throws: AgentWorkflowError.self) { try await history.items(for: other, load: load) }
    }
}
