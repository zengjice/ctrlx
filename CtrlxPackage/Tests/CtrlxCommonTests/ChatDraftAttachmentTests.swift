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
    func acceptedChatSendOnlyClearsTheSubmittedDraft() throws {
        let preferences = PreferencesService.inMemory()
        let drafts = ChatDrafts(preferences: preferences)
        let source = instance()
        drafts.setText("Repeat", host: "host", conversation: "process")
        let attempt = try drafts.beginSend(host: "host", conversation: "process", hostID: source.hostID, instance: source, clearComposer: true)
        #expect(drafts.draft(host: "host", conversation: "process").text.isEmpty)
        drafts.setText("Repeat", host: "host", conversation: "process")
        try drafts.migrate(host: "host", from: "process", to: "native")

        let reopened = ChatDrafts(preferences: preferences)
        reopened.acknowledge(attempt.id, failed: false, host: "host", conversation: "native")
        let next = reopened.draft(host: "host", conversation: "native")
        #expect(next.text == "Repeat" && next.attempt == nil)
    }

    @Test
    func lateReceiptKeepsNewInputSeparate() throws {
        let drafts = ChatDrafts(preferences: .inMemory())
        let source = instance()
        drafts.setText("First", host: "host", conversation: "native")
        let attempt = try drafts.beginSend(host: "host", conversation: "native", hostID: source.hostID, instance: source, clearComposer: true)
        drafts.setText("Next", host: "host", conversation: "native")
        drafts.restoreUnconfirmedInput(attempt.id, host: "host", conversation: "native")
        drafts.acknowledge(attempt.id, failed: false, host: "host", conversation: "native")
        let next = drafts.draft(host: "host", conversation: "native")
        #expect(next.text == "Next" && next.attempt == nil)
    }

    @Test(arguments: ["rejected", "unconfirmed", "discarded"])
    func submittedAttachmentsSurviveRestartAndFailure(result: String) throws {
        let preferences = PreferencesService.inMemory()
        let drafts = ChatDrafts(preferences: preferences)
        let photo = ChatDraftAttachment(name: "photo.jpg", path: "/uploads/photo.jpg")
        drafts.setText("See photo", host: "host", conversation: "native")
        drafts.setAttachments([photo], host: "host", conversation: "native")
        let source = instance()
        let attempt = try drafts.beginSend(host: "host", conversation: "native", hostID: source.hostID, instance: source, clearComposer: true)
        drafts.setText("Next draft", host: "host", conversation: "native")
        let reopened = ChatDrafts(preferences: preferences)
        let current = reopened.draft(host: "host", conversation: "native")
        #expect(current.text == "Next draft" && current.attachments.isEmpty && current.attempt == attempt)
        switch result {
        case "rejected":
            reopened.acknowledge(attempt.id, failed: true, host: "host", conversation: "native")
        case "unconfirmed":
            reopened.restoreUnconfirmedInput(attempt.id, host: "host", conversation: "native")
            #expect(reopened.draft(host: "host", conversation: "native").attempt == attempt)
            reopened.acknowledge(attempt.id, failed: true, host: "host", conversation: "native")
        default:
            reopened.discardAttempt(host: "host", conversation: "native")
        }
        let restored = reopened.draft(host: "host", conversation: "native")
        #expect(restored.text == "See photo\n\nNext draft" && restored.attachments == [photo] && restored.attempt == nil)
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
