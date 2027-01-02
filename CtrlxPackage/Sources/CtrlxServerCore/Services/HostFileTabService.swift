import CtrlxCore
import CtrlxNetworking
import Foundation
import Observation

/// Only identity and routing are shared. A client's directory/preview never drives another client.
@MainActor @Observable
final package class HostFileTabService {
    package private(set) var tabs: [HostFileTab] = []
    @ObservationIgnored package var onChange: (() -> Void)?
    @ObservationIgnored package var resolvePane: ((String, String) async throws -> PaneInfo)?
    @ObservationIgnored package var projectDirectory: (String) -> String? = { _ in nil }
    @ObservationIgnored private var sourceIdentities: [UUID: WorkspacePaneIdentity] = [:]
    @ObservationIgnored private var routes: [String: [PaneInfo]] = [:]
    @ObservationIgnored private var routeRevision: UInt64 = 0

    package init() { }

    package func open(session: ResourceRoom, directory: String? = nil, sourceRoomID: UUID? = nil) throws -> HostFileTab {
        guard tabs.filter({ $0.sessionName == session.name }).count < 30 else {
            throw FileBrowserError.message("Close a Files tab before opening another folder.")
        }
        let path = directory ?? session.directory
        guard path.hasPrefix("/"), !path.contains("\0") else {
            throw FileBrowserError.message("Choose an absolute folder on the Host.")
        }
        let tab = HostFileTab(
            sessionName: session.name,
            isPrimary: false,
            initialDirectory: path,
            resourceSessionID: session.id,
            sourceRoomID: sourceRoomID
        )
        tabs.append(tab)
        onChange?()
        return tab
    }

    package func restoreIndependent(_ saved: [HostFileTab], sessions: [ResourceRoom]) {
        for var tab in saved where !tabs.contains(where: { $0.id == tab.id }) {
            guard
                let session = sessions.first(where: { $0.id == tab.resourceSessionID }),
                tab.group == .human, tab.sourcePaneID == nil, tab.windowID == nil,
                tab.initialDirectory.hasPrefix("/") else { continue }
            tab.sessionName = session.name
            tabs.append(tab)
        }
        onChange?()
    }

    package func updateResourceRooms(_ sessions: [ResourceRoom]) {
        let previous = tabs
        for index in tabs.indices {
            if let id = tabs[index].resourceSessionID, let session = sessions.first(where: { $0.id == id }) {
                tabs[index].sessionName = session.name
            }
        }
        if tabs != previous {
            onChange?()
        }
    }

    package func closeSession(_ id: UUID) {
        let removed = tabs.filter { $0.resourceSessionID == id }.map(\.id)
        for id in removed {
            close(id)
        }
    }

    package func open(
        sessionName: String,
        paneID: String,
        new: Bool = false,
        initialDirectory: String? = nil,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil
    ) async throws -> HostFileTab {
        guard let resolvePane else { throw FileBrowserError.message("Host Files is unavailable.") }
        let revision = routeRevision
        let pane = try await resolvePane(sessionName, paneID)
        try Task.checkCancellation()
        let explicitDirectory: String?
        if let rawDir = initialDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDir.isEmpty {
            let expanded = (rawDir as NSString).expandingTildeInPath
            let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir), isDir.boolValue else {
                throw FileBrowserError.message("Folder does not exist on Host: \(rawDir)")
            }
            explicitDirectory = standardized
        } else {
            explicitDirectory = nil
        }
        if let expectedWorkspacePane, !expectedWorkspacePane.isSamePane(as: pane.workspaceIdentity) {
            throw FileBrowserError.message("The source terminal changed. Select it again to open Files.")
        }
        // A newer published snapshot wins over an earlier, suspended source query.
        if revision != routeRevision {
            guard
                let matches = routes[paneID], matches.count == 1, let current = matches.first,
                current.workspaceIdentity == pane.workspaceIdentity,
                current.sessionName == pane.sessionName, current.stableWindowId == pane.stableWindowId else {
                throw FileBrowserError.message("The source terminal changed while opening Files. Try again.")
            }
        }
        tabs.removeAll { tab in
            tab.sourcePaneID == paneID && sourceIdentities[tab.id].map { $0.paneID != pane.workspaceIdentity?.paneID } == true
        }
        let retainedIDs = Set(tabs.map(\.id))
        sourceIdentities = sourceIdentities.filter { retainedIDs.contains($0.key) }
        // There is no await between lookup and insertion: simultaneous opens share one default.
        // An explicit directory opens a dedicated tab so newly mounted FileBrowserTab views
        // show the requested path without resetting independent per-Viewer navigation on an
        // already-open primary tab (R53).
        let openDedicated = new || explicitDirectory != nil
        if
            !openDedicated, let index = tabs.firstIndex(where: { tab in
                (sourceIdentities[tab.id].map { $0.paneID == pane.workspaceIdentity?.paneID } ?? (tab.sourcePaneID == paneID)) && tab.group == .human && tab.isPrimary
            }) {
            let previous = tabs[index]
            tabs[index] = HostFileTab(
                id: previous.id, sessionName: pane.sessionName, windowID: pane.stableWindowId,
                sourcePaneID: pane.paneId, isPrimary: previous.isPrimary,
                initialDirectory: previous.initialDirectory
            )
            sourceIdentities[previous.id] = pane.workspaceIdentity
            if previous != tabs[index] {
                onChange?()
            }
            return tabs[index]
        }
        guard tabs.filter({ $0.sessionName == sessionName }).count < 30 else {
            throw FileBrowserError.message("Close a Files tab before opening another folder.")
        }
        let tab = HostFileTab(
            sessionName: pane.sessionName,
            windowID: pane.stableWindowId,
            sourcePaneID: paneID,
            isPrimary: !openDedicated,
            initialDirectory: explicitDirectory ?? projectDirectory(paneID) ?? pane.currentPath
        )
        tabs.append(tab)
        sourceIdentities[tab.id] = pane.workspaceIdentity
        onChange?()
        return tab
    }

    package func close(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        tabs.removeAll { $0.id == id }
        sourceIdentities.removeValue(forKey: id)
        onChange?()
    }

    /// Only the Host's recovery coordinator may rebuild shared Files identities.
    /// Viewer layout seeding still cannot recreate a Host-owned tab.
    package func restore(_ saved: [WorkspaceRecoveryFileTab], sessions: [WorkspaceRecoverySession], serverID: String?) {
        guard let serverID else { return }
        var changed = false
        for record in saved where !tabs.contains(where: { $0.id == record.id }) {
            guard
                let session = sessions.first(where: { $0.id == record.sessionID }),
                let window = session.windows.first(where: { $0.id == record.windowID }),
                let pane = window.panes.first(where: { $0.id == record.paneID }) else { continue }
            tabs.append(HostFileTab(
                id: record.id,
                sessionName: session.name,
                windowID: window.runtimeID,
                sourcePaneID: pane.runtimeID,
                group: record.group,
                isPrimary: record.isPrimary,
                initialDirectory: record.initialDirectory
            ))
            sourceIdentities[record.id] = .init(serverID: serverID, sessionID: session.id, windowID: window.id, paneID: pane.id)
            changed = true
        }
        if changed {
            onChange?()
        }
    }

    /// Files has no Agent creation API: old pane-linked Files were human tabs.
    package func migrateRestoredHumanTabs(_ saved: [WorkspaceRecoveryFileTab], sessions: [ResourceRoom]) {
        let ids = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0.sessionID) })
        var changed = false
        tabs = tabs.map { tab in
            guard let id = ids[tab.id], let session = sessions.first(where: { $0.id == id }) else { return tab }
            changed = true
            sourceIdentities.removeValue(forKey: tab.id)
            return HostFileTab(id: tab.id, sessionName: session.name, isPrimary: false, initialDirectory: tab.initialDirectory, resourceSessionID: id)
        }
        if changed {
            onChange?()
        }
    }

    package func updateRoutes(_ panes: [PaneInfo]) {
        let previous = tabs
        let byPane = Dictionary(grouping: panes, by: \.paneId)
        routes = byPane
        routeRevision &+= 1
        tabs = tabs.compactMap { tab in
            if tab.resourceSessionID != nil {
                return tab
            }
            let matches: [PaneInfo]
            if let identity = sourceIdentities[tab.id] {
                matches = panes.filter { $0.workspaceIdentity?.paneID == identity.paneID }
            } else {
                matches = tab.sourcePaneID.flatMap { byPane[$0] } ?? []
            }
            // Multiple display routes need an explicit choice, never arbitrary ownership.
            guard matches.count == 1, let pane = matches.first else { return nil }
            sourceIdentities[tab.id] = pane.workspaceIdentity
            return HostFileTab(
                id: tab.id,
                sessionName: pane.sessionName,
                windowID: pane.stableWindowId,
                sourcePaneID: pane.paneId,
                group: tab.group,
                isPrimary: tab.isPrimary,
                initialDirectory: tab.initialDirectory
            )
        }
        let retainedIDs = Set(tabs.map(\.id))
        sourceIdentities = sourceIdentities.filter { retainedIDs.contains($0.key) }
        if tabs != previous {
            onChange?()
        }
    }

    package func handle(_ operation: FileBrowserTabOperation, paneID: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws -> FileBrowserResponse {
        switch operation {
        case let .open(sessionName, new, initialDirectory):
            return try .tab(await open(
                sessionName: sessionName,
                paneID: paneID,
                new: new,
                initialDirectory: initialDirectory,
                expectedWorkspacePane: expectedWorkspacePane
            ))
        case let .close(id):
            close(id)
            return .tabClosed
        }
    }
}
