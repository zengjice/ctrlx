import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

package enum WorkspaceRecoveryMode: String, Codable, CaseIterable, Sendable {
    case layoutAndAgents
    case layoutOnly
    case disabled
}

package struct WorkspaceRecoverySnapshot: Codable, Equatable, Sendable {
    package static let currentVersion = 2
    package var schemaVersion = currentVersion
    package var generation: UInt64 = 0
    package var savedAt = Date()
    package var hostID: UUID
    package var bootID: String
    package var serverID: String?
    package var sessions: [WorkspaceRecoverySession] = []
    package var sessionOrder: [UUID] = []
    package var scenes: [WorkspaceRecoveryScene] = []
    package var drafts: [WorkspaceRecoveryDraft] = []
    package var fileTabs: [WorkspaceRecoveryFileTab] = []
    package var recovery: WorkspaceRecoveryAttempt?
    package var viewerScenes: [WorkspaceRecoveryScene]?
    package var resourceRooms: [ResourceRoom]?
    package var independentFileTabs: [HostFileTab]?

    package init(
        schemaVersion: Int = currentVersion,
        generation: UInt64 = 0,
        savedAt: Date = Date(),
        hostID: UUID,
        bootID: String,
        serverID: String? = nil,
        sessions: [WorkspaceRecoverySession] = [],
        sessionOrder: [UUID] = [],
        scenes: [WorkspaceRecoveryScene] = [],
        drafts: [WorkspaceRecoveryDraft] = [],
        fileTabs: [WorkspaceRecoveryFileTab] = [],
        recovery: WorkspaceRecoveryAttempt? = nil,
        viewerScenes: [WorkspaceRecoveryScene]? = nil,
        resourceRooms: [ResourceRoom]? = nil,
        independentFileTabs: [HostFileTab]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.generation = generation
        self.savedAt = savedAt
        self.hostID = hostID
        self.bootID = bootID
        self.serverID = serverID
        self.sessions = sessions
        self.sessionOrder = sessionOrder
        self.scenes = scenes
        self.drafts = drafts
        self.fileTabs = fileTabs
        self.recovery = recovery
        self.viewerScenes = viewerScenes
        self.resourceRooms = resourceRooms
        self.independentFileTabs = independentFileTabs
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case generation
        case savedAt
        case hostID
        case bootID
        case serverID
        case sessions
        case sessionOrder
        case scenes
        case drafts
        case fileTabs
        case recovery
        case viewerScenes
        case independentFileTabs
        case resourceRooms = "resourceSessions"
    }

    /// Only a verified, unlinked single-pane window can be moved. The last
    /// checkpoint may predate the creation of either the window or its room.
    package mutating func recordTabMove(_ moved: PaneInfo) {
        guard
            let identity = moved.workspaceIdentity, serverID == nil || serverID == identity.serverID,
            let session = moved.tmuxSessionID, let window = moved.tmuxWindowId else { return }
        serverID = identity.serverID
        let previous = sessions.flatMap(\.windows).first { $0.id == identity.windowID }
        var pane = previous?.panes.first { $0.id == identity.paneID }
            ?? WorkspaceRecoveryPane(id: identity.paneID, runtimeID: moved.paneId, directory: moved.currentPath)
        pane.runtimeID = moved.paneId
        if moved.currentPath.hasPrefix("/") {
            pane.directory = moved.currentPath
        }
        let relocated = WorkspaceRecoveryWindow(
            id: identity.windowID, runtimeID: window, index: moved.windowIndex, name: moved.windowName,
            manualTitle: moved.hasManualTitle ? true : nil,
            autoTitle: moved.autoTitle,
            selectedPaneID: pane.id, layout: .pane(pane.id, width: moved.width, height: moved.height), panes: [pane]
        )
        for index in sessions.indices {
            sessions[index].windows.removeAll { $0.id == relocated.id }
            if sessions[index].selectedWindowID == relocated.id {
                sessions[index].selectedWindowID = sessions[index].windows.first?.id
            }
        }
        if let index = sessions.firstIndex(where: { $0.id == identity.sessionID }) {
            sessions[index].windows.append(relocated)
            if moved.isWindowActive {
                sessions[index].selectedWindowID = relocated.id
            }
        } else {
            sessions.append(.init(
                id: identity.sessionID, runtimeID: session, name: moved.sessionName, selectedWindowID: relocated.id, windows: [relocated]
            ))
        }
        sessions.removeAll { $0.windows.isEmpty }
    }

    /// Metadata changes alone must not turn the two-second capture into disk churn.
    package func hasSameContents(as other: Self) -> Bool {
        var copy = self
        copy.generation = other.generation
        copy.savedAt = other.savedAt
        return copy == other
    }

    package func validate() throws {
        guard schemaVersion == Self.currentVersion else {
            throw WorkspaceRecoveryError("Workspace snapshot version \(schemaVersion) is unsupported. The saved file has been kept.")
        }
        guard
            !bootID.isEmpty, Set(sessions.map(\.id)).count == sessions.count,
            Set(sessions.map(\.name)).count == sessions.count else {
            throw WorkspaceRecoveryError("Invalid or duplicate workspace session identity.")
        }
        let orbieOwners = sessions.compactMap(\.orbieHostID)
        guard Set(orbieOwners).count == orbieOwners.count else { throw WorkspaceRecoveryError("Multiple saved sessions claim the same Orbie Host.") }
        let resources = resourceRooms ?? []
        let files = independentFileTabs ?? []
        guard
            Set(resources.map(\.id)).count == resources.count,
            Set(resources.map(\.name)).count == resources.count,
            resources.allSatisfy({ resource in
                !resource.name.isEmpty && resource.directory.hasPrefix("/") &&
                    sessions.allSatisfy { ($0.id != resource.id && $0.name != resource.name) || ($0.id == resource.id && $0.name == resource.name) }
            }),
            Set(files.map(\.id)).count == files.count,
            files.allSatisfy({ file in
                file.sourcePaneID == nil && file.windowID == nil && file.initialDirectory.hasPrefix("/") &&
                    resources.contains { $0.id == file.resourceSessionID && $0.name == file.sessionName }
            }) else { throw WorkspaceRecoveryError("Invalid independent resource identity.") }
        var sharedWindows: [UUID: WorkspaceRecoveryWindow] = [:]
        var paneWindows: [UUID: UUID] = [:]
        for session in sessions {
            guard
                !session.name.isEmpty, !session.windows.isEmpty,
                Set(session.windows.map(\.id)).count == session.windows.count,
                Set(session.windows.map(\.index)).count == session.windows.count,
                session.selectedWindowID.map({ id in session.windows.contains { $0.id == id } }) ?? true else {
                throw WorkspaceRecoveryError("Invalid saved windows in session '\(session.name)'.")
            }
            for window in session.windows {
                if var shared = sharedWindows[window.id] {
                    // A link has its own session index, but one physical window,
                    // layout and Agent description across all of its sessions.
                    shared.index = window.index
                    guard shared == window else {
                        throw WorkspaceRecoveryError("Conflicting saved links for window '\(window.name)'.")
                    }
                } else {
                    sharedWindows[window.id] = window
                }
                let ids = window.layout.paneIDs
                guard
                    window.index >= 0, window.layout.isValid,
                    !window.panes.isEmpty, ids.count == window.panes.count,
                    Set(ids).count == ids.count, Set(ids) == Set(window.panes.map(\.id)),
                    window.selectedPaneID.map({ ids.contains($0) }) ?? true,
                    window.panes.allSatisfy({ $0.directory.hasPrefix("/") }) else {
                    throw WorkspaceRecoveryError("Invalid saved panes in '\(session.name)/\(window.name)'.")
                }
                for id in ids {
                    guard paneWindows[id] == nil || paneWindows[id] == window.id else {
                        throw WorkspaceRecoveryError("A saved pane belongs to more than one physical window.")
                    }
                    paneWindows[id] = window.id
                }
            }
        }
        guard Set(scenes.map(\.id)).count == scenes.count else {
            throw WorkspaceRecoveryError("Duplicate saved native window identity.")
        }
        guard Set(drafts.map(\.id)).count == drafts.count, Set(fileTabs.map(\.id)).count == fileTabs.count else {
            throw WorkspaceRecoveryError("Duplicate saved draft or Files identity.")
        }
        for presentation in (scenes + (viewerScenes ?? [])).flatMap(\.sessions) {
            let files = presentation.layout.fileTabs
            let browsers = presentation.layout.browserTabs
            guard
                Set(files.map(\.id)).count == files.count, Set(browsers.map(\.id)).count == browsers.count,
                Set(presentation.ownedWindowIDs).count == presentation.ownedWindowIDs.count,
                Set(presentation.ownedWindowIDs).isSubset(of: Set(presentation.windowIDs.values)),
                Set(presentation.modelShortcuts?.keys.map { $0 } ?? []).isSubset(of: Set(presentation.ownedWindowIDs)),
                presentation.selectedWindowID.map({ presentation.ownedWindowIDs.contains($0) }) ?? true,
                presentation.layout.splitRatio.isFinite else {
                throw WorkspaceRecoveryError("Invalid saved workbench tabs.")
            }
        }
        if let viewerScenes {
            guard Set(viewerScenes.map(\.id)).count == viewerScenes.count, viewerScenes.filter(\.isMain).count <= 1 else {
                throw WorkspaceRecoveryError("Duplicate saved Viewer scene identity.")
            }
            for scene in viewerScenes {
                guard Set(scene.sessions.compactMap(\.remoteReference)).count == scene.sessions.count else {
                    throw WorkspaceRecoveryError("Duplicate saved Viewer session identity.")
                }
                for presentation in scene.sessions {
                    guard
                        let reference = presentation.remoteReference,
                        reference.pairID == presentation.hostID, reference.sessionID == presentation.sessionID,
                        !reference.pairID.isEmpty, !presentation.sessionName.isEmpty,
                        reference.windowID == nil, reference.paneID == nil,
                        Set(presentation.ownedWindowIDs).isSubset(of: Set(presentation.windowIDs.values)),
                        presentation.fileSources?.allSatisfy({ id, source in
                            presentation.layout.fileTabs.contains { $0.id == id } && source.sessionReference == reference && source.paneID != nil && source.windowID != nil
                        }) ?? true else {
                        throw WorkspaceRecoveryError("Invalid saved Viewer workspace identity.")
                    }
                }
            }
        }
        for draft in drafts {
            if let hostID = draft.hostID {
                guard let reference = draft.remoteReference, reference.pairID == hostID, reference.paneID == draft.paneID else {
                    throw WorkspaceRecoveryError("Invalid saved Viewer draft identity.")
                }
            } else if draft.remoteReference != nil {
                throw WorkspaceRecoveryError("A local draft cannot refer to a remote Host.")
            }
        }
    }
}

package struct WorkspaceRecoverySession: Codable, Equatable, Sendable {
    package var id: UUID
    package var runtimeID: String
    package var name: String
    package var description: String?
    package var color: String?
    package var emoji: String?
    package var pinned: Bool? = nil
    package var selectedWindowID: UUID?
    package var windows: [WorkspaceRecoveryWindow]
    package var orbieHostID: UUID? = nil

    package init(
        id: UUID,
        runtimeID: String,
        name: String,
        description: String? = nil,
        color: String? = nil,
        emoji: String? = nil,
        pinned: Bool? = nil,
        selectedWindowID: UUID? = nil,
        windows: [WorkspaceRecoveryWindow],
        orbieHostID: UUID? = nil
    ) {
        self.id = id
        self.runtimeID = runtimeID
        self.name = name
        self.description = description
        self.color = color
        self.emoji = emoji
        self.pinned = pinned
        self.selectedWindowID = selectedWindowID
        self.windows = windows
        self.orbieHostID = orbieHostID
    }
}

package struct WorkspaceRecoveryWindow: Codable, Equatable, Sendable {
    package var id: UUID
    package var runtimeID: String
    package var index: Int
    package var name: String
    package var manualTitle: Bool?
    package var autoTitle: String?
    package var selectedPaneID: UUID?
    package var layout: WorkspaceRecoveryLayout
    package var panes: [WorkspaceRecoveryPane]

    package init(
        id: UUID,
        runtimeID: String,
        index: Int,
        name: String,
        manualTitle: Bool? = nil,
        autoTitle: String? = nil,
        selectedPaneID: UUID? = nil,
        layout: WorkspaceRecoveryLayout,
        panes: [WorkspaceRecoveryPane]
    ) {
        self.id = id
        self.runtimeID = runtimeID
        self.index = index
        self.name = name
        self.manualTitle = manualTitle
        self.autoTitle = autoTitle
        self.selectedPaneID = selectedPaneID
        self.layout = layout
        self.panes = panes
    }
}

package struct WorkspaceRecoveryPane: Codable, Equatable, Sendable {
    package var id: UUID
    package var runtimeID: String
    package var directory: String
    package var agent: AgentResumeDescriptor?
    /// Last verified native identity, even if capturing its invocation failed.
    package var agentIdentity: AgentSessionIdentity?
    /// A confirmed replacement/exit must not revive an older standalone cache entry.
    package var savedAgentIdentityInvalidated: Bool?
    /// A recognized Agent whose conversation could not be verified must never silently
    /// become an auto-launched new conversation at the same directory.
    package var unavailableAgentReason: String?
    /// Non-sensitive refusal reason recorded when capture rejected an unsafe Agent
    /// configuration; prevents history reconstruction from bypassing the refusal.
    package var manualResumeBlockedReason: String?

    package init(
        id: UUID,
        runtimeID: String,
        directory: String,
        agent: AgentResumeDescriptor? = nil,
        agentIdentity: AgentSessionIdentity? = nil,
        savedAgentIdentityInvalidated: Bool? = nil,
        unavailableAgentReason: String? = nil,
        manualResumeBlockedReason: String? = nil
    ) {
        self.id = id
        self.runtimeID = runtimeID
        self.directory = directory
        self.agent = agent
        self.agentIdentity = agentIdentity
        self.savedAgentIdentityInvalidated = savedAgentIdentityInvalidated
        self.unavailableAgentReason = unavailableAgentReason
        self.manualResumeBlockedReason = manualResumeBlockedReason
    }
}

/// Geometry retains proportions; leaves use persistent identities, not recycled tmux IDs.
indirect package enum WorkspaceRecoveryLayout: Codable, Equatable, Sendable {
    case pane(UUID, width: Int, height: Int)
    case horizontal([Self], width: Int, height: Int)
    case vertical([Self], width: Int, height: Int)

    package var width: Int {
        switch self {
        case let .pane(_, width, _),
             let .horizontal(_, width, _),
             let .vertical(_, width, _): width
        }
    }

    package var height: Int {
        switch self {
        case let .pane(_, _, height),
             let .horizontal(_, _, height),
             let .vertical(_, _, height): height
        }
    }

    package var paneIDs: [UUID] {
        switch self {
        case let .pane(id, _, _): [id]
        case let .horizontal(children, _, _),
             let .vertical(children, _, _): children.flatMap(\.paneIDs)
        }
    }

    package var isValid: Bool {
        guard width > 0, height > 0 else { return false }
        switch self {
        case .pane: return true
        case let .horizontal(children, width, height):
            return children.count >= 2 && children.allSatisfy { $0.isValid && $0.height == height }
                && children.reduce(0) { $0 + $1.width } + children.count - 1 == width
        case let .vertical(children, width, height):
            return children.count >= 2 && children.allSatisfy { $0.isValid && $0.width == width }
                && children.reduce(0) { $0 + $1.height } + children.count - 1 == height
        }
    }

    package init(_ node: LayoutNode, identities: [String: UUID]) throws {
        switch node {
        case let .pane(id, width, height):
            guard let identity = identities["%\(id)"] else { throw WorkspaceRecoveryError("Pane identity changed during snapshot capture.") }
            self = .pane(identity, width: width, height: height)
        case let .horizontal(children, width, height):
            self = try .horizontal(children.map { try Self($0, identities: identities) }, width: width, height: height)
        case let .vertical(children, width, height):
            self = try .vertical(children.map { try Self($0, identities: identities) }, width: width, height: height)
        }
    }

    /// Closing a recovered pane also removes its saved slot. Remaining leaves
    /// keep their proportions and fill the original window rectangle.
    package func removing(_ identities: Set<UUID>) -> Self? {
        switch self {
        case let .pane(id, _, _): return identities.contains(id) ? nil : self
        case let .horizontal(children, width, height):
            let remaining = children.compactMap { $0.removing(identities) }
            guard !remaining.isEmpty else { return nil }
            if remaining.count == 1 {
                return remaining[0].expanded(width: width, height: height)
            }
            let retainedWidth = remaining.reduce(0) { $0 + $1.width } + remaining.count - 1
            return Self.horizontal(remaining, width: retainedWidth, height: height).expanded(width: width, height: height)
        case let .vertical(children, width, height):
            let remaining = children.compactMap { $0.removing(identities) }
            guard !remaining.isEmpty else { return nil }
            if remaining.count == 1 {
                return remaining[0].expanded(width: width, height: height)
            }
            let retainedHeight = remaining.reduce(0) { $0 + $1.height } + remaining.count - 1
            return Self.vertical(remaining, width: width, height: retainedHeight).expanded(width: width, height: height)
        }
    }

    private func expanded(width: Int, height: Int) -> Self {
        switch self {
        case let .pane(id, _, _): return .pane(id, width: width, height: height)
        case let .horizontal(children, oldWidth, _):
            let extra = width - oldWidth
            var used = 0
            let resized = children.enumerated().map { index, child in
                let addition = index == children.count - 1 ? extra - used : extra * child.width / oldWidth
                used += addition
                return child.expanded(width: child.width + addition, height: height)
            }
            return .horizontal(resized, width: width, height: height)
        case let .vertical(children, _, oldHeight):
            let extra = height - oldHeight
            var used = 0
            let resized = children.enumerated().map { index, child in
                let addition = index == children.count - 1 ? extra - used : extra * child.height / oldHeight
                used += addition
                return child.expanded(width: width, height: child.height + addition)
            }
            return .vertical(resized, width: width, height: height)
        }
    }

    package func tmuxLayout(panes: [UUID: String]) throws -> String {
        let body = try serialize(panes: panes, x: 0, y: 0)
        var checksum: UInt16 = 0
        for byte in body.utf8 {
            checksum = (checksum >> 1) | ((checksum & 1) << 15)
            checksum = checksum &+ UInt16(byte)
        }
        return String(format: "%04x", checksum) + "," + body
    }

    private func serialize(panes: [UUID: String], x: Int, y: Int) throws -> String {
        let prefix = "\(width)x\(height),\(x),\(y)"
        switch self {
        case let .pane(id, _, _):
            guard let runtime = panes[id], runtime.first == "%", let number = Int(runtime.dropFirst()), number >= 0 else {
                throw WorkspaceRecoveryError("A restored pane is missing its tmux identity.")
            }
            return prefix + ",\(number)"
        case let .horizontal(children, _, _):
            var offset = x
            let parts = try children.map { child in
                defer { offset += child.width + 1 }
                return try child.serialize(panes: panes, x: offset, y: y)
            }
            return prefix + "{" + parts.joined(separator: ",") + "}"
        case let .vertical(children, _, _):
            var offset = y
            let parts = try children.map { child in
                defer { offset += child.height + 1 }
                return try child.serialize(panes: panes, x: x, y: offset)
            }
            return prefix + "[" + parts.joined(separator: ",") + "]"
        }
    }
}

package struct WorkspaceRecoveryScene: Codable, Equatable, Sendable {
    package var id: UUID
    package var isMain: Bool
    package var frame: CGRect?
    package var sessions: [WorkspaceRecoveryPresentation]
    package var selectedSessionID: UUID?
    package var selectedHostID: String?
    package var isSessionWindow: Bool?

    package init(
        id: UUID,
        isMain: Bool,
        frame: CGRect? = nil,
        sessions: [WorkspaceRecoveryPresentation],
        selectedSessionID: UUID? = nil,
        selectedHostID: String? = nil,
        isSessionWindow: Bool? = nil
    ) {
        self.id = id
        self.isMain = isMain
        self.frame = frame
        self.sessions = sessions
        self.selectedSessionID = selectedSessionID
        self.selectedHostID = selectedHostID
        self.isSessionWindow = isSessionWindow
    }
}

package struct WorkspaceRecoveryPresentation: Codable, Equatable, Sendable {
    package var hostID: String?
    package var sessionID: UUID
    package var sessionName: String
    package var layout: SavedFolderLayout
    /// Folder templates use indices; this map resolves them through persistent identity.
    package var windowIDs: [Int: UUID]
    package var ownedWindowIDs: [UUID]
    package var focusedRight: Bool
    package var fileScrollOffsets: [UUID: CGFloat] = [:]
    package var gitDirectory: String?
    package var gitState: WorkspaceGitState?
    /// The backing terminal selection also matters while a utility tab is visible.
    package var selectedWindowID: UUID?
    package var remoteReference: ViewerWorkspaceReference?
    package var fileSources: [UUID: ViewerWorkspaceReference]?
    package var modelShortcuts: [UUID: AgentModelPreferences.Snapshot]?
    package var privateTabFolders: [UUID: Set<String>]?
    package var sharedTerminalLayout: WorkspaceRecoveryTerminalLayout?

    package init(
        hostID: String? = nil,
        sessionID: UUID,
        sessionName: String,
        layout: SavedFolderLayout,
        windowIDs: [Int: UUID],
        ownedWindowIDs: [UUID],
        focusedRight: Bool,
        fileScrollOffsets: [UUID: CGFloat] = [:],
        gitDirectory: String? = nil,
        gitState: WorkspaceGitState? = nil,
        selectedWindowID: UUID? = nil,
        remoteReference: ViewerWorkspaceReference? = nil,
        fileSources: [UUID: ViewerWorkspaceReference]? = nil,
        modelShortcuts: [UUID: AgentModelPreferences.Snapshot]? = nil,
        privateTabFolders: [UUID: Set<String>]? = nil,
        sharedTerminalLayout: WorkspaceRecoveryTerminalLayout? = nil
    ) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.layout = layout
        self.windowIDs = windowIDs
        self.ownedWindowIDs = ownedWindowIDs
        self.focusedRight = focusedRight
        self.fileScrollOffsets = fileScrollOffsets
        self.gitDirectory = gitDirectory
        self.gitState = gitState
        self.selectedWindowID = selectedWindowID
        self.remoteReference = remoteReference
        self.fileSources = fileSources
        self.modelShortcuts = modelShortcuts
        self.privateTabFolders = privateTabFolders
        self.sharedTerminalLayout = sharedTerminalLayout
    }
}

package struct WorkspaceRecoveryTerminalLayout: Codable, Equatable, Sendable {
    package var leftWindowID: UUID
    package var rightWindowIDs: [UUID]
    package var selectedRightWindowID: UUID?
    package var splitRatio: Double
    /// A saved right terminal temporarily shown on the left during partial recovery.
    package var deferredRightWindowID: UUID? = nil

    package init(
        leftWindowID: UUID,
        rightWindowIDs: [UUID],
        selectedRightWindowID: UUID? = nil,
        splitRatio: Double,
        deferredRightWindowID: UUID? = nil
    ) {
        self.leftWindowID = leftWindowID
        self.rightWindowIDs = rightWindowIDs
        self.selectedRightWindowID = selectedRightWindowID
        self.splitRatio = splitRatio
        self.deferredRightWindowID = deferredRightWindowID
    }

    package mutating func clearRestoredDeferredRightWindow(in session: WorkspaceRecoverySession, shared: SharedTerminalLayout) {
        if
            let deferredRightWindowID, let window = session.windows.first(where: { $0.id == deferredRightWindowID }),
            shared.rightWindowIds.contains(window.runtimeID) {
            self.deferredRightWindowID = nil
        }
    }
}

package struct WorkspaceRecoveryDraft: Codable, Equatable, Sendable, Identifiable {
    package var id: UUID
    package var hostID: String?
    package var paneID: UUID
    package var text: String
    package var remoteReference: ViewerWorkspaceReference?

    package init(
        id: UUID,
        hostID: String? = nil,
        paneID: UUID,
        text: String,
        remoteReference: ViewerWorkspaceReference? = nil
    ) {
        self.id = id
        self.hostID = hostID
        self.paneID = paneID
        self.text = text
        self.remoteReference = remoteReference
    }
}

package struct WorkspaceRecoveryFileTab: Codable, Equatable, Sendable {
    package var id: UUID
    package var sessionID: UUID
    package var windowID: UUID
    package var paneID: UUID
    package var group: PaneTabGroup
    package var isPrimary: Bool
    package var initialDirectory: String

    package init(
        id: UUID,
        sessionID: UUID,
        windowID: UUID,
        paneID: UUID,
        group: PaneTabGroup,
        isPrimary: Bool,
        initialDirectory: String
    ) {
        self.id = id
        self.sessionID = sessionID
        self.windowID = windowID
        self.paneID = paneID
        self.group = group
        self.isPrimary = isPrimary
        self.initialDirectory = initialDirectory
    }
}

/// Written before any reconstruction. On relaunch the source snapshot survives,
/// and uncertain Agent launches must be reconciled rather than sent a second time.
package struct WorkspaceRecoveryAttempt: Codable, Equatable, Sendable {
    package var id = UUID()
    package var bootID: String
    // Includes ordinary shells waiting for their original directory to return.
    package var pendingAgentPaneIDs: Set<UUID>
    package var agentLaunches: [UUID: WorkspaceRecoveryAgentLaunch] = [:]

    package init(
        id: UUID = UUID(),
        bootID: String,
        pendingAgentPaneIDs: Set<UUID>,
        agentLaunches: [UUID: WorkspaceRecoveryAgentLaunch] = [:]
    ) {
        self.id = id
        self.bootID = bootID
        self.pendingAgentPaneIDs = pendingAgentPaneIDs
        self.agentLaunches = agentLaunches
    }
}

package struct WorkspaceRecoveryAgentLaunch: Codable, Equatable, Sendable {
    package enum Kind: String, Codable, Sendable { case resume, shell }
    package var id = UUID()
    package var serverID: String
    package var runtimePaneID: String
    package var kind: Kind

    package init(
        id: UUID = UUID(),
        serverID: String,
        runtimePaneID: String,
        kind: Kind
    ) {
        self.id = id
        self.serverID = serverID
        self.runtimePaneID = runtimePaneID
        self.kind = kind
    }
}

package struct WorkspaceRecoveryError: LocalizedError, Equatable {
    package let message: String
    package init(_ message: String) {
        self.message = message
    }

    package var errorDescription: String? {
        message
    }
}
