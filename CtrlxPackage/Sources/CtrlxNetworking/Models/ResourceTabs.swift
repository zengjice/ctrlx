import Foundation

/// A Host room can outlive its last terminal while human resources remain open.
public struct ResourceRoom: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var name: String
    public var directory: String
    public var orbieHostID: UUID?
    public var isPinned: Bool?
    public var lastUserInteractionAt: Date?

    public init(
        id: UUID,
        name: String,
        directory: String,
        orbieHostID: UUID? = nil,
        isPinned: Bool? = nil,
        lastUserInteractionAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.directory = directory
        self.orbieHostID = orbieHostID
        self.isPinned = isPinned
        self.lastUserInteractionAt = lastUserInteractionAt
    }
}

/// Separate from legacy pane catalogs: older Viewers must never receive fake panes.
public struct IndependentResourceCatalog: Codable, Sendable, Equatable {
    public var rooms: [ResourceRoom]
    public var files: [HostFileTab]
    public var browsers: [RemoteBrowserTab]
    public var simulators: [RemoteSimulatorTab]

    private enum CodingKeys: String, CodingKey {
        case rooms = "sessions"
        case files, browsers, simulators
    }

    public init(rooms: [ResourceRoom], files: [HostFileTab] = [], browsers: [RemoteBrowserTab] = [], simulators: [RemoteSimulatorTab] = []) {
        self.rooms = rooms
        self.files = files
        self.browsers = browsers
        self.simulators = simulators
    }
}

public struct ResourceAgent: Codable, Sendable, Equatable, Identifiable {
    /// Opaque identity of this running Agent, resolved and revalidated by the Host.
    public let id: String
    public let title: String
    public let paneID: String

    public init(id: String, title: String, paneID: String) {
        self.id = id
        self.title = title
        self.paneID = paneID
    }
}

public struct ResourceTabGrant: Codable, Sendable, Equatable {
    public let agent: ResourceAgent
    public var canWrite: Bool

    public init(agent: ResourceAgent, canWrite: Bool) {
        self.agent = agent
        self.canWrite = canWrite
    }
}

public enum ResourceTabKind: String, Codable, Sendable, CaseIterable {
    case files
    case browser
    case simulator

    public static let canonicalGroupOrder: [Self] = [.files, .browser, .simulator]

    public var autoGroupKey: String {
        "resource:\(rawValue)"
    }

    public var displayName: String {
        switch self {
        case .files: "Files"
        case .browser: "Browser"
        case .simulator: "Simulator"
        }
    }

    public static var canonicalGroupKeys: [String] {
        canonicalGroupOrder.map(\.autoGroupKey)
    }

    public init?(autoGroupKey: String) {
        let prefix = "resource:"
        guard autoGroupKey.hasPrefix(prefix) else { return nil }
        self.init(rawValue: String(autoGroupKey.dropFirst(prefix.count)))
    }
}

public struct ResourceTabRequest: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    public let sessionID: UUID
    public let operation: Operation
    public let skipArchive: Bool?
    /// Optional frozen set of confirmed pane runtime IDs when closing a session via `.closeSession`
    /// so panes created while the confirmation alert was open are never killed (#3). Optional for older peers.
    public let expectedPaneIDs: [String]?
    /// Optional Room source key identifying the caller's authoritative Room catalog (#2/#3).
    public let workspaceSourceKey: String?
    /// Optional unified `WorkspaceRoom.id` attribution when a manual resource tab is opened
    /// from a unified Room. Omitted (`nil`) when opened from a Folder so Folder-created manual
    /// resources stay scoped to that Folder and never leak into unified Rooms.
    public let sourceRoomID: UUID?

    public enum Operation: Codable, Sendable, Equatable {
        case open(kind: ResourceTabKind, location: String?)
        case agents
        case sendPath(tabID: UUID, path: String, agentID: String)
        case authorize(kind: ResourceTabKind, tabID: UUID, agentID: String)
        case revoke(kind: ResourceTabKind, tabID: UUID)
        case returnControl(kind: ResourceTabKind, tabID: UUID)
        case closeSession
    }

    public init(
        sessionID: UUID,
        operation: Operation,
        skipArchive: Bool? = nil,
        expectedPaneIDs: [String]? = nil,
        workspaceSourceKey: String? = nil,
        sourceRoomID: UUID? = nil
    ) {
        self.sessionID = sessionID
        self.operation = operation
        self.skipArchive = skipArchive
        self.expectedPaneIDs = expectedPaneIDs
        self.workspaceSourceKey = workspaceSourceKey
        self.sourceRoomID = sourceRoomID
    }

    public var commandType: CommandType {
        .resourceTab(self)
    }
}

public struct ResourceTabResponse: Codable, Sendable, Equatable {
    public var file: HostFileTab?
    public var browser: RemoteBrowserTab?
    public var simulator: RemoteSimulatorTab?
    public var agents: [ResourceAgent]?

    public init(file: HostFileTab? = nil, browser: RemoteBrowserTab? = nil, simulator: RemoteSimulatorTab? = nil, agents: [ResourceAgent]? = nil) {
        self.file = file
        self.browser = browser
        self.simulator = simulator
        self.agents = agents
    }
}
