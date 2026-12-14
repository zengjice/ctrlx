import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentChatQuestionCompatibilityTests {
    @Test("Question content is additive on Chat snapshots; legacy peers retain the count")
    func additiveQuestions() throws {
        let form = AgentChatForm(requestID: "question", request: .askUserQuestion(.init(questions: [.init(id: "q0", question: "Which target?", header: "Target", options: [], multiSelect: false)])))
        let host = UUID()
        let instance = AgentWorkflowInstance(hostID: host, pluginID: "codex", processID: 42, processRuntimeID: "runtime", workspacePane: .init(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "session", displayName: "Test", workingDirectory: "/fixture", capabilities: nil, readiness: .busy)
        var snapshot = AgentChatSnapshot(hostID: host, instance: instance)
        snapshot.questionForms = [form]
        snapshot.pendingQuestionCount = 1
        let data = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(AgentChatSnapshot.self, from: data).questionForms == [form])
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "questionForms")
        let decoded = try JSONDecoder().decode(AgentChatSnapshot.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.questionForms == nil && decoded.pendingQuestionCount == 1)
    }
}
