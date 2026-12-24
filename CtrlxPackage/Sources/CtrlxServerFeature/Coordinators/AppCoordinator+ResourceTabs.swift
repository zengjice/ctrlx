import CtrlxCommon
import CtrlxNetworking
import CtrlxSimulatorProtocol
import Dependencies
import Foundation

extension AppCoordinator {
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

    func recordRoomUserInteraction(paneID: String, sessionName: String? = nil, sessionID: UUID? = nil) {
        if let pane = tmuxService.panes.first(where: { $0.paneId == paneID && !$0.sessionName.isEmpty }) {
            let resolvedID = sessionID ?? pane.workspaceIdentity?.sessionID
            recordLivePaneUserInteraction(
                sessionName: pane.sessionName,
                sessionID: resolvedID,
                orbieHostID: pane.orbieHostID
            )
            return
        }
        if let pane = windowManager.paneStates[paneID], !pane.sessionName.isEmpty {
            let resolvedID = sessionID ?? pane.workspaceIdentity?.sessionID
            recordLivePaneUserInteraction(
                sessionName: pane.sessionName,
                sessionID: resolvedID,
                orbieHostID: pane.orbieHostID
            )
            return
        }
        if let sessionName, !sessionName.isEmpty {
            recordRoomUserInteraction(sessionName: sessionName, sessionID: sessionID)
        } else if let sessionID {
            let resource = resourceRooms.sessions.first { $0.id == sessionID }
            windowManager.recordUserInteraction(
                sessionName: resource?.name ?? "",
                sessionID: sessionID,
                isOrbie: resource?.orbieHostID != nil
            )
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
        let target: String
        let expectedWorkspacePane: WorkspacePaneIdentity?
        let scope: WorkspaceTerminalInputGuard.Scope
    }

    /// Coalesces off-hot-path tmux ownership probes per target/identity/scope so
    /// rapid typing does not fan out subprocesses while still capturing a move
    /// that occurs while a prior probe is in flight.
    @discardableResult
    func scheduleTerminalTargetUserInteraction(
        target: String,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        scope: WorkspaceTerminalInputGuard.Scope = .pane
    ) -> Task<Void, Never> {
        let key = TerminalInteractionProbeKey(
            target: target,
            expectedWorkspacePane: expectedWorkspacePane,
            scope: scope
        )
        if let existing = terminalInteractionProbeTasks[key] {
            pendingTerminalInteractionProbes.insert(key)
            return existing
        }
        let task = Task { @MainActor [weak self] in
            while let self {
                await self.recordTerminalTargetUserInteraction(
                    target: key.target,
                    expectedWorkspacePane: key.expectedWorkspacePane,
                    scope: key.scope
                )
                guard self.pendingTerminalInteractionProbes.remove(key) != nil else {
                    self.terminalInteractionProbeTasks[key] = nil
                    return
                }
            }
        }
        terminalInteractionProbeTasks[key] = task
        return task
    }

    /// Queries tmux directly for the room that owns `target` (atomically guarded
    /// by `expectedWorkspacePane` and `scope` when present) so interaction recency
    /// never falls back to stale `panes` / `paneStates` after a `move-window`.
    func recordTerminalTargetUserInteraction(
        target: String,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        scope: WorkspaceTerminalInputGuard.Scope = .pane
    ) async {
        let interactionAt = windowManager.activityNow()
        guard
            let room = await tmuxService.terminalInteractionRoom(
                target: target,
                expectedWorkspacePane: expectedWorkspacePane,
                scope: scope
            ) else {
            return
        }
        recordLivePaneUserInteraction(
            sessionName: room.sessionName,
            sessionID: room.sessionID,
            orbieHostID: room.orbieHostID,
            at: interactionAt
        )
    }

    private func recordLivePaneUserInteraction(
        sessionName: String,
        sessionID: UUID?,
        orbieHostID: UUID?,
        at now: Date? = nil
    ) {
        let isOrbie = orbieHostID != nil || isOrbieResourceRoom(id: sessionID, name: sessionName)
        windowManager.recordUserInteraction(
            sessionName: sessionName,
            sessionID: sessionID,
            isOrbie: isOrbie,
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
            if let recovery = workspaceRecovery, recovery.phase != .ready || recovery.snapshot?.recovery != nil {
                retainedRooms.formUnion(recovery.snapshot?.sessions.map(\.id) ?? [])
            }
            agentNotes.reconcile(
                hostID: nil, livePanes: panes.compactMap(\.workspaceIdentity),
                resourceRoomIDs: retainedRooms
            )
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
                let file = try hostFileTabs.open(session: session, directory: location)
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
                let tab = try await agentBrowser.openResourceBrowser(session: session, url: url)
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
                let tab = try await agentSimulator.openResourceSimulator(session: session) { [weak self] in
                    guard let self else { throw CancellationError() }
                    _ = try self.resourceRooms.resolve(session.id)
                }
                recordRoomUserInteraction(sessionName: session.name, sessionID: session.id)
                return .init(simulator: tab)
            }
        case .closeSession:
            try await closeResourceRoom(session, skipArchive: request.skipArchive == true)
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
        let agent: ResourceAgent
        let owner: SimulatorOwner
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

    func closeResourceRoom(_ session: ResourceRoom, skipArchive: Bool = false) async throws {
        let sourcePanes = Set(tmuxService.panes.filter { $0.workspaceIdentity?.sessionID == session.id }.map(\.paneId))
        let browserIDs = Set(agentBrowser.sharedBrowserTabs.filter { $0.sourcePaneID.map(sourcePanes.contains) == true }.map(\.id))
        let simulatorIDs = Set(agentSimulator.sharedSimulatorTabs.filter { $0.sourcePaneID.map(sourcePanes.contains) == true }.map(\.id))
        resourceRooms.beginClosing(session.id)
        refreshResourceRooms()
        do {
            if let pane = tmuxService.panes.first(where: { $0.workspaceIdentity?.sessionID == session.id }) {
                try await tmuxService.killSession(
                    pane.sessionName,
                    expectedWorkspacePane: pane.workspaceIdentity,
                    skipArchive: skipArchive
                )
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
