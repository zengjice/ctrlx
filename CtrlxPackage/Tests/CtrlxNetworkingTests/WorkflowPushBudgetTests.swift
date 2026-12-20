import Crypto
import CtrlxEncryption
import Foundation
import Testing
@testable import CtrlxNetworking

struct WorkflowPushBudgetTests: Sendable {
    @Test(arguments: [491, NotificationActionContext.Limits.maxEncodedBytes], ["name", "中文", "escaping"])
    func approvalFitsWholeEnvelopeWithoutLosingActions(contextBytes: Int, nameKind: String) async throws {
        let name = switch nameKind {
        case "中文": String(repeating: "名", count: 85)
        case "escaping": String(repeating: "\"\\\n", count: 85)
        default: String(repeating: "n", count: 255)
        }
        let original = try approval(name: name, contextBytes: contextBytes)
        let unbounded = try encrypt(original)
        if contextBytes == NotificationActionContext.Limits.maxEncodedBytes {
            #expect(try envelopeSize(unbounded, pairID: original.pairId) > 4_096)
        }
        let prepared = try await original.encryptedForPush(encrypt: encrypt)

        #expect(try envelopeSize(prepared.encryptedContent, pairID: original.pairId) <= 4_096)
        let decoded = try decrypt(prepared.encryptedContent)
        #expect(decoded == prepared.content)
        #expect(decoded.workflow == original.workflow)
        #expect(decoded.action == original.action)
        #expect(decoded.agentID == original.agentID && decoded.paneId == original.paneId)
        #expect(decoded.eventType == original.eventType && decoded.timestamp == original.timestamp)
        #expect(decoded.subtitle == original.subtitle)
        #expect(!decoded.title.isEmpty && !decoded.body.isEmpty)
    }

    @Test
    func standaloneApprovalShortensContextBeforeTheOperation() async throws {
        let base = try approval(name: "Review", contextBytes: NotificationActionContext.Limits.maxEncodedBytes)
        let original = NotificationContent(
            title: "Needs approval · Developer", subtitle: String(repeating: "Long Host · Room · Codex ", count: 100), body: "Run command: git status",
            eventType: "agent.approval", pairId: base.pairId, paneId: base.paneId, agentID: base.agentID, action: base.action
        )
        let prepared = try await original.encryptedForPush(encrypt: encrypt)
        #expect(try envelopeSize(prepared.encryptedContent, pairID: original.pairId) <= 4_096)
        #expect(prepared.content.title == original.title && prepared.content.body == original.body)
        #expect(prepared.content.subtitle != original.subtitle)
        #expect(prepared.content.agentID == original.agentID && prepared.content.action == original.action)
    }

    @Test
    func longBotLaunchFailureRetainsTheSavedConversationWithoutAPane() async throws {
        let target = OrbiterNotificationTarget(hostID: UUID(), botID: UUID())
        let original = NotificationContent(
            title: "Release watcher", body: String(repeating: "启动失败", count: 800),
            eventType: "orbie.scheduled", pairId: UUID().uuidString, orbiter: target
        )
        let prepared = try await original.encryptedForPush(encrypt: encrypt)
        #expect(try envelopeSize(prepared.encryptedContent, pairID: original.pairId) <= 4_096)
        let decoded = try decrypt(prepared.encryptedContent)
        #expect(decoded.orbiter == target && decoded.agentID == nil && decoded.paneId == nil)
        #expect(!decoded.body.isEmpty && decoded.body != original.body)
    }

    @Test(arguments: [false, true])
    func ordinaryAndShortWorkflowCopyIsUnchanged(workflow: Bool) async throws {
        let original = NotificationContent(
            title: "Bugfix · Needs approval", subtitle: "Developer · Reviewer", body: "Round 1 · Review",
            eventType: "agent.approval", pairId: UUID().uuidString,
            workflow: workflow ? .init(hostID: UUID(), runID: UUID(), eventID: UUID()) : nil
        )
        let prepared = try await original.encryptedForPush(encrypt: encrypt)
        #expect(prepared.content == original)
        #expect(try decrypt(prepared.encryptedContent) == original)
    }

    @Test
    func oversizedMetadataFailsRatherThanDroppingRoutingEvidence() async throws {
        let original = NotificationContent(
            title: "Workflow completed", subtitle: "Developer", body: "Round 1",
            eventType: NotificationDelivery.workflowCompletionEventType, pairId: String(repeating: "x", count: 4_096),
            workflow: .init(hostID: UUID(), runID: UUID(), eventID: UUID())
        )
        await #expect(throws: AgentWorkflowError.self) {
            try await original.encryptedForPush(encrypt: encrypt)
        }
    }

    private func approval(name: String, contextBytes: Int) throws -> NotificationContent {
        let hostID = UUID(), paneID = UUID()
        let agentID = AgentID(hostID: hostID, paneID: paneID)
        let pane = PaneState(
            paneId: "%42", agentSession: .init(paneId: "%42", pluginID: "claude-code", processRuntimeID: "runtime"),
            claudeSessionID: UUID().uuidString,
            workspaceIdentity: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: paneID)
        )
        let binding = try #require(AgentNotificationBinding(agentID: agentID, pane: pane))
        func action(requestID: String) throws -> NotificationActionContext {
            try #require(NotificationActionContext.make(
                state: .awaitingPermission(.init(title: "Run Command", description: "ls", suggestions: []), requestID: requestID),
                sessionId: "%42", pluginId: "claude-code", agent: binding
            ))
        }
        let base = try JSONEncoder().encode(action(requestID: "")).count
        let context = try action(requestID: String(repeating: "r", count: contextBytes - base))
        #expect(try JSONEncoder().encode(context).count == contextBytes)
        let instance = try AgentWorkflowInstance(
            hostID: hostID, pluginID: "claude-code", processID: 100, processRuntimeID: "runtime",
            workspacePane: #require(pane.workspaceIdentity), paneID: "%42", conversationID: #require(pane.claudeSessionID),
            displayName: "Agent " + String(repeating: "s", count: 114), workingDirectory: "/work", capabilities: nil, readiness: .ready
        )
        let node = AgentWorkflowNode(name: name, agentInstanceID: instance.id)
        var run = AgentWorkflowRun(
            definition: .init(name: name, hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
            instances: [instance], createdAt: .now, authorizationExpiresAt: .now.addingTimeInterval(60)
        )
        try AgentWorkflowWire.validate(run.definition)
        run.issue = "\(name): approval required. " + String(repeating: "许", count: 200)
        var event = AgentWorkflowNotification(run: run, hostID: hostID, kind: .attention)
        event.nodeName = name
        event.approvalRequestID = context.requestId
        return NotificationContent(
            title: event.title, subtitle: event.subtitle, body: event.body, eventType: event.eventType,
            pairId: UUID().uuidString, paneId: "%42", agentID: agentID, workflow: event.target,
            timestamp: Date(timeIntervalSince1970: 1_750_000_000), action: context
        )
    }

    private static let key = SymmetricKey(data: Data(repeating: 1, count: 32))

    private func encrypt(_ content: NotificationContent) throws -> EncryptedPayload {
        let sealed = try ChaChaPoly.seal(JSONEncoder().encode(content), using: Self.key)
        return EncryptedPayload(ciphertext: sealed.combined, senderKeyId: "12345678-1234-1234-1234-123456789ABC")
    }

    private func decrypt(_ payload: EncryptedPayload) throws -> NotificationContent {
        let box = try ChaChaPoly.SealedBox(combined: payload.ciphertext)
        return try JSONDecoder().decode(NotificationContent.self, from: ChaChaPoly.open(box, using: Self.key))
    }

    private func envelopeSize(_ payload: EncryptedPayload, pairID: String) throws -> Int {
        let encrypted = try JSONEncoder().encode(payload).base64EncodedString()
        return try JSONSerialization.data(withJSONObject: [
            "aps": ["alert": ["title": "CtrlX", "body": "New activity"], "badge": Int.max, "mutable-content": 1],
            "encrypted": encrypted, "pairId": pairID,
        ]).count
    }
}
