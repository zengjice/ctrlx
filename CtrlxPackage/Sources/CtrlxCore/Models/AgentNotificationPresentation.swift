import CtrlxNetworking
import Foundation

/// User-facing copy for an Agent notification.
///
/// The Agent plugin owns the event copy, while CtrlX adds the tmux location
/// already present in `PaneState`. Keeping this transformation pure lets the
/// Mac local, Mac Viewer and iOS APNs paths share the same notification copy.
public struct AgentNotificationPresentation: Equatable, Sendable {
    public let title: String
    public let subtitle: String?
    public let body: String
    public let agentID: AgentID?
    public let eventType: String?
    public let orbiter: OrbiterNotificationTarget?
    public let workflow: AgentWorkflowNotificationTarget?
    public let schedule: AgentScheduleNotificationTarget?
    public let stableEventID: String?

    public init(
        title: String,
        subtitle: String? = nil,
        body: String,
        paneState: PaneState?,
        agentID: AgentID? = nil,
        eventType: String? = nil,
        orbiter: OrbiterNotificationTarget? = nil,
        workflow: AgentWorkflowNotificationTarget? = nil,
        schedule: AgentScheduleNotificationTarget? = nil,
        stableEventID: String? = nil
    ) {
        self.agentID = agentID
        self.eventType = eventType
        self.orbiter = orbiter
        self.workflow = workflow
        self.schedule = schedule
        self.stableEventID = stableEventID
        guard let paneState, workflow == nil, schedule == nil, eventType?.hasPrefix("agent.") != true else {
            self.title = title
            self.subtitle = subtitle
            self.body = body
            return
        }

        let sessionName = paneState.sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionName.isEmpty else {
            self.title = title
            self.subtitle = subtitle
            self.body = body
            return
        }

        let windowName = paneState.windowName.trimmingCharacters(in: .whitespacesAndNewlines)
        let contextTitle = windowName.isEmpty ? sessionName : "\(sessionName) · \(windowName)"
        self.title = NotificationContent.truncatedContext(
            contextTitle,
            maximumUTF8Bytes: NotificationContent.maximumContextTitleBytes
        )
        self.subtitle = (subtitle ?? Self.statusTitle(for: title)).map {
            NotificationContent.truncatedContext(
                $0,
                maximumUTF8Bytes: NotificationContent.maximumContextSubtitleBytes
            )
        }
        self.body = Self.removingRedundantContext(from: body, paneState: paneState)
    }

    public init(
        notification: NotificationSpec,
        state: AgentState?,
        paneState: PaneState?,
        hostName: String,
        agentName: String,
        agentID: AgentID?,
        workflowName: String? = nil,
        nodeName: String? = nil,
        workflow: AgentWorkflowNotificationTarget? = nil
    ) {
        let kind: NotificationSpec.Kind?
        let detail: String
        switch state {
        case let .awaitingReplies(request, _):
            kind = .question
            detail = request.questions.count > 1
                ? "(1/\(request.questions.count)) \(request.questions.first?.question ?? notification.body)"
                : request.questions.first?.question ?? notification.body
        case let .awaitingPermission(request, _):
            kind = .approval
            detail = "\(request.title): \(request.description)"
        case let .awaitingPlanApproval(request, _):
            kind = .approval
            detail = "\(request.title): \(request.plan)"
        default:
            kind = notification.isQuestion == true ? .question : notification.kind
            detail = paneState.map { Self.removingRedundantContext(from: notification.body, paneState: $0) } ?? notification.body
        }
        guard let kind else {
            self.init(title: notification.title, body: detail, paneState: paneState, agentID: agentID)
            return
        }
        let tab = paneState?.windowName.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = workflowName ?? (tab.flatMap { $0.isEmpty ? nil : $0 } ?? agentName)
        let title = NotificationContent.truncatedContext("\(kind.title) · \(subject)", maximumUTF8Bytes: NotificationContent.maximumContextTitleBytes)
        let subtitle = workflowName == nil
            ? NotificationCopy.context([hostName, paneState?.sessionName, agentName])
            : NotificationCopy.context([hostName, nodeName, tab?.isEmpty == false ? tab : agentName])
        self.init(title: title, subtitle: subtitle, body: NotificationCopy.preview(detail), paneState: nil, agentID: agentID, eventType: kind.eventType, workflow: workflow)
    }

    private static func statusTitle(for title: String) -> String? {
        guard !title.isEmpty else { return nil }
        return title == "Session Idle" ? "Finished" : title
    }

    private static func removingRedundantContext(
        from body: String,
        paneState: PaneState
    ) -> String {
        let prefixes = [paneState.agentSession?.projectFolderName, paneState.sessionName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for prefix in prefixes {
            let marker = "\(prefix): "
            if body.hasPrefix(marker) {
                return String(body.dropFirst(marker.count))
            }
        }
        return body
    }
}
