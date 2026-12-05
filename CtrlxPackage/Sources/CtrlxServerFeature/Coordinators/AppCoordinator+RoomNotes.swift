import CtrlxCommon
import CtrlxNetworking
import Foundation

extension AppCoordinator {
    func handleRoomNotes(_ request: ManageRoomNotes, senderID: String) throws -> RoomNotesReply {
        _ = try resourceRooms.resolve(request.roomID)
        return try agentNotes.handle(request, senderID: senderID)
    }

    func roomNotesAccess(for scope: RoomNoteScope) -> RoomNotesAccess {
        guard let hostID = scope.hostID else { return agentNotes.access(for: scope) }
        return .init(revision: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.roomNotesRevision
        }, supportsImages: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteImages == true
        }, supportsCompletion: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteCompletion == true
        }, supportsStatus: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteStatus == true
        }) { [weak self] operation in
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
                    let notes = try await access.perform(.importLegacy(legacy))
                    try self.agentNotes.removeImported(legacy, for: scope)
                    return notes
                }
            }
            return try await access.perform(operation)
        }
    }
}
