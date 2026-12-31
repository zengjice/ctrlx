@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import os.lock
import Testing
@testable import CtrlxServerCore

@MainActor
@Suite(.serialized)
struct ArchivedAgentStoreTests {
    private func makeMemoryStorage(_ initial: Data? = nil) -> (client: ArchivedAgentStorageClient, box: OSAllocatedUnfairLock<Data?>) {
        let box = OSAllocatedUnfairLock<Data?>(initialState: initial)
        let client = ArchivedAgentStorageClient(
            load: { box.withLock { $0 } },
            save: { data in box.withLock { $0 = data } }
        )
        return (client, box)
    }

    private func makeRecord(
        roomID: UUID,
        roomName: String = "ctrlx",
        pluginID: String = "claude-code",
        sessionID: String = UUID().uuidString,
        title: String = "Investigate bug",
        projectPath: String = "/tmp/project",
        gitBranch: String? = "main",
        firstPrompt: String? = "Why is CI failing?",
        lastReply: String? = "Fixed race in test",
        note: String? = nil,
        isPinned: Bool = false,
        archivedAt: Date = Date(timeIntervalSince1970: 1_766_000_000)
    ) -> ArchivedAgentRecord {
        let summary = ArchivedAgentTabSummary(
            id: UUID(),
            roomID: roomID,
            roomName: roomName,
            pluginID: pluginID,
            sessionID: sessionID,
            title: title,
            projectPath: projectPath,
            gitBranch: gitBranch,
            firstPromptPreview: firstPrompt,
            lastReplyPreview: lastReply,
            note: note,
            isPinned: isPinned,
            archivedAt: archivedAt,
            lastActiveAt: archivedAt
        )
        let descriptor = AgentResumeDescriptor(
            pluginID: pluginID,
            sessionID: sessionID,
            projectPath: projectPath,
            configurationRoot: "/tmp/.claude",
            usesDefaultConfiguration: false,
            executable: "/usr/local/bin/claude",
            cliVersion: "2.1.0",
            arguments: ["--permission-mode", "plan"],
            automaticResumeUnavailableReason: nil
        )
        return ArchivedAgentRecord(summary: summary, descriptor: descriptor)
    }

    @Test("Two-phase close transaction hides staged entries, rolls back on failure, and publishes on commit")
    func twoPhaseCloseTransaction() throws {
        let storage = makeMemoryStorage()
        let roomID = UUID()
        let paneID = UUID()

        try withDependencies {
            $0[ArchivedAgentStorageClient.self] = storage.client
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            let record = makeRecord(roomID: roomID, title: "Auth bug")

            // Phase 1: staged but NOT visible yet.
            let tx1 = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [paneID],
                serverID: "srv-1",
                records: [record]
            )
            #expect(store.list(roomID: roomID).entries.isEmpty)
            #expect(store.search(query: "Auth").isEmpty)
            #expect(store.hasPendingRecoveryTransactions)

            // Rollback on close failure -> zero ghost archive.
            store.rollbackPendingArchive(transactionID: tx1)
            #expect(store.list(roomID: roomID).entries.isEmpty)
            #expect(!store.hasPendingRecoveryTransactions)

            // Re-stage & commit -> becomes visible and persists across reload.
            let tx2 = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [paneID],
                serverID: "srv-1",
                records: [record]
            )
            let beforeRevision = store.revision
            try store.commitPendingArchive(transactionID: tx2)
            #expect(store.revision != beforeRevision)
            #expect(store.list(roomID: roomID).entries.count == 1)
            #expect(!store.hasPendingRecoveryTransactions)

            let reloaded = ArchivedAgentStore()
            #expect(reloaded.list(roomID: roomID).entries.first?.title == "Auth bug")
        }
    }

    @Test("Phase 1 persistence failure blocks close cleanly; Phase 2 commit failure retains recovery record for restart")
    func persistenceFailureAndCrashRecovery() throws {
        struct DiskFullError: Error, LocalizedError {
            var errorDescription: String? {
                "No space left on device"
            }
        }

        let box = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let failFlag = OSAllocatedUnfairLock(initialState: true)
        let roomID = UUID()
        let paneID = UUID()

        try withDependencies {
            $0[ArchivedAgentStorageClient.self] = ArchivedAgentStorageClient(
                load: { box.withLock { $0 } },
                save: { data in
                    if failFlag.withLock({ $0 }) {
                        throw DiskFullError()
                    }
                    box.withLock { $0 = data }
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            let record = makeRecord(roomID: roomID, title: "Critical trace")

            // Phase 1 fails before tmux close -> throws StoreError.persistenceFailed, nothing committed.
            #expect(throws: ArchivedAgentStore.StoreError.self) {
                _ = try store.stagePendingArchive(
                    targetKind: "window",
                    targetPaneIDs: [paneID],
                    serverID: "srv-1",
                    records: [record]
                )
            }
            #expect(store.list(roomID: roomID).entries.isEmpty)
            #expect(!store.hasPendingRecoveryTransactions)

            // Now Phase 1 succeeds, tmux closes, and Phase 2 disk write fails.
            failFlag.withLock { $0 = false }
            let txID = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [paneID],
                serverID: "srv-1",
                records: [record]
            )
            failFlag.withLock { $0 = true }
            #expect(throws: ArchivedAgentStore.StoreError.self) {
                try store.commitPendingArchive(transactionID: txID)
            }
            #expect(store.hasPendingRecoveryTransactions)
            #expect(store.pendingTransactions.first?.commitPending == true)

            // Disk becomes writable again -> restart reconciles & commits because pane is dead (and commitPending == true).
            failFlag.withLock { $0 = false }
            let restarted = ArchivedAgentStore()
            let result = restarted.reconcilePendingTransactions(livePaneIDs: [], liveServerID: "srv-1")
            #expect(result.committed == 1)
            #expect(result.rolledBack == 0)
            #expect(restarted.list(roomID: roomID).entries.count == 1)
            #expect(!restarted.hasPendingRecoveryTransactions)
        }
    }

    @Test("Startup reconciliation rolls back staged transactions whose target pane is still alive on the same server")
    func startupReconciliationSkipsLivePanes() throws {
        let storage = makeMemoryStorage()
        let roomID = UUID()
        let alivePane = UUID()
        let deadPane = UUID()

        try withDependencies {
            $0[ArchivedAgentStorageClient.self] = storage.client
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            _ = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [alivePane],
                serverID: "srv-A",
                records: [makeRecord(roomID: roomID, title: "Still alive")]
            )
            _ = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [deadPane],
                serverID: "srv-A",
                records: [makeRecord(roomID: roomID, title: "Already closed")]
            )

            // Simulate crash before commit/rollback, then restart with alivePane still present.
            let restarted = ArchivedAgentStore()
            let summary = restarted.reconcilePendingTransactions(livePaneIDs: [alivePane], liveServerID: "srv-A")
            #expect(summary.committed == 1)
            #expect(summary.rolledBack == 1)
            let titles = restarted.list(roomID: roomID).entries.map(\.title)
            #expect(titles == ["Already closed"])
        }
    }

    @Test("Deduplication preserves pin and existing note; eviction trims oldest unpinned while keeping pinned forever")
    func dedupAndRetentionEviction() throws {
        let storage = makeMemoryStorage()
        let roomID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_766_000_000)

        try withDependencies {
            $0[ArchivedAgentStorageClient.self] = storage.client
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore(maxUnpinnedPerRoom: 3)

            // Archive a session, pin it, add a note.
            let pinnedSessionID = UUID().uuidString
            let txPin = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv",
                records: [makeRecord(roomID: roomID, sessionID: pinnedSessionID, title: "Original", note: "Keep me", archivedAt: baseDate)]
            )
            try store.commitPendingArchive(transactionID: txPin)
            let originalID = try #require(store.list(roomID: roomID).entries.first?.id)
            _ = try store.setPinned(roomID: roomID, id: originalID, pinned: true)

            // Re-archive same (roomID, pluginID, sessionID) without a new note -> preserves id, isPinned, and note!
            let txRe = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv",
                records: [makeRecord(roomID: roomID, sessionID: pinnedSessionID, title: "Updated title", note: nil, archivedAt: baseDate.addingTimeInterval(10))]
            )
            try store.commitPendingArchive(transactionID: txRe)
            let merged = try #require(store.record(roomID: roomID, id: originalID))
            #expect(merged.summary.title == "Updated title")
            #expect(merged.summary.isPinned == true)
            #expect(merged.summary.note == "Keep me")

            // Add 5 unpinned records into a store capped at 3 unpinned.
            for idx in 1...5 {
                let tx = try store.stagePendingArchive(
                    targetKind: "window",
                    targetPaneIDs: [UUID()],
                    serverID: "srv",
                    records: [makeRecord(
                        roomID: roomID,
                        title: "Unpinned \(idx)",
                        archivedAt: baseDate.addingTimeInterval(Double(idx * 60))
                    )]
                )
                try store.commitPendingArchive(transactionID: tx)
            }

            let listed = store.list(roomID: roomID, limit: 50).entries
            #expect(listed.count == 4) // 1 pinned + 3 newest unpinned
            #expect(listed.first?.id == originalID)
            #expect(listed.first?.isPinned == true)
            let unpinnedTitles = listed.dropFirst().map(\.title)
            #expect(unpinnedTitles == ["Unpinned 5", "Unpinned 4", "Unpinned 3"])
        }
    }

    @Test("Same-name rooms with different UUIDs stay completely isolated")
    func sameNameDifferentUUIDIsolation() throws {
        let storage = makeMemoryStorage()
        let roomA = UUID()
        let roomB = UUID()

        try withDependencies {
            $0[ArchivedAgentStorageClient.self] = storage.client
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            let txA = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv",
                records: [makeRecord(roomID: roomA, roomName: "demo", title: "Room A work")]
            )
            try store.commitPendingArchive(transactionID: txA)

            let txB = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv",
                records: [makeRecord(roomID: roomB, roomName: "demo", title: "Room B work")]
            )
            try store.commitPendingArchive(transactionID: txB)

            #expect(store.list(roomID: roomA).entries.map(\.title) == ["Room A work"])
            #expect(store.list(roomID: roomB).entries.map(\.title) == ["Room B work"])

            // Mutating roomA's record with roomB's ID fails cleanly.
            let idA = try #require(store.list(roomID: roomA).entries.first?.id)
            #expect(throws: ArchivedAgentStore.StoreError.recordNotFound) {
                try store.delete(roomID: roomB, id: idA)
            }

            // Renaming roomA never renames roomB.
            store.updateRoomName("demo 2", for: roomA)
            #expect(store.list(roomID: roomA).entries.first?.roomName == "demo 2")
            #expect(store.list(roomID: roomB).entries.first?.roomName == "demo")
        }
    }

    @Test("Large pinned archives paginate cleanly within the Relay payload budget")
    func paginationAndPayloadBudget() throws {
        let storage = makeMemoryStorage()
        let roomID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_766_000_000)

        try withDependencies {
            $0[ArchivedAgentStorageClient.self] = storage.client
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            var batch: [ArchivedAgentRecord] = []
            for idx in 0..<120 {
                batch.append(makeRecord(
                    roomID: roomID,
                    title: "Pinned item \(idx)",
                    firstPrompt: String(repeating: "p", count: 280),
                    lastReply: String(repeating: "r", count: 550),
                    note: String(repeating: "n", count: 450),
                    isPinned: true,
                    archivedAt: baseDate.addingTimeInterval(Double(idx))
                ))
            }
            let tx = try store.stagePendingArchive(targetKind: "session", targetPaneIDs: [UUID()], serverID: "srv", records: batch)
            try store.commitPendingArchive(transactionID: tx)

            var collected: [ArchivedAgentTabSummary] = []
            var offset = 0
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            while true {
                let page = store.list(roomID: roomID, offset: offset, limit: ArchivedAgentsWire.maxPageLimit)
                let encoded = try encoder.encode(ArchivedAgentsReply.page(page))
                #expect(encoded.count <= ArchivedAgentsWire.maximumMessageBytes)
                collected.append(contentsOf: page.entries)
                if !page.hasMore {
                    break
                }
                offset += page.entries.count
            }
            #expect(collected.count == 120)
            #expect(Set(collected.map(\.id)).count == 120)
        }
    }

    @Test("Corrupt or future-version archive files are never overwritten")
    func corruptAndFutureSchemaProtection() {
        let corruptStorage = makeMemoryStorage(Data("{ not valid json".utf8))
        withDependencies {
            $0[ArchivedAgentStorageClient.self] = corruptStorage.client
        } operation: {
            let store = ArchivedAgentStore()
            #expect(store.isArchiveUnreadable)
            #expect(throws: ArchivedAgentStore.StoreError.self) {
                _ = try store.stagePendingArchive(targetKind: "window", targetPaneIDs: [], serverID: nil, records: [makeRecord(roomID: UUID())])
            }
            #expect(corruptStorage.box.withLock { $0 } == Data("{ not valid json".utf8))
        }

        let futureBytes = Data(#"{"version":999,"records":[],"pendingTransactions":[]}"#.utf8)
        let futureStorage = makeMemoryStorage(futureBytes)
        withDependencies {
            $0[ArchivedAgentStorageClient.self] = futureStorage.client
        } operation: {
            let store = ArchivedAgentStore()
            #expect(store.isArchiveUnreadable)
            #expect(throws: ArchivedAgentStore.StoreError.self) {
                try store.delete(roomID: UUID(), id: UUID())
            }
            #expect(futureStorage.box.withLock { $0 } == futureBytes)
        }
    }

    @Test("Deferred commitPending recovery folds chronologically and never overwrites a newer archive of the same session")
    func deferredCommitPendingNeverOverwritesNewerArchive() throws {
        struct TransientWriteError: Error, LocalizedError {
            var errorDescription: String? {
                "Temporary I/O error"
            }
        }

        let box = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let shouldFailWrite = OSAllocatedUnfairLock(initialState: false)
        let roomID = UUID()
        let sessionID = UUID().uuidString
        let t1 = Date(timeIntervalSince1970: 1_766_000_000)
        let t2 = t1.addingTimeInterval(120)
        let t3 = t2.addingTimeInterval(120)

        try withDependencies {
            $0[ArchivedAgentStorageClient.self] = ArchivedAgentStorageClient(
                load: { box.withLock { $0 } },
                save: { data in
                    if shouldFailWrite.withLock({ $0 }) {
                        throw TransientWriteError()
                    }
                    box.withLock { $0 = data }
                }
            )
            $0.date.now = t1
        } operation: {
            let store = ArchivedAgentStore()

            // First close stages at T1, then Phase-2 commit fails leaving commitPending = true.
            var oldRecord = makeRecord(
                roomID: roomID,
                sessionID: sessionID,
                title: "Old title",
                firstPrompt: "Initial prompt",
                lastReply: "Old reply",
                note: "Old note",
                archivedAt: t1
            )
            oldRecord.descriptor = AgentResumeDescriptor(
                pluginID: "claude-code",
                sessionID: sessionID,
                projectPath: "/tmp/old-project",
                configurationRoot: "/tmp/.claude-old",
                usesDefaultConfiguration: false,
                executable: "/old/claude",
                arguments: ["--model", "old"],
                automaticResumeUnavailableReason: nil
            )
            let tx1 = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv-1",
                records: [oldRecord]
            )
            shouldFailWrite.withLock { $0 = true }
            #expect(throws: ArchivedAgentStore.StoreError.self) {
                try store.commitPendingArchive(transactionID: tx1)
            }
            #expect(store.pendingTransactions.count == 1)
            #expect(store.pendingTransactions[0].commitPending == true)

            // Disk recovers; same session is archived again at T2 with newer title, note, reply, and descriptor.
            shouldFailWrite.withLock { $0 = false }
            var newerRecord = makeRecord(
                roomID: roomID,
                sessionID: sessionID,
                title: "Newer title",
                firstPrompt: nil,
                lastReply: "Newer reply",
                note: "Newer note",
                archivedAt: t2
            )
            newerRecord.descriptor = AgentResumeDescriptor(
                pluginID: "claude-code",
                sessionID: sessionID,
                projectPath: "/tmp/new-project",
                configurationRoot: "/tmp/.claude-new",
                usesDefaultConfiguration: false,
                executable: "/new/claude",
                arguments: ["--model", "new"],
                automaticResumeUnavailableReason: nil
            )
            let tx2 = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv-1",
                records: [newerRecord]
            )
            try store.commitPendingArchive(transactionID: tx2)

            let saved = try #require(store.allRecords().first)
            #expect(saved.summary.title == "Newer title")
            #expect(saved.summary.note == "Newer note")
            #expect(saved.summary.lastReplyPreview == "Newer reply")
            #expect(saved.summary.firstPromptPreview == "Initial prompt")
            #expect(saved.summary.archivedAt == t2)
            #expect(saved.descriptor.executable == "/new/claude")
            #expect(!store.hasPendingRecoveryTransactions)

            // Also verify natural-exit path never lets an older deferred commitPending overwrite a newer natural exit.
            let naturalSession = UUID().uuidString
            let txOldNat = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv-1",
                records: [makeRecord(roomID: roomID, sessionID: naturalSession, title: "Stale natural", note: "Stale note", archivedAt: t1)]
            )
            shouldFailWrite.withLock { $0 = true }
            #expect(throws: ArchivedAgentStore.StoreError.self) {
                try store.commitPendingArchive(transactionID: txOldNat)
            }
            shouldFailWrite.withLock { $0 = false }
            let freshNatural = makeRecord(roomID: roomID, sessionID: naturalSession, title: "Fresh natural", note: "Fresh note", archivedAt: t3)
            #expect(store.archiveNaturalExit([freshNatural]))

            let natSaved = try #require(store.allRecords().first(where: { $0.summary.sessionID == naturalSession }))
            #expect(natSaved.summary.title == "Fresh natural")
            #expect(natSaved.summary.note == "Fresh note")
            #expect(natSaved.summary.archivedAt == t3)
        }
    }

    @Test("Non-authoritative startup snapshot keeps Phase-1 staged transactions pending without creating ghost archives")
    func nonAuthoritativeStartupSnapshotPreventsGhostArchives() throws {
        let storage = makeMemoryStorage()
        let roomID = UUID()
        let alivePane = UUID()
        let committedPane = UUID()
        let t1 = Date(timeIntervalSince1970: 1_766_000_000)

        try withDependencies {
            $0[ArchivedAgentStorageClient.self] = storage.client
            $0.date.now = t1
        } operation: {
            let store = ArchivedAgentStore()
            // Phase-1 staged transaction (close outcome unconfirmed before crash).
            _ = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [alivePane],
                serverID: "srv-1",
                records: [makeRecord(roomID: roomID, title: "Must not ghost")]
            )

            // Restart when tmux discovery failed -> empty panes with isAuthoritativeSnapshot == false.
            let restarted = ArchivedAgentStore()
            let nonAuthResult = restarted.reconcilePendingTransactions(
                livePaneIDs: [],
                liveServerID: nil,
                isAuthoritativeSnapshot: false
            )
            #expect(nonAuthResult.committed == 0)
            #expect(nonAuthResult.rolledBack == 0)
            #expect(restarted.list(roomID: roomID).entries.isEmpty)
            #expect(restarted.hasPendingRecoveryTransactions)

            // Later an authoritative snapshot arrives showing alivePane is still running -> rolled back cleanly!
            let authResult = restarted.reconcilePendingTransactions(
                livePaneIDs: [alivePane],
                liveServerID: "srv-1",
                isAuthoritativeSnapshot: true
            )
            #expect(authResult.committed == 0)
            #expect(authResult.rolledBack == 1)
            #expect(restarted.list(roomID: roomID).entries.isEmpty)
            #expect(!restarted.hasPendingRecoveryTransactions)

            // Confirm already-closed commitPending transactions DO still recover even before authoritative tmux discovery.
            let store2 = ArchivedAgentStore()
            let tx2 = try store2.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [committedPane],
                serverID: "srv-1",
                records: [makeRecord(roomID: roomID, title: "Already closed before crash")]
            )
            // Force commitPending = true via failed write then recover with isAuthoritativeSnapshot == false.
            let failOnce = OSAllocatedUnfairLock(initialState: true)
            let box = storage.box
            withDependencies {
                $0[ArchivedAgentStorageClient.self] = ArchivedAgentStorageClient(
                    load: { box.withLock { $0 } },
                    save: { data in
                        if failOnce.withLock({ $0 }) {
                            throw ArchivedAgentStore.StoreError.persistenceFailed("transient")
                        }
                        box.withLock { $0 = data }
                    }
                )
            } operation: {
                #expect(throws: ArchivedAgentStore.StoreError.self) {
                    try store2.commitPendingArchive(transactionID: tx2)
                }
                failOnce.withLock { $0 = false }
                let recovered = store2.reconcilePendingTransactions(
                    livePaneIDs: [],
                    liveServerID: nil,
                    isAuthoritativeSnapshot: false
                )
                #expect(recovered.committed == 1)
                #expect(store2.list(roomID: roomID).entries.map(\.title) == ["Already closed before crash"])
            }
        }
    }

    @Test("User note edits, deletes, pins, and room renames fold commitPending atomically so stale deferred writes never overwrite or resurrect")
    func userMutationsFoldCommitPendingAtomically() throws {
        struct TransientWriteError: Error, LocalizedError {
            var errorDescription: String? {
                "Temporary disk failure"
            }
        }

        let box = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let shouldFailWrite = OSAllocatedUnfairLock(initialState: false)
        let roomID = UUID()
        let sessionNote = UUID().uuidString
        let sessionDelete = UUID().uuidString
        let t1 = Date(timeIntervalSince1970: 1_766_000_000)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)

        try withDependencies {
            $0[ArchivedAgentStorageClient.self] = ArchivedAgentStorageClient(
                load: { box.withLock { $0 } },
                save: { data in
                    if shouldFailWrite.withLock({ $0 }) {
                        throw TransientWriteError()
                    }
                    box.withLock { $0 = data }
                }
            )
            $0.date.now = t1
        } operation: {
            let store = ArchivedAgentStore()

            // 1. Commit initial records for both sessions.
            let txInit = try store.stagePendingArchive(
                targetKind: "session",
                targetPaneIDs: [UUID()],
                serverID: "srv-1",
                records: [
                    makeRecord(roomID: roomID, sessionID: sessionNote, title: "Note Session", note: "Original note", archivedAt: t1),
                    makeRecord(roomID: roomID, sessionID: sessionDelete, title: "Delete Session", note: "To delete", archivedAt: t1),
                ]
            )
            try store.commitPendingArchive(transactionID: txInit)
            let noteEntryID = try #require(store.allRecords().first(where: { $0.summary.sessionID == sessionNote })?.id)
            let deleteEntryID = try #require(store.allRecords().first(where: { $0.summary.sessionID == sessionDelete })?.id)

            // 2. Re-archive sessionNote at T2 with a Phase-2 write failure (commitPending == true, carrying stale note).
            let txDeferredNote = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv-1",
                records: [makeRecord(roomID: roomID, sessionID: sessionNote, title: "Note Session v2", note: "Deferred old note", archivedAt: t2)]
            )
            shouldFailWrite.withLock { $0 = true }
            #expect(throws: ArchivedAgentStore.StoreError.self) {
                try store.commitPendingArchive(transactionID: txDeferredNote)
            }
            #expect(store.pendingTransactions.count == 1)
            #expect(store.pendingTransactions[0].commitPending == true)

            // Disk recovers; user updates the note -> must fold commitPending first and persist user's note cleanly.
            shouldFailWrite.withLock { $0 = false }
            let updatedNote = try store.setNote(roomID: roomID, id: noteEntryID, note: "Fresh user note")
            #expect(updatedNote.note == "Fresh user note")
            #expect(!store.hasPendingRecoveryTransactions)

            // Subsequent restart reconciliation + unrelated archive must keep "Fresh user note".
            let reloadedAfterNote = ArchivedAgentStore()
            _ = reloadedAfterNote.reconcilePendingTransactions(livePaneIDs: [], liveServerID: "srv-1")
            #expect(reloadedAfterNote.record(roomID: roomID, id: noteEntryID)?.summary.note == "Fresh user note")

            // 3. Re-archive sessionDelete at T3 with a Phase-2 failure, then disk recovers and user deletes it!
            let txDeferredDelete = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv-1",
                records: [makeRecord(roomID: roomID, sessionID: sessionDelete, title: "Delete Session v2", archivedAt: t3)]
            )
            shouldFailWrite.withLock { $0 = true }
            #expect(throws: ArchivedAgentStore.StoreError.self) {
                try store.commitPendingArchive(transactionID: txDeferredDelete)
            }
            #expect(store.pendingTransactions.count == 1)

            shouldFailWrite.withLock { $0 = false }
            try store.delete(roomID: roomID, id: deleteEntryID)
            #expect(!store.hasPendingRecoveryTransactions)
            #expect(store.record(roomID: roomID, id: deleteEntryID) == nil)

            // Another archive & restart must NEVER resurrect the deleted record!
            let txOther = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv-1",
                records: [makeRecord(roomID: roomID, title: "Unrelated entry", archivedAt: t3.addingTimeInterval(10))]
            )
            try store.commitPendingArchive(transactionID: txOther)
            let reloadedAfterDelete = ArchivedAgentStore()
            _ = reloadedAfterDelete.reconcilePendingTransactions(livePaneIDs: [], liveServerID: "srv-1")
            #expect(reloadedAfterDelete.allRecords().contains(where: { $0.summary.sessionID == sessionDelete }) == false)

            // 4. Pinning while a deferred commitPending exists also drains it atomically and preserves pin.
            let txDeferredPin = try store.stagePendingArchive(
                targetKind: "window",
                targetPaneIDs: [UUID()],
                serverID: "srv-1",
                records: [makeRecord(roomID: roomID, sessionID: sessionNote, title: "Note Session v3", note: nil, archivedAt: t3.addingTimeInterval(20))]
            )
            shouldFailWrite.withLock { $0 = true }
            #expect(throws: ArchivedAgentStore.StoreError.self) {
                try store.commitPendingArchive(transactionID: txDeferredPin)
            }
            shouldFailWrite.withLock { $0 = false }
            let pinnedSummary = try store.setPinned(roomID: roomID, id: noteEntryID, pinned: true)
            #expect(pinnedSummary.isPinned)
            #expect(pinnedSummary.note == "Fresh user note")
            #expect(!store.hasPendingRecoveryTransactions)
        }
    }
}
