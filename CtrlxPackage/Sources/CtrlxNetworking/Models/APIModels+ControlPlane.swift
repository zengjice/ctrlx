import Foundation

/// Control-plane typed conveniences for `APIPaneInfo`, kept separate from
/// `APIModels.swift` so standalone wire-contract compilation stays dependency-free.
public extension APIPaneInfo {
    init(
        id: String,
        index: Int,
        isActive: Bool,
        command: String?,
        cwd: String?,
        width: Int,
        height: Int,
        windowId: String,
        hasAgentSession: Bool,
        pluginID: String?,
        agentState: String?,
        conversationID: String?,
        controlTarget: AgentSessionControlTarget?,
        yoloMode: Bool?,
        permissionMode: String?,
        hasOpenForm: Bool?,
        progress: TerminalProgressState?,
        providerID: String? = nil,
        accountAlias: String? = nil
    ) {
        let encodedProgress: JSONValue? = if let progress, progress != .removed {
            Self.encodeProgress(progress)
        } else {
            nil
        }
        self.init(
            id: id,
            index: index,
            isActive: isActive,
            command: command,
            cwd: cwd,
            width: width,
            height: height,
            windowId: windowId,
            hasAgentSession: hasAgentSession,
            pluginID: pluginID,
            agentState: agentState,
            conversationID: conversationID,
            controlTarget: controlTarget.map(Self.encodeControlTarget),
            yoloMode: yoloMode,
            permissionMode: permissionMode,
            hasOpenForm: hasOpenForm,
            progress: encodedProgress,
            providerID: providerID,
            accountAlias: accountAlias
        )
    }

    static func cliStateName(for session: AgentSession?) -> String? {
        guard let session else { return nil }
        if session.hasPendingQuestions {
            return "waiting"
        }
        switch session.state {
        case .working: return "working"
        case .awaitingPermission,
             .awaitingPlanApproval,
             .awaitingReplies: return "waiting"
        case .doneWorking: return "done"
        case .idle: return "idle"
        }
    }

    static func encodeControlTarget(_ target: AgentSessionControlTarget) -> JSONValue {
        .object([
            "workspace_pane": .object([
                "server_id": .string(target.workspacePane.serverID),
                "session_id": .string(target.workspacePane.sessionID.uuidString),
                "window_id": .string(target.workspacePane.windowID.uuidString),
                "pane_id": .string(target.workspacePane.paneID.uuidString),
            ]),
            "plugin_id": .string(target.pluginID),
            "runtime_id": .string(target.runtimeID),
            "conversation_id": .string(target.conversationID),
        ])
    }

    static func encodeProgress(_ progress: TerminalProgressState) -> JSONValue {
        switch progress {
        case .removed: .object(["kind": .string("removed")])
        case let .normal(percent): .object(["kind": .string("normal"), "percent": .int(percent)])
        case .error: .object(["kind": .string("error")])
        case .indeterminate: .object(["kind": .string("indeterminate")])
        case .warning: .object(["kind": .string("warning")])
        }
    }
}
