import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct ChatDraftAttachmentTests {
    private func instance() -> AgentWorkflowInstance {
        .init(hostID: UUID(), pluginID: "codex", processID: 1, processRuntimeID: "fixture", workspacePane: .init(serverID: "test", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "native", displayName: "Agent", workingDirectory: "/test", capabilities: nil, readiness: .ready)
    }

    @Test
    func legacyDraftDecodesAndAttachmentOnlySendKeepsPathsOutOfEditor() throws {
        let legacy = try JSONDecoder().decode(OrbieChatDraft.self, from: Data(#"{"text":"original"}"#.utf8))
        #expect(legacy.text == "original" && legacy.attachments.isEmpty)
        let preferences = PreferencesService.inMemory()
        let drafts = ChatDrafts(preferences: preferences, namespace: "fixture.")
        let attachment = ChatDraftAttachment(name: "Photo.jpg", path: "/host/private/Photo.jpg")
        drafts.setAttachments([attachment], host: "host", conversation: "process")
        let reopened = ChatDrafts(preferences: preferences, namespace: "fixture.")
        #expect(reopened.draft(host: "host", conversation: "process").text.isEmpty)
        #expect(reopened.draft(host: "host", conversation: "process").attachments == [attachment])
        let source = instance()
        let attempt = try reopened.beginSend(host: "host", conversation: "process", hostID: source.hostID, instance: source)
        #expect(attempt.text == "</host/private/Photo.jpg>")
        reopened.acknowledge(attempt.id, failed: false, host: "host", conversation: "process")
        #expect(reopened.draft(host: "host", conversation: "process").attachments.isEmpty)
    }

    @Test
    func failureOrEditsAfterSendingKeepAttachmentsAndMigrateThemOnce() throws {
        let drafts = ChatDrafts(preferences: .inMemory())
        let first = ChatDraftAttachment(name: "one.jpg", path: "/host/one.jpg")
        let second = ChatDraftAttachment(name: "two.png", path: "/host/two.png")
        drafts.setText("Please inspect", host: "host", conversation: "process")
        drafts.setAttachments([first], host: "host", conversation: "process")
        let source = instance()
        let attempt = try drafts.beginSend(host: "host", conversation: "process", hostID: source.hostID, instance: source)
        drafts.acknowledge(attempt.id, failed: true, host: "host", conversation: "process")
        #expect(drafts.draft(host: "host", conversation: "process").attachments == [first])
        let retry = try drafts.beginSend(host: "host", conversation: "process", hostID: source.hostID, instance: source)
        drafts.setAttachments([first, second], host: "host", conversation: "process")
        drafts.acknowledge(retry.id, failed: false, host: "host", conversation: "process")
        #expect(drafts.draft(host: "host", conversation: "process").attachments == [first, second])
        try drafts.migrate(host: "host", from: "process", to: "native")
        try drafts.migrate(host: "host", from: "process", to: "native")
        #expect(drafts.draft(host: "host", conversation: "native").attachments == [first, second])
        #expect(drafts.draft(host: "host", conversation: "process").messageText.isEmpty)
        #expect(drafts.draft(host: "other", conversation: "native").attachments.isEmpty)
    }
}
