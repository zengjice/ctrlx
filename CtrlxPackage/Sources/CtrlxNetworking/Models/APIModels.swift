import Foundation

/// API representation of a tmux session.
public struct APISessionInfo: Codable, Sendable {
    public let id: String
    public let name: String
    public let windowCount: Int
    public let isAttached: Bool
    public let isPinned: Bool?
    public let lastUserInteractionAt: Int?

    public init(
        id: String,
        name: String,
        windowCount: Int,
        isAttached: Bool,
        isPinned: Bool? = nil,
        lastUserInteractionAt: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.windowCount = windowCount
        self.isAttached = isAttached
        self.isPinned = isPinned
        self.lastUserInteractionAt = lastUserInteractionAt
    }

    /// Encode this model into a JSONValue dictionary for JSON-RPC responses.
    public func toJSONValue() -> [String: JSONValue] {
        var result: [String: JSONValue] = [
            "id": .string(id),
            "name": .string(name),
            "window_count": .int(windowCount),
            "is_attached": .bool(isAttached),
        ]
        if let isPinned {
            result["pinned"] = .bool(isPinned)
        }
        if let lastUserInteractionAt {
            result["last_user_interaction_at"] = .int(lastUserInteractionAt)
        }
        return result
    }
}

/// API representation of a tmux window.
public struct APIWindowInfo: Codable, Sendable {
    public let id: String
    public let index: Int
    public let name: String
    public let paneCount: Int
    public let isActive: Bool
    public let sessionId: String

    public init(id: String, index: Int, name: String, paneCount: Int, isActive: Bool, sessionId: String) {
        self.id = id
        self.index = index
        self.name = name
        self.paneCount = paneCount
        self.isActive = isActive
        self.sessionId = sessionId
    }

    public func toJSONValue() -> [String: JSONValue] {
        [
            "id": .string(id),
            "index": .int(index),
            "name": .string(name),
            "pane_count": .int(paneCount),
            "is_active": .bool(isActive),
            "session_id": .string(sessionId),
        ]
    }
}

/// API representation of a tmux pane.
public struct APIPaneInfo: Codable, Sendable {
    public let id: String
    public let index: Int
    public let isActive: Bool
    public let command: String?
    public let cwd: String?
    public let width: Int
    public let height: Int
    public let windowId: String
    public let hasAgentSession: Bool
    public let pluginID: String?
    public let agentState: String?
    public let conversationID: String?
    public let controlTarget: JSONValue?
    public let yoloMode: Bool?
    public let permissionMode: String?
    public let hasOpenForm: Bool?
    public let progress: JSONValue?
    public let providerID: String?
    public let accountAlias: String?

    public init(
        id: String,
        index: Int,
        isActive: Bool,
        command: String?,
        cwd: String?,
        width: Int,
        height: Int,
        windowId: String,
        hasAgentSession: Bool,
        pluginID: String? = nil,
        agentState: String? = nil,
        conversationID: String? = nil,
        controlTarget: JSONValue? = nil,
        yoloMode: Bool? = nil,
        permissionMode: String? = nil,
        hasOpenForm: Bool? = nil,
        progress: JSONValue? = nil,
        providerID: String? = nil,
        accountAlias: String? = nil
    ) {
        self.id = id
        self.index = index
        self.isActive = isActive
        self.command = command
        self.cwd = cwd
        self.width = width
        self.height = height
        self.windowId = windowId
        self.hasAgentSession = hasAgentSession
        self.pluginID = pluginID
        self.agentState = agentState
        self.conversationID = conversationID
        self.controlTarget = controlTarget
        self.yoloMode = yoloMode
        self.permissionMode = permissionMode
        self.hasOpenForm = hasOpenForm
        self.progress = progress
        self.providerID = providerID
        self.accountAlias = accountAlias
    }

    public func toJSONValue() -> [String: JSONValue] {
        var result: [String: JSONValue] = [
            "id": .string(id),
            "index": .int(index),
            "is_active": .bool(isActive),
            "command": command.map { .string($0) } ?? .null,
            "cwd": cwd.map { .string($0) } ?? .null,
            "width": .int(width),
            "height": .int(height),
            "window_id": .string(windowId),
            "has_agent_session": .bool(hasAgentSession),
        ]
        if let pluginID {
            result["plugin_id"] = .string(pluginID)
        }
        if let agentState {
            result["agent_state"] = .string(agentState)
        }
        if let conversationID {
            result["conversation_id"] = .string(conversationID)
        }
        if let controlTarget {
            result["control_target"] = controlTarget
        }
        if let yoloMode {
            result["yolo_mode"] = .bool(yoloMode)
        }
        if let permissionMode {
            result["permission_mode"] = .string(permissionMode)
        }
        if let hasOpenForm {
            result["has_open_form"] = .bool(hasOpenForm)
        }
        if let progress {
            result["progress"] = progress
        }
        if let providerID {
            result["provider_id"] = .string(providerID)
        }
        if let accountAlias {
            result["account_alias"] = .string(accountAlias)
        }
        return result
    }
}

/// API representation of an agent project discovered on the host.
public struct APIProjectInfo: Codable, Sendable {
    /// Shared ISO8601 formatter to avoid per-call allocation in `toJSONValue()`.
    /// Note: `nonisolated(unsafe)` is safe here because we never mutate the formatter after creation.
    private nonisolated(unsafe) static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    public let id: String
    public let name: String
    public let path: String
    public let lastUsed: Date?
    public let pluginID: String

    public init(id: String, name: String, path: String, lastUsed: Date?, pluginID: String = "claude-code") {
        self.id = id
        self.name = name
        self.path = path
        self.lastUsed = lastUsed
        self.pluginID = pluginID
    }

    public init(_ project: AgentProject) {
        self.id = project.id
        self.name = project.name
        self.path = project.path
        self.lastUsed = project.lastUsed
        self.pluginID = project.pluginID
    }

    public func toJSONValue() -> [String: JSONValue] {
        var dict: [String: JSONValue] = [
            "id": .string(id),
            "name": .string(name),
            "path": .string(path),
            "plugin_id": .string(pluginID),
        ]
        if let lastUsed {
            dict["last_used"] = .string(Self.iso8601.string(from: lastUsed))
        } else {
            dict["last_used"] = .null
        }
        return dict
    }
}

/// API response for the identify command.
public struct APIIdentifyInfo: Codable, Sendable {
    public let session: APISessionInfo?
    public let window: APIWindowInfo?
    public let pane: APIPaneInfo?

    public init(session: APISessionInfo?, window: APIWindowInfo?, pane: APIPaneInfo?) {
        self.session = session
        self.window = window
        self.pane = pane
    }

    public func toJSONValue() -> [String: JSONValue] {
        [
            "session": session.map { .object($0.toJSONValue()) } ?? .null,
            "window": window.map { .object($0.toJSONValue()) } ?? .null,
            "pane": pane.map { .object($0.toJSONValue()) } ?? .null,
        ]
    }
}
