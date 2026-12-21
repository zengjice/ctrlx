import Foundation

public enum AgentControlWire {
    /// Control-plane protocol version supporting `PaneState.agentControlTarget`,
    /// target-bound `SetWindowName`, `SyncAgentSessionTitle`, and required
    /// `expectedConversationID` on model switches.
    public static let protocolVersion = 2
}

public enum AgentControlTransport: String, Codable, Sendable, Equatable {
    case nativeControl
    case terminalCommand
}

/// Verified live control target published on `PaneState` and captured by clients
/// before issuing rename or sync commands. Independent of `claudeSessionID` (Fork/OTLP).
public struct AgentSessionControlTarget: Codable, Equatable, Sendable {
    public let workspacePane: WorkspacePaneIdentity
    public let pluginID: String
    public let runtimeID: String
    public let conversationID: String

    public init(
        workspacePane: WorkspacePaneIdentity,
        pluginID: String,
        runtimeID: String,
        conversationID: String
    ) {
        self.workspacePane = workspacePane
        self.pluginID = pluginID
        self.runtimeID = runtimeID
        self.conversationID = conversationID
    }
}

public struct AgentModelOption: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let efforts: [String]
    public let defaultEffort: String?
    public let screenNames: [String]
    public let contextWindowTokens: Int?

    public init(id: String, name: String, efforts: [String], defaultEffort: String?, screenNames: [String] = [], contextWindowTokens: Int? = nil) {
        self.id = id
        self.name = name
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.screenNames = screenNames
        self.contextWindowTokens = contextWindowTokens
    }
}

public struct AgentModelSelection: Codable, Equatable, Sendable {
    public var model: String
    public var effort: String?

    public init(model: String, effort: String?) {
        self.model = model
        self.effort = effort
    }
}

public struct AgentModelSnapshot: Codable, Equatable, Sendable {
    public let runtimeID: String
    public let models: [AgentModelOption]
    public let selection: AgentModelSelection?
    public let unavailableReason: String?
    public let catalogWarning: String?
    /// Verified active native conversation ID; clients must not treat `nil` as writable.
    public let conversationID: String?
    public let controlTransport: AgentControlTransport?
    /// Whether the active target supports switching next-turn Model / Effort while working.
    public let allowsSwitchWhileWorking: Bool?

    public init(
        runtimeID: String,
        models: [AgentModelOption],
        selection: AgentModelSelection?,
        unavailableReason: String?,
        catalogWarning: String? = nil,
        conversationID: String? = nil,
        controlTransport: AgentControlTransport? = nil,
        allowsSwitchWhileWorking: Bool? = nil
    ) {
        self.runtimeID = runtimeID
        self.models = models
        self.selection = selection
        self.unavailableReason = unavailableReason
        self.catalogWarning = catalogWarning
        self.conversationID = conversationID?.isEmpty == false ? conversationID : nil
        self.controlTransport = controlTransport
        self.allowsSwitchWhileWorking = allowsSwitchWhileWorking
    }
}

/// Read-only unless a selection is supplied. The Host revalidates the process,
/// pane identity, verified conversation target and write safety guards before
/// executing a session-only change.
public struct AgentModelControls: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    public static let commandTimeout: TimeInterval = 25

    public let workspacePane: WorkspacePaneIdentity
    public var runtimeID: String?
    public var selection: AgentModelSelection?
    public var expectedSelection: AgentModelSelection?
    public var refresh: Bool
    /// Verified native conversation ID captured from the snapshot; required for all writes.
    public var expectedConversationID: String?

    public init(
        workspacePane: WorkspacePaneIdentity,
        runtimeID: String? = nil,
        selection: AgentModelSelection? = nil,
        expectedSelection: AgentModelSelection? = nil,
        refresh: Bool = false,
        expectedConversationID: String? = nil
    ) {
        self.workspacePane = workspacePane
        self.runtimeID = runtimeID
        self.selection = selection
        self.expectedSelection = expectedSelection
        self.refresh = refresh
        self.expectedConversationID = expectedConversationID?.isEmpty == false ? expectedConversationID : nil
    }

    public var commandType: CommandType {
        .agentModelControls(self)
    }
}
