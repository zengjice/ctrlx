import CtrlxCore
import CtrlxNetworking
import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxSimulatorProtocol
import Dependencies
import Foundation

package extension AppCoordinator {
    var independentResourceCatalog: IndependentResourceCatalog {
        let rooms = resourceRooms.sessions
        let ids = Set(rooms.map(\.id))
        // Native close callbacks can outlive the room's explicit removal.
        return .init(
            rooms: rooms,
            files: hostFileTabs.tabs.filter { $0.resourceSessionID.map(ids.contains) == true },
            browsers: agentBrowser.sharedBrowserTabs.filter { $0.resourceSessionID.map(ids.contains) == true },
            simulators: agentSimulator.sharedSimulatorTabs.filter { $0.resourceSessionID.map(ids.contains) == true }
        )
    }

    func updateResourceRooms(_ panes: [PaneInfo]) {
        resourceRooms.update(panes) { [windowManager] id in
            windowManager.lastUserInteraction(forSessionID: id)
        }
        refreshResourceRooms()
        hostFileTabs.updateResourceRooms(resourceRooms.sessions)
        agentBrowser.updateResourceRooms(resourceRooms.sessions)
        agentSimulator.updateResourceRooms(resourceRooms.sessions)
        if tmuxService.hasAuthoritativePaneSnapshot {
            reconcileDeferredNaturalExits(livePanes: panes)
            if needsAuthoritativeArchiveReconciliation, !archivedAgentTracker.hasExplicitCloseInFlight {
                needsAuthoritativeArchiveReconciliation = false
                reconcilePendingArchivesAfterStartup()
            }
        }
    }

    func recordLocalRoomInteraction(_ session: LocalRoom) {
        guard !session.isOrbie else { return }
        let sessionID = session.resourceRoom?.id
            ?? session.windows.lazy.flatMap(\.panes).compactMap(\.workspaceIdentity?.sessionID).first
        windowManager.recordUserInteraction(
            sessionName: session.sessionName,
            sessionID: sessionID,
            isOrbie: false
        )
    }

    /// Records per-pane browsing recency (e.g. clicking a Mac Room tab or split pane)
    /// without mutating session-level `lastUserInteractionAt` or Recent Room ordering.
    func recordLocalPaneBrowsingInteraction(paneID: String, paneUUID: UUID?) {
        windowManager.recordPaneUserInteraction(paneID: paneID, paneUUID: paneUUID)
    }

    func recordRoomUserInteraction(
        paneID: String,
        sessionName: String? = nil,
        sessionID: UUID? = nil,
        paneUUID: UUID? = nil
    ) {
        if let pane = tmuxService.panes.first(where: { $0.paneId == paneID && !$0.sessionName.isEmpty }) {
            let resolvedID = sessionID ?? pane.workspaceIdentity?.sessionID
            recordLivePaneUserInteraction(
                sessionName: pane.sessionName,
                sessionID: resolvedID,
                orbieHostID: pane.orbieHostID,
                paneID: paneID,
                paneUUID: paneUUID ?? pane.workspaceIdentity?.paneID
            )
            return
        }
        if let pane = windowManager.paneStates[paneID], !pane.sessionName.isEmpty {
            let resolvedID = sessionID ?? pane.workspaceIdentity?.sessionID
            recordLivePaneUserInteraction(
                sessionName: pane.sessionName,
                sessionID: resolvedID,
                orbieHostID: pane.orbieHostID,
                paneID: paneID,
                paneUUID: paneUUID ?? pane.workspaceIdentity?.paneID
            )
            return
        }
        if let sessionName, !sessionName.isEmpty {
            let resolvedID = sessionID
                ?? resourceRooms.sessions.first(where: { $0.name == sessionName })?.id
            let isOrbie = isOrbieResourceRoom(id: resolvedID, name: sessionName)
            windowManager.recordUserInteraction(
                sessionName: sessionName,
                sessionID: resolvedID,
                isOrbie: isOrbie,
                paneID: paneID,
                paneUUID: paneUUID
            )
        } else if let sessionID {
            let resource = resourceRooms.sessions.first { $0.id == sessionID }
            windowManager.recordUserInteraction(
                sessionName: resource?.name ?? "",
                sessionID: sessionID,
                isOrbie: resource?.orbieHostID != nil,
                paneID: paneID,
                paneUUID: paneUUID
            )
        } else if let paneUUID {
            windowManager.recordPaneUserInteraction(paneID: paneID, paneUUID: paneUUID)
        }
    }

    func recordRoomUserInteraction(sessionName: String, sessionID: UUID? = nil) {
        let resolvedID = sessionID
            ?? resourceRooms.sessions.first(where: { $0.name == sessionName })?.id
        let isOrbie = isOrbieResourceRoom(id: resolvedID, name: sessionName)
        windowManager.recordUserInteraction(
            sessionName: sessionName,
            sessionID: resolvedID,
            isOrbie: isOrbie
        )
    }

    struct TerminalInteractionProbeKey: Hashable, Sendable {
        package let target: String
        package let expectedWorkspacePane: WorkspacePaneIdentity?
        package let scope: WorkspaceTerminalInputGuard.Scope
    }

    /// Coalesces off-hot-path tmux ownership probes per target/identity/scope so
    /// rapid typing does not fan out subprocesses while preserving the exact
    /// event timestamp captured when the interaction arrived.
    @discardableResult
    func scheduleTerminalTargetUserInteraction(
        target: String,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        scope: WorkspaceTerminalInputGuard.Scope = .pane
    ) -> Task<Void, Never> {
        let interactionAt = windowManager.activityNow()
        let key = TerminalInteractionProbeKey(
            target: target,
            expectedWorkspacePane: expectedWorkspacePane,
            scope: scope
        )
        if let existing = terminalInteractionProbeTasks[key] {
            pendingTerminalInteractionProbes[key] = max(
                pendingTerminalInteractionProbes[key] ?? .distantPast,
                interactionAt
            )
            return existing
        }
        let task = Task { @MainActor [weak self] in
            var currentAt = interactionAt
            while let self {
                await self.recordTerminalTargetUserInteraction(
                    target: key.target,
                    expectedWorkspacePane: key.expectedWorkspacePane,
                    scope: key.scope,
                    at: currentAt
                )
                guard let nextAt = self.pendingTerminalInteractionProbes.removeValue(forKey: key) else {
                    self.terminalInteractionProbeTasks[key] = nil
                    return
                }
                currentAt = nextAt
            }
        }
        terminalInteractionProbeTasks[key] = task
        return task
    }

    /// Resolves whether a terminal command targets a specific pane (safe for per-pane
    /// recency attribution) versus a window-wide target (`@N`) whose tmux active pane
    /// may belong to a different Agent in a multi-pane window.
    nonisolated static func attributedInteractionPane(
        target: String,
        scope: WorkspaceTerminalInputGuard.Scope,
        expectedWorkspacePane: WorkspacePaneIdentity?,
        room: TmuxService.TerminalInteractionRoom
    ) -> (paneID: String?, paneUUID: UUID?) {
        let targetsExplicitPane = scope == .pane
            || (target.hasPrefix("%") && (room.paneID == nil || room.paneID == target))
        guard targetsExplicitPane else { return (nil, nil) }
        return (
            paneID: room.paneID ?? (target.hasPrefix("%") ? target : nil),
            paneUUID: room.paneUUID ?? (scope == .pane ? expectedWorkspacePane?.paneID : nil)
        )
    }

    /// Queries tmux directly for the room that owns `target` (atomically guarded
    /// by `expectedWorkspacePane` and `scope` when present) so interaction recency
    /// never falls back to stale `panes` / `paneStates` after a `move-window`.
    func recordTerminalTargetUserInteraction(
        target: String,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        scope: WorkspaceTerminalInputGuard.Scope = .pane,
        at interactionAt: Date? = nil
    ) async {
        let interactionAt = interactionAt ?? windowManager.activityNow()
        guard
            let room = await tmuxService.terminalInteractionRoom(
                target: target,
                expectedWorkspacePane: expectedWorkspacePane,
                scope: scope
            ) else {
            return
        }
        let attributed = Self.attributedInteractionPane(
            target: target,
            scope: scope,
            expectedWorkspacePane: expectedWorkspacePane,
            room: room
        )
        recordLivePaneUserInteraction(
            sessionName: room.sessionName,
            sessionID: room.sessionID,
            orbieHostID: room.orbieHostID,
            paneID: attributed.paneID,
            paneUUID: attributed.paneUUID,
            at: interactionAt
        )
    }

    private func recordLivePaneUserInteraction(
        sessionName: String,
        sessionID: UUID?,
        orbieHostID: UUID?,
        paneID: String? = nil,
        paneUUID: UUID? = nil,
        at now: Date? = nil
    ) {
        let isOrbie = orbieHostID != nil || isOrbieResourceRoom(id: sessionID, name: sessionName)
        windowManager.recordUserInteraction(
            sessionName: sessionName,
            sessionID: sessionID,
            isOrbie: isOrbie,
            paneID: paneID,
            paneUUID: paneUUID,
            at: now
        )
    }

    /// Credits a Files mutation (Markdown save or finished upload) to either
    /// a verified live resource room or its source terminal pane.
    func recordFileBrowserUserInteraction(paneID: String?, resourceSessionID: UUID?) {
        if let resourceSessionID, let room = try? resourceRooms.resolve(resourceSessionID) {
            recordRoomUserInteraction(sessionName: room.name, sessionID: room.id)
            return
        }
        if let paneID, !paneID.isEmpty {
            recordRoomUserInteraction(paneID: paneID)
        }
    }

    private func isOrbieResourceRoom(id: UUID?, name: String) -> Bool {
        if let id, resourceRooms.sessions.first(where: { $0.id == id })?.orbieHostID != nil {
            return true
        }
        return !name.isEmpty && resourceRooms.sessions.first(where: { $0.name == name })?.orbieHostID != nil
    }

    nonisolated static func isSimulatorUserInteraction(_ operation: RemoteSimulatorControlOperation) -> Bool {
        switch operation {
        case .takeControl,
             .touch,
             .copy,
             .paste:
            true
        case .releaseControl,
             .readClipboard:
            false
        }
    }

    nonisolated static func isBrowserUserInteraction(_ operation: RemoteBrowserOperation) -> Bool {
        switch operation {
        case .create,
             .openPane,
             .navigate,
             .back,
             .forward,
             .reload,
             .copy,
             .paste,
             .text,
             .key,
             .selectOption,
             .networkPermission:
            true
        case let .pointer(pointer):
            pointer.kind == .down
        case .frame,
             .takeControl,
             .releaseControl,
             .audio,
             .close,
             .fit,
             .extensions,
             .bookmarks:
            false
        }
    }

    nonisolated static func isFileBrowserUserInteraction(_ operation: FileBrowserOperation) -> Bool {
        switch operation {
        case .saveMarkdown,
             .upload(.finish),
             .tabs(.open):
            true
        case .upload,
             .tabs,
             .list,
             .info,
             .repositoryInfo,
             .repositoryFile,
             .read,
             .download,
             .search:
            false
        }
    }

    func refreshResourceRooms() {
        let ids = hostFileTabs.tabs.compactMap(\.resourceSessionID)
            + agentBrowser.sharedBrowserTabs.compactMap(\.resourceSessionID)
            + agentSimulator.sharedSimulatorTabs.compactMap(\.resourceSessionID)
        let roomsWithNotes: Set<UUID> = if agentNotes.hasReadableCatalog {
            Set(resourceRooms.sessions.compactMap { room in
                agentNotes.hasNotesOrPendingMigration(for: .init(hostID: nil, roomID: room.id)) ? room.id : nil
            })
        } else {
            // Preserve persisted resource Rooms until saved notes load cleanly (R7, R19).
            Set(resourceRooms.sessions.map(\.id))
        }
        resourceRooms.retainResources(in: Set(ids), roomsWithNotes: roomsWithNotes)
        tmuxService.resourceRooms = resourceRooms.sessions.filter { (try? resourceRooms.resolve($0.id)) != nil }
        // Retain names of sessions still in `resourceRooms.sessions` (including in-flight closes)
        // so a failed close never drops a manual rank while confirmed removals prune immediately.
        let retainedResourceNames = Set(resourceRooms.sessions.map(\.name))
        if workspaceRecoveryReady, tmuxService.hasAuthoritativePaneSnapshot {
            windowManager.reconcileLocalResourceRoomOrder(resourceSessionNames: retainedResourceNames)
        } else if !retainedResourceNames.isEmpty {
            windowManager.observeResourceRoomNames(retainedResourceNames)
        }
        let panes = tmuxService.layoutPanes
        if agentNotes.hasReadableCatalog, workspaceRecoveryReady, tmuxService.hasAuthoritativePaneSnapshot, panes.allSatisfy({ $0.workspaceIdentity != nil }) {
            var retainedRooms = Set(tmuxService.resourceRooms.map(\.id))
            // Keep in-flight closing resource rooms retained for Notes reconciliation until
            // close succeeds and removes the session, so a rolled-back close never loses Notes (#3).
            retainedRooms.formUnion(resourceRooms.sessions.compactMap { resourceRooms.isClosing($0.id) ? $0.id : nil })
            if let recovery = workspaceRecovery, recovery.phase != .ready || recovery.snapshot?.recovery != nil {
                retainedRooms.formUnion(recovery.snapshot?.sessions.map(\.id) ?? [])
            }
            let allowPruning: Bool
            let ownedWorkspaceRoomIDs: Set<UUID>
            let workspaceSourceKey: String?
            if let localHostID = workspaceRecovery?.hostID {
                ownedWorkspaceRoomIDs = workspaceRoomStore.notesRoomIDs(ownedBy: localHostID)
                retainedRooms.formUnion(ownedWorkspaceRoomIDs)
                workspaceSourceKey = workspaceRoomStore.notesReconcileSourceKey
                // Retain per-`(sourceKey, roomID)` promotion observations as long as their durable
                // pin remains in `AgentNotesStore` so concurrent Primary Hosts or transient source
                // switches never wipe superseded-snapshot tracking (#11).
                sameSourcePromotedNoteObservedAt = sameSourcePromotedNoteObservedAt.filter { key, _ in
                    agentNotes.hasExternalPromotedWorkspaceSource(
                        for: RoomNoteScope(hostID: nil, roomID: key.roomID),
                        matching: key.sourceKey
                    )
                }
                verifiedAbsentSameSourceNoteRooms = verifiedAbsentSameSourceNoteRooms.filter { key, _ in
                    agentNotes.hasExternalPromotedWorkspaceSource(
                        for: RoomNoteScope(hostID: nil, roomID: key.roomID),
                        matching: key.sourceKey
                    )
                }
                // Retain same-source promotion pins persisted in `AgentNotesStore` without deleting
                // durable pins on arrival (preserving external access if this Host later switches
                // away) and without letting a stale pre-delete Room snapshot retire a new pin (#11).
                if let workspaceSourceKey, !workspaceSourceKey.isEmpty {
                    let activePinnedIDs = agentNotes.promotedRoomIDs(forSourceKey: workspaceSourceKey, hostID: nil)
                    let currentTime = sameSourcePromotedNoteClock()
                    let isAuthoritative = workspaceRoomStore.isAuthoritativeForNotesReconcile
                    for roomID in activePinnedIDs {
                        let key = SameSourcePromotionKey(sourceKey: workspaceSourceKey, roomID: roomID)
                        let liveRoom = workspaceRoomStore.room(id: roomID)
                        var observation: SameSourcePromotionObservation
                        if let existing = sameSourcePromotedNoteObservedAt[key] {
                            observation = existing
                        } else {
                            observation = SameSourcePromotionObservation(
                                sourceKey: workspaceSourceKey,
                                observedAt: currentTime,
                                supersededCreatedAt: nil,
                                supersededRoomRevision: nil,
                                sawAbsentSincePin: false,
                                landed: isAuthoritative && liveRoom != nil
                            )
                        }
                        if let liveRoom {
                            let snapshotPostDatesPin = workspaceRoomStore.authoritativeSnapshotRequestEpoch >= observation.requiredSnapshotEpoch
                            if !observation.landed, isAuthoritative, snapshotPostDatesPin {
                                let isNewRoomInstance: Bool = if let oldCreatedAt = observation.supersededCreatedAt {
                                    observation.sawAbsentSincePin
                                        || liveRoom.createdAt != oldCreatedAt
                                        || (observation.supersededRoomRevision.map { liveRoom.revision < $0 } ?? false)
                                } else {
                                    true
                                }
                                if isNewRoomInstance {
                                    observation.landed = true
                                }
                            }
                            sameSourcePromotedNoteObservedAt[key] = observation
                            if !observation.landed {
                                retainedRooms.insert(roomID)
                            }
                            continue
                        }
                        if isAuthoritative, workspaceRoomStore.authoritativeSnapshotRequestEpoch >= observation.requiredSnapshotEpoch {
                            observation.sawAbsentSincePin = true
                        }
                        sameSourcePromotedNoteObservedAt[key] = observation
                        if observation.landed {
                            // Genuine post-landing deletion: allow reconcile to prune activeKey.
                            continue
                        }
                        if
                            let verifiedAt = verifiedAbsentSameSourceNoteRooms[key],
                            verifiedAt >= observation.observedAt {
                            continue
                        }
                        retainedRooms.insert(roomID)
                        if
                            isAuthoritative,
                            currentTime.timeIntervalSince(observation.observedAt) >= Self.sameSourcePromotedNoteProtectionTTL,
                            !inFlightSameSourcePinVerifications.contains(key) {
                            scheduleExpiredSameSourcePinVerification(
                                roomID: roomID,
                                expectedSourceKey: workspaceSourceKey,
                                observedAt: observation.observedAt
                            )
                        }
                    }
                }
                // Never prune persisted Notes while unified Room metadata is initializing,
                // switching accounts, unconfigured, stale behind a newer revision hint,
                // or running on an offline cache.
                allowPruning = workspaceRoomStore.isAuthoritativeForNotesReconcile
            } else {
                ownedWorkspaceRoomIDs = []
                workspaceSourceKey = nil
                allowPruning = false
            }
            agentNotes.reconcile(
                hostID: nil,
                livePanes: panes.compactMap(\.workspaceIdentity),
                resourceRoomIDs: retainedRooms,
                workspaceRoomIDs: ownedWorkspaceRoomIDs,
                workspaceSourceKey: workspaceSourceKey,
                allowPruning: allowPruning
            )
        }
    }

    private func scheduleExpiredSameSourcePinVerification(
        roomID: UUID,
        expectedSourceKey: String,
        observedAt: Date
    ) {
        let sourceToken = workspaceRoomStore.captureSourceToken()
        guard sourceToken.sourceKey == expectedSourceKey else { return }
        let key = SameSourcePromotionKey(sourceKey: expectedSourceKey, roomID: roomID)
        inFlightSameSourcePinVerifications.insert(key)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inFlightSameSourcePinVerifications.remove(key) }
            guard let fresh = await self.workspaceRoomStore.refresh(forceFresh: true) else {
                // Offline or transient failure: keep provisional protection intact until a fresh
                // authoritative response succeeds (#11).
                return
            }
            guard self.workspaceRoomStore.captureSourceToken() == sourceToken else {
                return
            }
            if fresh.room(id: roomID) != nil {
                self.refreshResourceRooms()
                return
            }
            if
                let current = self.sameSourcePromotedNoteObservedAt[key],
                current.observedAt <= observedAt {
                self.verifiedAbsentSameSourceNoteRooms[key] = self.sameSourcePromotedNoteClock()
                self.refreshResourceRooms()
            }
        }
    }

    func setRoomPinned(
        _ pinned: Bool,
        for sessionName: String,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        resourceSessionID: UUID? = nil
    ) async throws {
        let liveIdentity = tmuxService.panes.first(where: { $0.sessionName == sessionName })?.workspaceIdentity
            ?? windowManager.paneStates.values.first(where: { $0.sessionName == sessionName })?.workspaceIdentity
        let hasTmuxPanes = windowManager.paneStates.values.contains { $0.sessionName == sessionName }
            || tmuxService.panes.contains { $0.sessionName == sessionName }

        if let resourceSessionID {
            let resource = try resourceRooms.resolve(resourceSessionID)
            guard resource.name == sessionName else {
                throw FileBrowserError.message("The room changed. Select it again.")
            }
            if hasTmuxPanes {
                guard let liveIdentity, liveIdentity.sessionID == resourceSessionID else {
                    throw FileBrowserError.message("The room changed. Select it again.")
                }
                try await windowManager.setSessionPinned(
                    pinned,
                    for: sessionName,
                    expectedWorkspacePane: liveIdentity,
                    broadcast: false
                )
                if resourceRooms.setPinned(pinned, id: resourceSessionID) {
                    refreshResourceRooms()
                }
                await connectedViewerManager?.pushSessionStateToAll()
                return
            }
            guard resourceRooms.setPinned(pinned, id: resourceSessionID) else {
                throw FileBrowserError.message("This room is no longer available.")
            }
            refreshResourceRooms()
            await connectedViewerManager?.pushSessionStateToAll()
            return
        }

        if hasTmuxPanes {
            try await windowManager.setSessionPinned(
                pinned,
                for: sessionName,
                expectedWorkspacePane: expectedWorkspacePane,
                broadcast: false
            )
            let updated: Bool = if let sessionID = expectedWorkspacePane?.sessionID ?? liveIdentity?.sessionID {
                resourceRooms.setPinned(pinned, id: sessionID)
            } else {
                resourceRooms.setPinned(pinned, for: sessionName)
            }
            if updated {
                refreshResourceRooms()
            }
            await connectedViewerManager?.pushSessionStateToAll()
            return
        }

        if let expectedWorkspacePane {
            guard
                let resource = try? resourceRooms.resolve(expectedWorkspacePane.sessionID),
                resource.name == sessionName,
                resourceRooms.setPinned(pinned, id: resource.id)
            else {
                throw FileBrowserError.message("The room changed. Select it again.")
            }
        } else {
            guard resourceRooms.setPinned(pinned, for: sessionName) else {
                throw FileBrowserError.message("This room is no longer available.")
            }
        }
        refreshResourceRooms()
        await connectedViewerManager?.pushSessionStateToAll()
    }

    func setCLISessionPinned(_ pinned: Bool, sessionId: String?, paneId: String?) async throws {
        if
            let sessionId,
            await !tmuxService.sessionExists(named: sessionId),
            let resourceRoom = resourceRooms.availableSessions.first(where: { $0.name == sessionId }) {
            try await setRoomPinned(
                pinned,
                for: resourceRoom.name,
                resourceSessionID: resourceRoom.id
            )
            return
        }
        let resolvedSession = try await Self.resolveSessionTarget(
            sessionId: sessionId,
            paneId: paneId,
            tmux: tmuxService,
            method: "session.set_pinned"
        )
        try await setRoomPinned(
            pinned,
            for: resolvedSession.info.sessionName,
            expectedWorkspacePane: resolvedSession.identity
        )
    }

    func handleResourceTab(_ request: ResourceTabRequest) async throws -> ResourceTabResponse {
        let session = try resourceRooms.reserve(request.sessionID)
        defer {
            resourceRooms.release(session.id)
            refreshResourceRooms()
        }
        switch request.operation {
        case let .open(kind, location):
            switch kind {
            case .files:
                let file = try hostFileTabs.open(session: session, directory: location, sourceRoomID: request.sourceRoomID)
                do {
                    try sessionTabLayouts.placeNewHumanFile(
                        file.id, sessionID: session.id, catalog: roomTabCatalogs[session.id] ?? [],
                        humanFiles: Set(hostFileTabs.tabs.filter { $0.resourceSessionID == session.id && $0.group == .human && $0.sourcePaneID == nil }.map { .file($0.id) })
                    )
                } catch {
                    hostFileTabs.close(file.id)
                    throw error
                }
                recordRoomUserInteraction(sessionName: session.name, sessionID: session.id)
                return .init(file: file)
            case .browser:
                let url: URL?
                if let location {
                    guard let parsed = URL(string: location), BrowserWebURL.isSupported(parsed) else {
                        throw FileBrowserError.message("Enter an HTTP or HTTPS address.")
                    }
                    url = parsed
                } else {
                    url = nil
                }
                let tab = try await agentBrowser.openResourceBrowser(session: session, url: url, sourceRoomID: request.sourceRoomID)
                do { _ = try resourceRooms.resolve(session.id) }
                catch {
                    agentBrowser.closeResourceRoom(session.id)
                    throw error
                }
                guard let descriptor = agentBrowser.sharedBrowserTabs.first(where: { $0.id == tab.id }) else {
                    throw FileBrowserError.message("The browser tab closed while opening.")
                }
                recordRoomUserInteraction(sessionName: session.name, sessionID: session.id)
                return .init(browser: descriptor)
            case .simulator:
                let tab = try await agentSimulator.openResourceSimulator(session: session, sourceRoomID: request.sourceRoomID) { [weak self] in
                    guard let self else { throw CancellationError() }
                    _ = try self.resourceRooms.resolve(session.id)
                }
                recordRoomUserInteraction(sessionName: session.name, sessionID: session.id)
                return .init(simulator: tab)
            }
        case .closeSession:
            try await closeResourceRoom(
                session,
                skipArchive: request.skipArchive == true,
                expectedPaneIDs: request.expectedPaneIDs,
                workspaceSourceKey: request.workspaceSourceKey
            )
            return .init()
        case let .sendPath(tabID, path, agentID):
            @Dependency(SimulatorSystemClient.self) var system
            guard
                hostFileTabs.tabs.contains(where: { $0.id == tabID && $0.resourceSessionID == session.id }),
                path.hasPrefix("/"), !path.contains("\0"), path.utf8.count <= 8_192,
                let target = try await resourceAgents(in: session.id).first(where: { $0.agent.id == agentID }),
                let pane = tmuxService.panes.first(where: { $0.paneId == target.agent.paneID && $0.workspaceIdentity?.sessionID == session.id }),
                let identity = pane.workspaceIdentity,
                try system.inspect(target.owner.pid).owner == target.owner,
                let content = DroppedPathFormatter.format(urls: [URL(fileURLWithPath: path)]) else {
                throw FileBrowserError.message("The file tab or chosen Agent changed. Choose the recipient again.")
            }
            try await tmuxService.loadAndPasteBuffer(target: pane.paneId, content: " \(content) ", bufferName: "ctrlx-path-\(UUID().uuidString)", expectedWorkspacePane: identity)
            recordRoomUserInteraction(sessionName: session.name, sessionID: session.id)
            return .init()
        case .agents:
            return try await .init(agents: resourceAgents(in: session.id).map(\.agent))
        case let .authorize(kind, tabID, agentID):
            try await authorizeResource(kind, tabID: tabID, sessionID: session.id, agentID: agentID)
            recordRoomUserInteraction(sessionName: session.name, sessionID: session.id)
            return .init()
        case let .revoke(kind, tabID):
            try revokeResource(kind, tabID: tabID, sessionID: session.id)
            recordRoomUserInteraction(sessionName: session.name, sessionID: session.id)
            return .init()
        case let .returnControl(kind, tabID):
            let grant: ResourceTabGrant?
            switch kind {
            case .browser: grant = agentBrowser.sharedBrowserTabs.first { $0.id == tabID && $0.resourceSessionID == session.id }?.grant
            case .simulator: grant = agentSimulator.sharedSimulatorTabs.first { $0.id == tabID && $0.resourceSessionID == session.id }?.grant
            case .files: grant = nil
            }
            guard let grant else { throw FileBrowserError.message("This tab has no active Agent authorization.") }
            try await authorizeResource(kind, tabID: tabID, sessionID: session.id, agentID: grant.agent.id)
            recordRoomUserInteraction(sessionName: session.name, sessionID: session.id)
            return .init()
        }
    }

    struct ResourceAgentTarget {
        package let agent: ResourceAgent
        package let owner: SimulatorOwner
    }

    func resourceAgents(in sessionID: UUID) async throws -> [ResourceAgentTarget] {
        @Dependency(SimulatorSystemClient.self) var system
        guard
            let registry = pluginRegistry,
            let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: registry.processNamesByPlugin, refreshSnapshot: true) else {
            throw FileBrowserError.message("Cannot inspect running Agents. Try again after the Host is ready.")
        }
        _ = try resourceRooms.resolve(sessionID)
        return detected.keys.sorted().compactMap { paneID in
            guard
                let candidate = detected[paneID], candidate.processIDs.count == 1,
                let process = candidate.processIDs.first, let pid = Int32(process),
                let pane = tmuxService.panes.first(where: { $0.paneId == paneID && $0.workspaceIdentity?.sessionID == sessionID }),
                let owner = try? system.inspect(pid).owner else { return nil }
            return .init(agent: .init(id: owner.key, title: "\(pane.windowName) · \(candidate.pluginID)", paneID: paneID), owner: owner)
        }
    }

    private func authorizeResource(_ kind: ResourceTabKind, tabID: UUID, sessionID: UUID, agentID: String) async throws {
        guard let target = try await resourceAgents(in: sessionID).first(where: { $0.agent.id == agentID }) else {
            throw FileBrowserError.message("The chosen Agent is no longer running in this room.")
        }
        let conversation = await resourceIdentity(for: target.owner)
        switch kind {
        case .browser: try agentBrowser.setResourceGrant(tabID: tabID, sessionID: sessionID, agent: target.agent, owner: target.owner, conversation: conversation)
        case .simulator: try await agentSimulator.setResourceGrant(tabID: tabID, sessionID: sessionID, agent: target.agent, owner: target.owner, conversation: conversation)
        case .files: throw FileBrowserError.message("Files supports sending paths, not Agent control.")
        }
        do {
            guard try await resourceAgents(in: sessionID).contains(where: { $0.owner == target.owner && $0.agent.paneID == target.agent.paneID }) else {
                throw FileBrowserError.message("The Agent moved or exited during authorization.")
            }
        } catch {
            // A second Viewer may already have authorized a different Agent.
            let current = kind == .browser
                ? agentBrowser.sharedBrowserTabs.first(where: { $0.id == tabID })?.grant
                : agentSimulator.sharedSimulatorTabs.first(where: { $0.id == tabID })?.grant
            if current?.agent.id == target.agent.id {
                try revokeResource(kind, tabID: tabID, sessionID: sessionID)
            }
            throw error
        }
    }

    private func revokeResource(_ kind: ResourceTabKind, tabID: UUID, sessionID: UUID) throws {
        switch kind {
        case .browser: try agentBrowser.revokeResourceGrant(tabID: tabID, sessionID: sessionID)
        case .simulator: try agentSimulator.revokeResourceGrant(tabID: tabID, sessionID: sessionID)
        case .files: throw FileBrowserError.message("Files has no Agent authorization.")
        }
    }

    /// Returns true if any live pane belonging to persistent `sessionID` (or `sessionName`
    /// when `sessionID` is unavailable) is currently claimed by a unified Room on this Host,
    /// or if local Host identity cannot be verified while claimed Agents exist (#2/#3).
    func localSessionHasClaimedWorkspaceAgents(sessionID: UUID?, sessionName: String? = nil) async -> Bool {
        let claimed = workspaceRoomStore.claimedAgentIDs
        guard !claimed.isEmpty else { return false }
        guard let localHostID = workspaceRecovery?.hostID else { return true }
        let panes = await tmuxService.refreshPanes()
        let matchingPanes: [PaneInfo]
        if let sessionID {
            matchingPanes = panes.filter { $0.workspaceIdentity?.sessionID == sessionID }
        } else if let sessionName {
            matchingPanes = panes.filter { $0.sessionName == sessionName }
        } else {
            return true
        }
        return matchingPanes.contains { pane in
            guard let paneUUID = pane.workspaceIdentity?.paneID else { return true }
            return claimed.contains(AgentID(hostID: localHostID, paneID: paneUUID))
        }
    }

    enum CloseMembershipAuthority: Equatable, Sendable {
        /// Caller shares this Host's authoritative `workspaceRoomStore` (local UI, hosted Relay
        /// account, or self-hosted Host configured with the same Primary Room Host).
        case localStore
        /// Self-hosted Host running an independent local store that still has a live viewer
        /// connection to the caller's Primary Room Host and can verify against it directly.
        case pairedPrimaryHost(pairID: String, ownerHostID: UUID)
        /// Independent one-way paired Host with no transport to the caller's private local store.
        case externalUnreachable
    }

    @MainActor
    final private class CloseAuthoritySnapshotBox {
        package var snapshot: WorkspaceRoomsSnapshot?
    }

    @MainActor
    final private class CloseFreshPanesBox {
        package var panes: [PaneInfo] = []
    }

    func resolveCloseMembershipAuthority(callerSourceKey: String?) -> CloseMembershipAuthority {
        let trimmed = callerSourceKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        if normalized == nil || normalized == workspaceRoomStore.notesReconcileSourceKey {
            return .localStore
        }
        if
            let normalized,
            normalized.hasPrefix("local:"),
            let ownerHostID = UUID(uuidString: String(normalized.dropFirst("local:".count))),
            let pairID = remoteRoomStore?.workspaceCatalogsByHost.first(where: { $0.value.scope.hostID == ownerHostID })?.key {
            return .pairedPrimaryHost(pairID: pairID, ownerHostID: ownerHostID)
        }
        return .externalUnreachable
    }

    /// Builds paired async refresh + synchronous pre-kill ownership checks for a close
    /// operation, routing against the caller's authoritative Room source and fencing against
    /// mid-close source/account switches (including switches during confirmation dialogs) (#2/#3).
    func makeCloseMembershipGuards(
        callerSourceKey: String?,
        expectedSourceToken: WorkspaceRoomSourceToken? = nil,
        verify: @escaping @MainActor @Sendable (CloseMembershipAuthority, WorkspaceRoomsSnapshot?) throws -> Void
    ) -> (
        refresh: @MainActor @Sendable () async throws -> Void,
        check: @MainActor @Sendable () throws -> Void
    ) {
        let authority = resolveCloseMembershipAuthority(callerSourceKey: callerSourceKey)
        let initialSourceToken = expectedSourceToken ?? workspaceRoomStore.captureSourceToken()
        let box = CloseAuthoritySnapshotBox()
        let refresh: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw WorkspaceRecoveryError("Host is shutting down.") }
            if let expectedSourceToken, self.workspaceRoomStore.captureSourceToken() != expectedSourceToken {
                throw WorkspaceRecoveryError("Active Room storage changed while closing. Verify Room membership and try again.")
            }
            switch authority {
            case .localStore:
                guard self.workspaceRoomStore.captureSourceToken() == initialSourceToken else {
                    throw WorkspaceRecoveryError("Active Room storage changed while closing. Verify Room membership and try again.")
                }
                switch self.workspaceRoomStore.source {
                case .relayAccount,
                     .primaryRemoteHost:
                    guard await self.workspaceRoomStore.refresh(forceFresh: true) != nil else {
                        throw WorkspaceRecoveryError("Could not verify Room membership while offline. Reconnect and try closing again.")
                    }
                    guard self.workspaceRoomStore.captureSourceToken() == initialSourceToken else {
                        throw WorkspaceRecoveryError("Active Room storage changed while closing. Verify Room membership and try again.")
                    }
                case .localHost,
                     .unconfigured:
                    break
                }
            case let .pairedPrimaryHost(pairID, ownerHostID):
                box.snapshot = try await self.workspaceRoomStore.fetchRemoteHostSnapshot(
                    pairID: pairID,
                    expectedHostID: ownerHostID
                )
            case .externalUnreachable:
                box.snapshot = nil
            }
        }
        let check: @MainActor @Sendable () throws -> Void = { [weak self] in
            if let expectedSourceToken {
                guard let self else { throw WorkspaceRecoveryError("Host is shutting down.") }
                guard self.workspaceRoomStore.captureSourceToken() == expectedSourceToken else {
                    throw WorkspaceRecoveryError("Active Room storage changed while closing. Verify Room membership and try again.")
                }
            }
            if authority == .localStore {
                guard let self else { throw WorkspaceRecoveryError("Host is shutting down.") }
                guard self.workspaceRoomStore.captureSourceToken() == initialSourceToken else {
                    throw WorkspaceRecoveryError("Active Room storage changed while closing. Verify Room membership and try again.")
                }
                // Never freeze a stale snapshot for `.localStore`: always read live
                // `workspaceRoomStore.snapshot` synchronously at check time (#2/#3).
                try verify(authority, nil)
                return
            }
            try verify(authority, box.snapshot)
        }
        return (refresh: refresh, check: check)
    }

    /// Synchronously verifies right before physical close that no live pane in the target
    /// session is claimed by a unified Room, failing closed when Host/pane identity cannot
    /// be confirmed while claimed Room Agents exist (#2/#3).
    func verifyLocalSessionUnclaimedForClose(
        sessionID: UUID?,
        sessionName: String? = nil,
        additionalPanes: [PaneInfo] = [],
        authority: CloseMembershipAuthority = .localStore,
        snapshot: WorkspaceRoomsSnapshot? = nil
    ) throws {
        let effectiveSnapshot: WorkspaceRoomsSnapshot
        switch authority {
        case .localStore:
            effectiveSnapshot = snapshot ?? workspaceRoomStore.snapshot
        case .pairedPrimaryHost:
            guard let snapshot else {
                throw FileBrowserError.message("Could not verify Room membership with the Primary Host before closing.")
            }
            effectiveSnapshot = snapshot
        case .externalUnreachable:
            // Still protect this Host's own local Rooms against whole-session close.
            effectiveSnapshot = workspaceRoomStore.snapshot
        }
        let claimed = effectiveSnapshot.claimedAgentIDs
        guard !claimed.isEmpty else { return }
        guard let localHostID = workspaceRecovery?.hostID else {
            throw FileBrowserError.message("This folder contains Agents belonging to a Room and cannot be closed as a whole.")
        }
        let allInfoPanes = tmuxService.panes + additionalPanes
        let matchingInfoPanes: [PaneInfo] = if let sessionID {
            allInfoPanes.filter { $0.workspaceIdentity?.sessionID == sessionID }
        } else if let sessionName {
            allInfoPanes.filter { $0.sessionName == sessionName }
        } else {
            []
        }
        let matchingStatePanes: [PaneState] = if let sessionID {
            windowManager.paneStates.values.filter { $0.workspaceIdentity?.sessionID == sessionID }
        } else if let sessionName {
            windowManager.paneStates.values.filter { $0.sessionName == sessionName }
        } else {
            []
        }
        if sessionID == nil && sessionName == nil {
            throw FileBrowserError.message("This folder contains Agents belonging to a Room and cannot be closed as a whole.")
        }
        for pane in matchingInfoPanes {
            guard let paneUUID = pane.workspaceIdentity?.paneID else {
                throw FileBrowserError.message("This folder contains Agents belonging to a Room and cannot be closed as a whole.")
            }
            if claimed.contains(AgentID(hostID: localHostID, paneID: paneUUID)) {
                throw FileBrowserError.message("This folder contains Agents belonging to a Room and cannot be closed as a whole.")
            }
        }
        for pane in matchingStatePanes {
            guard let paneUUID = pane.workspaceIdentity?.paneID else {
                throw FileBrowserError.message("This folder contains Agents belonging to a Room and cannot be closed as a whole.")
            }
            if claimed.contains(AgentID(hostID: localHostID, paneID: paneUUID)) {
                throw FileBrowserError.message("This folder contains Agents belonging to a Room and cannot be closed as a whole.")
            }
        }
    }

    /// Synchronously verifies right before physical close that no live pane in the target
    /// window is claimed by a unified Room, failing closed when Host/pane identity cannot
    /// be confirmed while claimed Room Agents exist (#2/#3).
    func verifyLocalWindowUnclaimedForClose(
        windowID: UUID?,
        windowTarget: String,
        sessionName: String? = nil,
        authority: CloseMembershipAuthority = .localStore,
        snapshot: WorkspaceRoomsSnapshot? = nil
    ) throws {
        let effectiveSnapshot: WorkspaceRoomsSnapshot
        switch authority {
        case .localStore:
            effectiveSnapshot = snapshot ?? workspaceRoomStore.snapshot
        case .pairedPrimaryHost:
            guard let snapshot else {
                throw FileBrowserError.message("Could not verify Room membership with the Primary Host before closing.")
            }
            effectiveSnapshot = snapshot
        case .externalUnreachable:
            effectiveSnapshot = workspaceRoomStore.snapshot
        }
        let claimed = effectiveSnapshot.claimedAgentIDs
        guard !claimed.isEmpty else { return }
        guard let localHostID = workspaceRecovery?.hostID else {
            throw FileBrowserError.message("This window contains Agents belonging to a Room and cannot be closed as a whole.")
        }
        let matchesInfo: (PaneInfo) -> Bool = { pane in
            if let windowID, let paneWindowID = pane.workspaceIdentity?.windowID {
                return paneWindowID == windowID
            }
            if pane.stableWindowId == windowTarget || pane.tmuxWindowId == windowTarget || windowTarget == "\(pane.sessionName):\(pane.windowIndex)" {
                return sessionName == nil || pane.sessionName == sessionName
            }
            return false
        }
        let matchesState: (PaneState) -> Bool = { pane in
            if let windowID, let paneWindowID = pane.workspaceIdentity?.windowID {
                return paneWindowID == windowID
            }
            if pane.stableWindowId == windowTarget || pane.tmuxWindowId == windowTarget || windowTarget == "\(pane.sessionName):\(pane.windowIndex)" {
                return sessionName == nil || pane.sessionName == sessionName
            }
            return false
        }
        for pane in tmuxService.panes where matchesInfo(pane) {
            guard let paneUUID = pane.workspaceIdentity?.paneID else {
                throw FileBrowserError.message("This window contains Agents belonging to a Room and cannot be closed as a whole.")
            }
            if claimed.contains(AgentID(hostID: localHostID, paneID: paneUUID)) {
                throw FileBrowserError.message("This window contains Agents belonging to a Room and cannot be closed as a whole.")
            }
        }
        for pane in windowManager.paneStates.values where matchesState(pane) {
            guard let paneUUID = pane.workspaceIdentity?.paneID else {
                throw FileBrowserError.message("This window contains Agents belonging to a Room and cannot be closed as a whole.")
            }
            if claimed.contains(AgentID(hostID: localHostID, paneID: paneUUID)) {
                throw FileBrowserError.message("This window contains Agents belonging to a Room and cannot be closed as a whole.")
            }
        }
    }

    /// Synchronously verifies right before physical close that a single-pane close still
    /// matches its authorized Room membership (either member of `expectedWorkspaceRoomID`
    /// or unclaimed fallback when `requireUnclaimedMembership` is true) (#2/#3).
    func verifyLocalPaneMembershipForClose(
        paneID: String,
        paneUUID: UUID?,
        expectedWorkspaceRoomID: UUID?,
        requireUnclaimedMembership: Bool,
        authority: CloseMembershipAuthority = .localStore,
        snapshot: WorkspaceRoomsSnapshot? = nil
    ) throws {
        let effectivePaneUUID = paneUUID
            ?? tmuxService.panes.first(where: { $0.paneId == paneID })?.workspaceIdentity?.paneID
            ?? windowManager.paneStates[paneID]?.workspaceIdentity?.paneID
        if let expectedWorkspaceRoomID {
            switch authority {
            case .externalUnreachable:
                // Independent one-way self-hosted Host does not hold the caller's private
                // Primary Host Room store; single-pane identity is still enforced by
                // `expectedWorkspacePane` (serverID + paneUUID).
                return
            case .localStore:
                let effectiveSnapshot = snapshot ?? workspaceRoomStore.snapshot
                guard
                    let localHostID = workspaceRecovery?.hostID,
                    let effectivePaneUUID,
                    effectiveSnapshot.room(id: expectedWorkspaceRoomID)?.contains(hostID: localHostID, paneID: effectivePaneUUID) == true else {
                    throw FileBrowserError.message("This Agent is no longer a member of this Room.")
                }
                return
            case .pairedPrimaryHost:
                guard
                    let snapshot,
                    let localHostID = workspaceRecovery?.hostID,
                    let effectivePaneUUID,
                    snapshot.room(id: expectedWorkspaceRoomID)?.contains(hostID: localHostID, paneID: effectivePaneUUID) == true else {
                    throw FileBrowserError.message("This Agent is no longer a member of this Room.")
                }
                return
            }
        }
        if requireUnclaimedMembership {
            let effectiveSnapshot: WorkspaceRoomsSnapshot
            switch authority {
            case .localStore:
                effectiveSnapshot = snapshot ?? workspaceRoomStore.snapshot
            case .pairedPrimaryHost:
                guard let snapshot else {
                    throw FileBrowserError.message("Could not verify Room membership with the Primary Host before closing.")
                }
                effectiveSnapshot = snapshot
            case .externalUnreachable:
                effectiveSnapshot = workspaceRoomStore.snapshot
            }
            guard !effectiveSnapshot.claimedAgentIDs.isEmpty else { return }
            guard
                let localHostID = workspaceRecovery?.hostID,
                let effectivePaneUUID,
                !effectiveSnapshot.claimedAgentIDs.contains(AgentID(hostID: localHostID, paneID: effectivePaneUUID)) else {
                throw FileBrowserError.message("This Agent now belongs to a Room and cannot be closed from this folder.")
            }
        }
    }

    func closeResourceRoom(
        _ session: ResourceRoom,
        skipArchive: Bool = false,
        expectedPaneIDs: [String]? = nil,
        workspaceSourceKey: String? = nil,
        expectedSourceToken: WorkspaceRoomSourceToken? = nil
    ) async throws {
        let freshPanesBox = CloseFreshPanesBox()
        let guards = makeCloseMembershipGuards(
            callerSourceKey: workspaceSourceKey,
            expectedSourceToken: expectedSourceToken
        ) { [weak self] authority, snapshot in
            let fallbackName = freshPanesBox.panes.first?.sessionName
                ?? self?.tmuxService.panes.first(where: { $0.workspaceIdentity?.sessionID == session.id })?.sessionName
                ?? session.name
            try self?.verifyLocalSessionUnclaimedForClose(
                sessionID: session.id,
                sessionName: fallbackName,
                additionalPanes: freshPanesBox.panes,
                authority: authority,
                snapshot: snapshot
            )
        }
        try await guards.refresh()
        // Fence new terminals/resources from attaching to `session.id` BEFORE reading live
        // tmux panes and performing scope/membership validation (#3).
        resourceRooms.beginClosing(session.id)
        refreshResourceRooms()
        let browserIDs: Set<UUID>
        let simulatorIDs: Set<UUID>
        do {
            // Use `readWorkspacePanes()` (never `refreshPanes()`) so an in-flight background
            // refresh or transient tmux read failure can never return a stale empty cache (#3).
            let livePanes = try await tmuxService.readWorkspacePanes()
            let liveSessionPanes = livePanes.filter { $0.workspaceIdentity?.sessionID == session.id }
            freshPanesBox.panes = liveSessionPanes
            let liveSessionPaneIDs = Set(liveSessionPanes.map(\.paneId))
            if let expectedPaneIDs {
                if expectedPaneIDs.isEmpty {
                    guard liveSessionPaneIDs.isEmpty else {
                        throw WorkspaceRecoveryCloseRequest.scopeChanged
                    }
                } else {
                    guard liveSessionPaneIDs.isSubset(of: Set(expectedPaneIDs)) else {
                        throw WorkspaceRecoveryCloseRequest.scopeChanged
                    }
                }
            }
            try await guards.refresh()
            try guards.check()

            let effectiveExpectedPaneIDs: [String]? = if let expectedPaneIDs {
                expectedPaneIDs
            } else {
                liveSessionPaneIDs.isEmpty ? nil : Array(liveSessionPaneIDs).sorted()
            }
            browserIDs = Set(agentBrowser.sharedBrowserTabs.filter { $0.sourcePaneID.map(liveSessionPaneIDs.contains) == true }.map(\.id))
            simulatorIDs = Set(agentSimulator.sharedSimulatorTabs.filter { $0.sourcePaneID.map(liveSessionPaneIDs.contains) == true }.map(\.id))
            if let pane = liveSessionPanes.first {
                try await tmuxService.killSession(
                    pane.sessionName,
                    expectedWorkspacePane: pane.workspaceIdentity,
                    skipArchive: skipArchive,
                    expectedPaneIDs: effectiveExpectedPaneIDs,
                    refreshBeforePhysicalCloseCheck: guards.refresh,
                    beforePhysicalCloseCheck: guards.check
                )
            } else {
                // Re-read live panes directly from tmux after the final async `guards.refresh()`
                // for 0-pane resource rooms in case a terminal appeared concurrently (#3).
                let recheckedPanes = try await tmuxService.readWorkspacePanes()
                let recheckedSessionPanes = recheckedPanes.filter { $0.workspaceIdentity?.sessionID == session.id }
                guard recheckedSessionPanes.isEmpty else {
                    throw WorkspaceRecoveryCloseRequest.scopeChanged
                }
            }
        } catch {
            resourceRooms.cancelClosing(session)
            updateResourceRooms(tmuxService.panes)
            throw error
        }
        resourceRooms.remove(session.id)
        windowManager.removeUserInteraction(forSessionID: session.id)
        let layoutRemoval = Result { try sessionTabLayouts.remove(session.id) }
        hostFileTabs.closeSession(session.id)
        agentBrowser.closeResourceRoom(session.id, including: browserIDs)
        await agentSimulator.closeResourceRoom(session.id, including: simulatorIDs)
        refreshResourceRooms()
        try layoutRemoval.get()
    }
}
