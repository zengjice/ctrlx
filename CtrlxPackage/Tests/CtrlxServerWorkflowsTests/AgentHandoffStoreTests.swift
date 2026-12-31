@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentHandoffStoreTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-handoff-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSource(pluginID: String = "codex", sessionID: String = UUID().uuidString) throws -> AgentForkSource {
        try #require(AgentForkSource(pane: PaneState(
            paneId: "%1",
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: "/repo",
            agentSession: .init(paneId: "%1", pluginID: pluginID),
            claudeSessionID: sessionID
        )))
    }

    private func makeRecord(
        id: UUID = UUID(),
        requestID: UUID = UUID(),
        snapshotID: UUID = UUID(),
        source: AgentForkSource,
        targetPluginID: String = "claude-code",
        stage: AgentHandoffStage = .prepared,
        targetPaneID: String? = "%9",
        targetWorkspacePane: WorkspacePaneIdentity? = nil,
        targetConversationID: String? = nil,
        targetDeliveryTurnID: String? = nil,
        renderedPrompt: String = "Handoff prompt",
        createdAt: Date = Date()
    ) -> AgentHandoffRecord {
        AgentHandoffRecord(
            id: id,
            requestID: requestID,
            snapshotID: snapshotID,
            parentHandoffID: nil,
            source: source,
            targetPluginID: targetPluginID,
            targetProviderID: nil,
            requestedWorkingDirectory: nil,
            targetWorkingDirectory: "/repo",
            worktree: nil,
            windowName: "handoff",
            continuationPrompt: "Continue work",
            pinnedItemIDs: [],
            renderedPrompt: renderedPrompt,
            renderedSHA256: AgentHandoffBuilder.sha256Hex(AgentHandoffBuilder.normalizedPromptForDigest(renderedPrompt)),
            targetPaneID: targetPaneID,
            targetWorkspacePane: targetWorkspacePane,
            targetAgentID: nil,
            targetProcessID: 4_242,
            targetProcessRuntimeID: "rt-4242",
            targetConversationID: targetConversationID,
            targetDeliveryTurnID: targetDeliveryTurnID,
            messageID: UUID(),
            stage: stage,
            errorMessage: nil,
            createdAt: createdAt,
            updatedAt: createdAt
        )
    }

    private func makeSnapshot(
        id: UUID = UUID(),
        parentSnapshotID: UUID? = nil,
        items: [AgentHandoffItem],
        createdAt: Date = Date()
    ) -> AgentContextSnapshot {
        AgentContextSnapshot(
            id: id,
            createdAt: createdAt,
            sourcePluginID: "codex",
            sourceConversationID: UUID().uuidString,
            sourceWorkingDirectory: "/repo",
            parentSnapshotID: parentSnapshotID,
            evidence: AgentHandoffFileEvidence(path: "/tmp/transcript.jsonl", byteCount: 128, modifiedAt: createdAt, contentSHA256: "abc"),
            omittedAtSource: 0,
            items: items
        )
    }

    @Test("Store enforces 0o700 directories, 0o600 files, and requestID idempotency across reloads")
    func privatePermissionsAndPersistence() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource()
        let item = AgentHandoffItem(id: "m-1", sequence: 1, kind: .userMessage, role: .user, text: "Hello")
        let snapshot = makeSnapshot(items: [item])
        let record = makeRecord(snapshotID: snapshot.id, source: source, stage: .accepted)

        try await store.saveSnapshot(snapshot)
        try await store.insertRecord(record)

        // Duplicate requestID is rejected.
        let duplicate = makeRecord(requestID: record.requestID, snapshotID: snapshot.id, source: source)
        await #expect(throws: AgentForkError.self) {
            try await store.insertRecord(duplicate)
        }

        // Verify POSIX permissions on directories and files.
        let rootAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        #expect((rootAttrs[.posixPermissions] as? Int).map { $0 & 0o777 } == 0o700)
        let recordFile = dir.appendingPathComponent("records/\(record.id.uuidString).json")
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: recordFile.path)
        #expect((fileAttrs[.posixPermissions] as? Int).map { $0 & 0o777 } == 0o600)

        // Reload in a fresh store instance.
        let reloaded = AgentHandoffStore(directory: dir)
        #expect(try await reloaded.record(forRequestID: record.requestID) == record)
        #expect(try await reloaded.snapshot(id: snapshot.id) == snapshot)
    }

    @Test("Startup reconciliation transitions submitting -> uncertain and launching -> awaitingDelivery without auto-resend")
    func startupReconciliation() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = try makeSource()
        let store = AgentHandoffStore(directory: dir)
        let submitting = makeRecord(source: source, stage: .submitting, targetPaneID: "%10")
        let launching = makeRecord(source: source, stage: .launchingTarget, targetPaneID: "%11")
        let prepared = makeRecord(source: source, stage: .prepared, targetPaneID: nil)
        let accepted = makeRecord(source: source, stage: .accepted, targetPaneID: "%12")

        for rec in [submitting, launching, prepared, accepted] {
            try await store.insertRecord(rec)
        }

        let restarted = AgentHandoffStore(directory: dir)
        let changed = try await restarted.reconcileOnStartup()
        #expect(changed.count == 3)
        #expect(try await restarted.record(id: submitting.id)?.stage == .uncertain)
        #expect(try await restarted.record(id: submitting.id)?.paneStatus?.canRetry == false)
        #expect(try await restarted.record(id: launching.id)?.stage == .awaitingDelivery)
        #expect(try await restarted.record(id: launching.id)?.paneStatus?.canRetry == true)
        #expect(try await restarted.record(id: prepared.id)?.stage == .failed)
        #expect(try await restarted.record(id: accepted.id)?.stage == .accepted)
    }

    @Test("TTL pruning deletes unreferenced expired snapshots while protecting active records and ancestor chains")
    func ttlPruningProtectsActiveAndParentChains() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let expiredDate = now.addingTimeInterval(-10 * 24 * 60 * 60)
        let recentDate = now.addingTimeInterval(-60)

        let store = AgentHandoffStore(directory: dir, now: { now })
        let source = try makeSource()

        let orphanExpired = makeSnapshot(items: [], createdAt: expiredDate)
        let parentExpired = makeSnapshot(items: [], createdAt: expiredDate)
        let childRecent = makeSnapshot(parentSnapshotID: parentExpired.id, items: [], createdAt: recentDate)
        let activeExpired = makeSnapshot(items: [], createdAt: expiredDate)

        for snap in [orphanExpired, parentExpired, childRecent, activeExpired] {
            try await store.saveSnapshot(snap)
        }

        let oldAccepted = makeRecord(snapshotID: orphanExpired.id, source: source, stage: .accepted, createdAt: expiredDate)
        let recentAccepted = makeRecord(snapshotID: childRecent.id, source: source, stage: .accepted, createdAt: recentDate)
        let activeUncertain = makeRecord(snapshotID: activeExpired.id, source: source, stage: .uncertain, createdAt: expiredDate)
        for rec in [oldAccepted, recentAccepted, activeUncertain] {
            try await store.insertRecord(rec)
        }

        let deleted = try await store.pruneExpiredSnapshots(olderThan: 7 * 24 * 60 * 60)
        #expect(deleted == 1)
        #expect(try await store.snapshot(id: orphanExpired.id) == nil)
        #expect(try await store.snapshot(id: parentExpired.id) != nil)
        #expect(try await store.snapshot(id: childRecent.id) != nil)
        #expect(try await store.snapshot(id: activeExpired.id) != nil)
    }

    @Test("Cold-read paginates items, slices large single items, and never exceeds 64 KiB JSON response")
    func coldReadPaginationAndByteCap() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource()
        let hugeMultiByte = String(repeating: "日志输出🔥", count: 20_000) // ~200 KB UTF-8
        let items = [
            AgentHandoffItem(id: "item-1", sequence: 1, kind: .userMessage, role: .user, text: "First prompt"),
            AgentHandoffItem(id: "item-2", sequence: 2, kind: .commandExecution, role: .assistant, text: hugeMultiByte, exitCode: 1),
            AgentHandoffItem(id: "item-3", sequence: 3, kind: .assistantMessage, role: .assistant, text: "Final summary"),
        ]
        let snapshot = makeSnapshot(items: items)
        let record = makeRecord(snapshotID: snapshot.id, source: source, stage: .accepted)
        try await store.saveSnapshot(snapshot)
        try await store.insertRecord(record)

        // Page 1: limit 1
        let page1 = try await store.readContext(handoffID: record.id, itemID: nil, afterSequence: nil, offset: nil, limit: 1, maxChars: 4_000)
        #expect(page1["hasMore"]?.boolValue == true)
        #expect(page1["nextSequence"]?.intValue == 1)
        let page1Bytes = try JSONEncoder().encode(JSONRPCResponse(id: "1", result: page1)).count
        #expect(page1Bytes <= AgentHandoffStore.maxColdReadResponseBytes)

        // Page 2: afterSequence 1 with tight maxChars stops after item-2 -> hasMore == true, nextSequence == 2.
        let page2Tight = try await store.readContext(handoffID: record.id, itemID: nil, afterSequence: 1, offset: nil, limit: 5, maxChars: 2_000)
        #expect(page2Tight["hasMore"]?.boolValue == true)
        #expect(page2Tight["nextSequence"]?.intValue == 2)
        if case let .array(tightItems) = page2Tight["items"] {
            #expect(tightItems.first?.objectValue?["truncated"]?.boolValue == true)
        } else {
            Issue.record("Expected items array in page2Tight")
        }

        // Page 2 with max allowed maxChars still stays strictly within the 64 KiB serialized JSON cap.
        let page2Max = try await store.readContext(handoffID: record.id, itemID: nil, afterSequence: 1, offset: nil, limit: 5, maxChars: 32_768)
        let page2MaxBytes = try JSONEncoder().encode(JSONRPCResponse(id: "2", result: page2Max)).count
        #expect(page2MaxBytes <= AgentHandoffStore.maxColdReadResponseBytes)
        if case let .array(maxItems) = page2Max["items"] {
            #expect(maxItems.first?.objectValue?["truncated"]?.boolValue == true)
        } else {
            Issue.record("Expected items array in page2Max")
        }

        // Single-item read with huge multibyte payload + offset pagination
        let single1 = try await store.readContext(handoffID: record.id, itemID: "item-2", afterSequence: nil, offset: 0, limit: nil, maxChars: 32_768)
        let single1Bytes = try JSONEncoder().encode(JSONRPCResponse(id: "3", result: single1)).count
        #expect(single1Bytes <= AgentHandoffStore.maxColdReadResponseBytes)
        let itemObj1 = try #require(single1["item"]?.objectValue)
        #expect(itemObj1["hasMore"]?.boolValue == true)
        let nextOffset = try #require(itemObj1["nextOffset"]?.intValue)
        #expect(nextOffset > 0 && nextOffset < hugeMultiByte.count)

        let single2 = try await store.readContext(handoffID: record.id, itemID: "item-2", afterSequence: nil, offset: nextOffset, limit: nil, maxChars: 2_000)
        let itemObj2 = try #require(single2["item"]?.objectValue)
        #expect(itemObj2["offset"]?.intValue == nextOffset)
        #expect((itemObj2["text"]?.stringValue?.isEmpty) == false)

        // Missing item throws itemNotFound.
        await #expect(throws: AgentHandoffReadError.itemNotFound("missing")) {
            _ = try await store.readContext(handoffID: record.id, itemID: "missing", afterSequence: nil, offset: nil, limit: nil, maxChars: nil)
        }
    }

    @Test("Verified parent chain keeps native turn ID for Codex/Antigravity and omits mismatched turn ID for Claude")
    func verifiedParentChainTurnPolicy() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource(pluginID: "codex")
        let snap = makeSnapshot(items: [
            AgentHandoffItem(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: "Original request", sourcePluginID: "codex", sourceConversationID: source.sessionID),
        ])
        try await store.saveSnapshot(snap)

        let claudeSession = UUID().uuidString
        let claudeRecord = makeRecord(
            snapshotID: snap.id,
            source: source,
            targetPluginID: "claude-code",
            stage: .accepted,
            targetConversationID: claudeSession,
            targetDeliveryTurnID: "hook-turn-claude"
        )
        let codexSession = UUID().uuidString
        let codexRecord = makeRecord(
            snapshotID: snap.id,
            source: source,
            targetPluginID: "codex",
            stage: .accepted,
            targetConversationID: codexSession,
            targetDeliveryTurnID: "turn-codex-1"
        )
        try await store.insertRecord(claudeRecord)
        try await store.insertRecord(codexRecord)

        let claudeParent = try #require(await store.verifiedParent(forPluginID: "claude-code", conversationID: claudeSession))
        #expect(claudeParent.verified.expectedNativeTurnID == nil)
        #expect(claudeParent.verified.expectedPromptSHA256 == claudeRecord.renderedSHA256)

        let codexParent = try #require(await store.verifiedParent(forPluginID: "codex", conversationID: codexSession))
        #expect(codexParent.verified.expectedNativeTurnID == "turn-codex-1")
    }

    @Test("Decode error during initial load does not poison loaded state; retry succeeds once corrupt file is removed")
    func corruptRecordDoesNotPoisonStoreLoad() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let writer = AgentHandoffStore(directory: dir)
        let source = try makeSource()
        let valid = makeRecord(source: source, stage: .accepted)
        try await writer.insertRecord(valid)

        let corruptURL = dir.appendingPathComponent("records/\(UUID().uuidString).json")
        try Data("{not valid json".utf8).write(to: corruptURL)

        let reader = AgentHandoffStore(directory: dir)
        await #expect(throws: (any Error).self) {
            _ = try await reader.records()
        }

        // Removing the corrupt file allows the exact same store instance to load cleanly.
        try FileManager.default.removeItem(at: corruptURL)
        let loaded = try await reader.records()
        #expect(loaded == [valid])
    }
}
