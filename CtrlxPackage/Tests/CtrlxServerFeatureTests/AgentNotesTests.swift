import AppKit
import ConcurrencyExtras
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct AgentNotesTests {
    private func legacyArchive(_ entries: [(host: String?, pane: UUID, notes: [AgentNote])]) throws -> Data {
        let collections = entries.map { entry -> [String: Any] in
            var scope: [String: Any] = ["paneID": entry.pane.uuidString]
            scope["hostID"] = entry.host
            let notes = entry.notes.map { note -> [String: Any] in
                ["id": note.id.uuidString, "text": note.text, "createdAt": note.createdAt.timeIntervalSinceReferenceDate, "updatedAt": note.updatedAt.timeIntervalSinceReferenceDate]
            }
            return ["scope": scope, "notes": notes]
        }
        return try JSONSerialization.data(withJSONObject: ["version": 1, "collections": collections])
    }

    @Test("Legacy pane notes merge into their Rooms once, retaining identities, timestamps and offline notes", arguments: [nil, "remote"] as [String?])
    func migratePaneNotes(hostID: String?) async throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
        } operation: {
            let room = RoomNoteScope(hostID: hostID, roomID: UUID())
            let lateRoom = RoomNoteScope(hostID: hostID, roomID: UUID())
            let first = AgentNote(id: UUID(), text: "  Original 👩🏽‍💻\n", createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: 100))
            let second = AgentNote(id: UUID(), text: "From another tab", createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: 200))
            let pending = AgentNote(id: UUID(), text: "Host not yet connected", createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: 300))
            let panes = [first, second, pending].map { _ in UUID() }
            let otherHost = "another-host"
            let original = try legacyArchive([
                (hostID, panes[0], [first]), (hostID, panes[1], [second]), (hostID, panes[2], [pending]),
                (otherHost, panes[0], [first]),
            ])
            preferences.setData(original, AgentNotesStore.storageKey)
            let store = AgentNotesStore()
            #expect(store.issue == nil && store.notes(for: room).isEmpty)
            let initialSaved = try storage.load()
            #expect(initialSaved == original)
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)
            let identities = panes.prefix(2).map {
                WorkspacePaneIdentity(serverID: "fixture", sessionID: room.roomID, windowID: UUID(), paneID: $0)
            }
            store.reconcile(hostID: hostID, livePanes: identities)
            await store.flushPersistence()
            #expect(store.notes(for: room) == [second, first])
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: room) == [second, first])
            reloaded.reconcile(hostID: hostID, livePanes: identities)
            await reloaded.flushPersistence()
            #expect(reloaded.notes(for: room) == [second, first])
            try reloaded.delete(first.id, for: room)
            // Closing every terminal preserves the Room's notes while its Files/browser remain open.
            reloaded.reconcile(hostID: hostID, livePanes: [], resourceRoomIDs: [room.roomID])
            await reloaded.flushPersistence()
            #expect(reloaded.notes(for: room) == [second])
            let late = AgentNotesStore()
            late.reconcile(hostID: hostID, livePanes: [
                .init(serverID: "fixture", sessionID: lateRoom.roomID, windowID: UUID(), paneID: panes[2]),
            ], resourceRoomIDs: [room.roomID])
            await late.flushPersistence()
            #expect(late.notes(for: lateRoom) == [pending])
            #expect(late.notes(for: room) == [second])
            late.reconcile(hostID: otherHost, livePanes: identities)
            await late.flushPersistence()
            #expect(late.notes(for: .init(hostID: otherHost, roomID: room.roomID)) == [first])
            #expect(AgentNotesStore().notes(for: lateRoom) == [pending])
        }
    }

    @Test("Incomplete remote discovery preserves legacy notes until their Room can be identified")
    func migrationWaitsForIdentity() async throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let pane = UUID()
            let room = RoomNoteScope(hostID: "remote", roomID: UUID())
            let note = AgentNote(id: UUID(), text: "Keep", createdAt: .distantPast, updatedAt: .distantFuture)
            let original = try legacyArchive([("remote", pane, [note])])
            preferences.setData(original, AgentNotesStore.storageKey)
            let store = AgentNotesStore()
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)
            for confirmed in [false, true] {
                store.reconcile(.init(pairId: "remote", paneStates: ["%1": .init(paneId: "%1")], workspaceIdentity: .init(hostID: UUID(), serverID: "fixture"), hasAuthoritativePaneSnapshot: confirmed))
                await store.flushPersistence()
                let persisted = try storage.load()
                #expect(persisted == original)
            }
            let newID = try #require(try store.save("Added before migration", for: room))
            let reloaded = AgentNotesStore()
            reloaded.reconcile(.init(pairId: "remote", paneStates: ["%1": .init(paneId: "%1", sessionName: "work", workspaceIdentity: .init(serverID: "fixture", sessionID: room.roomID, windowID: UUID(), paneID: pane))], workspaceIdentity: .init(hostID: UUID(), serverID: "fixture"), hasAuthoritativePaneSnapshot: true))
            await reloaded.flushPersistence()
            #expect(reloaded.notes(for: room).map(\.id) == [note.id, newID])
            #expect(reloaded.notes(for: room).first == note)
            #expect(AgentNotesStore().notes(for: room) == reloaded.notes(for: room))
        }
    }

    @Test("Notes preserve pasted text, reload, edit in place and stay isolated by Room and Host")
    func persistenceAndIsolation() throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        try withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let local = RoomNoteScope(hostID: nil, roomID: UUID())
            let other = RoomNoteScope(hostID: nil, roomID: UUID())
            let remote = RoomNoteScope(hostID: "remote-pair", roomID: local.roomID)
            let text = "  第一行 👩🏽‍💻\n\t<repo:src/main.swift>\n"
            let store = AgentNotesStore()
            let first = try #require(try store.save(text, for: local))
            try store.save("Other Room", for: other)
            try store.save("Other Host", for: remote)
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: local).first?.text == text)
            #expect(reloaded.notes(for: other).first?.text == "Other Room")
            #expect(reloaded.notes(for: remote).first?.text == "Other Host")
            try reloaded.save("Updated\n", id: first, for: local)
            #expect(reloaded.notes(for: local).map(\.id) == [first])
            #expect(AgentNotesStore().notes(for: local).first?.text == "Updated\n")
        }
    }

    @Test("Empty notes are skipped; deletion and Room closure persist without clearing other Rooms")
    func cleanup() async throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let a = RoomNoteScope(hostID: nil, roomID: UUID())
            let b = RoomNoteScope(hostID: nil, roomID: UUID())
            let remote = RoomNoteScope(hostID: "remote", roomID: a.roomID)
            let store = AgentNotesStore()
            #expect(try store.save(" \n\t ", for: a) == nil)
            let emptyLoaded = try storage.load()
            #expect(emptyLoaded == nil)
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)
            let id = try #require(try store.save("First", for: a))
            try store.save("Second", for: a)
            try store.save("Keep", for: b)
            try store.save("Remote", for: remote)
            try store.delete(id, for: a)
            #expect(throws: AgentNotesStore.NoteError.self) { try store.save("Stale editor", id: id, for: a) }
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [b.roomID])
            await store.flushPersistence()
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: a).isEmpty)
            #expect(reloaded.notes(for: b).first?.text == "Keep")
            #expect(reloaded.notes(for: remote).first?.text == "Remote")
            reloaded.reconcile(hostID: "remote", livePanes: [])
            await reloaded.flushPersistence()
            #expect(AgentNotesStore().notes(for: remote).isEmpty)
        }
    }

    @Test("Unreadable or future notes are retained rather than overwritten", arguments: ["{", #"{"version":8,"collections":[]}"#])
    func invalidArchive(text: String) throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        let original = Data(text.utf8)
        preferences.setData(original, AgentNotesStore.storageKey)
        try withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            #expect(store.issue != nil)
            #expect(throws: AgentNotesStore.NoteError.self) {
                try store.save("New", for: .init(hostID: nil, roomID: UUID()))
            }
            #expect(preferences.data(AgentNotesStore.storageKey) == original)
            let persisted = try storage.load()
            #expect(persisted == nil)
        }
    }

    @Test("File-backed storage migrates legacy UserDefaults atomically and preserves UserDefaults when migration write fails")
    func fileBackedPersistenceAndMigrationSafety() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-notes-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-notes.json")
        let room = RoomNoteScope(hostID: nil, roomID: UUID())
        let preferences = PreferencesService.inMemory()

        // Seed a legacy v2 archive directly in UserDefaults.
        let seededStorage = RoomNotesStorageClient.inMemory()
        let legacyBytes = try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = seededStorage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let writer = AgentNotesStore()
            _ = try writer.save("Legacy note from UserDefaults", for: room)
            return try #require(try seededStorage.load())
        }
        preferences.setData(legacyBytes, AgentNotesStore.storageKey)

        // If the file write fails during migration, UserDefaults must remain intact.
        withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = .init(
                load: { nil },
                save: { _ in throw CocoaError(.fileWriteOutOfSpace) }
            )
        } operation: {
            let store = AgentNotesStore()
            #expect(store.issue == nil)
            #expect(store.notes(for: room).map(\.text) == ["Legacy note from UserDefaults"])
            #expect(preferences.data(AgentNotesStore.storageKey) == legacyBytes)
        }

        // Once disk storage succeeds, the file holds the archive and UserDefaults is cleared.
        try withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = .fileBacked(url: file)
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let migrated = AgentNotesStore()
            #expect(migrated.issue == nil)
            #expect(migrated.notes(for: room).map(\.text) == ["Legacy note from UserDefaults"])
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)

            _ = try migrated.save("Saved directly to disk", for: room)
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: room).map(\.text) == ["Saved directly to disk", "Legacy note from UserDefaults"])

            // Deleting all notes removes the file cleanly.
            for note in reloaded.notes(for: room) {
                try reloaded.delete(note.id, for: room)
            }
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }

        // Corrupt on-disk archive is retained untouched and surfaced as an issue.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let corrupt = Data("{bad".utf8)
        try corrupt.write(to: file, options: .atomic)
        try withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = .fileBacked(url: file)
        } operation: {
            let store = AgentNotesStore()
            #expect(store.issue != nil)
            let onDisk = try Data(contentsOf: file)
            #expect(onDisk == corrupt)
        }
    }

    @Test("Dual archives merge losslessly on upgrade, clear identical copies, and preserve unreadable legacy data (R1)")
    func dualArchiveMigrationAndConflictProtection() throws {
        let roomA = RoomNoteScope(hostID: nil, roomID: UUID())
        let roomB = RoomNoteScope(hostID: nil, roomID: UUID())
        let sharedID = UUID()

        func encodeArchive(date: Date, _ populate: @MainActor (AgentNotesStore) throws -> Void) throws -> Data {
            let box = RoomNotesStorageClient.inMemory()
            return try withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = box
                $0.date.now = date
            } operation: {
                let store = AgentNotesStore()
                try populate(store)
                return try #require(try box.load())
            }
        }

        // 1. Identical file and legacy preferences: clears legacy preferences cleanly.
        let identical = try encodeArchive(date: Date(timeIntervalSince1970: 1_000)) { store in
            _ = try store.apply(.save(id: sharedID, text: "Same note", expectedText: nil), for: roomA)
        }
        let identicalPrefs = PreferencesService.inMemory()
        identicalPrefs.setData(identical, AgentNotesStore.storageKey)
        let identicalStorage = RoomNotesStorageClient.inMemory(identical)
        try withDependencies {
            $0[PreferencesService.self] = identicalPrefs
            $0[RoomNotesStorageClient.self] = identicalStorage
        } operation: {
            let store = AgentNotesStore()
            #expect(store.issue == nil)
            #expect(store.notes(for: roomA).map(\.text) == ["Same note"])
            #expect(identicalPrefs.data(AgentNotesStore.storageKey) == nil)
            let persisted = try identicalStorage.load()
            #expect(persisted == identical)
        }

        // 2. Divergent valid archives (rollback + edit in old version): merges both without losing either.
        let fileArchive = try encodeArchive(date: Date(timeIntervalSince1970: 1_000)) { store in
            _ = try store.apply(.save(id: sharedID, text: "Older shared", expectedText: nil), for: roomA)
            _ = try store.save("Only in file", for: roomA)
        }
        let legacyArchive = try encodeArchive(date: Date(timeIntervalSince1970: 2_000)) { store in
            _ = try store.apply(.save(id: sharedID, text: "Newer shared from rollback", expectedText: nil), for: roomA)
            _ = try store.save("Only in legacy", for: roomB)
        }
        let mergePrefs = PreferencesService.inMemory()
        mergePrefs.setData(legacyArchive, AgentNotesStore.storageKey)
        let mergeStorage = RoomNotesStorageClient.inMemory(fileArchive)
        try withDependencies {
            $0[PreferencesService.self] = mergePrefs
            $0[RoomNotesStorageClient.self] = mergeStorage
        } operation: {
            let store = AgentNotesStore()
            #expect(store.issue == nil)
            #expect(mergePrefs.data(AgentNotesStore.storageKey) == nil)
            #expect(Set(store.notes(for: roomA).map(\.text)) == ["Newer shared from rollback", "Only in file"])
            #expect(store.notes(for: roomB).map(\.text) == ["Only in legacy"])
            let reloaded = AgentNotesStore()
            #expect(Set(reloaded.notes(for: roomA).map(\.text)) == ["Newer shared from rollback", "Only in file"])
            #expect(reloaded.notes(for: roomB).map(\.text) == ["Only in legacy"])
        }

        // 3. Valid file + corrupt legacy preferences: preserves both and refuses destructive writes.
        let corrupt = Data("{not-json".utf8)
        let corruptPrefs = PreferencesService.inMemory()
        corruptPrefs.setData(corrupt, AgentNotesStore.storageKey)
        let corruptStorage = RoomNotesStorageClient.inMemory(fileArchive)
        try withDependencies {
            $0[PreferencesService.self] = corruptPrefs
            $0[RoomNotesStorageClient.self] = corruptStorage
        } operation: {
            let store = AgentNotesStore()
            #expect(store.issue != nil)
            #expect(throws: AgentNotesStore.NoteError.self) {
                try store.save("Blocked", for: roomA)
            }
            #expect(corruptPrefs.data(AgentNotesStore.storageKey) == corrupt)
            let onDisk = try corruptStorage.load()
            #expect(onDisk == fileArchive)
        }

        // 4. Deferred migration cleanup only removes the exact legacy bytes that were migrated.
        let deferredPrefs = PreferencesService.inMemory()
        deferredPrefs.setData(legacyArchive, AgentNotesStore.storageKey)
        let failFirst = LockIsolated(true)
        let deferredBox = LockIsolated<Data?>(nil)
        try withDependencies {
            $0[PreferencesService.self] = deferredPrefs
            $0[RoomNotesStorageClient.self] = .init(
                load: { deferredBox.value },
                save: { data in
                    if failFirst.value {
                        throw CocoaError(.fileWriteOutOfSpace)
                    }
                    deferredBox.setValue(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 3_000)
        } operation: {
            let store = AgentNotesStore()
            #expect(store.issue == nil)
            #expect(deferredPrefs.data(AgentNotesStore.storageKey) == legacyArchive)
            // Simulate an external write to legacy preferences before retry: must not be deleted.
            deferredPrefs.setData(fileArchive, AgentNotesStore.storageKey)
            failFirst.setValue(false)
            _ = try store.save("Saved later", for: roomA)
            #expect(deferredPrefs.data(AgentNotesStore.storageKey) == fileArchive)
        }
    }

    @Test("Async note writes run off MainActor, stay ordered across concurrent edits, and do not publish on disk failure (R7)")
    func asyncPersistenceOffloadsMainActorOrdersWritesAndPreservesStateOnFailure() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        let storageState = LockIsolated<Data?>(nil)
        let shouldFail = LockIsolated(false)
        let offMainThreadChecks = LockIsolated<[Bool]>([])
        let gate = Signal()
        let enteredSave = Signal()
        let holdNextSave = LockIsolated(true)
        let room = RoomNoteScope(hostID: nil, roomID: UUID())

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { storageState.value },
                save: { data in
                    offMainThreadChecks.withValue { $0.append(!Thread.isMainThread) }
                    let shouldHold = holdNextSave.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredSave.fire()
                        gate.wait()
                    }
                    if shouldFail.value {
                        throw CocoaError(.fileWriteOutOfSpace)
                    }
                    storageState.setValue(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            let access = store.access(for: room)
            let initialRevision = store.revision
            let firstID = UUID()
            let secondID = UUID()

            let firstWrite = Task { @MainActor in
                try await access.perform(.save(id: firstID, text: "First async note", expectedText: nil))
            }
            // Wait on a background thread for the storage client to enter save(),
            // proving the slow disk write does not block MainActor.
            await Task.detached { enteredSave.wait() }.value

            // MainActor remains responsive and has not published the unpersisted note yet.
            #expect(store.notes(for: room).isEmpty)
            #expect(store.revision == initialRevision)

            // Queue a second concurrent write behind the first.
            let secondWrite = Task { @MainActor in
                try await access.perform(.save(id: secondID, text: "Second async note", expectedText: nil))
            }
            await Task.megaYield()
            gate.fire()

            let afterFirst = try await firstWrite.value
            let afterSecond = try await secondWrite.value
            #expect(afterFirst.map(\.id) == [firstID])
            #expect(Set(afterSecond.map(\.id)) == [firstID, secondID])
            #expect(Set(AgentNotesStore().notes(for: room).map(\.id)) == [firstID, secondID])
            #expect(offMainThreadChecks.value == [true, true])

            // Disk write failure leaves in-memory notes and revision unchanged; retry succeeds.
            let revisionBeforeFailure = store.revision
            let thirdID = UUID()
            shouldFail.setValue(true)
            await #expect(throws: Error.self) {
                _ = try await access.perform(.save(id: thirdID, text: "Should fail", expectedText: nil))
            }
            #expect(store.revision == revisionBeforeFailure)
            #expect(!store.notes(for: room).contains { $0.id == thirdID })

            shouldFail.setValue(false)
            let retried = try await access.perform(.save(id: thirdID, text: "Should succeed", expectedText: nil))
            #expect(retried.contains { $0.id == thirdID && $0.text == "Should succeed" })
            #expect(AgentNotesStore().notes(for: room).contains { $0.id == thirdID })
        }
    }

    @Test("Async startup loading, legacy migration, and Room reconcile run off MainActor without dropping notes (R7)")
    func asyncStartupLoadMigrationAndReconcileRunOffMainActor() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        let keepRoom = RoomNoteScope(hostID: nil, roomID: UUID())
        let closedRoom = RoomNoteScope(hostID: nil, roomID: UUID())
        let seededBox = RoomNotesStorageClient.inMemory()
        let seededBytes = try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = seededBox
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let writer = AgentNotesStore()
            _ = try writer.save("Surviving note", for: keepRoom)
            _ = try writer.save("Closing room note", for: closedRoom)
            return try #require(try seededBox.load())
        }

        let storageState = LockIsolated<Data?>(seededBytes)
        let loadOffMain = LockIsolated<[Bool]>([])
        let saveOffMain = LockIsolated<[Bool]>([])
        let enteredLoad = Signal()
        let releaseLoad = Signal()
        let holdLoad = LockIsolated(true)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: {
                    loadOffMain.withValue { $0.append(!Thread.isMainThread) }
                    let shouldHold = holdLoad.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredLoad.fire()
                        releaseLoad.wait()
                    }
                    return storageState.value
                },
                save: { data in
                    saveOffMain.withValue { $0.append(!Thread.isMainThread) }
                    storageState.setValue(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_100)
        } operation: {
            let store = AgentNotesStore(loadsAsynchronously: true)
            #expect(!store.isLoaded)
            await Task.detached { enteredLoad.wait() }.value

            // Early reconcile and queued write arriving before initial load finishes
            // must wait for loaded data rather than treating unloaded state as empty.
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [keepRoom.roomID])
            let queuedWrite = Task { @MainActor in
                try await store.access(for: keepRoom).perform(.save(id: UUID(), text: "Added after boot", expectedText: nil))
            }
            await Task.megaYield()
            releaseLoad.fire()

            let updatedNotes = try await queuedWrite.value
            await store.flushPersistence()
            #expect(store.isLoaded)
            #expect(Set(updatedNotes.map(\.text)) == ["Surviving note", "Added after boot"])
            #expect(store.notes(for: closedRoom).isEmpty)
            #expect(loadOffMain.value == [true])
            #expect(!saveOffMain.value.isEmpty && saveOffMain.value.allSatisfy { $0 })

            let reloaded = AgentNotesStore()
            #expect(Set(reloaded.notes(for: keepRoom).map(\.text)) == ["Surviving note", "Added after boot"])
            #expect(reloaded.notes(for: closedRoom).isEmpty)
        }

        // Legacy UserDefaults migration also runs off MainActor when loading asynchronously.
        let legacyPrefs = PreferencesService.inMemory()
        legacyPrefs.setData(seededBytes, AgentNotesStore.storageKey)
        let migratedBox = LockIsolated<Data?>(nil)
        let migrationSaveOffMain = LockIsolated<[Bool]>([])
        try await withDependencies {
            $0[PreferencesService.self] = legacyPrefs
            $0[RoomNotesStorageClient.self] = .init(
                load: { migratedBox.value },
                save: { data in
                    migrationSaveOffMain.withValue { $0.append(!Thread.isMainThread) }
                    migratedBox.setValue(data)
                }
            )
        } operation: {
            let migrating = AgentNotesStore(loadsAsynchronously: true)
            await migrating.ensureLoaded()
            #expect(migrating.isLoaded)
            #expect(migrating.notes(for: keepRoom).map(\.text) == ["Surviving note"])
            #expect(legacyPrefs.data(AgentNotesStore.storageKey) == nil)
            #expect(migratedBox.value == seededBytes)
            #expect(migrationSaveOffMain.value == [true])
        }
    }

    @Test("Closing a Room while an async write is in flight never resurrects deleted notes on disk (R11)")
    func closingRoomDuringInFlightWriteNeverResurrectsNotesOnDisk() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r11-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-notes.json")
        let baseStorage = RoomNotesStorageClient.fileBacked(url: file)
        let room = RoomNoteScope(hostID: nil, roomID: UUID())
        let enteredWrite = Signal()
        let releaseWrite = Signal()
        let holdNextSave = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { try baseStorage.load() },
                save: { data in
                    let shouldHold = holdNextSave.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredWrite.fire()
                        releaseWrite.wait()
                    }
                    try baseStorage.save(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            let noteID = try #require(try store.save("Original note", for: room))
            _ = try store.save("Second note", for: room)
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [room.roomID])
            await store.flushPersistence()
            #expect(FileManager.default.fileExists(atPath: file.path))

            let access = store.access(for: room)
            holdNextSave.setValue(true)
            let inFlightEdit = Task { @MainActor in
                try await access.perform(.save(id: noteID, text: "Edited before close", expectedText: "Original note"))
            }
            await Task.detached { enteredWrite.wait() }.value

            // Close the Room while the edit is mid-write on disk.
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [])
            releaseWrite.fire()

            await #expect(throws: AgentNotesStore.NoteError.self) {
                _ = try await inFlightEdit.value
            }
            // Memory and disk must already be clean the instant the aborted write throws.
            #expect(store.notes(for: room).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(AgentNotesStore().notes(for: room).isEmpty)
            await store.flushPersistence()
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test("Closing an empty Room mid-first-write or while Viewer writes are queued rejects orphan notes (R12)")
    func closingEmptyRoomDuringFirstWriteOrViewerQueueRejectsNotes() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r12-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-notes.json")
        let baseStorage = RoomNotesStorageClient.fileBacked(url: file)

        // Part 1: Local editor closes empty Room mid-first-write (archive revision never changes).
        let enteredFirstWrite = Signal()
        let releaseFirstWrite = Signal()
        let holdFirstWrite = LockIsolated(true)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { try baseStorage.load() },
                save: { data in
                    let shouldHold = holdFirstWrite.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredFirstWrite.fire()
                        releaseFirstWrite.wait()
                    }
                    try baseStorage.save(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            let emptyRoom = RoomNoteScope(hostID: nil, roomID: UUID())
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [emptyRoom.roomID])
            await store.flushPersistence()

            let access = store.access(for: emptyRoom)
            let firstSave = Task { @MainActor in
                try await access.perform(.save(id: UUID(), text: "First note in closing empty Room", expectedText: nil))
            }
            await Task.detached { enteredFirstWrite.wait() }.value

            // Close the empty Room mid-write: archive revision stays identical because it had 0 notes.
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [])
            releaseFirstWrite.fire()

            await #expect(throws: AgentNotesStore.NoteError.self) {
                _ = try await firstSave.value
            }
            // Memory and disk must already be clean the instant the aborted first write throws.
            #expect(store.notes(for: emptyRoom).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(AgentNotesStore().notes(for: emptyRoom).isEmpty)
            await store.flushPersistence()
        }

        // Part 2: Viewer direct write and chunked writeChunk targeting empty Room closed while queued.
        let enteredRoomA = Signal()
        let releaseRoomA = Signal()
        let holdRoomA = LockIsolated(true)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { try baseStorage.load() },
                save: { data in
                    let shouldHold = holdRoomA.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredRoomA.fire()
                        releaseRoomA.wait()
                    }
                    try baseStorage.save(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            let roomA = RoomNoteScope(hostID: nil, roomID: UUID())
            let roomB = RoomNoteScope(hostID: nil, roomID: UUID())
            var roomBOpen = true
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [roomA.roomID, roomB.roomID])
            await store.flushPersistence()

            let saveA = Task { @MainActor in
                try await store.handleRequest(
                    ManageRoomNotes(roomID: roomA.roomID, operation: .save(id: UUID(), text: "Room A note", expectedText: nil)),
                    senderID: "viewer-a"
                )
            }
            await Task.detached { enteredRoomA.wait() }.value

            let directWriteB = Task { @MainActor in
                try await store.handleRequest(
                    ManageRoomNotes(roomID: roomB.roomID, operation: .save(id: UUID(), text: "Viewer direct orphan", expectedText: nil)),
                    senderID: "viewer-b",
                    isAvailable: { roomBOpen }
                )
            }
            let chunkPayload = try JSONEncoder().encode(
                ManageRoomNotes.Operation.saveContent(
                    id: UUID(),
                    content: RoomNoteContent(blocks: [.text("Viewer chunk orphan")]),
                    expectedContent: nil
                )
            )
            let chunkWriteB = Task { @MainActor in
                try await store.handleRequest(
                    ManageRoomNotes(
                        roomID: roomB.roomID,
                        operation: .writeChunk(transferID: UUID(), offset: 0, total: chunkPayload.count, data: chunkPayload)
                    ),
                    senderID: "viewer-c",
                    isAvailable: { roomBOpen }
                )
            }
            await Task.megaYield()

            roomBOpen = false
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [roomA.roomID])
            releaseRoomA.fire()

            _ = try await saveA.value
            await #expect(throws: AgentNotesStore.NoteError.self) {
                _ = try await directWriteB.value
            }
            await #expect(throws: AgentNotesStore.NoteError.self) {
                _ = try await chunkWriteB.value
            }
            await store.flushPersistence()

            #expect(store.notes(for: roomA).map(\.text) == ["Room A note"])
            #expect(store.notes(for: roomB).isEmpty)
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: roomA).map(\.text) == ["Room A note"])
            #expect(reloaded.notes(for: roomB).isEmpty)
        }
    }

    @Test("Legacy pane migration pins its first unambiguous Room across concurrent tab moves and closes (R15)")
    func legacyPaneMigrationPinsFirstUnambiguousRoomAcrossTabMoves() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        let paneID = UUID()
        let roomA = UUID()
        let roomB = UUID()
        let scopeA = RoomNoteScope(hostID: "remote", roomID: roomA)
        let scopeB = RoomNoteScope(hostID: "remote", roomID: roomB)
        let legacyNote = AgentNote(id: UUID(), text: "legacy", createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: 100))
        let original = try legacyArchive([("remote", paneID, [legacyNote])])

        // 1. Ambiguous mapping stays pending; once uniquely resolved to A, moving the tab to B
        // before persistence completes still migrates the note into A (never B).
        let storage1 = LockIsolated<Data?>(original)
        let entered1 = Signal()
        let release1 = Signal()
        let hold1 = LockIsolated(true)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { storage1.value },
                save: { data in
                    let shouldHold = hold1.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        entered1.fire()
                        release1.wait()
                    }
                    storage1.setValue(data)
                }
            )
        } operation: {
            let store = AgentNotesStore()
            // Ambiguous: same pane linked in both A and B — must remain pending.
            store.reconcile(hostID: "remote", livePanes: [
                .init(serverID: "s", sessionID: roomA, windowID: UUID(), paneID: paneID),
                .init(serverID: "s", sessionID: roomB, windowID: UUID(), paneID: paneID),
            ])
            await store.flushPersistence()
            #expect(store.notes(for: scopeA).isEmpty && store.notes(for: scopeB).isEmpty)

            // First unambiguous catalog pins paneID -> roomA.
            store.reconcile(
                hostID: "remote",
                livePanes: [.init(serverID: "s", sessionID: roomA, windowID: UUID(), paneID: paneID)],
                resourceRoomIDs: [roomA, roomB]
            )
            await Task.detached { entered1.wait() }.value

            // Tab moves to B while first migration is still in flight (both A and B stay open).
            store.reconcile(
                hostID: "remote",
                livePanes: [.init(serverID: "s", sessionID: roomB, windowID: UUID(), paneID: paneID)],
                resourceRoomIDs: [roomA, roomB]
            )
            release1.fire()
            await store.flushPersistence()

            #expect(store.notes(for: scopeA).map(\.text) == ["legacy"])
            #expect(store.notes(for: scopeB).isEmpty)
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: scopeA).map(\.text) == ["legacy"])
            #expect(reloaded.notes(for: scopeB).isEmpty)

            // Moving after persistence completes also leaves the note in A.
            reloaded.reconcile(
                hostID: "remote",
                livePanes: [.init(serverID: "s", sessionID: roomB, windowID: UUID(), paneID: paneID)],
                resourceRoomIDs: [roomA, roomB]
            )
            await reloaded.flushPersistence()
            #expect(reloaded.notes(for: scopeA).map(\.text) == ["legacy"])
            #expect(reloaded.notes(for: scopeB).isEmpty)
        }

        // 2. Resolved to A, then before persistence completes moved to B AND A actually closes:
        // A's migrated note is cleaned up and B never receives it.
        let storage2 = LockIsolated<Data?>(original)
        let entered2 = Signal()
        let release2 = Signal()
        let hold2 = LockIsolated(true)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { storage2.value },
                save: { data in
                    let shouldHold = hold2.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        entered2.fire()
                        release2.wait()
                    }
                    storage2.setValue(data)
                }
            )
        } operation: {
            let store = AgentNotesStore()
            store.reconcile(
                hostID: "remote",
                livePanes: [.init(serverID: "s", sessionID: roomA, windowID: UUID(), paneID: paneID)],
                resourceRoomIDs: [roomA, roomB]
            )
            await Task.detached { entered2.wait() }.value

            // A closes while pane moves to B.
            store.reconcile(
                hostID: "remote",
                livePanes: [.init(serverID: "s", sessionID: roomB, windowID: UUID(), paneID: paneID)],
                resourceRoomIDs: [roomB]
            )
            release2.fire()
            await store.flushPersistence()

            #expect(store.notes(for: scopeA).isEmpty)
            #expect(store.notes(for: scopeB).isEmpty)
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: scopeA).isEmpty)
            #expect(reloaded.notes(for: scopeB).isEmpty)
        }
    }

    @Test("Staged file writes never touch live archive on rejection, and transient write failure self-heals (R11)")
    func stagedFileWriteNeverMutatesLiveArchiveAndTransientReconcileFailureSelfHeals() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        // Part 1: Real `fileBacked` two-phase staging discards rejected temp file without touching live file.
        let dir1 = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r11-staged-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir1) }
        let file1 = dir1.appendingPathComponent("agent-notes.json")
        let realBacked = RoomNotesStorageClient.fileBacked(url: file1)
        let realStage = try #require(realBacked.stage)
        let enteredStage = Signal()
        let releaseStage = Signal()
        let holdStage = LockIsolated(false)
        let commitCount = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: realBacked.load,
                save: realBacked.save,
                stage: { data in
                    let staged = try realStage(data)
                    let shouldHold = holdStage.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredStage.fire()
                        releaseStage.wait()
                    }
                    return RoomNotesStorageClient.StagedWrite(
                        commit: {
                            commitCount.withValue { $0 += 1 }
                            try staged.commit()
                        },
                        discard: staged.discard
                    )
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let roomA = RoomNoteScope(hostID: nil, roomID: UUID())
            let roomB = RoomNoteScope(hostID: nil, roomID: UUID())
            let store = AgentNotesStore()
            let idA = try #require(try store.save("old", for: roomA))
            _ = try store.save("keep", for: roomB)
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [roomA.roomID, roomB.roomID])
            await store.flushPersistence()

            let commitsBeforeEdit = commitCount.value
            let accessA = store.access(for: roomA)
            holdStage.setValue(true)
            let rejectedEdit = Task { @MainActor in
                try await accessA.perform(.save(id: idA, text: "unpublished", expectedText: "old"))
            }
            await Task.detached { enteredStage.wait() }.value

            // Live file must still hold "old" while the edit is staged in a temp file.
            #expect(AgentNotesStore().notes(for: roomA).map(\.text) == ["old"])

            // Close Room A while staged edit is paused, then release.
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [roomB.roomID])
            releaseStage.fire()

            await #expect(throws: AgentNotesStore.NoteError.self) {
                _ = try await rejectedEdit.value
            }
            await store.flushPersistence()

            // Only the reconcile cleanup committed (never the rejected "unpublished" edit).
            #expect(commitCount.value == commitsBeforeEdit + 1)
            #expect(store.notes(for: roomA).isEmpty)
            #expect(store.notes(for: roomB).map(\.text) == ["keep"])
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: roomA).isEmpty)
            #expect(reloaded.notes(for: roomB).map(\.text) == ["keep"])
            let entries = try FileManager.default.contentsOfDirectory(atPath: dir1.path)
            #expect(!entries.contains { $0.hasSuffix(".tmp") })
        }

        // Part 2: `save`-only fallback where compensating write fails once with ENOSPC, then recovers on next reconcile.
        let dir2 = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r11-fallback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir2) }
        let file2 = dir2.appendingPathComponent("agent-notes.json")
        let fallbackBacked = RoomNotesStorageClient.fileBacked(url: file2)
        let enteredFirstSave = Signal()
        let releaseFirstSave = Signal()
        let holdFirstSave = LockIsolated(false)
        let failCompensatingSave = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: fallbackBacked.load,
                save: { data in
                    let wasHeldFirstSave = holdFirstSave.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if wasHeldFirstSave {
                        enteredFirstSave.fire()
                        releaseFirstSave.wait()
                        // Complete save #1 so unpublished bytes reach disk, then fail save #2 (compensating write).
                        try fallbackBacked.save(data)
                        return
                    }
                    let shouldFail = failCompensatingSave.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldFail {
                        throw CocoaError(.fileWriteOutOfSpace)
                    }
                    try fallbackBacked.save(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let roomA = RoomNoteScope(hostID: nil, roomID: UUID())
            let roomB = RoomNoteScope(hostID: nil, roomID: UUID())
            let store = AgentNotesStore()
            let idA = try #require(try store.save("old", for: roomA))
            _ = try store.save("keep", for: roomB)
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [roomA.roomID, roomB.roomID])
            await store.flushPersistence()

            let accessA = store.access(for: roomA)
            holdFirstSave.setValue(true)
            let rejectedEdit = Task { @MainActor in
                try await accessA.perform(.save(id: idA, text: "unpublished", expectedText: "old"))
            }
            await Task.detached { enteredFirstSave.wait() }.value

            // Close A and inject a one-shot ENOSPC on the compensating write (save #2).
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [roomB.roomID])
            failCompensatingSave.setValue(true)
            releaseFirstSave.fire()

            await #expect(throws: AgentNotesStore.NoteError.self) {
                _ = try await rejectedEdit.value
            }
            #expect(store.notes(for: roomA).map(\.text) == ["old"])
            #expect(store.issue != nil)

            // Once storage recovers, a subsequent full catalog reconcile heals disk and clears the transient issue.
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [roomB.roomID])
            await store.flushPersistence()
            #expect(store.issue == nil)
            #expect(store.notes(for: roomA).isEmpty)
            #expect(store.notes(for: roomB).map(\.text) == ["keep"])
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: roomA).isEmpty)
            #expect(reloaded.notes(for: roomB).map(\.text) == ["keep"])
        }
    }

    @Test("Repeated unchanged reconciles on same or other Hosts do not starve in-flight saves (R13)")
    func repeatedUnchangedReconcilesDoNotStarveInFlightSave() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        let box = LockIsolated<Data?>(nil)
        let enteredStage = Signal()
        let releaseStage = Signal()
        let holdNextStage = LockIsolated(false)
        let stageCalls = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { box.value },
                save: { data in box.setValue(data) },
                stage: { data in
                    stageCalls.withValue { $0 += 1 }
                    let shouldHold = holdNextStage.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredStage.fire()
                        releaseStage.wait()
                    }
                    return .init(commit: { box.setValue(data) })
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let roomA = RoomNoteScope(hostID: nil, roomID: UUID())
            let remoteRoom = UUID()
            let store = AgentNotesStore()
            let idA = try #require(try store.save("initial", for: roomA))
            store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [roomA.roomID])
            store.reconcile(hostID: "other-host", livePanes: [], resourceRoomIDs: [remoteRoom])
            await store.flushPersistence()

            let stagesBefore = stageCalls.value
            let accessA = store.access(for: roomA)
            holdNextStage.setValue(true)
            let saveTask = Task { @MainActor in
                try await accessA.perform(.setStatus(id: idA, status: .done))
            }
            await Task.detached { enteredStage.wait() }.value

            // Hammer with repeated identical catalogs on both the same host and an unrelated host.
            for _ in 0..<25 {
                store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [roomA.roomID])
                store.reconcile(hostID: "other-host", livePanes: [], resourceRoomIDs: [remoteRoom])
            }
            releaseStage.fire()

            let updated = try await saveTask.value
            #expect(updated.first?.status == .done)
            #expect(stageCalls.value == stagesBefore + 1)
            #expect(AgentNotesStore().notes(for: roomA).first?.status == .done)
        }
    }

    @Test("Unreadable archive retains note-only Rooms across restart until readable again (R19)")
    func unreadableArchiveRetainsNoteOnlyRoomAcrossRestartUntilReadableAgain() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r19-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-notes.json")
        let roomA = ResourceRoom(id: UUID(), name: "note-only", directory: "/tmp/a")
        let roomB = ResourceRoom(id: UUID(), name: "live-term", directory: "/tmp/b")
        let scopeA = RoomNoteScope(hostID: nil, roomID: roomA.id)
        let scopeB = RoomNoteScope(hostID: nil, roomID: roomB.id)
        let paneB = WorkspacePaneIdentity(serverID: "s", sessionID: roomB.id, windowID: UUID(), paneID: UUID())
        let paneBInfo = PaneInfo(
            paneId: "%1",
            target: "\(roomB.name):0.0",
            sessionName: roomB.name,
            windowIndex: 0,
            paneIndex: 0,
            command: "zsh",
            currentPath: roomB.directory,
            width: 80,
            height: 24,
            isActive: true,
            workspaceIdentity: paneB
        )

        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .fileBacked(url: file)
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let seed = AgentNotesStore()
            _ = try seed.save("Keep in A", for: scopeA)
            _ = try seed.save("Keep in B", for: scopeB)
        }

        // Launch 1: file is temporarily unreadable (permission denied).
        try #require(chmod(file.path, 0o000) == 0)
        defer { _ = chmod(file.path, 0o600) }

        let capturedRoomsAfterUnreadableLaunch: [ResourceRoom] = try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .fileBacked(url: file)
        } operation: {
            let store = AgentNotesStore(loadsAsynchronously: true)
            await store.ensureLoaded()
            #expect(store.isLoaded)
            #expect(store.isArchiveUnreadable)
            #expect(!store.hasReadableCatalog)
            #expect(store.issue != nil)

            let resourceStore = HostResourceRoomStore()
            resourceStore.restore([roomA, roomB])
            resourceStore.update([paneBInfo])

            let roomsWithNotes: Set<UUID> = if store.hasReadableCatalog {
                Set(resourceStore.sessions.compactMap { room in
                    store.hasNotesOrPendingMigration(for: .init(hostID: nil, roomID: room.id)) ? room.id : nil
                })
            } else {
                Set(resourceStore.sessions.map(\.id))
            }
            resourceStore.retainResources(in: [], roomsWithNotes: roomsWithNotes)
            #expect(Set(resourceStore.sessions.map(\.id)) == [roomA.id, roomB.id])
            return resourceStore.sessions
        }

        // Launch 2: file becomes readable again; restored workspace retains A so its notes survive.
        try #require(chmod(file.path, 0o600) == 0)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .fileBacked(url: file)
        } operation: {
            let store = AgentNotesStore(loadsAsynchronously: true)
            await store.ensureLoaded()
            #expect(store.hasReadableCatalog)
            #expect(store.issue == nil)

            let resourceStore = HostResourceRoomStore()
            resourceStore.restore(capturedRoomsAfterUnreadableLaunch)
            resourceStore.update([paneBInfo])
            let roomsWithNotes = Set(resourceStore.sessions.compactMap { room in
                store.hasNotesOrPendingMigration(for: .init(hostID: nil, roomID: room.id)) ? room.id : nil
            })
            resourceStore.retainResources(in: [], roomsWithNotes: roomsWithNotes)
            store.reconcile(hostID: nil, livePanes: [paneB], resourceRoomIDs: Set(resourceStore.sessions.map(\.id)))
            await store.flushPersistence()

            #expect(store.notes(for: scopeA).map(\.text) == ["Keep in A"])
            #expect(store.notes(for: scopeB).map(\.text) == ["Keep in B"])
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: scopeA).map(\.text) == ["Keep in A"])
            #expect(reloaded.notes(for: scopeB).map(\.text) == ["Keep in B"])

            // Contrast: explicit closure of Room A still cleans up A cleanly once readable.
            resourceStore.remove(roomA.id)
            store.reconcile(hostID: nil, livePanes: [paneB], resourceRoomIDs: Set(resourceStore.sessions.map(\.id)))
            await store.flushPersistence()
            #expect(AgentNotesStore().notes(for: scopeA).isEmpty)
            #expect(AgentNotesStore().notes(for: scopeB).map(\.text) == ["Keep in B"])
        }
    }

    @Test("Inaccessible archive directory rejects same-process overwrites after permissions recover (R19)")
    func inaccessibleArchiveDirectoryBlocksOverwriteAfterPermissionsRecover() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r19-dir-\(UUID().uuidString)", isDirectory: true)
        defer {
            _ = chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        let file = dir.appendingPathComponent("agent-notes.json")
        let roomA = ResourceRoom(id: UUID(), name: "room-a", directory: "/tmp/a")
        let roomB = ResourceRoom(id: UUID(), name: "room-b", directory: "/tmp/b")
        let scopeA = RoomNoteScope(hostID: nil, roomID: roomA.id)
        let scopeB = RoomNoteScope(hostID: nil, roomID: roomB.id)

        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .fileBacked(url: file)
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let seed = AgentNotesStore()
            _ = try seed.save("existing", for: scopeA)
        }

        // Remove directory traversal permission before async startup load.
        try #require(chmod(dir.path, 0o000) == 0)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .fileBacked(url: file)
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_100)
        } operation: {
            let store = AgentNotesStore(loadsAsynchronously: true)
            await store.ensureLoaded()
            #expect(store.isLoaded)
            #expect(store.isArchiveUnreadable)
            #expect(!store.hasReadableCatalog)
            #expect(store.issue != nil)

            // Restore directory permissions in the same process: writes must still be refused
            // so the unparsed archive on disk cannot be overwritten with an empty base.
            try #require(chmod(dir.path, 0o700) == 0)
            let cli = RoomNotesCLIService(store: store, rooms: { [roomA, roomB] }, roomForPane: { _ in nil })
            let reply = await cli.handle(.init(
                id: "create-b",
                method: "notes.create",
                params: ["room": .string(roomB.id.uuidString), "id": .string(UUID().uuidString), "text": .string("new")]
            ))
            #expect(!reply.ok)
            await #expect(throws: AgentNotesStore.NoteError.self) {
                _ = try await store.access(for: scopeB).perform(.save(id: UUID(), text: "new", expectedText: nil))
            }

            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: scopeA).map(\.text) == ["existing"])
            #expect(reloaded.notes(for: scopeB).isEmpty)
        }

        // Contrast: a genuinely missing directory/file still permits first-time note creation.
        let freshDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r19-fresh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: freshDir) }
        let freshFile = freshDir.appendingPathComponent("agent-notes.json")
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .fileBacked(url: freshFile)
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_200)
        } operation: {
            let fresh = AgentNotesStore(loadsAsynchronously: true)
            await fresh.ensureLoaded()
            #expect(fresh.hasReadableCatalog)
            #expect(fresh.issue == nil)
            _ = try await fresh.access(for: scopeB).perform(.save(id: UUID(), text: "first", expectedText: nil))
            #expect(AgentNotesStore().notes(for: scopeB).map(\.text) == ["first"])
        }
    }

    @Test("Viewer first open waits for pending legacy migration and surfaces migration errors (R17)")
    func viewerFirstOpenWaitsForPendingLegacyMigrationAndSurfacesErrors() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        let paneID = UUID()
        let roomID = UUID()
        let scope = RoomNoteScope(hostID: "remote", roomID: roomID)
        let note = AgentNote(id: UUID(), text: "Migrating remote legacy note", createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: 500))
        let original = try legacyArchive([("remote", paneID, [note])])

        // 1. Opening while migration is still writing waits and returns the note on the first call.
        let box1 = LockIsolated<Data?>(original)
        let entered1 = Signal()
        let release1 = Signal()
        let hold1 = LockIsolated(true)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { box1.value },
                save: { data in
                    let shouldHold = hold1.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        entered1.fire()
                        release1.wait()
                    }
                    box1.setValue(data)
                }
            )
        } operation: {
            let store = AgentNotesStore()
            let state = SessionStateMessage(
                pairId: "remote",
                paneStates: ["%1": .init(paneId: "%1", sessionName: "work", workspaceIdentity: .init(serverID: "s", sessionID: roomID, windowID: UUID(), paneID: paneID))],
                workspaceIdentity: .init(hostID: UUID(), serverID: "s"),
                hasAuthoritativePaneSnapshot: true
            )
            store.reconcile(state)
            await Task.detached { entered1.wait() }.value

            // Before migration finishes, collections[scope] is still empty, yet legacyNotesReadyForImport waits.
            #expect(store.notes(for: scope).isEmpty)
            let firstOpen = Task { @MainActor in
                try await store.legacyNotesReadyForImport(for: scope)
            }
            await Task.megaYield()
            release1.fire()

            let imported = try await firstOpen.value
            #expect(imported.map(\.text) == ["Migrating remote legacy note"])
        }

        // 2. If migration fails, legacyNotesReadyForImport throws and preserves the local archive untouched.
        let box2 = LockIsolated<Data?>(original)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { box2.value },
                save: { _ in throw CocoaError(.fileWriteOutOfSpace) }
            )
        } operation: {
            let store = AgentNotesStore()
            store.reconcile(hostID: "remote", livePanes: [.init(serverID: "s", sessionID: roomID, windowID: UUID(), paneID: paneID)])
            await #expect(throws: AgentNotesStore.NoteError.self) {
                _ = try await store.legacyNotesReadyForImport(for: scope)
            }
            #expect(box2.value == original)
        }

        // 3. Unrelated later saves queued on other Rooms must not block Viewer's first import (R20).
        let box3 = LockIsolated<Data?>(original)
        let enteredMigration = Signal()
        let releaseMigration = Signal()
        let enteredLocalSave = Signal()
        let releaseLocalSave = Signal()
        let saveNumber = LockIsolated(0)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { box3.value },
                save: { data in
                    let step = saveNumber.withValue { count -> Int in
                        count += 1
                        return count
                    }
                    if step == 1 {
                        enteredMigration.fire()
                        releaseMigration.wait()
                    } else if step == 2 {
                        enteredLocalSave.fire()
                        releaseLocalSave.wait()
                    }
                    box3.setValue(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            let localScope = RoomNoteScope(hostID: nil, roomID: UUID())
            store.reconcile(
                hostID: "remote",
                livePanes: [.init(serverID: "s", sessionID: roomID, windowID: UUID(), paneID: paneID)]
            )
            await Task.detached { enteredMigration.wait() }.value

            // Queue two unrelated local Room writes directly behind the remote migration.
            let localWrite1 = Task { @MainActor in
                try await store.access(for: localScope).perform(.save(id: UUID(), text: "Local 1", expectedText: nil))
            }
            let localWrite2 = Task { @MainActor in
                try await store.access(for: localScope).perform(.save(id: UUID(), text: "Local 2", expectedText: nil))
            }
            let firstOpen = Task { @MainActor in
                try await store.legacyNotesReadyForImport(for: scope)
            }
            await Task.megaYield()

            // Allow remote migration (save #1) to finish while local write #1 (save #2) stays blocked.
            releaseMigration.fire()
            await Task.detached { enteredLocalSave.wait() }.value

            // Viewer's import readiness must resolve BEFORE releasing the blocked unrelated local write.
            let readyForImport = try await firstOpen.value
            #expect(readyForImport.map(\.text) == ["Migrating remote legacy note"])

            releaseLocalSave.fire()
            _ = try await localWrite1.value
            let finalLocal = try await localWrite2.value
            #expect(Set(finalLocal.map(\.text)) == ["Local 1", "Local 2"])
        }

        // 4. Duplicate same-Host snapshots arriving while migration is draining must not queue
        // a trailing task behind blocked local saves, and unrelated Rooms on that Host must not wait (R20).
        let box4 = LockIsolated<Data?>(original)
        let enteredMig4 = Signal()
        let releaseMig4 = Signal()
        let enteredLocal4 = Signal()
        let releaseLocal4 = Signal()
        let saveNumber4 = LockIsolated(0)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { box4.value },
                save: { data in
                    let step = saveNumber4.withValue { count -> Int in
                        count += 1
                        return count
                    }
                    if step == 1 {
                        enteredMig4.fire()
                        releaseMig4.wait()
                    } else if step == 2 {
                        enteredLocal4.fire()
                        releaseLocal4.wait()
                    }
                    box4.setValue(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            let localScope = RoomNoteScope(hostID: nil, roomID: UUID())
            let otherRemoteScope = RoomNoteScope(hostID: "remote", roomID: UUID())
            let remotePanes = [WorkspacePaneIdentity(serverID: "s", sessionID: roomID, windowID: UUID(), paneID: paneID)]
            let remoteRooms: Set<UUID> = [roomID, otherRemoteScope.roomID]

            store.reconcile(hostID: "remote", livePanes: remotePanes, resourceRoomIDs: remoteRooms)
            await Task.detached { enteredMig4.wait() }.value

            // Queue two unrelated local Room saves behind the in-flight remote migration.
            let localWrite1 = Task { @MainActor in
                try await store.access(for: localScope).perform(.save(id: UUID(), text: "Blocked local 1", expectedText: nil))
            }
            let localWrite2 = Task { @MainActor in
                try await store.access(for: localScope).perform(.save(id: UUID(), text: "Blocked local 2", expectedText: nil))
            }
            await Task.megaYield()

            // Re-deliver the exact same remote catalog while migration is draining and local saves are queued.
            store.reconcile(hostID: "remote", livePanes: remotePanes, resourceRoomIDs: remoteRooms)
            store.reconcile(hostID: "remote", livePanes: remotePanes, resourceRoomIDs: remoteRooms)

            // Another Room on the same remote Host with no pending legacy migration returns immediately.
            let otherRoomNotes = try await store.legacyNotesReadyForImport(for: otherRemoteScope)
            #expect(otherRoomNotes.isEmpty)

            let firstOpen = Task { @MainActor in
                try await store.legacyNotesReadyForImport(for: scope)
            }
            await Task.megaYield()

            // Finish remote migration (save #1) while local write #1 (save #2) remains blocked.
            releaseMig4.fire()
            await Task.detached { enteredLocal4.wait() }.value

            // Must resolve BEFORE releasing the blocked local write.
            let ready = try await firstOpen.value
            #expect(ready.map(\.text) == ["Migrating remote legacy note"])

            releaseLocal4.fire()
            _ = try await localWrite1.value
            let localFinal = try await localWrite2.value
            #expect(Set(localFinal.map(\.text)) == ["Blocked local 1", "Blocked local 2"])
        }

        // 5. Early remote catalog arriving BEFORE async initial load finishes:
        // ordinary Room B (no pending legacy pane notes) must NOT wait for Room A's migration write,
        // while Room A still waits and imports on first open (R20).
        let box5 = LockIsolated<Data?>(original)
        let enteredLoad5 = Signal()
        let releaseLoad5 = Signal()
        let holdLoad5 = LockIsolated(true)
        let enteredMig5 = Signal()
        let releaseMig5 = Signal()
        let holdMig5 = LockIsolated(true)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: {
                    let shouldHold = holdLoad5.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredLoad5.fire()
                        releaseLoad5.wait()
                    }
                    return box5.value
                },
                save: { data in
                    let shouldHold = holdMig5.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredMig5.fire()
                        releaseMig5.wait()
                    }
                    box5.setValue(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore(loadsAsynchronously: true)
            await Task.detached { enteredLoad5.wait() }.value

            let roomB = UUID()
            let paneB = UUID()
            let scopeB = RoomNoteScope(hostID: "remote", roomID: roomB)
            // Deliver complete catalog containing both Room A (has v1 note) and ordinary Room B before load finishes.
            store.reconcile(
                hostID: "remote",
                livePanes: [
                    .init(serverID: "s", sessionID: roomID, windowID: UUID(), paneID: paneID),
                    .init(serverID: "s", sessionID: roomB, windowID: UUID(), paneID: paneB),
                ]
            )
            releaseLoad5.fire()
            await store.ensureLoaded()
            await Task.detached { enteredMig5.wait() }.value

            // Room B has no pending legacy notes and must resolve BEFORE Room A's migration write finishes.
            let notesB = try await store.legacyNotesReadyForImport(for: scopeB)
            #expect(notesB.isEmpty)

            // Room A still waits for its pinned migration write and returns the note on first open.
            let openA = Task { @MainActor in
                try await store.legacyNotesReadyForImport(for: scope)
            }
            await Task.megaYield()
            releaseMig5.fire()
            let notesA = try await openA.value
            #expect(notesA.map(\.text) == ["Migrating remote legacy note"])
        }

        // 6. Early remote catalog with NO pending legacy pane notes at all (only pruning a closed Room C):
        // ordinary Room B must NOT wait for Room C's cleanup write (R20).
        let closedRoomC = RoomNoteScope(hostID: "remote", roomID: UUID())
        let seedV2Box = RoomNotesStorageClient.inMemory()
        let v2WithClosedC = try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = seedV2Box
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let writer = AgentNotesStore()
            _ = try writer.save("Stale closed room note", for: closedRoomC)
            return try #require(try seedV2Box.load())
        }

        let box6 = LockIsolated<Data?>(v2WithClosedC)
        let enteredLoad6 = Signal()
        let releaseLoad6 = Signal()
        let holdLoad6 = LockIsolated(true)
        let enteredCleanup6 = Signal()
        let releaseCleanup6 = Signal()
        let holdCleanup6 = LockIsolated(true)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: {
                    let shouldHold = holdLoad6.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredLoad6.fire()
                        releaseLoad6.wait()
                    }
                    return box6.value
                },
                save: { data in
                    let shouldHold = holdCleanup6.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredCleanup6.fire()
                        releaseCleanup6.wait()
                    }
                    box6.setValue(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore(loadsAsynchronously: true)
            await Task.detached { enteredLoad6.wait() }.value

            let roomB = UUID()
            let paneB = UUID()
            let scopeB = RoomNoteScope(hostID: "remote", roomID: roomB)
            // Deliver early catalog with live Room B (omitting closedRoomC) before load finishes.
            store.reconcile(
                hostID: "remote",
                livePanes: [.init(serverID: "s", sessionID: roomB, windowID: UUID(), paneID: paneB)]
            )
            releaseLoad6.fire()
            await store.ensureLoaded()
            await Task.detached { enteredCleanup6.wait() }.value

            // Room B must return immediately without waiting for closedRoomC's cleanup write.
            let notesB = try await store.legacyNotesReadyForImport(for: scopeB)
            #expect(notesB.isEmpty)

            releaseCleanup6.fire()
            await store.flushPersistence()
            #expect(store.notes(for: closedRoomC).isEmpty)
        }
    }

    @Test("Mac Viewer blocks remote move of unmigrated legacy panes and preserves Room attribution across restart (R15)")
    func remoteViewerMoveGateAndCrossRestartMigrationPreserveOriginalRoom() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r15-remote-\(UUID().uuidString)", isDirectory: true)
        defer {
            _ = chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        let viewerFile = dir.appendingPathComponent("agent-notes.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let pairID = "remote-pair"
        let roomA = UUID()
        let roomB = UUID()
        let paneP = UUID()
        let paneQ = UUID()
        let paneR = UUID()
        let noteFromA = AgentNote(id: UUID(), text: "from A", createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: 200))
        let v1Bytes = try legacyArchive([(pairID, paneP, [noteFromA])])
        try v1Bytes.write(to: viewerFile, options: .atomic)
        try #require(chmod(dir.path, 0o500) == 0)

        let viewerPrefs = PreferencesService.inMemory()
        let hostStorage = RoomNotesStorageClient.inMemory()
        let hostStore = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = hostStorage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            AgentNotesStore()
        }

        // Launch 1: Viewer's archive directory is read-only (0500), so migration fails continuously.
        try await withDependencies {
            $0[PreferencesService.self] = viewerPrefs
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomNotesStorageClient.self] = .fileBacked(url: viewerFile)
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            await coordinator.agentNotes.ensureLoaded()
            coordinator.agentNotes.reconcile(
                hostID: pairID,
                livePanes: [
                    .init(serverID: "s", sessionID: roomA, windowID: UUID(), paneID: paneP),
                    .init(serverID: "s", sessionID: roomA, windowID: UUID(), paneID: paneQ),
                    .init(serverID: "s", sessionID: roomB, windowID: UUID(), paneID: paneR),
                ]
            )
            await coordinator.agentNotes.flushPersistence()

            #expect(coordinator.agentNotes.hasReadableCatalog)
            #expect(coordinator.agentNotes.issue != nil)
            #expect(coordinator.agentNotes.hasPendingLegacyMigration(forPaneID: paneP, hostID: pairID))
            #expect(!coordinator.agentNotes.hasPendingLegacyMigration(forPaneID: paneQ, hostID: pairID))

            // Viewer blocks moving pane P (menu/drag/send) while allowing unrelated pane Q.
            #expect(coordinator.remoteAgentTabMoveBlockReason(paneID: paneP, pairID: pairID) != nil)
            #expect(coordinator.remoteAgentTabMoveBlockReason(paneID: paneQ, pairID: pairID) == nil)
            let moveP = MoveAgentTab(
                hostID: UUID(),
                paneID: "%0",
                source: .init(serverID: "s", sessionID: roomA, windowID: UUID(), paneID: paneP),
                destination: .room(roomB)
            )
            await #expect(throws: ViewerRelayClientError.self) {
                try await coordinator.moveRemoteAgentTab(moveP, pairID: pairID)
            }
        }

        // Launch 2: Another device moved pane P from A to B while Viewer was read-only;
        // Viewer restarts with writable directory and receives post-move snapshot (A and B both live).
        try #require(chmod(dir.path, 0o700) == 0)
        try await withDependencies {
            $0[PreferencesService.self] = viewerPrefs
            $0[RoomNotesStorageClient.self] = .fileBacked(url: viewerFile)
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_100)
        } operation: {
            let restartedViewer = AgentNotesStore(loadsAsynchronously: true)
            await restartedViewer.ensureLoaded()
            restartedViewer.reconcile(
                hostID: pairID,
                livePanes: [
                    .init(serverID: "s", sessionID: roomA, windowID: UUID(), paneID: paneQ),
                    .init(serverID: "s", sessionID: roomB, windowID: UUID(), paneID: paneP),
                    .init(serverID: "s", sessionID: roomB, windowID: UUID(), paneID: paneR),
                ]
            )
            await restartedViewer.flushPersistence()

            let viewerScopeA = RoomNoteScope(hostID: pairID, roomID: roomA)
            let viewerScopeB = RoomNoteScope(hostID: pairID, roomID: roomB)
            #expect(restartedViewer.issue == nil)
            #expect(viewerPrefs.data(AgentNotesStore.legacyPaneTargetsKey) == nil)

            // Opening B first must find zero legacy notes and must NOT import anything into Host's B.
            let legacyForB = try await restartedViewer.legacyNotesReadyForImport(for: viewerScopeB)
            #expect(legacyForB.isEmpty)
            #expect(hostStore.notes(for: .init(hostID: nil, roomID: roomB)).isEmpty)

            // Opening A imports "from A" into Host's A and removes Viewer's local copy cleanly.
            let legacyForA = try await restartedViewer.legacyNotesReadyForImport(for: viewerScopeA)
            #expect(legacyForA.map(\.text) == ["from A"])
            _ = try await hostStore.applyAsync(.importLegacy(legacyForA), for: .init(hostID: nil, roomID: roomA))
            try await restartedViewer.removeImportedAsync(legacyForA, for: viewerScopeA)

            // Verify both reloaded stores: only Host's A has "from A"; Host's B and Viewer's A/B are empty.
            let reloadedViewer = AgentNotesStore()
            #expect(reloadedViewer.notes(for: viewerScopeA).isEmpty)
            #expect(reloadedViewer.notes(for: viewerScopeB).isEmpty)
            #expect(hostStore.notes(for: .init(hostID: nil, roomID: roomA)).map(\.text) == ["from A"])
            #expect(hostStore.notes(for: .init(hostID: nil, roomID: roomB)).isEmpty)
        }
    }

    @Test("Coexisting v1 legacy pane and v2 Room archives deduplicate by note ID and keep other Rooms writable (R18)")
    func coexistingLegacyPaneAndRoomArchivesDeduplicateByIDAndKeepOtherRoomsWritable() async throws {
        let paneID = UUID()
        let roomA = RoomNoteScope(hostID: nil, roomID: UUID())
        let roomB = RoomNoteScope(hostID: nil, roomID: UUID())
        let sharedID = UUID()
        let v1OnlyID = UUID()

        // Seed v2 file with newer version of `sharedID` in Room A.
        let seedBox = RoomNotesStorageClient.inMemory()
        let v2FileBytes = try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = seedBox
            $0.date.now = Date(timeIntervalSince1970: 2_000)
        } operation: {
            let writer = AgentNotesStore()
            _ = try writer.apply(.save(id: sharedID, text: "Newer in v2 file", expectedText: nil), for: roomA)
            return try #require(try seedBox.load())
        }

        // Seed coexisting v1 UserDefaults archive with older `sharedID` + distinct `v1OnlyID` under `paneID`.
        let v1Bytes = try legacyArchive([(
            nil,
            paneID,
            [
                AgentNote(id: sharedID, text: "Older in v1", createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: 1_000)),
                AgentNote(id: v1OnlyID, text: "Distinct v1 note", createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: 1_500)),
            ]
        )])

        let prefs = PreferencesService.inMemory()
        prefs.setData(v1Bytes, AgentNotesStore.storageKey)
        let storage = RoomNotesStorageClient.inMemory(v2FileBytes)

        try await withDependencies {
            $0[PreferencesService.self] = prefs
            $0[RoomNotesStorageClient.self] = storage
            $0.date.now = Date(timeIntervalSince1970: 3_000)
        } operation: {
            let store = AgentNotesStore()
            #expect(store.issue == nil)

            store.reconcile(
                hostID: nil,
                livePanes: [.init(serverID: "s", sessionID: roomA.roomID, windowID: UUID(), paneID: paneID)],
                resourceRoomIDs: [roomA.roomID, roomB.roomID]
            )
            await store.flushPersistence()
            #expect(store.issue == nil)
            #expect(store.notes(for: roomA).map(\.text) == ["Newer in v2 file", "Distinct v1 note"])

            // Unrelated Room B must remain writable after deduplicated migration.
            let notesB = try await store.access(for: roomB).perform(.save(id: UUID(), text: "Room B stays writable", expectedText: nil))
            #expect(notesB.map(\.text) == ["Room B stays writable"])

            let reloaded = AgentNotesStore()
            #expect(reloaded.issue == nil)
            #expect(reloaded.notes(for: roomA).map(\.text) == ["Newer in v2 file", "Distinct v1 note"])
            #expect(reloaded.notes(for: roomB).map(\.text) == ["Room B stays writable"])
        }
    }

    @Test("Only a confirmed tmux catalog can trigger note cleanup")
    func authoritativeCatalog() async {
        await withDependencies {
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running".utf8))
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let service = TmuxService(tmuxPath: "/usr/bin/true")
            let changes = LockIsolated(0)
            service.setPanesChangedHandler { changes.withValue { $0 += 1 } }
            #expect(!service.hasAuthoritativePaneSnapshot)
            #expect(!HostRoomStateSnapshot.isAuthoritative([:], tmux: service))
            await service.refreshPanes()
            #expect(service.hasAuthoritativePaneSnapshot)
            #expect(HostRoomStateSnapshot.isAuthoritative([:], tmux: service))
            await Task.megaYield()
            #expect(changes.value == 1)
            await service.refreshPanes()
            await Task.megaYield()
            #expect(changes.value == 1)
            #expect(!HostRoomStateSnapshot.isAuthoritative(["%1": .init(paneId: "%1")], tmux: service))
            service.configure(tmuxPath: "/nonexistent/ctrlx-tmux", socketPath: nil)
            await service.refreshPanes()
            #expect(!service.hasAuthoritativePaneSnapshot)
            #expect(!HostRoomStateSnapshot.isAuthoritative([:], tmux: service))
        }
    }

    @Test("Remote snapshot callbacks retain notes until their terminal catalog is confirmed", arguments: [nil, false, true] as [Bool?])
    func remoteSnapshot(confirmed: Bool?) async throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0[SecretsService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let notes = AgentNotesStore()
            let remote = RoomNoteScope(hostID: "remote", roomID: UUID())
            let other = RoomNoteScope(hostID: "other", roomID: remote.roomID)
            let local = RoomNoteScope(hostID: nil, roomID: remote.roomID)
            for scope in [remote, other, local] {
                try notes.save("Keep", for: scope)
            }
            let original = try storage.load()
            let manager = try await ViewerConnectionManager()
            let sessions = RoomStore()
            manager.onSessionState = { sessions.handleStateUpdate($0) }
            AppCoordinator.wireAgentNotes(on: manager, into: notes)
            let receive = try #require(manager.onSessionState)
            let state = SessionStateMessage(
                pairId: "remote", paneStates: [:], workspaceIdentity: .init(hostID: UUID(), serverID: nil),
                hasAuthoritativePaneSnapshot: confirmed
            )
            let available = notes.availability(for: remote)
            try receive(JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)))
            await notes.flushPersistence()
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: remote).isEmpty == (confirmed == true))
            #expect(available() == (confirmed != true))
            if confirmed != true {
                #expect(try storage.load() == original)
            }
            #expect(reloaded.notes(for: other).first?.text == "Keep")
            #expect(reloaded.notes(for: local).first?.text == "Keep")
            #expect(sessions.sessionSnapshotIDsByHost["remote"] != nil)
        }
    }

    @Test("A confirmed snapshot must include every discovered pane with its current identity")
    func matchingCatalog() async {
        let identity = WorkspacePaneIdentity(serverID: "100:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let line = [
            "%5", "work", "0", "0", "codex", "/tmp", "80", "24", "1", "codex", "layout", "Agent", "1", "", "", "",
            "@1", identity.serverID, identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString, "$1",
        ].joined(separator: String(PaneInfo.fieldSeparator))
        await withDependencies {
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                ProcessResult(exitCode: 0, stdout: arguments.contains("list-panes") ? Data(line.utf8) : Data(), stderr: Data())
            }
        } operation: {
            let tmux = TmuxService(tmuxPath: "/usr/bin/true")
            await tmux.refreshPanes()
            let pane = PaneState(paneId: "%5", workspaceIdentity: identity)
            #expect(HostRoomStateSnapshot.isAuthoritative(["%5": pane], tmux: tmux))
            #expect(!HostRoomStateSnapshot.isAuthoritative([:], tmux: tmux))
            #expect(!HostRoomStateSnapshot.isAuthoritative(["%5": .init(paneId: "%5")], tmux: tmux))
        }
    }

    @Test("The native note editor focuses at end by default, supports Cmd+C without selection, and keeps Escape local", arguments: [false, true])
    func textSelection(selectOnFocus: Bool) async {
        await withMainSerialExecutor {
            var copied: RoomNoteContent?
            var copyNotified = 0
            await withDependencies {
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
            } operation: {
                _ = NSApplication.shared
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let editor = AgentNoteNativeTextView(frame: .init(x: 0, y: 0, width: 500, height: 300))
                let text = "中文 👩🏽‍💻\nsecond line"
                editor.string = text
                editor.selectOnFocus = selectOnFocus
                var escaped = false
                editor.onEscape = { escaped = true }
                editor.onCopyNote = { copyNotified += 1 }
                window.contentView = editor
                defer { window.contentView = nil
                    window.close()
                }
                await Task.megaYield()
                #expect(window.firstResponder === editor)
                let length = (text as NSString).length
                if selectOnFocus {
                    #expect(editor.selectedRange() == NSRange(location: 0, length: length))
                    #expect(copied == nil)
                    // Cmd+C on auto-selected full note copies the entire note and notifies feedback.
                    editor.copy(nil)
                    #expect(copied?.plainText == text)
                    #expect(copyNotified == 1)
                    // Selecting a substring copies only that substring without whole-note feedback.
                    editor.setSelectedRange(NSRange(location: 0, length: 2))
                    editor.copy(nil)
                    #expect(copied?.plainText == "中文")
                    #expect(copyNotified == 1)
                } else {
                    #expect(editor.selectedRange() == NSRange(location: length, length: 0))
                    // Cmd+C with empty selection copies the entire note and notifies feedback.
                    editor.copy(nil)
                    #expect(copied?.plainText == text)
                    #expect(copyNotified == 1)
                    // Selecting a substring copies only that substring.
                    editor.setSelectedRange(NSRange(location: 0, length: 2))
                    editor.copy(nil)
                    #expect(copied?.plainText == "中文")
                    #expect(copyNotified == 1)
                }
                editor.cancelOperation(nil)
                #expect(escaped)
            }
        }
    }

    enum CloseReason: CaseIterable, Sendable { case panel, hostDisconnected, transportInterrupted, terminalClosed, anotherTabRemains, resourcesRemain }

    @Test("A failed remote save retains the draft and retries with the same note identity")
    func remoteDraftRetry() async throws {
        try await withMainSerialExecutor {
            _ = NSApplication.shared
            var closeRequest: ((Bool) async -> Bool)?
            var closed = false
            var shouldFail = true
            var saved: [RoomNote] = []
            var sentIDs: [UUID] = []
            let access = RoomNotesAccess(revision: { nil }) { operation in
                switch operation {
                case .list: return saved
                case let .save(id, text, _):
                    sentIDs.append(id)
                    if shouldFail {
                        throw AgentNotesStore.NoteError("Host disconnected")
                    }
                    saved = [.init(id: id, text: text, createdAt: .distantPast, updatedAt: .distantPast)]
                    return saved
                default: Issue.record("Unexpected note operation")
                    return saved
                }
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(access: access, title: "Remote Room", newNote: true, registerClose: { closeRequest = $0 }, close: { closed = true }))
            window.contentView = host
            defer { closeRequest = nil
                window.contentView = nil
                window.close()
            }
            host.layoutSubtreeIfNeeded()
            await Task.megaYield()
            func editor(in view: NSView) -> AgentNoteNativeTextView? {
                (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap { editor(in: $0) }.first
            }
            let textView = try #require(editor(in: host))
            textView.insertText("Keep this thought", replacementRange: .init(location: 0, length: 0))
            await Task.megaYield()
            let finish = try #require(closeRequest)
            #expect(await finish(false) == false)
            #expect(!closed)
            #expect(textView.string == "Keep this thought")
            shouldFail = false
            #expect(await finish(false))
            #expect(closed)
            #expect(saved.map(\.text) == ["Keep this thought"])
            #expect(sentIDs.count == 2 && Set(sentIDs).count == 1)
        }
    }

    @Test("Closing a tab keeps the Room draft; confirmed Room closure prevents resurrection", arguments: CloseReason.allCases)
    func draftLifecycle(reason: CloseReason) async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                let store = AgentNotesStore()
                let scope = RoomNoteScope(hostID: "remote", roomID: UUID())
                let manager = try await ViewerConnectionManager()
                let sessions = RoomStore()
                manager.onSessionState = { sessions.handleStateUpdate($0) }
                manager.onHostDisconnected = { sessions.clearRooms(for: $0) }
                manager.onTransportInterrupted = { sessions.clearRooms(for: $0) }
                AppCoordinator.wireAgentNotes(on: manager, into: store)
                let receive = try #require(manager.onSessionState)
                let identity = WorkspacePaneIdentity(serverID: "100:1", sessionID: scope.roomID, windowID: UUID(), paneID: UUID())
                let state = SessionStateMessage(
                    pairId: "remote", paneStates: ["%1": .init(paneId: "%1", sessionName: "work", workspaceIdentity: identity)],
                    workspaceIdentity: .init(hostID: UUID(), serverID: identity.serverID), hasAuthoritativePaneSnapshot: true
                )
                receive(state)
                let available = store.availability(for: scope)
                var closeRequest: ((Bool) async -> Bool)?
                var closed = false
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope), title: "Fixture Room", newNote: true,
                    registerClose: { closeRequest = $0 }, close: { closed = true }
                ))
                window.contentView = host
                defer {
                    closeRequest = nil
                    window.contentView = nil
                    window.close()
                }
                host.layoutSubtreeIfNeeded()
                await Task.megaYield()
                func editor(in view: NSView) -> AgentNoteNativeTextView? {
                    if let editor = view as? AgentNoteNativeTextView {
                        return editor
                    }
                    return view.subviews.lazy.compactMap { editor(in: $0) }.first
                }
                let textView = try #require(editor(in: host))
                #expect(window.firstResponder === textView)
                #expect((textView.enclosingScrollView?.contentSize.height ?? 0) > 200)
                #expect((textView.textContainer?.containerSize.width ?? 0) > 200)
                textView.insertText("  A pasted thought 👩🏽‍💻\n", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                switch reason {
                case .panel: break
                case .hostDisconnected: await manager.onHostDisconnected?("remote")
                case .transportInterrupted: await manager.onTransportInterrupted?("remote")
                case .terminalClosed:
                    receive(SessionStateMessage(pairId: "remote", paneStates: [:], workspaceIdentity: state.workspaceIdentity, hasAuthoritativePaneSnapshot: true))
                case .anotherTabRemains:
                    let replacement = WorkspacePaneIdentity(serverID: identity.serverID, sessionID: scope.roomID, windowID: UUID(), paneID: UUID())
                    receive(SessionStateMessage(pairId: "remote", paneStates: ["%2": .init(paneId: "%2", sessionName: "work", workspaceIdentity: replacement)], workspaceIdentity: state.workspaceIdentity, hasAuthoritativePaneSnapshot: true))
                case .resourcesRemain:
                    receive(SessionStateMessage(pairId: "remote", paneStates: [:], workspaceIdentity: state.workspaceIdentity, hasAuthoritativePaneSnapshot: true, independentResources: .init(rooms: [.init(id: scope.roomID, name: "work", directory: "/tmp")])))
                }
                let paneClosed = reason == .terminalClosed
                #expect(available() == !paneClosed)
                if reason != .panel, reason != .anotherTabRemains {
                    #expect(sessions.windows(for: "remote").isEmpty)
                }
                let finish = try #require(closeRequest)
                _ = await finish(false)
                #expect(closed)
                #expect(store.notes(for: scope).map(\.text) == (paneClosed ? [] : ["  A pasted thought 👩🏽‍💻\n"]))
                if !paneClosed {
                    receive(state)
                }
                #expect(AgentNotesStore().notes(for: scope).map(\.text) == (paneClosed ? [] : ["  A pasted thought 👩🏽‍💻\n"]))
            }
        }
    }

    @Test("Render the note-card grid in an isolated native view", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_AGENT_NOTES_PREVIEW"] != nil))
    func renderPreview() throws {
        _ = NSApplication.shared
        let texts = ["接下来要做\n\n把交互再打磨一点。\n让记录一个想法像呼吸一样轻。", "常用命令\n\ngit status --short\nswift test", "一段灵感\n\n卡片在网格中清晰展开，\n无遮挡无翻页。", "下次继续\n\n记得检查保存后的反馈。", "给未来的自己\n\n保持简单。\n先把重要的一件事做好。"]
        let preview = VStack(alignment: .leading, spacing: 16) {
            Text("Room Notes").font(.title2.bold()).padding(.horizontal, 24)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                ForEach(Array(texts.enumerated()), id: \.offset) { index, text in
                    AgentNoteCard(note: .init(.init(id: UUID(), text: text, createdAt: .now, updatedAt: .now)), colorIndex: index, selected: index == 2, thumbnail: { _ in nil })
                }
            }
            .padding(.horizontal, 24)
            Spacer()
            Text("⌘N 新建便签    ⌘J 打开列表    Esc 保存并关闭").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 24)
        }
        .padding(.vertical, 24).frame(width: 880, height: 520)
        .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .light)
        let host = NSHostingView(rootView: preview)
        host.frame = .init(x: 0, y: 0, width: 880, height: 520)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        let output = try #require(ProcessInfo.processInfo.environment["CTRLX_AGENT_NOTES_PREVIEW"])
        try data.write(to: URL(fileURLWithPath: output))
    }
}
