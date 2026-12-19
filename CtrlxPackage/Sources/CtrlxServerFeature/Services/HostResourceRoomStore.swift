import CtrlxCommon
import CtrlxNetworking
import Foundation
import Observation

@MainActor @Observable
final class HostResourceRoomStore {
    private(set) var sessions: [ResourceRoom] = []
    @ObservationIgnored private var terminalIDs: Set<UUID> = []
    @ObservationIgnored private var resourceIDs: Set<UUID> = []
    // The first refresh after a move can still return cached panes. Detect
    // the actual transfer when the new route arrives, independently of its receipt.
    @ObservationIgnored private var paneRoutes: [UUID: WorkspacePaneIdentity] = [:]
    @ObservationIgnored private var noteOnlyIDs: Set<UUID> = []
    @ObservationIgnored private var reservations: [UUID: Int] = [:]
    @ObservationIgnored private var closedIDs: Set<UUID> = []

    var availableSessions: [ResourceRoom] {
        sessions.filter { !closedIDs.contains($0.id) }
    }

    func update(_ panes: [PaneInfo]) {
        var live: [UUID: ResourceRoom] = [:]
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
            if live[id]?.directory.hasPrefix("/") != true {
                live[id] = .init(
                    id: id,
                    name: pane.sessionName,
                    directory: pane.currentPath,
                    orbieHostID: pane.orbieHostID,
                    isPinned: pane.isPinned ? true : nil
                )
            } else if pane.isPinned {
                live[id]?.isPinned = true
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
            if names.contains(retained[index].name) {
                retained[index].name += " · " + retained[index].id.uuidString.prefix(8)
            }
            names.insert(retained[index].name)
        }
        sessions = (Array(live.values) + retained).sorted { $0.name < $1.name }
    }

    @discardableResult
    func setPinned(_ pinned: Bool, id: UUID) -> Bool {
        guard !closedIDs.contains(id), let index = sessions.firstIndex(where: { $0.id == id }) else {
            return false
        }
        sessions[index].isPinned = pinned ? true : nil
        return true
    }

    @discardableResult
    func setPinned(_ pinned: Bool, for sessionName: String) -> Bool {
        guard let index = sessions.firstIndex(where: { $0.name == sessionName && !closedIDs.contains($0.id) }) else {
            return false
        }
        sessions[index].isPinned = pinned ? true : nil
        return true
    }

    func retainResources(in ids: Set<UUID>, roomsWithNotes: Set<UUID> = []) {
        noteOnlyIDs.formIntersection(roomsWithNotes)
        resourceIDs = ids.union(noteOnlyIDs)
        prune()
    }

    func restore(_ saved: [ResourceRoom]) {
        for var session in saved where !closedIDs.contains(session.id) && !sessions.contains(where: { $0.id == session.id }) {
            if sessions.contains(where: { $0.name == session.name }) {
                session.name += " · " + session.id.uuidString.prefix(8)
            }
            sessions.append(session)
            noteOnlyIDs.insert(session.id)
        }
    }

    func resolve(_ id: UUID) throws -> ResourceRoom {
        guard !closedIDs.contains(id), let session = sessions.first(where: { $0.id == id }) else {
            throw FileBrowserError.message("This room is no longer available. Refresh the room list.")
        }
        return session
    }

    func reserve(_ id: UUID) throws -> ResourceRoom {
        let session = try resolve(id)
        reservations[id, default: 0] += 1
        return session
    }

    func release(_ id: UUID) {
        if let count = reservations[id], count > 1 {
            reservations[id] = count - 1
        } else {
            reservations.removeValue(forKey: id)
        }
        prune()
    }

    func beginClosing(_ id: UUID) {
        closedIDs.insert(id)
    }

    func cancelClosing(_ session: ResourceRoom) {
        closedIDs.remove(session.id)
        if !sessions.contains(where: { $0.id == session.id }) {
            sessions.append(session)
        }
    }

    func remove(_ id: UUID) {
        closedIDs.insert(id)
        sessions.removeAll { $0.id == id }
        terminalIDs.remove(id)
        resourceIDs.remove(id)
        noteOnlyIDs.remove(id)
        reservations.removeValue(forKey: id)
    }

    private func prune() {
        sessions.removeAll { !terminalIDs.contains($0.id) && !resourceIDs.contains($0.id) && reservations[$0.id] == nil }
    }
}
