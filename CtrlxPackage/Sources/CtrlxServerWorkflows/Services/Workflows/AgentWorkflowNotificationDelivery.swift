import CtrlxServerCore
import CtrlxNetworking
import Foundation

/// Retries only destinations without a confirmed submission. Run revisions are
/// deliberately independent of notification bookkeeping.
package actor AgentWorkflowNotificationDelivery {
    private let store: AgentWorkflowStore
    private let destinations: @Sendable () async -> [String]
    private let send: @Sendable (AgentWorkflowNotification, String) async throws -> Void
    private let now: @Sendable () -> Date
    private var flushing = false
    private var needsReflush = false

    package init(
        store: AgentWorkflowStore,
        destinations: @escaping @Sendable () async -> [String],
        send: @escaping @Sendable (AgentWorkflowNotification, String) async throws -> Void,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.destinations = destinations
        self.send = send
        self.now = now
    }

    package func flush() async throws {
        if flushing {
            needsReflush = true
            return
        }
        flushing = true
        defer {
            flushing = false
            needsReflush = false
        }
        repeat {
            needsReflush = false
            let currentDestinations = Set(await destinations())
            let events = try await store.snapshot().deliverableNotifications
            for event in events {
                let deliveries = event.deliveries ?? currentDestinations.sorted().map { .init(destination: $0) }
                try await store.setNotificationDeliveries(eventID: event.id, runID: event.target.runID, deliveries: deliveries)
                for var delivery in deliveries where delivery.submittedAt == nil && currentDestinations.contains(delivery.destination) {
                    try Task.checkCancellation()
                    let timestamp = now()
                    let delay = min(300.0, 10 * pow(2, Double(min(delivery.attempts, 5))))
                    if let last = delivery.lastAttemptAt, timestamp.timeIntervalSince(last) < delay {
                        continue
                    }
                    guard
                        let current = try await store.snapshot().deliverableNotification(eventID: event.id, runID: event.target.runID),
                        current.viewedAt == nil else { break }
                    delivery.attempts += 1
                    delivery.lastAttemptAt = timestamp
                    do {
                        try await send(current, delivery.destination)
                        delivery.submittedAt = timestamp
                        delivery.error = nil
                    } catch {
                        if Task.isCancelled {
                            throw error
                        }
                        delivery.error = String(error.localizedDescription.prefix(300))
                    }
                    try await store.recordNotificationDelivery(eventID: event.id, runID: event.target.runID, delivery: delivery)
                }
            }
        } while needsReflush
    }
}

extension AgentWorkflowStore {
    package func suppressesProgressNotifications(agentID: AgentID, runtimeID: String, conversationID: String) throws -> Bool {
        try load().runs.contains { run in
            !run.status.isTerminal && run.instances.contains {
                $0.agentID == agentID && $0.processRuntimeID == runtimeID && $0.conversationID == conversationID
            }
        }
    }

    package func acknowledgeNotification(runID: UUID, eventID: UUID, now: Date = Date()) throws {
        var archive = try snapshot()
        guard
            var event = archive.notifications?[runID], event.id == eventID, event.viewedAt == nil,
            event.approvalRequestID == nil, event.action == nil else { return }
        event.viewedAt = now
        archive.notifications?[runID] = event
        try commit(archive)
    }

    @discardableResult
    package func acknowledgeCompletedNotifications(
        upToSequence: UInt64,
        includeRoomWorkflows: Bool = true,
        now: Date = Date()
    ) throws -> Int {
        var archive = try snapshot()
        guard var notifications = archive.notifications, !notifications.isEmpty else { return 0 }
        let completedRunIDs = Set(
            archive.runs.lazy
                .filter { $0.status == .completed && (includeRoomWorkflows || $0.definition.roomID == nil) }
                .map(\.id)
        )
        var acknowledged = 0
        for (runID, var event) in notifications {
            guard
                completedRunIDs.contains(runID),
                event.isUnreadCompletion,
                event.approvalRequestID == nil,
                event.action == nil,
                (event.completionSequence ?? 0) <= upToSequence else { continue }
            event.viewedAt = now
            notifications[runID] = event
            acknowledged += 1
        }
        guard acknowledged > 0 else { return 0 }
        archive.notifications = notifications
        try commit(archive)
        return acknowledged
    }

    package struct NotificationContext: Sendable {
        package let run: AgentWorkflowRun
        package let invocation: AgentWorkflowInvocation
        package let instance: AgentWorkflowInstance

        package var nodeName: String {
            run.definition.nodes.first { $0.id == invocation.nodeID }?.name ?? instance.displayName
        }

        package var target: AgentWorkflowNotificationTarget {
            .init(hostID: run.definition.hostID, runID: run.id, eventID: run.id)
        }
    }

    package func notificationContext(agentID: AgentID, runtimeID: String, conversationID: String) throws -> NotificationContext? {
        for run in try load().runs.reversed() where !run.status.isTerminal {
            for call in run.invocations.reversed() where call.round == run.round && [.writing, .awaitingAcceptance, .uncertain, .running].contains(call.status) {
                guard
                    let instance = run.instance(for: call), instance.agentID == agentID,
                    instance.processRuntimeID == runtimeID, instance.conversationID == conversationID else { continue }
                return NotificationContext(run: run, invocation: call, instance: instance)
            }
        }
        return nil
    }

    /// Persist the approval alert without pausing the run. The Agent alert is
    /// replaced by this intent so workflow and Agent notifications cannot
    /// double-alert, while resolving the approval lets the workflow continue.
    package func recordApprovalNotification(context: NotificationContext, requestID: String, body: String, action: NotificationActionContext?) throws -> Bool {
        var archive = try load()
        guard
            let index = archive.runs.firstIndex(where: { $0.id == context.run.id }),
            !archive.runs[index].status.isTerminal,
            let call = archive.runs[index].invocations.first(where: { $0.id == context.invocation.id }),
            [.running, .uncertain, .awaitingAcceptance].contains(call.status),
            archive.runs[index].instance(for: call)?.matchesBinding(context.instance) == true else { return false }
        let current = archive.runs[index]
        let hasActiveFailure = archive.hasActiveFailure(in: current)
        guard
            current.controlRevision == context.run.controlRevision,
            archive.suppressedApprovalRunIDs?.contains(current.id) != true,
            current.status != .paused || hasActiveFailure else { return false }
        if
            archive.approvalNotifications?[context.run.id]?.contains(where: {
                $0.invocationID == context.invocation.id && $0.approvalRequestID == requestID
            }) == true || (
                archive.notifications?[context.run.id]?.invocationID == context.invocation.id
                    && archive.notifications?[context.run.id]?.approvalRequestID == requestID
            ) {
            return true
        }
        var approvalRun = current
        approvalRun.issue = nil
        var event = AgentWorkflowNotification(run: approvalRun, hostID: archive.hostID, kind: .attention, hostName: notificationHostName, invocationID: context.invocation.id)
        event.nodeName = context.nodeName
        event.agentID = context.instance.agentID
        event.paneID = context.instance.paneID
        event.action = action
        event.approvalRequestID = requestID
        event.attentionDetail = NotificationCopy.preview(body)
        if
            let legacy = archive.notifications?[context.run.id],
            legacy.approvalRequestID != nil, legacy.invocationID == context.invocation.id {
            archive.notifications?.removeValue(forKey: context.run.id)
        }
        var approvals = archive.approvalNotifications?[context.run.id] ?? []
        approvals.removeAll { $0.invocationID == context.invocation.id }
        approvals.append(event)
        if archive.approvalNotifications == nil {
            archive.approvalNotifications = [:]
        }
        archive.approvalNotifications?[context.run.id] = approvals
        try commit(archive)
        return true
    }

    package func clearApprovalNotifications(forPane paneID: String, agentID: AgentID? = nil, keepingRequestID activeRequestID: String? = nil) throws {
        var archive = try load()
        var changed = false
        let matchesTarget: (AgentWorkflowNotification) -> Bool = { event in
            guard let requestID = event.approvalRequestID, requestID != activeRequestID else { return false }
            if let agentID, let eventAgentID = event.agentID {
                return eventAgentID == agentID
            }
            return event.paneID == paneID
        }
        if let notifications = archive.notifications {
            for (runID, event) in notifications where matchesTarget(event) {
                archive.notifications?.removeValue(forKey: runID)
                changed = true
            }
        }
        if var approvalMap = archive.approvalNotifications {
            for (runID, events) in approvalMap {
                let remaining = events.filter { !matchesTarget($0) }
                if remaining.count != events.count {
                    approvalMap[runID] = remaining.isEmpty ? nil : remaining
                    changed = true
                }
            }
            archive.approvalNotifications = approvalMap.isEmpty ? nil : approvalMap
        }
        if changed {
            try commit(archive)
        }
    }

    package func reconcileApprovalNotifications(
        activeApprovalsByPane: [String: String],
        activeApprovalsByAgent: [AgentID: String]
    ) throws {
        var archive = try load()
        var changed = false
        let isStale: (AgentWorkflowNotification) -> Bool = { event in
            guard let requestID = event.approvalRequestID else { return false }
            let active = event.agentID.flatMap { activeApprovalsByAgent[$0] }
                ?? event.paneID.flatMap { activeApprovalsByPane[$0] }
            return active != requestID
        }
        if let notifications = archive.notifications {
            for (runID, event) in notifications where isStale(event) {
                archive.notifications?.removeValue(forKey: runID)
                changed = true
            }
        }
        if var approvalMap = archive.approvalNotifications {
            for (runID, events) in approvalMap {
                let remaining = events.filter { !isStale($0) }
                if remaining.count != events.count {
                    approvalMap[runID] = remaining.isEmpty ? nil : remaining
                    changed = true
                }
            }
            archive.approvalNotifications = approvalMap.isEmpty ? nil : approvalMap
        }
        if changed {
            try commit(archive)
        }
    }

    package func setNotificationDeliveries(eventID: UUID, runID: UUID, deliveries: [AgentWorkflowNotification.Delivery]) throws {
        var archive = try snapshot()
        if archive.notifications?[runID]?.id == eventID {
            guard archive.notifications?[runID]?.deliveries == nil else { return }
            archive.notifications?[runID]?.deliveries = deliveries
            try commit(archive)
            return
        }
        guard
            let index = archive.approvalNotifications?[runID]?.firstIndex(where: { $0.id == eventID }),
            archive.approvalNotifications?[runID]?[index].deliveries == nil else { return }
        archive.approvalNotifications?[runID]?[index].deliveries = deliveries
        try commit(archive)
    }

    package func recordNotificationDelivery(eventID: UUID, runID: UUID, delivery: AgentWorkflowNotification.Delivery) throws {
        var archive = try snapshot()
        if archive.notifications?[runID]?.id == eventID {
            guard let index = archive.notifications?[runID]?.deliveries?.firstIndex(where: { $0.destination == delivery.destination }) else { return }
            archive.notifications?[runID]?.deliveries?[index] = delivery
            try commit(archive)
            return
        }
        guard
            let eventIndex = archive.approvalNotifications?[runID]?.firstIndex(where: { $0.id == eventID }),
            let deliveryIndex = archive.approvalNotifications?[runID]?[eventIndex].deliveries?.firstIndex(where: { $0.destination == delivery.destination }) else { return }
        archive.approvalNotifications?[runID]?[eventIndex].deliveries?[deliveryIndex] = delivery
        try commit(archive)
    }
}
