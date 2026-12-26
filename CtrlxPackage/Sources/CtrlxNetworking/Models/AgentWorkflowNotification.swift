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

/// Compact snapshot of an unread completed workflow carried in `SessionStateMessage`
/// so App bells, badges, and menu bars surface finished runs regardless of pane state.
public struct AgentWorkflowCompletedAlert: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let target: AgentWorkflowNotificationTarget
    public let name: String
    public let round: Int
    public let completedAt: Date

    public var id: UUID {
        target.runID
    }

    public init(
        target: AgentWorkflowNotificationTarget,
        name: String,
        round: Int,
        completedAt: Date
    ) {
        self.target = target
        self.name = name
        self.round = round
        self.completedAt = completedAt
    }

    public init(notification: AgentWorkflowNotification) {
        self.init(
            target: notification.target,
            name: notification.name,
            round: notification.round,
            completedAt: notification.createdAt
        )
    }

    /// Dedicated byte budget for unread completed workflow alerts embedded in
    /// `SessionStateMessage`, leaving nearly the entire 1 MiB frame for panes.
    public static let maximumSnapshotBytes = 32 * 1_024

    /// Maximum number of individual completed workflow items carried in one
    /// snapshot (matches `AgentWorkflowWire.maximumPageItems`).
    public static let maximumSnapshotItems = AgentWorkflowWire.maximumPageItems

    /// Safety margin reserved for `withPairId(_:)` substitution and framing.
    public static let frameHeadroomMarginBytes = 512

    /// Returns the newest prefix of normalized alerts fitting within `maxBytes`
    /// and `maxCount`, along with the total deduplicated count.
    public static func boundedForSnapshot(
        _ alerts: [Self],
        maxBytes: Int = maximumSnapshotBytes,
        maxCount: Int = maximumSnapshotItems
    ) -> (alerts: [Self], totalCount: Int) {
        let normalized = alerts.normalizedCompletedWorkflowAlerts()
        guard !normalized.isEmpty else { return ([], 0) }
        guard maxBytes >= 2, maxCount > 0 else { return ([], normalized.count) }
        let encoder = JSONEncoder()
        var kept: [Self] = []
        var bytes = 2 // "[]"
        for alert in normalized.prefix(maxCount) {
            guard let encoded = try? encoder.encode(alert) else { continue }
            let addition = encoded.count + (kept.isEmpty ? 0 : 1)
            guard bytes + addition <= maxBytes else { break }
            kept.append(alert)
            bytes += addition
        }
        return (kept, normalized.count)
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
    public var subtitle: String?
    public let taskSummary: String?
    public let resultSummary: String?
    public var attentionDetail: String?
    public let round: Int
    public let issue: String?
    public let createdAt: Date
    /// Monotonic Host-assigned sequence for `.completed` notifications so bulk
    /// acknowledgement clears an exact snapshot boundary without whole-second
    /// timestamp skew. Absent on pre-upgrade notifications (treated as 0).
    public var completionSequence: UInt64?
    public var viewedAt: Date?
    public var nodeName: String?
    public var invocationID: UUID?
    public var stepTurnID: String?
    public var agentID: AgentID?
    public var paneID: String?
    public var action: NotificationActionContext?
    public var approvalRequestID: String?
    public var awaitingStepReply: Bool?
    public var stalledStep: Bool?
    public var deliveries: [Delivery]?
    public var id: UUID {
        target.eventID
    }

    public var needsAttention: Bool {
        kind == .attention && viewedAt == nil
    }

    public var isUnreadCompletion: Bool {
        kind == .completed && viewedAt == nil
    }

    public var title: String {
        if approvalRequestID != nil {
            return "Needs approval · \(name)"
        }
        if awaitingStepReply == true {
            return "Waiting for reply · \(name)"
        }
        if stalledStep == true {
            return "Step may be stuck · \(name)"
        }
        return kind == .completed ? "Workflow completed · \(name)" : "Workflow paused · \(name)"
    }

    public var eventType: String {
        if approvalRequestID != nil {
            return "agent.approval"
        }
        if awaitingStepReply == true || stalledStep == true, agentID != nil {
            return "agent.question"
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

    public init(
        run: AgentWorkflowRun,
        hostID: UUID,
        kind: Kind,
        hostName: String? = nil,
        invocationID: UUID? = nil,
        createdAt: Date = Date(),
        awaitingStepReply: Bool = false,
        stalledStep: Bool = false,
        detail: String? = nil
    ) {
        self.target = .init(hostID: hostID, runID: run.id, eventID: UUID())
        self.kind = kind
        self.name = run.definition.name
        self.round = run.round
        self.issue = kind == .attention ? run.issue : nil
        self.createdAt = createdAt
        self.awaitingStepReply = awaitingStepReply ? true : nil
        self.stalledStep = (!awaitingStepReply && stalledStep) ? true : nil
        let calls = run.invocations.filter { $0.round == run.round }
        let call = calls.first { $0.id == invocationID }
            ?? (awaitingStepReply ? run.awaitingStepCompletionCalls.last : nil)
            ?? (stalledStep ? run.stalledCalls.last : nil)
            ?? calls.last { $0.status == .failed }
            ?? calls.last { $0.status == .uncertain }
            ?? calls.last { $0.status == .running || $0.status == .awaitingAcceptance || $0.status == .writing }
        self.invocationID = call?.id
        self.stepTurnID = awaitingStepReply ? call?.stepTurn?.id : (stalledStep ? call?.resultTurnID : nil)
        if awaitingStepReply || stalledStep, let instance = call.flatMap({ run.instance(for: $0) }) {
            self.agentID = instance.agentID
            self.paneID = instance.paneID
        }
        self.nodeName = call.flatMap { call in run.definition.nodes.first { $0.id == call.nodeID }?.name }
        self.subtitle = Self.subtitle(run: run, kind: kind, hostName: hostName, call: call, awaitingStepReply: awaitingStepReply, stalledStep: stalledStep)
        if let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.attentionDetail = NotificationCopy.preview(detail)
        } else if awaitingStepReply {
            self.attentionDetail = "Waiting for your reply or step completion."
        } else if stalledStep {
            self.attentionDetail = "No progress detected. Check the Agent tab or background tasks."
        }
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

    public static func subtitle(
        run: AgentWorkflowRun,
        kind: Kind,
        hostName: String?,
        call: AgentWorkflowInvocation?,
        awaitingStepReply: Bool,
        stalledStep: Bool = false
    ) -> String? {
        if kind == .completed {
            return NotificationCopy.context([hostName, "\(run.round) \(run.round == 1 ? "round" : "rounds")"])
        }
        let nodeName = call.flatMap { current in run.definition.nodes.first { $0.id == current.nodeID }?.name }
        let extraWaiting = awaitingStepReply ? max(0, run.awaitingStepCompletionCalls.count - 1) : 0
        let extraStalled = (!awaitingStepReply && stalledStep) ? max(0, run.stalledCalls.count - 1) : 0
        let waitingContext: String? = if extraWaiting > 0 {
            "+\(extraWaiting) other waiting"
        } else if extraStalled > 0 {
            "+\(extraStalled) other stuck"
        } else {
            nil
        }
        return NotificationCopy.context([hostName, nodeName, call.flatMap { run.instance(for: $0)?.displayName }, waitingContext])
    }
}
