import CtrlxCommon
import CtrlxNetworking
import Foundation

extension AppCoordinator {
    func handleRoomNotes(_ request: ManageRoomNotes, senderID: String) async throws -> RoomNotesReply {
        _ = try resourceRooms.resolve(request.roomID)
        return try await agentNotes.handleRequest(request, senderID: senderID)
    }

    func roomNotesAccess(for scope: RoomNoteScope) -> RoomNotesAccess {
        guard let hostID = scope.hostID else { return agentNotes.access(for: scope) }
        let remote: () throws -> RoomNotesAccess = { [weak self] in
            guard let client = self?.viewerConnectionManager?.connection(for: hostID)?.relayClient else {
                throw ViewerRelayClientError.notConnected
            }
            return client.roomNotesAccess(roomID: scope.roomID)
        }
        let load: (ManageRoomNotes.Operation) async throws -> RoomNotesAccess.LoadedCatalog = { [weak self] operation in
            let access = try remote()
            if case .list = operation, let self {
                if let issue = self.agentNotes.issue {
                    throw AgentNotesStore.NoteError(issue)
                }
                let legacy = self.agentNotes.notes(for: scope)
                if !legacy.isEmpty {
                    let loaded = try await access.load(.importLegacy(legacy))
                    try self.agentNotes.removeImported(legacy, for: scope)
                    return loaded
                }
            }
            return try await access.load(operation)
        }
        let update: (ManageRoomNotes.Operation, [RoomNote]) async throws -> RoomNotesAccess.LoadedNotes = { [weak self] operation, known in
            guard let self, let client = self.viewerConnectionManager?.connection(for: hostID)?.relayClient else {
                throw ViewerRelayClientError.notConnected
            }
            let access = client.roomNotesAccess(roomID: scope.roomID)
            if case .list = operation {
                if let issue = self.agentNotes.issue {
                    throw AgentNotesStore.NoteError(issue)
                }
                let legacy = self.agentNotes.notes(for: scope)
                if !legacy.isEmpty {
                    let loaded = try await access.update(.importLegacy(legacy), known)
                    try self.agentNotes.removeImported(legacy, for: scope)
                    return loaded
                }
            }
            return try await access.update(operation, known)
        }
        return .init(revision: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.roomNotesRevision
        }, supportsImages: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteImages == true
        }, supportsCompletion: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteCompletion == true
        }, supportsStatus: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteStatus == true
        }, supportsDates: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteDates == true
        }, update: update, load: load, content: { summary in
            try await remote().content(summary)
        }, thumbnail: { summary in
            try await remote().thumbnail(summary)
        }) { operation in
            try await update(operation, []).notes
        }
    }
}
