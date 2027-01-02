import CtrlxEncryption
import Foundation

// MARK: - Notification Content

/// The notification content that gets encrypted by the host and decrypted by iOS Notification Service Extension.
///
/// This struct contains the actual notification text that will be displayed to the user.
/// It travels encrypted through the server and APNs infrastructure.
public struct NotificationContent: Codable, Sendable, Equatable {
    /// Copy limits used by contextual Agent notifications. Workflow pushes also
    /// check the complete encrypted payload in `encryptedForPush`.
    public static let maximumContextTitleBytes = 120
    public static let maximumContextSubtitleBytes = 120

    public static func truncatedContext(_ value: String, maximumUTF8Bytes: Int) -> String {
        guard value.utf8.count > maximumUTF8Bytes else { return value }

        let ellipsis = "…"
        let ellipsisBytes = ellipsis.utf8.count
        guard maximumUTF8Bytes >= ellipsisBytes else { return "" }
        var result = ""
        var usedBytes = 0
        for character in value {
            let characterBytes = String(character).utf8.count
            guard usedBytes + characterBytes + ellipsisBytes <= maximumUTF8Bytes else { break }
            result.append(character)
            usedBytes += characterBytes
        }
        return result + ellipsis
    }

    /// The notification title (e.g., "Ctrlx" or project name)
    public let title: String

    /// Optional event status or Workflow participant names shown below the title.
    public let subtitle: String?

    /// The notification body text describing the event
    public let body: String

    /// The event type for categorization (e.g., "SessionStart", "SessionEnd")
    public let eventType: String

    /// The pair ID for routing (also included unencrypted for server routing)
    public let pairId: String

    /// The tmux pane ID for deep linking to the specific session
    public let paneId: String?
    public let agentID: AgentID?
    public let orbiter: OrbiterNotificationTarget?
    public let workflow: AgentWorkflowNotificationTarget?
    public let schedule: AgentScheduleNotificationTarget?
    public let stableEventID: String?

    /// When the event occurred
    public let timestamp: Date

    /// Action-button context when the notification accompanies an open
    /// permission / question form (issue #710). The NSE turns it into a
    /// notification category and stashes it in `userInfo` so the app can
    /// submit the answer straight from the action tap. Optional and absent
    /// for plain notifications — older hosts never send it, older viewers
    /// ignore it (additive, no version bump).
    public let action: NotificationActionContext?

    public init(
        title: String,
        subtitle: String? = nil,
        body: String,
        eventType: String,
        pairId: String,
        paneId: String? = nil,
        agentID: AgentID? = nil,
        orbiter: OrbiterNotificationTarget? = nil,
        workflow: AgentWorkflowNotificationTarget? = nil,
        schedule: AgentScheduleNotificationTarget? = nil,
        stableEventID: String? = nil,
        timestamp: Date = Date(),
        action: NotificationActionContext? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.eventType = eventType
        self.pairId = pairId
        self.paneId = paneId
        self.agentID = agentID
        self.orbiter = orbiter
        self.workflow = workflow
        self.schedule = schedule
        self.stableEventID = stableEventID
        self.timestamp = timestamp
        self.action = action
    }

    /// Both APNs and the live Viewer alert use this negotiated target.
    public func forPeer(supportsStableAgentNotifications supported: Bool) -> Self {
        let target = supported ? agentID : nil
        let resolvedEventType = if target == nil, workflow != nil, eventType == "agent.question" {
            NotificationDelivery.workflowAttentionEventType
        } else {
            eventType
        }
        return Self(
            title: title,
            subtitle: subtitle,
            body: body,
            eventType: resolvedEventType,
            pairId: pairId,
            paneId: target == nil ? nil : paneId,
            agentID: target,
            orbiter: supported ? orbiter : nil,
            workflow: workflow,
            schedule: schedule,
            stableEventID: stableEventID,
            timestamp: timestamp,
            action: target != nil && action?.agent?.agentID == target ? action : nil
        )
    }

    /// Measure both Base64 layers and JSON escaping after encryption. Reserve
    /// 256 bytes for the Relay's placeholder `aps`, including its aggregated badge.
    /// Structured display copy may shrink; action and navigation evidence stay intact.
    public func encryptedForPush(
        encrypt: @Sendable (Self) async throws -> EncryptedPayload
    ) async throws -> (content: Self, encryptedContent: EncryptedPayload) {
        var content = self
        while true {
            let encrypted = try await encrypt(content)
            guard workflow != nil || schedule != nil || eventType.hasPrefix("agent.") || eventType.hasPrefix("schedule.") || eventType == "orbie.scheduled" else { return (content, encrypted) }
            let fields = try APNsFields(
                encrypted: JSONEncoder().encode(encrypted).base64EncodedString(),
                pairId: pairId
            )
            if try JSONEncoder().encode(fields).count <= 4_096 - 256 {
                return (content, encrypted)
            }
            // Remove secondary context before shortening the actual question or error.
            let shortenSubtitle = content.subtitle?.isEmpty == false
            let shortenTitle = !shortenSubtitle && (content.title.utf8.count > Self.maximumContextTitleBytes || content.body.isEmpty)
            let shortened = Self(
                title: shortenTitle ? Self.truncatedContext(content.title, maximumUTF8Bytes: content.title.utf8.count / 2) : content.title,
                subtitle: shortenSubtitle ? content.subtitle.map { Self.truncatedContext($0, maximumUTF8Bytes: $0.utf8.count / 2) } : content.subtitle,
                body: shortenSubtitle || shortenTitle ? content.body : Self.truncatedContext(content.body, maximumUTF8Bytes: content.body.utf8.count / 2),
                eventType: eventType, pairId: pairId, paneId: paneId, agentID: agentID,
                orbiter: orbiter, workflow: workflow, schedule: schedule, stableEventID: stableEventID,
                timestamp: timestamp, action: action
            )
            guard shortened != content else {
                throw AgentWorkflowError("Notification metadata exceeds the APNs payload budget.")
            }
            content = shortened
        }
    }

    private struct APNsFields: Encodable {
        let encrypted: String
        let pairId: String
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case subtitle
        case body
        case eventType
        case pairId
        case paneId
        case agentID
        case orbiter
        case workflow
        case schedule
        case stableEventID
        case timestamp
        case action
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try container.decode(String.self, forKey: .title)
        self.subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        self.body = try container.decode(String.self, forKey: .body)
        self.eventType = try container.decode(String.self, forKey: .eventType)
        self.pairId = try container.decode(String.self, forKey: .pairId)
        self.paneId = try container.decodeIfPresent(String.self, forKey: .paneId)
        self.agentID = try container.decodeIfPresent(AgentID.self, forKey: .agentID)
        self.orbiter = try container.decodeIfPresent(OrbiterNotificationTarget.self, forKey: .orbiter)
        self.workflow = try container.decodeIfPresent(AgentWorkflowNotificationTarget.self, forKey: .workflow)
        self.schedule = (try? container.decodeIfPresent(AgentScheduleNotificationTarget.self, forKey: .schedule)) ?? nil
        self.stableEventID = (try? container.decodeIfPresent(String.self, forKey: .stableEventID)) ?? nil
        self.timestamp = try container.decode(Date.self, forKey: .timestamp)
        // Lenient on purpose (cross-host version skew): a future host may add
        // a `Form` case this build can't decode. A strict decode here would
        // fail the WHOLE content — and the NSE's catch would show its scary
        // "decryption failed / re-pair" notification. Degrade to a plain
        // notification instead.
        self.action = (try? container.decodeIfPresent(NotificationActionContext.self, forKey: .action)) ?? nil
    }
}

// MARK: - Encrypted Push Payload

/// The payload sent through APNs containing encrypted notification content.
///
/// The server receives this and forwards it to APNs. The iOS Notification Service Extension
/// decrypts `encryptedContent` and updates the notification with the decrypted title/body.
///
/// ## Flow
/// 1. Host creates `NotificationContent` with title, body, etc.
/// 2. Host encrypts it using E2EEService to produce `EncryptedPayload`
/// 3. Host wraps it in `EncryptedPushPayload` and sends to server
/// 4. Server sends to APNs with generic placeholder text + this payload
/// 5. iOS Notification Service Extension receives push, decrypts, and displays
public struct EncryptedPushPayload: Codable, Sendable, Equatable {
    /// The encrypted notification content (contains encrypted NotificationContent)
    public let encryptedContent: EncryptedPayload

    /// The pair ID for routing (unencrypted, needed by server for push token lookup)
    /// This is intentionally duplicated from NotificationContent for server access.
    public let pairId: String

    /// Absolute APNs badge value to set on the iOS app, or `nil` to leave the
    /// badge unchanged. Unencrypted because the APS payload needs it in the clear.
    public let badge: Int?

    /// When `true`, server sends a badge-only APNs alert push: no banner,
    /// sound, background wake or Notification Service Extension.
    /// Used to update the badge after `markRoomHandled` clears a session.
    public let silent: Bool

    public init(
        encryptedContent: EncryptedPayload,
        pairId: String,
        badge: Int? = nil,
        silent: Bool = false
    ) {
        self.encryptedContent = encryptedContent
        self.pairId = pairId
        self.badge = badge
        self.silent = silent
    }
}
