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

struct AgentNote: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var text: String
    let createdAt: Date
    var updatedAt: Date

    var preview: String {
        String(text.prefix(600))
    }
}

@MainActor @Observable
final class AgentNotesStore {
    private struct RoomCatalog {
        let revision = UUID()
        let rooms: Set<UUID>
    }

    private struct Collection: Codable {
        let scope: RoomNoteScope
        var notes: [AgentNote]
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

    static let storageKey = "agentNotes.v1"
    private(set) var issue: String?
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
            case 2:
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
        guard updated != collections || pending != pendingPaneNotes else { return }
        do { try commit(updated, pending: pending) }
        catch { issue = error.localizedDescription }
    }

    private func commit(_ updated: [RoomNoteScope: [AgentNote]], pending: [LegacyScope: [AgentNote]]? = nil) throws {
        if let issue {
            throw NoteError(issue)
        }
        guard updated.values.allSatisfy({ Set($0.map(\.id)).count == $0.count }) else {
            throw NoteError("The saved notes contain duplicate entries.")
        }
        let pending = pending ?? pendingPaneNotes
        let entries = updated.map { Collection(scope: $0.key, notes: $0.value) }
        let legacy = pending.map { LegacyCollection(scope: $0.key, notes: $0.value) }
        let data = try JSONEncoder().encode(Archive(version: 2, collections: entries, pendingPaneCollections: legacy.isEmpty ? nil : legacy))
        preferences.setData(entries.isEmpty && legacy.isEmpty ? nil : data, Self.storageKey)
        collections = updated
        pendingPaneNotes = pending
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

/// A shallow fan leaves the leading edge of every card clickable.
struct AgentNoteFanPosition: Equatable {
    let x: Double
    let y: Double
    let angle: Double

    init(index: Int, count: Int, width: Double) {
        let center = Double(max(count - 1, 0)) / 2
        let normalized = center == 0 ? 0 : (Double(index) - center) / center
        let spacing = count <= 1 ? 0 : min(136, max(0, width - 256) / Double(count - 1))
        self.x = (Double(index) - center) * spacing
        self.y = normalized * normalized * 32
        self.angle = normalized * 12
    }
}
