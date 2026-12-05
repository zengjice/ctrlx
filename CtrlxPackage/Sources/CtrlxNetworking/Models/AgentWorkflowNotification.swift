import Foundation

/// An additive, encrypted notification target. The transport still selects the
/// paired Host; these IDs select a run within that Host's ledger.
public struct AgentWorkflowNotificationTarget: Codable, Equatable, Hashable, Sendable {
    public let hostID: UUID
    public let runID: UUID
    public let eventID: UUID

    public init(hostID: UUID, runID: UUID, eventID: UUID) {
        self.hostID = hostID
        self.runID = runID
        self.eventID = eventID
    }

    public var userInfo: [String: String] {
        ["workflowHostID": hostID.uuidString, "workflowRunID": runID.uuidString, "workflowEventID": eventID.uuidString]
    }

    public init?(userInfo: [AnyHashable: Any]) {
        guard
            let host = userInfo["workflowHostID"] as? String, let hostID = UUID(uuidString: host),
            let run = userInfo["workflowRunID"] as? String, let runID = UUID(uuidString: run),
            let event = userInfo["workflowEventID"] as? String, let eventID = UUID(uuidString: event) else { return nil }
        self.init(hostID: hostID, runID: runID, eventID: eventID)
    }
}

/// The latest notification intent is saved with the run transition. Submitted
/// means accepted by the local notification center or sent to the Relay socket,
/// not proof that a banner was displayed on another device.
public struct AgentWorkflowNotification: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case completed
        case attention
    }

    public struct Delivery: Codable, Equatable, Sendable {
        public let destination: String
        public var attempts = 0
        public var lastAttemptAt: Date?
        public var submittedAt: Date?
        public var error: String?

        public init(destination: String) {
            self.destination = destination
        }
    }

    public let target: AgentWorkflowNotificationTarget
    public let kind: Kind
    public let name: String
    /// Event context captured with the transition; old alerts may contain participant names.
    public let subtitle: String?
    public let taskSummary: String?
    public let resultSummary: String?
    public var attentionDetail: String?
    public let round: Int
    public let issue: String?
    public let createdAt: Date
    public var viewedAt: Date?
    public var nodeName: String?
    public var agentID: AgentID?
    public var paneID: String?
    public var action: NotificationActionContext?
    public var approvalRequestID: String?
    public var deliveries: [Delivery]?
    public var id: UUID {
        target.eventID
    }

    public var needsAttention: Bool {
        kind == .attention && viewedAt == nil
    }

    public var title: String {
        if approvalRequestID != nil {
            return "Needs approval · \(name)"
        }
        return kind == .completed ? "Workflow completed · \(name)" : "Workflow paused · \(name)"
    }

    public var eventType: String {
        if approvalRequestID != nil {
            return "agent.approval"
        }
        return kind == .completed ? NotificationDelivery.workflowCompletionEventType : NotificationDelivery.workflowAttentionEventType
    }

    public var body: String {
        if kind == .completed {
            let lines = [taskSummary.map { "Task: \($0)" }, resultSummary.map { "Result: \($0)" }].compactMap { $0 }
            return lines.isEmpty ? "Completed in \(round) \(round == 1 ? "round" : "rounds")." : lines.joined(separator: "\n")
        }
        var detail = attentionDetail ?? issue ?? "Open the run to check what needs attention."
        if let nodeName, detail.hasPrefix("\(nodeName): ") {
            detail = String(detail.dropFirst(nodeName.count + 2))
        }
        return NotificationCopy.preview(detail)
    }

    public init(run: AgentWorkflowRun, hostID: UUID, kind: Kind, hostName: String? = nil, invocationID: UUID? = nil, createdAt: Date = Date()) {
        self.target = .init(hostID: hostID, runID: run.id, eventID: UUID())
        self.kind = kind
        self.name = run.definition.name
        self.round = run.round
        self.issue = kind == .attention ? run.issue : nil
        self.createdAt = createdAt
        let calls = run.invocations.filter { $0.round == run.round }
        let call = calls.first { $0.id == invocationID } ?? calls.last { $0.status == .failed } ?? calls.last { $0.status == .uncertain } ?? calls.last { $0.status == .running || $0.status == .awaitingAcceptance || $0.status == .writing }
        self.nodeName = call.flatMap { call in run.definition.nodes.first { $0.id == call.nodeID }?.name }
        self.subtitle = kind == .completed
            ? NotificationCopy.context([hostName, "\(run.round) \(run.round == 1 ? "round" : "rounds")"])
            : NotificationCopy.context([hostName, nodeName, call.flatMap { run.instance(for: $0)?.displayName }])
        let task = NotificationCopy.preview(run.definition.initialInput.text, maximumUTF8Bytes: 240)
        let attachmentCount = run.definition.initialInput.attachmentIDs.count
        self.taskSummary = task.isEmpty ? (attachmentCount == 0 ? nil : "\(attachmentCount) \(attachmentCount == 1 ? "attachment" : "attachments")") : task
        let successful = calls.filter { $0.status == .succeeded && $0.result != nil }
        let agentCalls = successful.filter { call in run.definition.nodes.contains { $0.id == call.nodeID && $0.kind == .agent } }
        let result = successful.first { $0.id == run.finishRequest?.invocationID }?.result
            ?? (agentCalls.isEmpty ? successful : agentCalls).compactMap(\.result).max { $0.completedAt < $1.completedAt }
        let summary = result.map { NotificationCopy.preview($0.text, maximumUTF8Bytes: 480) }
        self.resultSummary = summary?.isEmpty == false ? summary : nil
    }
}
