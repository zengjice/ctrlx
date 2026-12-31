import CryptoKit
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
struct OrbieChatClientTests {
    private func instance(hostID: UUID) -> AgentWorkflowInstance {
        .init(
            hostID: hostID,
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "42:start",
            workspacePane: .init(serverID: "isolated", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "original",
            displayName: "Orbie",
            workingDirectory: "/repo",
            capabilities: .init(maximumInputBytes: 32_000),
            readiness: .ready
        )
    }

    private struct LegacyMessage: Codable {
        let id: UUID
        let text: String
        let answer: String?
        let activity: [String]
        let pending: Bool
        let issue: String?
        let actions: [RichChatMessage.Action]
        let references: [RichChatMessage.Reference]
    }

    @Test
    func optionalMessageSourceAndActivityIDsPreserveOldPeerDecoding() throws {
        let original = instance(hostID: UUID())
        let message = RichChatMessage(id: UUID(), text: "Work", answer: nil, activity: ["Same text", "Same text"], pending: true, activityIDs: ["first", "second"], source: .init(original), recovery: .init(retryMessageID: UUID(), phase: .restarting))
        let data = try JSONEncoder().encode(message)
        #expect(try JSONDecoder().decode(RichChatMessage.self, from: data) == message)
        let oldPeer = try JSONDecoder().decode(LegacyMessage.self, from: data)
        let legacy = try JSONDecoder().decode(RichChatMessage.self, from: JSONEncoder().encode(oldPeer))
        #expect(legacy.activity == message.activity && legacy.source == nil && legacy.activityIDs == nil && legacy.recovery == nil)
        var current = original
        current.readiness = .awaitingHuman
        #expect(RichChatPendingStatus(instance: current).notice(for: message) != nil)
        #expect(RichChatPendingStatus(instance: current).notice(for: legacy) == "Waiting for an Agent update.")
        #expect(RichChatPendingStatus.offline.notice(for: legacy) != nil)
        current.conversationID = "replacement in the same pane"
        #expect(RichChatPendingStatus(instance: current).notice(for: message) == nil)
        var moved = original
        moved.workspacePane.windowID = UUID()
        #expect(RichChatMessage.Source(moved).matches(.init(original)))
        let resumed = AgentWorkflowInstance(hostID: original.hostID, pluginID: original.pluginID, processID: 99, processRuntimeID: "99:new", workspacePane: original.workspacePane, paneID: original.paneID, conversationID: original.conversationID, displayName: original.displayName, workingDirectory: original.workingDirectory, capabilities: original.capabilities, readiness: .awaitingHuman)
        #expect(RichChatPendingStatus(instance: resumed).notice(for: message) != nil)
        var unbound = original
        unbound.conversationID = ""
        var otherUnbound = resumed
        otherUnbound.conversationID = ""
        #expect(!RichChatMessage.Source(unbound).matches(.init(otherUnbound)))
    }

    @Test
    func oldAndOfflineHostsNeverReceiveChatCommands() async throws {
        var connected = false, supported = false, requests = 0
        let hostID = UUID()
        let endpoint = OrbieChatEndpoint(id: "route", name: "Host", connected: { connected }, supported: { supported }) { _ in
            requests += 1
            return .init(hostID: hostID)
        }
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.request(.snapshot(conversationID: "orbie", endingAt: nil)) }
        connected = true
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.request(.snapshot(conversationID: "orbie", endingAt: nil)) }
        #expect(requests == 0)
        supported = true
        #expect(try await endpoint.request(.snapshot(conversationID: "orbie", endingAt: nil)).hostID == hostID)
        #expect(requests == 1)
    }

    @Test
    func endpointBindsMutationsAndRejectsChangedHostAndProtocol() async throws {
        let hostID = UUID(), creationID = UUID(), bound = instance(hostID: hostID)
        var response = OrbieChatResponse(hostID: hostID)
        var sent: ManageOrbieChat?
        let endpoint = OrbieChatEndpoint(id: "route", name: "Host", connected: { true }, supported: { true }) {
            sent = $0
            return response
        }
        _ = try await endpoint.request(.send(conversationID: "orbie", id: UUID(), text: "hello"), hostID: hostID, creationID: creationID, instance: bound)
        #expect(sent?.expectedHostID == hostID && sent?.expectedCreationID == creationID && sent?.expectedInstance == bound)
        response = .init(hostID: UUID())
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.request(.reset, hostID: hostID) }
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any])
        json["version"] = OrbieChatWire.version + 1
        response = try JSONDecoder().decode(OrbieChatResponse.self, from: JSONSerialization.data(withJSONObject: json))
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.request(.snapshot(conversationID: "orbie", endingAt: nil)) }
    }

    @Test
    func draftsAndUnconfirmedAttemptsSurviveReopenAndStayScoped() throws {
        let preferences = PreferencesService.inMemory()
        let store = OrbieChatDrafts(preferences: preferences)
        let hostID = UUID()
        var snapshot = OrbieChatSnapshot(hostID: hostID)
        snapshot.creationID = UUID()
        snapshot.instance = instance(hostID: hostID)
        store.setText("first", host: "host-a", conversation: "orbie")
        let attempt = try store.beginSend(host: "host-a", snapshot: snapshot)
        #expect(throws: AgentWorkflowError.self) { try store.beginSend(host: "host-a", snapshot: snapshot) }
        let reopened = OrbieChatDrafts(preferences: preferences)
        #expect(reopened.draft(host: "host-a", conversation: "orbie").attempt == attempt)
        #expect(reopened.draft(host: "host-b", conversation: "orbie").text.isEmpty)
        #expect(reopened.draft(host: "host-a", conversation: "orbiter").text.isEmpty)
        reopened.setText("next", host: "host-a", conversation: "orbie")
        reopened.acknowledge(UUID(), failed: false, host: "host-a", conversation: "orbie")
        #expect(reopened.draft(host: "host-a", conversation: "orbie").attempt != nil)
        reopened.acknowledge(attempt.id, failed: false, host: "host-a", conversation: "orbie")
        #expect(reopened.draft(host: "host-a", conversation: "orbie").text == "next")
        #expect(reopened.draft(host: "host-a", conversation: "orbie").attempt == nil)
        let next = try reopened.beginSend(host: "host-a", snapshot: snapshot)
        reopened.acknowledge(next.id, failed: false, host: "host-a", conversation: "orbie")
        #expect(reopened.draft(host: "host-a", conversation: "orbie").text.isEmpty)
    }

    @Test
    func failedOrDiscardedAttemptKeepsDraftAndOversizedInputIsRejected() throws {
        let store = OrbieChatDrafts(preferences: .inMemory())
        let hostID = UUID()
        var snapshot = OrbieChatSnapshot(hostID: hostID)
        snapshot.instance = instance(hostID: hostID)
        store.setText("retry me", host: "host", conversation: "orbie")
        let attempt = try store.beginSend(host: "host", snapshot: snapshot)
        store.acknowledge(attempt.id, failed: true, host: "host", conversation: "orbie")
        #expect(store.draft(host: "host", conversation: "orbie").text == "retry me")
        _ = try store.beginSend(host: "host", snapshot: snapshot)
        store.discardAttempt(host: "host", conversation: "orbie")
        #expect(store.draft(host: "host", conversation: "orbie").text == "retry me")
        store.setText(String(repeating: "中", count: 10_667), host: "host", conversation: "orbie")
        #expect(throws: AgentWorkflowError.self) { try store.beginSend(host: "host", snapshot: snapshot) }
    }

    @Test
    func capabilityIsOptionalAndSurvivesRoutingCopies() throws {
        let target = OrbieChatTarget(agentID: .init(hostID: UUID(), paneID: UUID()), conversationID: OrbieChatWire.mainConversation)
        let original = SessionStateMessage(pairId: "a", paneStates: [:], orbieChatVersion: OrbieChatWire.version, orbieChatTargets: [target])
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(SessionStateMessage.self, from: data)
        #expect(decoded.orbieChatVersion == OrbieChatWire.version)
        #expect(decoded.withPairId("b").orbieChatVersion == OrbieChatWire.version)
        #expect(decoded.withPairId("b").orbieChatTargets == [target])
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "orbieChatVersion")
        object.removeValue(forKey: "orbieChatTargets")
        let legacy = try JSONDecoder().decode(SessionStateMessage.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.orbieChatVersion == nil)
        #expect(legacy.orbieChatTargets == nil)
    }

    @Test
    func wireRoundTripsMixedContentAndStableSendIdentity() throws {
        let hostID = UUID(), id = UUID(), bound = instance(hostID: hostID)
        let command = ManageOrbieChat(.send(conversationID: "orbie", id: id, text: "hello"), expectedHostID: hostID, expectedInstance: bound)
        #expect(try JSONDecoder().decode(CommandType.self, from: JSONEncoder().encode(command.commandType)) == command.commandType)
        var snapshot = OrbieChatSnapshot(hostID: hostID)
        snapshot.messages = [.init(id: id, text: "hello", answer: "Text\n\n<repo:outputs/图.png>\n\n```html\n<button>Run</button>\n```", actions: [.init(id: "copy", title: "Copy")])]
        let response = CommandResponseMessage(commandId: UUID(), success: true, orbieChat: .init(hostID: hostID, snapshot: snapshot))
        let decoded = try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(response))
        #expect(decoded.orbieChat?.snapshot == snapshot)
        #expect(decoded.orbieChat?.snapshot?.messages[0].references[0].previewKind == .image)
    }

    @Test
    func restoredConversationMovesDraftAndOriginalSendBindingWithoutResending() throws {
        let prefs = PreferencesService.inMemory(), drafts = OrbieChatDrafts(preferences: .inMemory())
        let store = OrbieChatDrafts(preferences: prefs), hostID = UUID()
        var snapshot = OrbieChatSnapshot(hostID: hostID)
        snapshot.conversationID = "old"
        snapshot.instance = instance(hostID: hostID)
        store.setText("Send once", host: "A", conversation: "old")
        let attempt = try store.beginSend(host: "A", snapshot: snapshot)
        store.setText("Keep next draft", host: "A", conversation: "old")
        store.setText("Other Host", host: "B", conversation: "old")
        var restored = OrbieChatSnapshot(hostID: hostID)
        restored.conversationID = "new"
        restored.previousConversationIDs = ["old"]
        // Reopening can request the new ID directly, without an old-ID poll.
        #expect(try store.synchronize(host: "A", snapshot: restored, requested: "new") == "new")
        #expect(store.draft(host: "A", conversation: "old") == .init())
        let reopened = OrbieChatDrafts(preferences: prefs)
        #expect(reopened.draft(host: "A", conversation: "new").text == "Keep next draft")
        #expect(reopened.draft(host: "A", conversation: "new").attempt == attempt)
        #expect(reopened.draft(host: "B", conversation: "old").text == "Other Host")
        reopened.acknowledge(attempt.id, failed: false, host: "A", conversation: "new")
        #expect(reopened.draft(host: "A", conversation: "new").text == "Keep next draft")
        #expect(reopened.draft(host: "A", conversation: "new").attempt == nil)
        drafts.setText("Old text", host: "A", conversation: "old")
        drafts.setText("New text", host: "A", conversation: "new")
        try drafts.migrate(host: "A", from: "old", to: "new")
        #expect(drafts.draft(host: "A", conversation: "new").text == "New text\n\nOld text")
    }

    @Test
    func budgetMatchesRealEncryptedFramesAndTerminalFramesStillDecode() async throws {
        try await withDependencies {
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let key = StoredKeyPair.generateNew(), peer = StoredKeyPair.generateNew()
            let service = E2EEService(keyPair: key)
            try await service.establishSession(partnerPublicKey: peer.publicKeyData, partnerKeyId: peer.keyId, pairId: "isolated-budget-test")
            var page = OrbieChatSnapshot(hostID: UUID())
            page.messages = (0..<3).map { _ in .init(id: UUID(), text: "Question", answer: String(repeating: "x", count: 300 * 1_024), activity: ["Read"], activityIDs: ["entry"], source: .init(instance(hostID: page.hostID))) }
            let large = WebSocketMessage.commandResponse(.init(commandId: UUID(), success: true, orbieChat: .init(hostID: page.hostID, snapshot: page)))
            let terminal = WebSocketMessage.terminalStream(.init(paneId: "%1", updateType: .dataChunk(.init(data: Data("hello\r\n".utf8)))))
            let comparisonEncoder = JSONEncoder()
            comparisonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            comparisonEncoder.dateEncodingStrategy = .iso8601
            for message in [large, terminal] {
                let encrypted = try await message.encrypt(using: service)
                let frame = try RelayPayloadLimits.encodeFrame(encrypted)
                #expect(try frame.count == (RelayPayloadLimits.encryptedFrameBytes(message, senderKeyID: key.keyId)))
                let decoded = try await JSONDecoder().decode(WebSocketMessage.self, from: frame).decrypt(using: service)
                #expect(try comparisonEncoder.encode(decoded) == comparisonEncoder.encode(message))
            }
            #expect(try RelayPayloadLimits.encryptedFrameBytes(large, senderKeyID: key.keyId) > RelayPayloadLimits.maxWebSocketFrameBytes)
            #expect(try RelayPayloadLimits.encryptedFrameBytes(terminal, senderKeyID: key.keyId) < RelayPayloadLimits.maxWebSocketFrameBytes)
            let plain = try RelayPayloadLimits.encodeFrame(large)
            let slashCipher = WebSocketMessage.encrypted(.init(payload: .init(ciphertext: Data(repeating: 255, count: plain.count + 28), senderKeyId: key.keyId)))
            #expect(try RelayPayloadLimits.encodeFrame(slashCipher).count == RelayPayloadLimits.encryptedFrameBytes(large, senderKeyID: key.keyId))
        }
    }

    @Test
    func draftMigrationRejectsUnrelatedSnapshotsAndKeepsConflictingAttempts() throws {
        let store = OrbieChatDrafts(preferences: .inMemory()), hostID = UUID()
        var old = OrbieChatSnapshot(hostID: hostID)
        old.conversationID = "old"
        old.instance = instance(hostID: hostID)
        var current = old
        current.conversationID = "new"
        store.setText("Old", host: "A", conversation: "old")
        store.setText("New", host: "A", conversation: "new")
        let a = try store.beginSend(host: "A", snapshot: old)
        let b = try store.beginSend(host: "A", snapshot: current)
        #expect(throws: AgentWorkflowError.self) { try store.synchronize(host: "A", snapshot: current, requested: "unrelated") }
        current.previousConversationIDs = ["old"]
        #expect(throws: AgentWorkflowError.self) { try store.synchronize(host: "A", snapshot: current, requested: "new") }
        #expect(store.draft(host: "A", conversation: "old").attempt == a)
        #expect(store.draft(host: "A", conversation: "new").attempt == b)
        store.discardAttempt(host: "A", conversation: "old")
        current.redirectedFrom = "old"
        #expect(try store.synchronize(host: "A", snapshot: current, requested: "old") == "new")
        #expect(store.draft(host: "A", conversation: "new").text == "New\n\nOld")
        #expect(store.draft(host: "A", conversation: "new").attempt == b)
    }

    @Test
    func negotiationResetsAcrossGenerationHostChangeAndDowngrade() {
        let negotiation = OrbieChatNegotiation()
        let hostA = UUID(), hostB = UUID(), gen1 = UUID(), gen2 = UUID()
        var modern = OrbieChatSnapshot(hostID: hostA)
        modern.sharedChatVersion = AgentChatWire.version
        modern.capabilities = [.readOnlyHistory]
        negotiation.record(snapshot: modern, generation: gen1)
        #expect(negotiation.supports(.readOnlyHistory) && !negotiation.supports(.writeControls))

        negotiation.resetIfNeeded(generation: gen1)
        #expect(negotiation.supports(.readOnlyHistory))
        negotiation.resetIfNeeded(generation: gen2)
        #expect(!negotiation.isNegotiated && !negotiation.supports(.readOnlyHistory))

        negotiation.record(snapshot: modern, generation: gen2)
        let legacyB = OrbieChatSnapshot(hostID: hostB)
        negotiation.record(snapshot: legacyB, generation: gen2)
        #expect(!negotiation.isNegotiated)

        negotiation.record(snapshot: modern, generation: gen2)
        var downgraded = OrbieChatSnapshot(hostID: hostA)
        downgraded.sharedChatVersion = nil
        negotiation.record(snapshot: downgraded, generation: gen2)
        #expect(!negotiation.isNegotiated)
    }

    @Test
    func negotiationIsRecordedChecksGenerationIncludingLocalNil() {
        let negotiation = OrbieChatNegotiation()
        let hostID = UUID(), gen1 = UUID(), gen2 = UUID()
        let snapshot = OrbieChatSnapshot(hostID: hostID)
        #expect(!negotiation.isRecorded(for: nil))
        #expect(!negotiation.isRecorded(for: gen1))

        negotiation.record(snapshot: snapshot, generation: nil)
        #expect(negotiation.isRecorded(for: nil))
        #expect(!negotiation.isRecorded(for: gen1))

        negotiation.record(snapshot: snapshot, generation: gen1)
        #expect(negotiation.isRecorded(for: gen1))
        #expect(!negotiation.isRecorded(for: gen2))
        #expect(!negotiation.isRecorded(for: nil))
    }

    @Test
    func endpointTextReassemblesAndVerifiesChunks() async throws {
        let hostID = UUID()
        let full = "Hello 🌍 " + String(repeating: "a", count: AgentChatWire.textChunkBytes + 25)
        let data = Data(full.utf8)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let reference = AgentChatTextReference(messageID: UUID(), part: .answer, byteCount: data.count, sha256: digest)
        let endpoint = OrbieChatEndpoint.local { request in
            guard case let .chat("orbie", .text(ref, offset)) = request.operation, ref == reference else {
                throw AgentWorkflowError("unexpected")
            }
            let end = min(data.count, offset + AgentChatWire.textChunkBytes)
            let chunk = String(decoding: data[offset..<end], as: UTF8.self)
            var response = OrbieChatResponse(hostID: hostID)
            response.text = .init(reference: reference, offset: offset, text: chunk, nextOffset: end < data.count ? end : nil)
            return response
        }
        let loaded = try await endpoint.text(reference, conversationID: "orbie", hostID: hostID, historySource: .saved)
        #expect(loaded == full)
    }

    @Test
    func localDeviceDraftAttachmentsAndAttemptsBlockRunNowScopedByHostAndConversation() throws {
        let store = OrbieChatDrafts(preferences: .inMemory())
        let hostID = UUID()
        let botA = "bot/11111111-1111-1111-1111-111111111111"
        let botB = "bot/22222222-2222-2222-2222-222222222222"

        #expect(!OrbiterBotManager.localDraftBlocksRunNow(drafts: store, host: "host-a", conversationID: botA))

        // Unsent text blocks only the matching host + conversation.
        store.setText("Unsent text", host: "host-a", conversation: botA)
        #expect(OrbiterBotManager.localDraftBlocksRunNow(drafts: store, host: "host-a", conversationID: botA))
        #expect(!OrbiterBotManager.localDraftBlocksRunNow(drafts: store, host: "host-a", conversationID: botB))
        #expect(!OrbiterBotManager.localDraftBlocksRunNow(drafts: store, host: "host-b", conversationID: botA))
        store.setText("", host: "host-a", conversation: botA)
        #expect(!OrbiterBotManager.localDraftBlocksRunNow(drafts: store, host: "host-a", conversationID: botA))

        // Attachment-only draft blocks Run Now.
        store.setAttachments([.init(name: "spec.md", path: "/tmp/spec.md")], host: "host-a", conversation: botA)
        #expect(OrbiterBotManager.localDraftBlocksRunNow(drafts: store, host: "host-a", conversationID: botA))
        store.setAttachments([], host: "host-a", conversation: botA)
        #expect(!OrbiterBotManager.localDraftBlocksRunNow(drafts: store, host: "host-a", conversationID: botA))

        // Unconfirmed attempt (even with empty composer via clearComposer) blocks Run Now until discarded.
        store.setText("In flight", host: "host-a", conversation: botA)
        var snapshot = OrbieChatSnapshot(hostID: hostID)
        snapshot.conversationID = botA
        snapshot.instance = instance(hostID: hostID)
        _ = try store.beginSend(host: "host-a", snapshot: snapshot, clearComposer: true)
        #expect(store.draft(host: "host-a", conversation: botA).text.isEmpty)
        #expect(OrbiterBotManager.localDraftBlocksRunNow(drafts: store, host: "host-a", conversationID: botA))
        store.discardAttempt(host: "host-a", conversation: botA)
        store.setText("", host: "host-a", conversation: botA)
        #expect(!OrbiterBotManager.localDraftBlocksRunNow(drafts: store, host: "host-a", conversationID: botA))
    }

    @Test
    func chatIdentitySplitsLeadingIconWithoutDuplication() {
        let explicit = OrbieChatIdentity.splitTitle("📖 Vocabulary", explicitIcon: "📖")
        #expect(explicit.icon == "📖" && explicit.displayTitle == "Vocabulary")

        let inferred = OrbieChatIdentity.splitTitle("📖 Vocabulary", explicitIcon: nil)
        #expect(inferred.icon == "📖" && inferred.displayTitle == "Vocabulary")

        let separate = OrbieChatIdentity.splitTitle("Release Watcher", explicitIcon: "🛰")
        #expect(separate.icon == "🛰" && separate.displayTitle == "Release Watcher")

        let plain = OrbieChatIdentity.splitTitle("Plain Title", explicitIcon: nil)
        #expect(plain.icon == nil && plain.displayTitle == "Plain Title")
    }

    @Test
    func orbiterDirectoryEncodesAvailableEnginesBackwardCompatibly() throws {
        let engines = [
            OrbiterEngineOption(id: "codex", name: "Codex", providers: [.init(id: "openai", name: "OpenAI")], defaultProviderID: "openai"),
        ]
        let directory = OrbiterDirectory(
            bots: [],
            history: [],
            vocabularyID: nil,
            timeZoneID: "Asia/Shanghai",
            engine: "codex",
            providerID: "openai",
            nextOffset: nil,
            availableEngines: engines
        )
        let data = try JSONEncoder().encode(directory)
        let decoded = try JSONDecoder().decode(OrbiterDirectory.self, from: data)
        #expect(decoded.availableEngines == engines)

        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "availableEngines")
        let legacy = try JSONDecoder().decode(OrbiterDirectory.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(legacy.availableEngines == nil)
    }
}
