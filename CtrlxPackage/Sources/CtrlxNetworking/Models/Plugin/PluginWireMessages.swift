import Foundation

// MARK: - Plugin wire messages (Mac ↔ iOS)

/// High-frequency session-status update (spec §7.2). Carries the session's
/// `AgentState`, tagged by plugin — including the open response form (a permission
/// fires ONE message, not a status plus a separate form message).
public struct AgentSessionStatusMessage: Codable, Sendable, Equatable {
    public let pairId: String
    public let sessionId: String
    public let pluginId: String
    public let state: AgentState
    public let timestamp: Date
    public let completionTurn: PluginWorkflowTurn?
    /// Host-assigned completion event identifier for `.doneWorking` updates.
    public let completionID: UUID?
    /// Native conversation ID for this pane's active session (matches
    /// `PaneState.claudeSessionID`). Optional because a pane may not yet have a
    /// discovered native conversation ID.
    public let conversationID: String?

    public init(
        pairId: String,
        sessionId: String,
        pluginId: String,
        state: AgentState,
        timestamp: Date,
        completionTurn: PluginWorkflowTurn? = nil,
        completionID: UUID? = nil,
        conversationID: String? = nil
    ) {
        self.pairId = pairId
        self.sessionId = sessionId
        self.pluginId = pluginId
        self.state = state
        self.timestamp = timestamp
        self.completionTurn = completionTurn
        self.completionID = completionID
        self.conversationID = conversationID
    }

    /// Returns a copy with `pairId` replaced (filled per-connection on send).
    public func withPairId(_ pairId: String) -> AgentSessionStatusMessage {
        AgentSessionStatusMessage(
            pairId: pairId,
            sessionId: sessionId,
            pluginId: pluginId,
            state: state,
            timestamp: timestamp,
            completionTurn: completionTurn,
            completionID: completionID,
            conversationID: conversationID
        )
    }
}

/// iOS submits a response for a request the Mac previously emitted. The Mac
/// matches `requestId` and calls `core.deliverResponse(...)` (spec §7.2).
public struct AgentResponseSubmissionMessage: Codable, Sendable, Equatable {
    public let pairId: String
    public let sessionId: String
    public let pluginId: String
    public let requestId: String
    public let response: AgentResponse
    public let expectedWorkspacePane: WorkspacePaneIdentity?
    public let notificationBinding: AgentNotificationBinding?

    public init(
        pairId: String,
        sessionId: String,
        pluginId: String,
        requestId: String,
        response: AgentResponse,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        notificationBinding: AgentNotificationBinding? = nil
    ) {
        self.pairId = pairId
        self.sessionId = sessionId
        self.pluginId = pluginId
        self.requestId = requestId
        self.response = response
        self.expectedWorkspacePane = expectedWorkspacePane
        self.notificationBinding = notificationBinding
    }

    public func withPairId(_ pairId: String) -> AgentResponseSubmissionMessage {
        AgentResponseSubmissionMessage(
            pairId: pairId,
            sessionId: sessionId,
            pluginId: pluginId,
            requestId: requestId,
            response: response,
            expectedWorkspacePane: expectedWorkspacePane,
            notificationBinding: notificationBinding
        )
    }
}

/// The complete enabled-plugin presentation set, pushed on every viewer connect
/// and on enable/disable/upgrade. **Always the complete set** (spec §7.2/§7.3).
public struct PluginPresentationsMessage: Codable, Sendable, Equatable {
    public let pairId: String
    public let presentations: [PluginPresentation]

    public init(pairId: String, presentations: [PluginPresentation]) {
        self.pairId = pairId
        self.presentations = presentations
    }

    public func withPairId(_ pairId: String) -> PluginPresentationsMessage {
        PluginPresentationsMessage(pairId: pairId, presentations: presentations)
    }
}

/// A pre-baked notification delivered over the live WebSocket to Mac Viewers.
/// iOS system notifications use APNs independently of WebSocket presence.
/// This message is presentation-only; lifecycle remains owned by Agent status
/// and session-state snapshots. `sessionId` carries the pane ID.
public struct AgentNotificationMessage: Codable, Sendable, Equatable {
    public let pairId: String
    public let sessionId: String?
    public let agentID: AgentID?
    public let title: String
    public let subtitle: String?
    public let body: String
    public let timestamp: Date
    public let isQuestion: Bool?
    public let eventType: String?
    public let orbiter: OrbiterNotificationTarget?
    public let workflow: AgentWorkflowNotificationTarget?
    public let schedule: AgentScheduleNotificationTarget?
    public let stableEventID: String?

    /// Action-button context when the notification accompanies an open
    /// permission / question form (issue #710), mirroring
    /// `NotificationContent.action` on the APNs path.
    public let action: NotificationActionContext?

    public init(
        pairId: String,
        sessionId: String?,
        title: String,
        subtitle: String? = nil,
        body: String,
        timestamp: Date,
        action: NotificationActionContext? = nil,
        isQuestion: Bool? = nil,
        agentID: AgentID? = nil,
        eventType: String? = nil,
        orbiter: OrbiterNotificationTarget? = nil,
        workflow: AgentWorkflowNotificationTarget? = nil,
        schedule: AgentScheduleNotificationTarget? = nil,
        stableEventID: String? = nil
    ) {
        self.pairId = pairId
        self.sessionId = sessionId
        self.agentID = agentID
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.timestamp = timestamp
        self.action = action
        self.isQuestion = isQuestion
        self.eventType = eventType
        self.orbiter = orbiter
        self.workflow = workflow
        self.schedule = schedule
        self.stableEventID = stableEventID
    }

    public func withPairId(_ pairId: String) -> AgentNotificationMessage {
        AgentNotificationMessage(
            pairId: pairId,
            sessionId: sessionId,
            title: title,
            subtitle: subtitle,
            body: body,
            timestamp: timestamp,
            action: action,
            isQuestion: isQuestion,
            agentID: agentID,
            eventType: eventType,
            orbiter: orbiter,
            workflow: workflow,
            schedule: schedule,
            stableEventID: stableEventID
        )
    }

    private enum CodingKeys: String, CodingKey {
        case pairId
        case sessionId
        case agentID
        case title
        case subtitle
        case body
        case timestamp
        case action
        case isQuestion
        case eventType
        case orbiter
        case workflow
        case schedule
        case stableEventID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.pairId = try container.decode(String.self, forKey: .pairId)
        self.sessionId = try container.decodeIfPresent(String.self, forKey: .sessionId)
        self.agentID = try container.decodeIfPresent(AgentID.self, forKey: .agentID)
        self.title = try container.decode(String.self, forKey: .title)
        self.subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        self.body = try container.decode(String.self, forKey: .body)
        self.timestamp = try container.decode(Date.self, forKey: .timestamp)
        self.isQuestion = try container.decodeIfPresent(Bool.self, forKey: .isQuestion)
        self.eventType = try container.decodeIfPresent(String.self, forKey: .eventType)
        self.orbiter = try container.decodeIfPresent(OrbiterNotificationTarget.self, forKey: .orbiter)
        self.workflow = try container.decodeIfPresent(AgentWorkflowNotificationTarget.self, forKey: .workflow)
        self.schedule = (try? container.decodeIfPresent(AgentScheduleNotificationTarget.self, forKey: .schedule)) ?? nil
        self.stableEventID = (try? container.decodeIfPresent(String.self, forKey: .stableEventID)) ?? nil
        // Lenient like `NotificationContent.action`: an undecodable context
        // from a newer host degrades to a plain notification rather than
        // dropping the whole message.
        self.action = (try? container.decodeIfPresent(NotificationActionContext.self, forKey: .action)) ?? nil
    }
}
