import CtrlxCommon
import CtrlxNetworking
import Foundation

extension AppCoordinator {
    func handleRoomNotes(_ request: ManageRoomNotes, senderID: String) async throws -> RoomNotesReply {
        let room = try resourceRooms.resolve(request.roomID)
        let reply = try await agentNotes.handleRequest(
            request,
            senderID: senderID,
            isAvailable: { [weak self] in
                (try? self?.resourceRooms.resolve(request.roomID)) != nil
            }
        )
        if Self.isRoomNoteUserMutation(request.operation) {
            recordRoomUserInteraction(sessionName: room.name, sessionID: room.id)
        }
        return reply
    }

    private static func isRoomNoteUserMutation(_ operation: ManageRoomNotes.Operation) -> Bool {
        switch operation {
        case .save,
             .saveContent,
             .savePatch,
             .writeChunk,
             .setCompleted,
             .setStatus,
             .setReminderDate,
             .setPinned,
             .delete:
            true
        case .list,
             .catalog,
             .content,
             .thumbnail,
             .synchronize,
             .readChanges,
             .read,
             .importChunk,
             .importLegacy:
            false
        }
    }

    func roomNotesAccess(for scope: RoomNoteScope) -> RoomNotesAccess {
        guard let hostID = scope.hostID else {
            let local = agentNotes.access(for: scope, isAvailable: { [weak self] in
                !(self?.resourceRooms.isClosing(scope.roomID) ?? false)
            })
            let recordIfMutation: @MainActor (ManageRoomNotes.Operation) -> Void = { [weak self] operation in
                guard let self, Self.isRoomNoteUserMutation(operation) else { return }
                let name = self.resourceRooms.sessions.first(where: { $0.id == scope.roomID })?.name
                    ?? self.windowManager.paneStates.values.first(where: { $0.workspaceIdentity?.sessionID == scope.roomID })?.sessionName
                    ?? self.tmuxService.panes.first(where: { $0.workspaceIdentity?.sessionID == scope.roomID })?.sessionName
                    ?? ""
                self.recordRoomUserInteraction(sessionName: name, sessionID: scope.roomID)
            }
            return RoomNotesAccess(
                revision: local.revision,
                isAvailable: local.isAvailable,
                supportsImages: local.supportsImages,
                supportsCompletion: local.supportsCompletion,
                supportsStatus: local.supportsStatus,
                supportsDates: local.supportsDates,
                supportsPinning: local.supportsPinning,
                cachedCatalog: local.cachedCatalog,
                invalidateCatalog: local.invalidateCatalog,
                update: { operation, known in
                    let result = try await local.update(operation, known)
                    recordIfMutation(operation)
                    return result
                },
                load: { operation in
                    let result = try await local.load(operation)
                    recordIfMutation(operation)
                    return result
                },
                loadBatch: local.loadBatch.map { localBatch in
                    { operations in
                        let result = try await localBatch(operations)
                        if let mutation = operations.first(where: Self.isRoomNoteUserMutation) {
                            recordIfMutation(mutation)
                        }
                        return result
                    }
                },
                content: local.content,
                thumbnail: local.thumbnail,
                perform: { operation in
                    let result = try await local.perform(operation)
                    recordIfMutation(operation)
                    return result
                }
            )
        }
        let remote: () throws -> RoomNotesAccess = { [weak self] in
            guard let client = self?.viewerConnectionManager?.connection(for: hostID)?.relayClient else {
                throw ViewerRelayClientError.notConnected
            }
            return client.roomNotesAccess(roomID: scope.roomID)
        }
        let load: (ManageRoomNotes.Operation) async throws -> RoomNotesAccess.LoadedCatalog = { [weak self] operation in
            let access = try remote()
            if case .list = operation, let self {
                let legacy = try await self.agentNotes.legacyNotesReadyForImport(for: scope)
                if !legacy.isEmpty {
                    let loaded = try await access.load(.importLegacy(legacy))
                    try await self.agentNotes.removeImportedAsync(legacy, for: scope)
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
                let legacy = try await self.agentNotes.legacyNotesReadyForImport(for: scope)
                if !legacy.isEmpty {
                    let loaded = try await access.update(.importLegacy(legacy), known)
                    try await self.agentNotes.removeImportedAsync(legacy, for: scope)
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
        }, supportsPinning: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsRoomNotePinning == true
        }, cachedCatalog: { [weak self] in
            guard
                let self,
                self.agentNotes.hasReadableCatalog,
                !self.agentNotes.hasNotesOrPendingMigration(for: scope),
                let client = self.viewerConnectionManager?.connection(for: hostID)?.relayClient else { return nil }
            return client.roomNotesAccess(roomID: scope.roomID).cachedCatalog()
        }, invalidateCatalog: { [weak self] in
            self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.roomNotesAccess(roomID: scope.roomID).invalidateCatalog()
        }, update: update, load: load, content: { summary in
            try await remote().content(summary)
        }, thumbnail: { summary in
            try await remote().thumbnail(summary)
        }) { operation in
            try await update(operation, []).notes
        }
    }
}
