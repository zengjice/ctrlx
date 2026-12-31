import CtrlxCore
import CtrlxNetworking
import Foundation
import Observation

@MainActor @Observable
final package class HostResourceRoomStore {
    package private(set) var sessions: [ResourceRoom] = []
    @ObservationIgnored private var terminalIDs: Set<UUID> = []
    @ObservationIgnored private var resourceIDs: Set<UUID> = []
    // The first refresh after a move can still return cached panes. Detect
    // the actual transfer when the new route arrives, independently of its receipt.
    @ObservationIgnored private var paneRoutes: [UUID: WorkspacePaneIdentity] = [:]
    @ObservationIgnored private var noteOnlyIDs: Set<UUID> = []
    @ObservationIgnored private var reservations: [UUID: Int] = [:]
    @ObservationIgnored private var closedIDs: Set<UUID> = []

    package init() { }

    package var availableSessions: [ResourceRoom] {
        sessions.filter { !closedIDs.contains($0.id) }
    }

    package func update(_ panes: [PaneInfo], interactionAt: (UUID) -> Date? = { _ in nil }) {
        let existingInteractions = Dictionary(uniqueKeysWithValues: sessions.compactMap { room in
            room.lastUserInteractionAt.map { (room.id, $0) }
        })
        var live: [UUID: ResourceRoom] = [:]
        var anchoredSessionIDs: Set<UUID> = []
        var routes: [UUID: WorkspacePaneIdentity] = [:]
        for pane in panes {
            guard let identity = pane.workspaceIdentity, !closedIDs.contains(identity.sessionID) else { continue }
            let id = identity.sessionID
            if pane.orbieHostID == nil {
                routes[identity.paneID] = identity
                if let old = paneRoutes[identity.paneID], old.sessionID != id, old.isSameWindow(as: identity) {
                    noteOnlyIDs.insert(old.sessionID)
                }
            }
            let interaction = [interactionAt(id), existingInteractions[id]].compactMap { $0 }.max()
            // Prefer the immutable session Directory anchor (`directoryPath`) over mutable shell
            // `currentPath` so `cd` in a terminal never drifts remote Directory matching or
            // pane-less resource-only session reuse (#8b).
            let explicitAnchor = pane.directoryPath?.hasPrefix("/") == true ? pane.directoryPath : nil
            let candidateDirectory = explicitAnchor ?? pane.currentPath
            let shouldAdoptDirectory = live[id]?.directory.hasPrefix("/") != true
                || (explicitAnchor != nil && !anchoredSessionIDs.contains(id))
            if shouldAdoptDirectory {
                if explicitAnchor != nil {
                    anchoredSessionIDs.insert(id)
                }
                let previous = live[id]
                live[id] = .init(
                    id: id,
                    name: pane.sessionName,
                    directory: candidateDirectory,
                    orbieHostID: pane.orbieHostID,
                    isPinned: (previous?.isPinned == true || pane.isPinned) ? true : nil,
                    lastUserInteractionAt: [previous?.lastUserInteractionAt, interaction].compactMap { $0 }.max()
                )
            } else {
                if pane.isPinned {
                    live[id]?.isPinned = true
                }
                if let interaction {
                    let existing = live[id]?.lastUserInteractionAt ?? .distantPast
                    live[id]?.lastUserInteractionAt = max(existing, interaction)
                }
            }
        }
        paneRoutes = routes
        terminalIDs = Set(live.keys)
        noteOnlyIDs.subtract(terminalIDs)
        var names = Set(live.values.map(\.name))
        live = live.compactMapValues { session in
            guard !session.directory.hasPrefix("/") else { return session }
            // A transient missing cwd must not replace a known directory or block the journal.
            guard let previous = sessions.first(where: { $0.id == session.id && $0.directory.hasPrefix("/") }) else { return nil }
            var retained = session
            retained.directory = previous.directory
            return retained
        }
        var retained = sessions.filter {
            !terminalIDs.contains($0.id) && (resourceIDs.contains($0.id) || noteOnlyIDs.contains($0.id) || reservations[$0.id] != nil)
        }
        // Reserve names even while their new session's directory is unavailable.
        // A later tmux session with a reused name cannot inherit human resources.
        for index in retained.indices {
            if let interaction = interactionAt(retained[index].id) {
                let existing = retained[index].lastUserInteractionAt ?? .distantPast
                retained[index].lastUserInteractionAt = max(existing, interaction)
            }
            if names.contains(retained[index].name) {
                retained[index].name += " · " + retained[index].id.uuidString.prefix(8)
            }
            names.insert(retained[index].name)
        }
        sessions = (Array(live.values) + retained).sorted { $0.name < $1.name }
    }

    @discardableResult
    package func setLastUserInteraction(_ date: Date, id: UUID) -> Bool {
        guard !closedIDs.contains(id), let index = sessions.firstIndex(where: { $0.id == id }) else {
            return false
        }
        guard date > (sessions[index].lastUserInteractionAt ?? .distantPast) else { return false }
        sessions[index].lastUserInteractionAt = date
        return true
    }

    @discardableResult
    package func setLastUserInteraction(_ date: Date, for sessionName: String) -> Bool {
        guard let index = sessions.firstIndex(where: { $0.name == sessionName && !closedIDs.contains($0.id) }) else {
            return false
        }
        guard date > (sessions[index].lastUserInteractionAt ?? .distantPast) else { return false }
        sessions[index].lastUserInteractionAt = date
        return true
    }

    @discardableResult
    package func setPinned(_ pinned: Bool, id: UUID) -> Bool {
        guard !closedIDs.contains(id), let index = sessions.firstIndex(where: { $0.id == id }) else {
            return false
        }
        sessions[index].isPinned = pinned ? true : nil
        return true
    }

    @discardableResult
    package func setPinned(_ pinned: Bool, for sessionName: String) -> Bool {
        guard let index = sessions.firstIndex(where: { $0.name == sessionName && !closedIDs.contains($0.id) }) else {
            return false
        }
        sessions[index].isPinned = pinned ? true : nil
        return true
    }

    package func retainResources(in ids: Set<UUID>, roomsWithNotes: Set<UUID> = []) {
        noteOnlyIDs.formIntersection(roomsWithNotes)
        resourceIDs = ids.union(noteOnlyIDs)
        prune()
    }

    package func restore(_ saved: [ResourceRoom], interactionAt: (UUID) -> Date? = { _ in nil }) {
        for var session in saved where !closedIDs.contains(session.id) && !sessions.contains(where: { $0.id == session.id }) {
            if let interaction = interactionAt(session.id) {
                session.lastUserInteractionAt = max(session.lastUserInteractionAt ?? .distantPast, interaction)
            }
            if sessions.contains(where: { $0.name == session.name }) {
                session.name += " · " + session.id.uuidString.prefix(8)
            }
            sessions.append(session)
            noteOnlyIDs.insert(session.id)
        }
    }

    package func resolve(_ id: UUID) throws -> ResourceRoom {
        guard !closedIDs.contains(id), let session = sessions.first(where: { $0.id == id }) else {
            throw FileBrowserError.message("This room is no longer available. Refresh the room list.")
        }
        return session
    }

    package func reserve(_ id: UUID) throws -> ResourceRoom {
        let session = try resolve(id)
        reservations[id, default: 0] += 1
        return session
    }

    package func release(_ id: UUID) {
        if let count = reservations[id], count > 1 {
            reservations[id] = count - 1
        } else {
            reservations.removeValue(forKey: id)
        }
        prune()
    }

    package func isClosing(_ id: UUID) -> Bool {
        closedIDs.contains(id)
    }

    package func beginClosing(_ id: UUID) {
        closedIDs.insert(id)
    }

    package func cancelClosing(_ session: ResourceRoom) {
        closedIDs.remove(session.id)
        if !sessions.contains(where: { $0.id == session.id }) {
            sessions.append(session)
        }
    }

    package func remove(_ id: UUID) {
        closedIDs.insert(id)
        sessions.removeAll { $0.id == id }
        terminalIDs.remove(id)
        resourceIDs.remove(id)
        noteOnlyIDs.remove(id)
        reservations.removeValue(forKey: id)
    }

    /// Clears a Room UUID's closed tombstone when restoring a previously closed Room from archive.
    package func reopen(_ id: UUID) {
        closedIDs.remove(id)
    }

    private func prune() {
        sessions.removeAll { !terminalIDs.contains($0.id) && !resourceIDs.contains($0.id) && reservations[$0.id] == nil }
    }
}
