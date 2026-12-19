import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct ChatDraftUnificationRegressionTests {
    private func instance() -> AgentWorkflowInstance {
        .init(
            hostID: UUID(), pluginID: "codex", processID: 1, processRuntimeID: "fixture",
            workspacePane: .init(serverID: "test", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "native", displayName: "Agent", workingDirectory: "/test",
            capabilities: nil, readiness: .ready
        )
    }

    @Test
    func lateReceiptAfterRestoreClearAndRetypeIdenticalTextKeepsNewDraft() throws {
        let preferences = PreferencesService.inMemory()
        let drafts = ChatDrafts(preferences: preferences, namespace: "unification.")
        let source = instance()
        drafts.setText("Same text", host: "host", conversation: "native")
        let attempt = try drafts.beginSend(host: "host", conversation: "native", hostID: source.hostID, instance: source, clearComposer: true)
        drafts.restoreUnconfirmedInput(attempt.id, host: "host", conversation: "native")
        drafts.setText("", host: "host", conversation: "native")
        drafts.setText("Same text", host: "host", conversation: "native")
        drafts.acknowledge(attempt.id, failed: false, host: "host", conversation: "native")
        #expect(drafts.draft(host: "host", conversation: "native").text == "Same text")
        #expect(drafts.draft(host: "host", conversation: "native").attempt == nil)
    }

    @Test
    func restoreWithoutEditClearsOnLateSuccessAndLegacyUnattributedDraftStays() throws {
        let preferences = PreferencesService.inMemory()
        let drafts = ChatDrafts(preferences: preferences, namespace: "unification.")
        let source = instance()
        drafts.setText("Keep or clear", host: "host", conversation: "old")
        let attempt = try drafts.beginSend(host: "host", conversation: "old", hostID: source.hostID, instance: source, clearComposer: true)
        drafts.restoreUnconfirmedInput(attempt.id, host: "host", conversation: "old")
        try drafts.migrate(host: "host", from: "old", to: "new")
        let reopened = ChatDrafts(preferences: preferences, namespace: "unification.")
        reopened.acknowledge(attempt.id, failed: false, host: "host", conversation: "new")
        #expect(reopened.draft(host: "host", conversation: "new").text.isEmpty)

        // Legacy persisted JSON lacking editorAttempt must never be wiped by string equality.
        let legacyID = UUID()
        let legacyPayload = try """
        {"text":"Legacy text","attachments":[],"attempt":{"id":"\(legacyID.uuidString)","text":"Legacy text","hostID":"\(source.hostID.uuidString)","instance":\(String(decoding: JSONEncoder().encode(source), as: UTF8.self))}}
        """
        let key = "unification." + Data("host\0legacy".utf8).base64EncodedString()
        preferences.setData(value: Data(legacyPayload.utf8), forKey: key)
        let fresh = ChatDrafts(preferences: preferences, namespace: "unification.")
        fresh.acknowledge(legacyID, failed: false, host: "host", conversation: "legacy")
        #expect(fresh.draft(host: "host", conversation: "legacy").text == "Legacy text")
    }

    @Test
    func legacyMigrationIsIdempotentAndInitialDraftAppliesOnce() {
        let preferences = PreferencesService.inMemory()
        let drafts = ChatDrafts(preferences: preferences, namespace: "unification.")
        #expect(drafts.migrateLegacyText("Saved once", marker: "orbie-v1", host: "local", conversation: "orbie"))
        #expect(drafts.migrateLegacyText("Saved once", marker: "orbie-v1", host: "local", conversation: "orbie"))
        #expect(drafts.migrateLegacyText("Different text", marker: "orbie-v1", host: "local", conversation: "orbie"))
        #expect(drafts.draft(host: "local", conversation: "orbie").text == "Saved once")

        let creation = UUID()
        drafts.applyInitialDraftIfNeeded("Initial brief", creationID: creation, host: "local", conversation: "creation/\(creation)")
        #expect(drafts.draft(host: "local", conversation: "creation/\(creation)").text == "Initial brief")
        drafts.setText("", host: "local", conversation: "creation/\(creation)")
        drafts.applyInitialDraftIfNeeded("Initial brief", creationID: creation, host: "local", conversation: "creation/\(creation)")
        #expect(drafts.draft(host: "local", conversation: "creation/\(creation)").text.isEmpty)
    }

    @Test
    func immediateRetypeAndRestoredChangedTextRemainSeparate() throws {
        let drafts = ChatDrafts(preferences: .inMemory(), namespace: "unification.")
        let source = instance()
        drafts.setText("Repeat", host: "host", conversation: "a")
        let immediate = try drafts.beginSend(host: "host", conversation: "a", hostID: source.hostID, instance: source, clearComposer: true)
        drafts.setText("Repeat", host: "host", conversation: "a")
        drafts.acknowledge(immediate.id, failed: false, host: "host", conversation: "a")
        #expect(drafts.draft(host: "host", conversation: "a").text == "Repeat")

        drafts.setText("Original", host: "host", conversation: "b")
        let restored = try drafts.beginSend(host: "host", conversation: "b", hostID: source.hostID, instance: source, clearComposer: true)
        drafts.restoreUnconfirmedInput(restored.id, host: "host", conversation: "b")
        drafts.setText("Edited", host: "host", conversation: "b")
        drafts.acknowledge(restored.id, failed: false, host: "host", conversation: "b")
        #expect(drafts.draft(host: "host", conversation: "b").text == "Edited")
    }
}
