import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import Foundation

extension AppCoordinator {
    /// Returns true when `roomID` is an active local ResourceRoom, a synced unified
    /// `WorkspaceRoom` whose durable Notes are owned by this Mac (`notesHostID == localHostID`),
    /// or a Room explicitly pinned via external remote promotion for `externalSourceKey` (#11).
    package func ownsNotesForRoom(_ roomID: UUID, externalSourceKey: String? = nil) -> Bool {
        if (try? resourceRooms.resolve(roomID)) != nil {
            return true
        }
        if
            let localHostID = workspaceRecovery?.hostID,
            let room = workspaceRoomStore.room(id: roomID),
            room.notesHostID == localHostID {
            return true
        }
        let scope = RoomNoteScope(hostID: nil, roomID: roomID)
        if
            let localSourceKey = workspaceRoomStore.notesReconcileSourceKey,
            agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: localSourceKey) {
            return true
        }
        if
            let externalSourceKey = externalSourceKey?.trimmingCharacters(in: .whitespacesAndNewlines),
            !externalSourceKey.isEmpty,
            externalSourceKey != workspaceRoomStore.notesReconcileSourceKey,
            agentNotes.hasExternalPromotedWorkspaceSource(
                for: scope,
                matching: externalSourceKey
            ) {
            return true
        }
        return false
    }

    package func handleRoomNotes(_ request: ManageRoomNotes, senderID: String) async throws -> RoomNotesReply {
        await agentNotes.ensureLoaded()
        let externalSourceKey: String? = {
            guard let trimmed = request.workspaceSourceKey?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }()
        let scope = RoomNoteScope(hostID: nil, roomID: request.roomID)
        switch request.operation {
        case let .pinPromotionSource(rawSourceKey, pinID):
            let trimmedKey = rawSourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else {
                throw RoomNotesWire.Failure("Missing Room storage source key for Notes protection.")
            }
            // Only a live local physical session can be pinned for promotion.
            _ = try resourceRooms.resolve(request.roomID)
            // Always persist the promotion pin durably in `AgentNotesStore` (both same-source
            // and external-source) so switching accounts or restarting before the Room snapshot
            // arrives can never prune the original source's Notes (#11).
            let created = try await agentNotes.pinExternalWorkspaceSource(trimmedKey, pinID: pinID, for: scope)
            recordSameSourcePromotionPin(roomID: request.roomID, sourceKey: trimmedKey)
            refreshResourceRooms()
            return .promotionPin(created: created)
        case let .unpinPromotionSource(rawSourceKey, pinID):
            let trimmedKey = rawSourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else {
                throw RoomNotesWire.Failure("Missing Room storage source key for Notes rollback.")
            }
            try await agentNotes.unpinExternalWorkspaceSource(trimmedKey, pinID: pinID, for: scope)
            if !agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: trimmedKey) {
                let key = SameSourcePromotionKey(sourceKey: trimmedKey, roomID: request.roomID)
                sameSourcePromotedNoteObservedAt.removeValue(forKey: key)
                verifiedAbsentSameSourceNoteRooms.removeValue(forKey: key)
            }
            refreshResourceRooms()
            return .acknowledged
        default:
            break
        }
        let resolvedResourceRoom = try? resourceRooms.resolve(request.roomID)
        var ownedWorkspaceRoom: WorkspaceRoom? = if
            resolvedResourceRoom == nil,
            let localHostID = workspaceRecovery?.hostID,
            let room = workspaceRoomStore.room(id: request.roomID),
            room.notesHostID == localHostID {
            room
        } else {
            nil
        }
        let isExternalOwner = externalSourceKey != nil && externalSourceKey != workspaceRoomStore.notesReconcileSourceKey
        let isExternallyPinned = isExternalOwner && (externalSourceKey.map {
            agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: $0)
        } ?? false)
        // If another device just fixed `notesHostID` to this Mac and sent its first write
        // before our periodic sync caught up, refresh once before rejecting with notFound.
        if
            resolvedResourceRoom == nil,
            ownedWorkspaceRoom == nil,
            !isExternallyPinned,
            workspaceRoomStore.source != .unconfigured,
            let localHostID = workspaceRecovery?.hostID {
            _ = await workspaceRoomStore.refresh(forceFresh: true)
            if
                let refreshed = workspaceRoomStore.room(id: request.roomID),
                refreshed.notesHostID == localHostID {
                ownedWorkspaceRoom = refreshed
            }
        }
        if resolvedResourceRoom == nil && ownedWorkspaceRoom == nil && !isExternallyPinned {
            // Preserve the standard notFound error when neither a live ResourceRoom, a
            // locally-hosted unified WorkspaceRoom, nor an externally-promoted Room matches.
            _ = try resourceRooms.resolve(request.roomID)
        }
        if
            request.pinExternalWorkspaceSource == true,
            let externalSourceKey,
            resolvedResourceRoom != nil,
            isExternalOwner {
            _ = try await agentNotes.pinExternalWorkspaceSource(externalSourceKey, for: scope)
        } else if
            ownedWorkspaceRoom != nil || workspaceRoomStore.room(id: request.roomID) != nil,
            let sourceKey = workspaceRoomStore.notesReconcileSourceKey {
            agentNotes.tagWorkspaceSource(sourceKey, for: scope)
        }
        let reply = try await agentNotes.handleRequest(
            request,
            senderID: senderID,
            isAvailable: { [weak self] in
                self?.ownsNotesForRoom(request.roomID, externalSourceKey: externalSourceKey) == true
            }
        )
        if Self.isRoomNoteUserMutation(request.operation) {
            if let room = resolvedResourceRoom {
                recordRoomUserInteraction(sessionName: room.name, sessionID: room.id)
            } else if let room = ownedWorkspaceRoom {
                recordRoomUserInteraction(sessionName: room.name, sessionID: room.id)
            }
        }
        return reply
    }

    /// Receipt returned by a remote Host confirming promotion Notes protection, recording
    /// this attempt's `pinID` and whether it newly created the pin so definitive promotion
    /// failure rolls back ONLY this attempt without disturbing other devices or newer pins (#11).
    package struct RemotePromotionPinReceipt: Equatable, Sendable {
        package let pairID: String
        package let roomID: UUID
        package let sourceKey: String
        package let pinID: UUID?
        package let didCreatePin: Bool

        package init(pairID: String, roomID: UUID, sourceKey: String, pinID: UUID? = nil, didCreatePin: Bool) {
            self.pairID = pairID
            self.roomID = roomID
            self.sourceKey = sourceKey
            self.pinID = pinID
            self.didCreatePin = didCreatePin
        }
    }

    /// True ONLY when a promotion failure is a definitive pre-send or server rejection
    /// proving the Room was NOT created (never true for post-send `.offline`/`.unavailable`
    /// or transport timeouts where the server may have committed) (#11).
    package static func isDefinitiveNonCommitPromotionError(_ error: Error) -> Bool {
        WorkspaceRoomStore.isDefinitiveNonCommitPromotionError(error)
    }

    /// Durably pins a remote live session's Notes protection on the remote Host BEFORE
    /// committing promotion (both self-hosted open mode and hosted Relay mode), rejecting
    /// older Hosts that do not support unified Workspace Rooms or fail to return an explicit
    /// `.promotionPin` confirmation (#11).
    @discardableResult
    package func pinRemotePromotedRoomNotes(
        pairID: String,
        roomID: UUID,
        sourceKey explicitSourceKey: String? = nil,
        pinID: UUID? = nil
    ) async throws -> RemotePromotionPinReceipt {
        let sourceKey = explicitSourceKey ?? workspaceRoomStore.notesReconcileSourceKey
        guard let sourceKey, !sourceKey.isEmpty else {
            throw WorkspaceRoomError(
                code: .unavailable,
                message: "Cannot confirm Notes protection because Room storage is not ready yet."
            )
        }
        guard
            let client = viewerConnectionManager?.connection(for: pairID)?.relayClient,
            client.isHostConnected else {
            throw WorkspaceRoomError(
                code: .unavailable,
                message: "Host disconnected before its Notes could be protected. Reconnect and try promoting again."
            )
        }
        guard client.hostSupportsWorkspaceRooms else {
            throw WorkspaceRoomError(
                code: .unavailable,
                message: "Update the remote Host Mac to protect Notes when promoting a Room."
            )
        }
        let effectivePinID = pinID ?? UUID()
        let command = ManageRoomNotes(
            roomID: roomID,
            operation: .pinPromotionSource(sourceKey: sourceKey, pinID: effectivePinID),
            workspaceSourceKey: sourceKey
        )
        let pendingRollback = PendingRemoteNoteUnpin(
            pairID: pairID,
            roomID: roomID,
            sourceKey: sourceKey,
            pinID: effectivePinID
        )
        let response: CommandResponseMessage
        do {
            response = try await client.sendCommand(command, paneId: "", timeout: 15).get()
        } catch {
            // The Host may have persisted `effectivePinID` before disconnecting or timing out,
            // while Room creation has NOT been sent yet. Queue an idempotent per-`pinID` rollback
            // so the orphaned pin is cleared on reconnect without affecting other attempts (#11).
            workspaceRoomStore.enqueuePendingRemoteNoteUnpin(pendingRollback)
            throw error
        }
        guard response.success, case let .promotionPin(created) = response.roomNotes else {
            workspaceRoomStore.enqueuePendingRemoteNoteUnpin(pendingRollback)
            throw WorkspaceRoomError(
                code: .unavailable,
                message: response.error ?? "The remote Host could not confirm Notes protection before promotion."
            )
        }
        return RemotePromotionPinReceipt(
            pairID: pairID,
            roomID: roomID,
            sourceKey: sourceKey,
            pinID: effectivePinID,
            didCreatePin: created
        )
    }

    /// Sends `.unpinPromotionSource` for a newly created remote promotion pin when Room
    /// creation definitively failed, queueing the unpin (scoped by `pinID`) for automatic
    /// retry on reconnect if the target Host is currently disconnected or rejects the call (#11).
    package func unpinRemotePromotedRoomNotes(_ receipt: RemotePromotionPinReceipt) async {
        guard receipt.didCreatePin else { return }
        let entry = PendingRemoteNoteUnpin(
            pairID: receipt.pairID,
            roomID: receipt.roomID,
            sourceKey: receipt.sourceKey,
            pinID: receipt.pinID
        )
        let delivered = await sendRemoteNoteUnpin(entry)
        if !delivered {
            workspaceRoomStore.enqueuePendingRemoteNoteUnpin(entry)
        }
    }

    /// Drains any queued rollback unpins for `pairID` once it reconnects with unified Rooms support (#11).
    package func drainPendingRemoteNoteUnpins(
        forPairID pairID: String,
        sendOverride: (@MainActor @Sendable (PendingRemoteNoteUnpin) async -> Bool)? = nil
    ) async {
        await workspaceRoomStore.drainPendingRemoteNoteUnpins(forPairID: pairID) { [weak self] entry in
            if let sendOverride {
                return await sendOverride(entry)
            }
            guard let self else { return false }
            return await self.sendRemoteNoteUnpin(entry)
        }
    }

    private func sendRemoteNoteUnpin(_ entry: PendingRemoteNoteUnpin) async -> Bool {
        guard
            let client = viewerConnectionManager?.connection(for: entry.pairID)?.relayClient,
            client.isHostConnected,
            client.hostSupportsWorkspaceRooms else {
            return false
        }
        let command = ManageRoomNotes(
            roomID: entry.roomID,
            operation: .unpinPromotionSource(sourceKey: entry.sourceKey, pinID: entry.pinID),
            workspaceSourceKey: entry.sourceKey
        )
        guard let response = try? await client.sendCommand(command, paneId: "", timeout: 10).get() else {
            return false
        }
        return response.success
    }

    /// Atomically coordinates local Notes pre-protection + source-generation-fenced Room
    /// promotion + rollback of this attempt's pin on definitive failure so Mac menu/drag
    /// promotions never lose Notes if the last pane exits while Relay/Primary creation is in flight (#11).
    package func promoteLocalSessionWithProtectedNotes(
        sessionID: UUID,
        hostID: UUID,
        name: String,
        description: String? = nil,
        emoji: String? = nil,
        color: String? = nil,
        isPinned: Bool = false,
        sessionPaneIDs: [UUID],
        additionalMember: WorkspaceRoomInitialMember? = nil
    ) async throws -> WorkspaceRoom {
        let sourceToken = workspaceRoomStore.captureSourceToken()
        guard let sourceKey = sourceToken.sourceKey, !sourceKey.isEmpty else {
            throw WorkspaceRoomError(
                code: .unavailable,
                message: "Cannot confirm Notes protection because Room storage is not ready yet."
            )
        }
        await agentNotes.ensureLoaded()
        _ = try resourceRooms.resolve(sessionID)
        let pinID = UUID()
        let scope = RoomNoteScope(hostID: nil, roomID: sessionID)
        let didCreatePin = try await agentNotes.pinExternalWorkspaceSource(sourceKey, pinID: pinID, for: scope)
        recordSameSourcePromotionPin(roomID: sessionID, sourceKey: sourceKey)
        refreshResourceRooms()
        do {
            return try await workspaceRoomStore.promoteUnassignedSession(
                sessionID: sessionID,
                hostID: hostID,
                name: name,
                description: description,
                emoji: emoji,
                color: color,
                isPinned: isPinned,
                sessionPaneIDs: sessionPaneIDs,
                additionalMember: additionalMember,
                expectedSourceGeneration: sourceToken.generation
            )
        } catch {
            if didCreatePin, Self.isDefinitiveNonCommitPromotionError(error) {
                try? await agentNotes.unpinExternalWorkspaceSource(sourceKey, pinID: pinID, for: scope)
                if !agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKey) {
                    let key = SameSourcePromotionKey(sourceKey: sourceKey, roomID: sessionID)
                    sameSourcePromotedNoteObservedAt.removeValue(forKey: key)
                    verifiedAbsentSameSourceNoteRooms.removeValue(forKey: key)
                }
                refreshResourceRooms()
            }
            throw error
        }
    }

    /// Atomically coordinates remote Notes protection + source-generation-fenced Room
    /// promotion + per-attempt `pinID` rollback on definitive failure (#11).
    package func promoteRemoteSessionWithProtectedNotes(
        pairID: String,
        sessionID: UUID,
        hostID: UUID,
        name: String,
        description: String? = nil,
        emoji: String? = nil,
        color: String? = nil,
        isPinned: Bool = false,
        sessionPaneIDs: [UUID],
        additionalMember: WorkspaceRoomInitialMember? = nil,
        pinOverride: (@MainActor (_ pairID: String, _ roomID: UUID, _ sourceKey: String) async throws -> RemotePromotionPinReceipt)? = nil,
        unpinOverride: (@MainActor (_ receipt: RemotePromotionPinReceipt) async -> Void)? = nil
    ) async throws -> WorkspaceRoom {
        let sourceToken = workspaceRoomStore.captureSourceToken()
        guard let sourceKey = sourceToken.sourceKey, !sourceKey.isEmpty else {
            throw WorkspaceRoomError(
                code: .unavailable,
                message: "Cannot confirm Notes protection because Room storage is not ready yet."
            )
        }
        let receipt: RemotePromotionPinReceipt = if let pinOverride {
            try await pinOverride(pairID, sessionID, sourceKey)
        } else {
            try await pinRemotePromotedRoomNotes(pairID: pairID, roomID: sessionID, sourceKey: sourceKey, pinID: UUID())
        }
        do {
            return try await workspaceRoomStore.promoteUnassignedSession(
                sessionID: sessionID,
                hostID: hostID,
                name: name,
                description: description,
                emoji: emoji,
                color: color,
                isPinned: isPinned,
                sessionPaneIDs: sessionPaneIDs,
                additionalMember: additionalMember,
                expectedSourceGeneration: sourceToken.generation
            )
        } catch {
            if receipt.didCreatePin, Self.isDefinitiveNonCommitPromotionError(error) {
                if let unpinOverride {
                    await unpinOverride(receipt)
                } else {
                    await unpinRemotePromotedRoomNotes(receipt)
                }
            }
            throw error
        }
    }

    package func recordSameSourcePromotionPin(roomID: UUID, sourceKey: String) {
        let key = SameSourcePromotionKey(sourceKey: sourceKey, roomID: roomID)
        verifiedAbsentSameSourceNoteRooms.removeValue(forKey: key)
        let requiredSnapshotEpoch = workspaceRoomStore.recordFreshnessBarrier()
        let existingRoom: WorkspaceRoom? = if workspaceRoomStore.notesReconcileSourceKey == sourceKey {
            workspaceRoomStore.room(id: roomID)
        } else {
            nil
        }
        sameSourcePromotedNoteObservedAt[key] = SameSourcePromotionObservation(
            sourceKey: sourceKey,
            observedAt: sameSourcePromotedNoteClock(),
            requiredSnapshotEpoch: requiredSnapshotEpoch,
            supersededCreatedAt: existingRoom?.createdAt,
            supersededRoomRevision: existingRoom?.revision,
            sawAbsentSincePin: false,
            landed: false
        )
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
             .importLegacy,
             .pinPromotionSource,
             .unpinPromotionSource:
            false
        }
    }

    package func roomNotesAccess(for scope: RoomNoteScope) -> RoomNotesAccess {
        guard let hostID = scope.hostID else {
            let local = agentNotes.access(for: scope, isAvailable: { [weak self] in
                !(self?.resourceRooms.isClosing(scope.roomID) ?? false)
            })
            let recordIfMutation: @MainActor (ManageRoomNotes.Operation) -> Void = { [weak self] operation in
                guard let self, Self.isRoomNoteUserMutation(operation) else { return }
                if
                    self.workspaceRoomStore.room(id: scope.roomID) != nil,
                    let sourceKey = self.workspaceRoomStore.notesReconcileSourceKey {
                    self.agentNotes.tagWorkspaceSource(sourceKey, for: scope)
                }
                let name = self.resourceRooms.sessions.first(where: { $0.id == scope.roomID })?.name
                    ?? self.windowManager.paneStates.values.first(where: { $0.workspaceIdentity?.sessionID == scope.roomID })?.sessionName
                    ?? self.tmuxService.panes.first(where: { $0.workspaceIdentity?.sessionID == scope.roomID })?.sessionName
                    ?? ""
                self.recordRoomUserInteraction(sessionName: name, sessionID: scope.roomID)
            }
            if
                workspaceRoomStore.room(id: scope.roomID) != nil,
                let sourceKey = workspaceRoomStore.notesReconcileSourceKey {
                agentNotes.tagWorkspaceSource(sourceKey, for: scope)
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
        let remoteSourceKey: @MainActor () -> String? = { [weak self] in
            guard let self, self.workspaceRoomStore.room(id: scope.roomID) != nil else { return nil }
            return self.workspaceRoomStore.notesReconcileSourceKey
        }
        let remote: () throws -> RoomNotesAccess = { [weak self] in
            guard let client = self?.viewerConnectionManager?.connection(for: hostID)?.relayClient else {
                throw ViewerRelayClientError.notConnected
            }
            return client.roomNotesAccess(roomID: scope.roomID, workspaceSourceKey: remoteSourceKey())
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
            let access = client.roomNotesAccess(roomID: scope.roomID, workspaceSourceKey: remoteSourceKey())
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
