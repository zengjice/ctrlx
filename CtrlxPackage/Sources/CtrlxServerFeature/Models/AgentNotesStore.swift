import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import Observation

/// Local notes follow a persistent room across tabs, renames and workbench windows.
struct RoomNoteScope: Codable, Hashable, Sendable {
    let hostID: String?
    let roomID: UUID
}

typealias AgentNote = RoomNote

@MainActor @Observable
final class AgentNotesStore {
    private struct RoomCatalog {
        let revision = UUID()
        let rooms: Set<UUID>
    }

    private struct Collection: Codable {
        let scope: RoomNoteScope
        var notes: [AgentNote]
        var importedIDs: Set<UUID>?
    }

    private struct LegacyScope: Codable, Hashable {
        let hostID: String?
        let paneID: UUID
    }

    private struct LegacyCollection: Codable {
        let scope: LegacyScope
        var notes: [AgentNote]
    }

    private struct LegacyArchive: Decodable {
        var collections: [LegacyCollection]
    }

    private struct ArchiveVersion: Decodable {
        let version: Int
    }

    private struct Archive: Codable {
        let version: Int
        var collections: [Collection]
        var pendingPaneCollections: [LegacyCollection]?
    }

    private struct Snapshot {
        let scope: RoomNoteScope
        let revision: UUID
        let data: Data
        var lastRead: Date
    }

    private struct ImportKey: Hashable {
        let senderID: String
        let transferID: UUID
    }

    private struct PendingImport {
        let scope: RoomNoteScope
        let total: Int
        let contentWrite: Bool
        var data: Data
        var lastWrite: Date
    }

    @ObservationIgnored private var snapshots: [RoomNoteScope: Snapshot] = [:]
    @ObservationIgnored private var changeSnapshots: [ImportKey: Snapshot] = [:]
    @ObservationIgnored private var pendingImports: [ImportKey: PendingImport] = [:]
    @ObservationIgnored private let readCache = RoomNotesReadCache()

    static let storageKey = "agentNotes.v1"
    private(set) var revision = UUID()
    private(set) var issue: String?
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var importedIDs: [RoomNoteScope: Set<UUID>] = [:]
    private var collections: [RoomNoteScope: [AgentNote]] = [:]
    @ObservationIgnored private var pendingPaneNotes: [LegacyScope: [AgentNote]] = [:]
    @ObservationIgnored private var roomCatalogs: [String?: RoomCatalog] = [:]
    @ObservationIgnored @Dependency(PreferencesService.self) private var preferences
    @ObservationIgnored @Dependency(\.date.now) private var now

    init() {
        guard let data = preferences.data(Self.storageKey) else { return }
        do {
            let decoder = JSONDecoder()
            let version = try decoder.decode(ArchiveVersion.self, from: data).version
            let archive: Archive
            switch version {
            case 1:
                let legacy = try decoder.decode(LegacyArchive.self, from: data)
                archive = Archive(version: 2, collections: [], pendingPaneCollections: legacy.collections)
            case 2,
                 3,
                 4,
                 5,
                 6:
                archive = try decoder.decode(Archive.self, from: data)
            default:
                throw NoteError("These notes were saved by a newer version of CtrlX.")
            }
            for collection in archive.collections {
                guard
                    collections[collection.scope] == nil,
                    Set(collection.notes.map(\.id)).count == collection.notes.count else {
                    throw NoteError("The saved notes contain duplicate entries.")
                }
                collections[collection.scope] = collection.notes
                importedIDs[collection.scope] = collection.importedIDs
            }
            for collection in archive.pendingPaneCollections ?? [] {
                guard
                    pendingPaneNotes[collection.scope] == nil,
                    Set(collection.notes.map(\.id)).count == collection.notes.count else {
                    throw NoteError("The saved notes contain duplicate entries.")
                }
                pendingPaneNotes[collection.scope] = collection.notes
            }
        } catch {
            self.collections = [:]
            self.pendingPaneNotes = [:]
            self.issue = "Saved notes could not be read. The original data has been kept. \(error.localizedDescription)"
        }
    }

    func notes(for scope: RoomNoteScope) -> [AgentNote] {
        collections[scope] ?? []
    }

    /// A captured editor remains valid until a later confirmed catalog closes its room.
    func availability(for scope: RoomNoteScope) -> @MainActor () -> Bool {
        let openedAt = roomCatalogs[scope.hostID]?.revision
        return { [weak self] in
            guard let catalog = self?.roomCatalogs[scope.hostID] else { return true }
            return catalog.revision == openedAt || catalog.rooms.contains(scope.roomID)
        }
    }

    func reconcile(_ state: SessionStateMessage) {
        guard
            state.hasAuthoritativePaneSnapshot == true, state.workspaceIdentity != nil,
            state.paneStates.values.allSatisfy({ $0.workspaceIdentity != nil }) else { return }
        reconcile(
            hostID: state.pairId, livePanes: state.paneStates.values.compactMap(\.workspaceIdentity),
            resourceRoomIDs: Set(state.independentResources?.rooms.map(\.id) ?? [])
        )
    }

    @discardableResult
    func save(_ text: String, id: UUID? = nil, for scope: RoomNoteScope) throws -> UUID? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var notes = notes(for: scope)
        let note: AgentNote
        if let id {
            guard let index = notes.firstIndex(where: { $0.id == id }) else { throw NoteError("This note was deleted. Open the notes list again.") }
            var existing = notes.remove(at: index)
            guard existing.richContent == nil else { throw NoteError("Update CtrlX to edit notes with images.") }
            existing.text = text
            existing.updatedAt = now
            note = existing
        } else {
            note = .init(id: UUID(), text: text, createdAt: now, updatedAt: now)
        }
        notes.insert(note, at: 0)
        var updated = collections
        updated[scope] = notes
        try commit(updated)
        return note.id
    }

    func delete(_ id: UUID, for scope: RoomNoteScope) throws {
        var updated = collections
        updated[scope]?.removeAll { $0.id == id }
        if updated[scope]?.isEmpty == true {
            updated.removeValue(forKey: scope)
        }
        try commit(updated)
    }

    /// Only call with a complete, current room catalog; disconnects are not closes.
    func reconcile(hostID: String?, livePanes: [WorkspacePaneIdentity], resourceRoomIDs: Set<UUID> = []) {
        let rooms = Set(livePanes.map(\.sessionID)).union(resourceRoomIDs)
        pruneTransfers()
        snapshots = snapshots.filter { $0.key.hostID != hostID || rooms.contains($0.key.roomID) }
        pendingImports = pendingImports.filter { $0.value.scope.hostID != hostID || rooms.contains($0.value.scope.roomID) }
        roomCatalogs[hostID] = RoomCatalog(rooms: rooms)
        var updated = collections.filter { $0.key.hostID != hostID || rooms.contains($0.key.roomID) }
        var pending = pendingPaneNotes
        let paneRooms = Dictionary(grouping: livePanes, by: \.paneID).compactMapValues { identities -> UUID? in
            let rooms = Set(identities.map(\.sessionID))
            return rooms.count == 1 ? rooms.first : nil
        }
        for (scope, notes) in pendingPaneNotes where scope.hostID == hostID {
            guard let roomID = paneRooms[scope.paneID] else { continue }
            let destination = RoomNoteScope(hostID: hostID, roomID: roomID)
            updated[destination, default: []].append(contentsOf: notes)
            updated[destination]?.sort {
                if $0.updatedAt != $1.updatedAt {
                    return $0.updatedAt > $1.updatedAt
                }
                return $0.id.uuidString < $1.id.uuidString
            }
            pending.removeValue(forKey: scope)
        }
        let imports = importedIDs.filter { $0.key.hostID != hostID || rooms.contains($0.key.roomID) }
        guard updated != collections || pending != pendingPaneNotes || imports != importedIDs else { return }
        do { try commit(updated, pending: pending, imports: imports) }
        catch { issue = error.localizedDescription }
    }

    func access(for scope: RoomNoteScope) -> RoomNotesAccess {
        let available = availability(for: scope)
        let apply: (ManageRoomNotes.Operation) throws -> [RoomNote] = { operation in
            guard available() else { throw NoteError("This Room was closed.") }
            return try self.apply(operation, for: scope)
        }
        return .init(revision: { self.revision }, isAvailable: available, update: { operation, _ in
            try (apply(operation), self.revision)
        }) { try apply($0) }
    }

    func handleRequest(_ request: ManageRoomNotes, senderID: String) async throws -> RoomNotesReply {
        try RoomNotesWire.validate(request)
        if let issue {
            throw NoteError(issue)
        }
        let scope = RoomNoteScope(hostID: nil, roomID: request.roomID)
        let data: Data
        let offset: Int
        switch request.operation {
        case let .catalog(pageOffset, expectedRevision):
            let version = revision
            guard expectedRevision == nil || expectedRevision == version else {
                throw NoteError("Notes changed during loading. Refresh Notes to load the current list.")
            }
            data = try await readCache.catalog(notes(for: scope), roomID: scope.roomID, revision: version)
            guard revision == version else { throw NoteError("Notes changed during loading. Refresh Notes to load the current list.") }
            offset = pageOffset
        case let .content(id, contentID, pageOffset):
            guard let note = notes(for: scope).first(where: { $0.id == id }) else { throw NoteError("This note was deleted. Open the notes list again.") }
            data = try await readCache.content(note.content, id: contentID)
            guard notes(for: scope).first(where: { $0.id == id })?.content == note.content else {
                throw NoteError("This note changed. Reopen it from the notes list.")
            }
            offset = pageOffset
        case let .thumbnail(id, imageID):
            guard let image = notes(for: scope).first(where: { $0.id == id })?.content.images.first else {
                throw NoteError("This note image changed. Refresh Notes to try again.")
            }
            let thumbnail = try await readCache.thumbnail(image, id: imageID)
            guard notes(for: scope).first(where: { $0.id == id })?.content.images.first == image else {
                throw NoteError("This note image changed. Refresh Notes to try again.")
            }
            return .thumbnail(imageID: imageID, image: thumbnail)
        default:
            return try handle(request, senderID: senderID)
        }
        guard offset >= 0, offset < data.count else { throw NoteError("Invalid notes page. Refresh Notes to try again.") }
        let end = min(data.count, offset + RoomNotesWire.chunkBytes)
        return .chunk(.init(revision: revision, offset: offset, total: data.count, data: data.subdata(in: offset..<end)))
    }

    /// Validate the wire request before changing storage. Writes return a small
    /// acknowledgement; collection bodies travel only through snapshot chunks.
    func handle(_ request: ManageRoomNotes, senderID: String) throws -> RoomNotesReply {
        try RoomNotesWire.validate(request)
        if let issue {
            throw NoteError(issue)
        }
        pruneTransfers()
        let scope = RoomNoteScope(hostID: nil, roomID: request.roomID)
        switch request.operation {
        case .catalog,
             .content,
             .thumbnail:
            throw NoteError("Use the asynchronous notes reader to read note summaries and content.")
        case .list:
            return try snapshot(for: scope, offset: 0, expectedRevision: nil)
        case let .synchronize(knownContentIDs):
            guard
                knownContentIDs.count <= RoomNotesWire.maximumKnownContentIDs,
                changeSnapshots.keys.filter({ $0.senderID == senderID }).count < 8 else { throw NoteError("Too many notes readers. Refresh Notes to try again.") }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(notes(for: scope).map { RoomNoteChange(note: $0, knownContentID: knownContentIDs[$0.id]) })
            let id = UUID()
            let key = ImportKey(senderID: senderID, transferID: id)
            changeSnapshots[key] = Snapshot(scope: scope, revision: revision, data: data, lastRead: now)
            return try changePage(for: scope, senderID: senderID, snapshotID: id, offset: 0, expectedRevision: revision)
        case let .readChanges(offset, expectedRevision, snapshotID):
            return try changePage(for: scope, senderID: senderID, snapshotID: snapshotID, offset: offset, expectedRevision: expectedRevision)
        case let .read(offset, revision):
            return try snapshot(for: scope, offset: offset, expectedRevision: revision)
        case let .importChunk(transferID, offset, total, data),
             let .writeChunk(transferID, offset, total, data):
            let contentWrite: Bool
            if case .writeChunk = request.operation {
                contentWrite = true
            } else {
                contentWrite = false
            }
            guard
                total > 0, offset >= 0, offset < total,
                !data.isEmpty, data.count <= RoomNotesWire.chunkBytes,
                data.count <= total - offset,
                !contentWrite || total <= RoomNotesWire.maximumContentWriteBytes else { throw NoteError("Invalid notes transfer chunk.") }
            let key = ImportKey(senderID: senderID, transferID: transferID)
            if offset == 0 {
                guard pendingImports[key] != nil || pendingImports.keys.filter({ $0.senderID == senderID }).count < 8 else {
                    throw NoteError("Too many notes transfers. Please retry shortly.")
                }
                pendingImports[key] = .init(scope: scope, total: total, contentWrite: contentWrite, data: Data(), lastWrite: now)
            }
            guard
                var transfer = pendingImports.removeValue(forKey: key), transfer.scope == scope,
                transfer.total == total, transfer.contentWrite == contentWrite, transfer.data.count == offset else {
                throw NoteError("The notes transfer expired or changed. Retry to keep transferring your local notes.")
            }
            transfer.data.append(data)
            transfer.lastWrite = now
            if transfer.data.count == total {
                pendingImports.removeValue(forKey: key)
                if contentWrite {
                    let operation = try JSONDecoder().decode(ManageRoomNotes.Operation.self, from: transfer.data)
                    switch operation {
                    case .saveContent,
                         .savePatch: break
                    default: throw NoteError("Invalid note write.")
                    }
                    _ = try apply(operation, for: scope)
                } else {
                    _ = try apply(.importLegacy(RoomNotesWire.decode(transfer.data)), for: scope)
                }
            } else {
                pendingImports[key] = transfer
            }
            return .acknowledged
        case .save,
             .saveContent,
             .savePatch,
             .setCompleted,
             .setStatus,
             .setReminderDate,
             .delete,
             .importLegacy:
            _ = try apply(request.operation, for: scope)
            return .acknowledged
        }
    }

    private func snapshot(for scope: RoomNoteScope, offset: Int, expectedRevision: UUID?) throws -> RoomNotesReply {
        guard expectedRevision == nil || expectedRevision == revision else {
            throw NoteError("Notes changed during loading. Refresh Notes to load the current list.")
        }
        var snapshot = try snapshots[scope] ?? Snapshot(scope: scope, revision: revision, data: RoomNotesWire.encode(notes(for: scope)), lastRead: now)
        guard snapshot.revision == revision, offset >= 0, offset < snapshot.data.count else {
            throw NoteError("Invalid notes page. Refresh Notes to load the current list.")
        }
        let end = min(snapshot.data.count, offset + RoomNotesWire.chunkBytes)
        let reply = RoomNotesChunk(revision: revision, offset: offset, total: snapshot.data.count, data: snapshot.data.subdata(in: offset..<end))
        if end == snapshot.data.count {
            snapshots.removeValue(forKey: scope)
        } else {
            snapshot.lastRead = now
            snapshots[scope] = snapshot
        }
        return .chunk(reply)
    }

    private func pruneTransfers() {
        snapshots = snapshots.filter { now.timeIntervalSince($0.value.lastRead) < 60 }
        changeSnapshots = changeSnapshots.filter { now.timeIntervalSince($0.value.lastRead) < 60 }
        pendingImports = pendingImports.filter { now.timeIntervalSince($0.value.lastWrite) < 60 }
    }

    private func changePage(for scope: RoomNoteScope, senderID: String, snapshotID: UUID, offset: Int, expectedRevision: UUID) throws -> RoomNotesReply {
        let key = ImportKey(senderID: senderID, transferID: snapshotID)
        guard
            var snapshot = changeSnapshots[key], snapshot.scope == scope,
            snapshot.revision == expectedRevision, expectedRevision == revision,
            offset >= 0, offset < snapshot.data.count else { throw NoteError("Notes changed during loading. Refresh Notes to load the current list.") }
        let end = min(snapshot.data.count, offset + RoomNotesWire.chunkBytes)
        let chunk = RoomNotesChunk(revision: revision, offset: offset, total: snapshot.data.count, data: snapshot.data.subdata(in: offset..<end), snapshotID: snapshotID)
        if end == snapshot.data.count {
            changeSnapshots.removeValue(forKey: key)
        } else {
            snapshot.lastRead = now
            changeSnapshots[key] = snapshot
        }
        return .chunk(chunk)
    }

    func apply(_ operation: ManageRoomNotes.Operation, for scope: RoomNoteScope) throws -> [RoomNote] {
        if let issue {
            throw NoteError(issue)
        }
        switch operation {
        case .list: break
        case .catalog,
             .content,
             .thumbnail,
             .read,
             .synchronize,
             .readChanges,
             .writeChunk,
             .importChunk: throw NoteError("Use the Host notes transfer API to transfer chunks.")
        case let .save(id, text, expectedText):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NoteError("A note cannot be empty.") }
            var notes = notes(for: scope)
            if let index = notes.firstIndex(where: { $0.id == id }) {
                if notes[index].text == text {
                    return notes
                }
                guard notes[index].richContent == nil else { throw NoteError("Update CtrlX to edit notes with images.") }
                guard notes[index].text == expectedText else { throw NoteError("This note changed on another device. Reopen it from the notes list before editing.") }
                var note = notes.remove(at: index)
                note.text = text
                note.updatedAt = now
                notes.insert(note, at: 0)
            } else {
                guard expectedText == nil else { throw NoteError("This note was deleted. Open the notes list again.") }
                notes.insert(.init(id: id, text: text, createdAt: now, updatedAt: now), at: 0)
            }
            var updated = collections
            updated[scope] = notes
            try commit(updated)
        case let .savePatch(id, patch, expectedContentID):
            let existing = notes(for: scope).first { $0.id == id }
            let content = try patch.materialize(from: existing?.content)
            guard existing?.content == content || existing?.content.contentID == expectedContentID else {
                throw NoteError("This note changed on another device. Reopen it from the notes list before editing.")
            }
            guard existing != nil || expectedContentID == nil else { throw NoteError("This note was deleted. Open the notes list again.") }
            return try apply(.saveContent(id: id, content: content, expectedContent: existing?.content), for: scope)
        case let .saveContent(id, content, expectedContent):
            try content.validate()
            var notes = notes(for: scope)
            let richContent = content.images.isEmpty ? nil : content
            if let index = notes.firstIndex(where: { $0.id == id }) {
                if notes[index].content == content {
                    return notes
                }
                guard notes[index].content == expectedContent else { throw NoteError("This note changed on another device. Reopen it from the notes list before editing.") }
                var note = notes.remove(at: index)
                note.text = content.plainText
                note.richContent = richContent
                note.updatedAt = now
                notes.insert(note, at: 0)
            } else {
                guard expectedContent == nil else { throw NoteError("This note was deleted. Open the notes list again.") }
                notes.insert(.init(id: id, text: content.plainText, createdAt: now, updatedAt: now, richContent: richContent), at: 0)
            }
            var updated = collections
            updated[scope] = notes
            try commit(updated)
        case let .setCompleted(id, completed):
            return try apply(.setStatus(id: id, status: completed ? .done : .active), for: scope)
        case let .setStatus(id, status):
            var notes = notes(for: scope)
            guard let index = notes.firstIndex(where: { $0.id == id }) else { throw NoteError("This note was deleted. Open the notes list again.") }
            guard notes[index].status != status else { return notes }
            notes[index].completedAt = status == .done ? now : nil
            notes[index].pendingAcceptanceAt = status == .pendingAcceptance ? now : nil
            notes[index].updatedAt = now
            var updated = collections
            updated[scope] = notes
            try commit(updated)
        case let .setReminderDate(id, date, expectedDate):
            var notes = notes(for: scope)
            guard let index = notes.firstIndex(where: { $0.id == id }) else { throw NoteError("This note was deleted. Open the notes list again.") }
            guard notes[index].reminderDate != date else { return notes }
            guard notes[index].reminderDate == expectedDate else { throw NoteError("This note’s reminder date changed on another device. Reopen it from the notes list before editing.") }
            notes[index].reminderDate = date
            notes[index].updatedAt = now
            var updated = collections
            updated[scope] = notes
            try commit(updated)
        case let .delete(id): try delete(id, for: scope)
        case let .importLegacy(legacy):
            var notes = notes(for: scope)
            var imported = importedIDs
            for note in legacy where imported[scope]?.contains(note.id) != true {
                if let content = note.richContent {
                    try content.validate()
                }
                if !notes.contains(where: { $0.id == note.id }) {
                    notes.append(note)
                }
                imported[scope, default: []].insert(note.id)
            }
            notes.sort { $0.updatedAt == $1.updatedAt ? $0.id.uuidString < $1.id.uuidString : $0.updatedAt > $1.updatedAt }
            var updated = collections
            updated[scope] = notes
            try commit(updated, imports: imported)
        }
        return notes(for: scope)
    }

    /// Remove only the exact local copies confirmed by the Host.
    func removeImported(_ notes: [RoomNote], for scope: RoomNoteScope) throws {
        var updated = collections
        updated[scope]?.removeAll { notes.contains($0) }
        if updated[scope]?.isEmpty == true {
            updated.removeValue(forKey: scope)
        }
        try commit(updated)
    }

    private func commit(_ updated: [RoomNoteScope: [AgentNote]], pending: [LegacyScope: [AgentNote]]? = nil, imports: [RoomNoteScope: Set<UUID>]? = nil) throws {
        if let issue {
            throw NoteError(issue)
        }
        guard updated.values.allSatisfy({ Set($0.map(\.id)).count == $0.count }) else {
            throw NoteError("The saved notes contain duplicate entries.")
        }
        let pending = pending ?? pendingPaneNotes
        let imports = imports ?? importedIDs
        guard updated != collections || pending != pendingPaneNotes || imports != importedIDs else { return }
        let scopes = Set(updated.keys).union(imports.keys)
        let entries = scopes.map { Collection(scope: $0, notes: updated[$0] ?? [], importedIDs: imports[$0]) }
        let legacy = pending.map { LegacyCollection(scope: $0.key, notes: $0.value) }
        // Older Hosts must refuse archives whose state they cannot preserve.
        let hasImages = entries.contains { $0.notes.contains { $0.richContent != nil } }
            || legacy.contains { $0.notes.contains { $0.richContent != nil } }
        let hasCompleted = entries.contains { $0.notes.contains(where: \.isCompleted) }
            || legacy.contains { $0.notes.contains(where: \.isCompleted) }
        let hasPendingAcceptance = entries.contains { $0.notes.contains { $0.pendingAcceptanceAt != nil } }
            || legacy.contains { $0.notes.contains { $0.pendingAcceptanceAt != nil } }
        let hasReminderDates = entries.contains { $0.notes.contains { $0.reminderDate != nil } }
            || legacy.contains { $0.notes.contains { $0.reminderDate != nil } }
        let data = try JSONEncoder().encode(Archive(version: hasReminderDates ? 6 : hasPendingAcceptance ? 5 : hasCompleted ? 4 : hasImages ? 3 : 2, collections: entries, pendingPaneCollections: legacy.isEmpty ? nil : legacy))
        preferences.setData(entries.isEmpty && legacy.isEmpty ? nil : data, Self.storageKey)
        collections = updated
        pendingPaneNotes = pending
        importedIDs = imports
        revision = UUID()
        snapshots.removeAll()
        changeSnapshots.removeAll()
        onChange?()
    }

    struct NoteError: Error, LocalizedError {
        let message: String
        init(_ message: String) {
            self.message = message
        }

        var errorDescription: String? {
            message
        }
    }
}
