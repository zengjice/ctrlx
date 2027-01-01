import CtrlxNetworking
import Dependencies
import SwiftUI

enum WorkflowStatusIconBadge: Equatable {
    case running
    case paused
    case attention
    case completed
    case ended
}

private struct WorkflowStatusBadgeIcon: View {
    enum Scale {
        case toolbar
        case compact
    }

    let badge: WorkflowStatusIconBadge?
    let scale: Scale

    var body: some View {
        Symbols.flowchart.image
            .padding([.trailing, .bottom], scale == .toolbar ? 3 : 2)
            .overlay(alignment: .bottomTrailing) {
                if let badge {
                    Group {
                        switch badge {
                        case .running:
                            Circle().fill(.blue).frame(
                                width: scale == .toolbar ? 7 : 5.5,
                                height: scale == .toolbar ? 7 : 5.5
                            )
                        case .paused:
                            Symbols.pauseCircleFill.image.foregroundStyle(.orange)
                        case .attention:
                            Symbols.exclamationmarkCircleFill.image.foregroundStyle(.orange)
                        case .completed:
                            Symbols.checkmarkCircleFill.image.foregroundStyle(.green)
                        case .ended:
                            Symbols.stopCircleFill.image.foregroundStyle(.secondary)
                        }
                    }
                    .font(.system(size: scale == .toolbar ? 10 : 8))
                    .padding(scale == .toolbar ? 1 : 0.5)
                    .background(.background, in: .circle)
                    .accessibilityHidden(true)
                }
            }
    }
}

public struct WorkflowPaneStatusLabel: View {
    public let status: AgentWorkflowPaneStatus
    public let roomName: String?

    public init(status: AgentWorkflowPaneStatus, roomName: String? = nil) {
        self.status = status
        self.roomName = roomName
    }

    nonisolated static func attentionLabel(for status: AgentWorkflowPaneStatus) -> String? {
        guard !status.status.isTerminal else { return nil }
        if status.awaitingStepCompletion == true {
            return "Waiting for reply"
        }
        if status.stalled == true {
            return "May be stuck"
        }
        if status.needsAttention {
            return "Needs attention"
        }
        return nil
    }

    nonisolated static func badge(for status: AgentWorkflowPaneStatus) -> WorkflowStatusIconBadge {
        switch status.status {
        case .completed:
            .completed
        case .ended:
            .ended
        case .paused:
            if status.isRestartRecovering == true {
                .running
            } else {
                attentionLabel(for: status) != nil ? .attention : .paused
            }
        case .running,
             .finishing:
            attentionLabel(for: status) != nil ? .attention : .running
        }
    }

    nonisolated static func formattedAgentName(_ raw: String, inRoom roomName: String?) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let roomName, !roomName.isEmpty else { return trimmed }
        let prefix = "\(roomName) · "
        if trimmed.hasPrefix(prefix) {
            let stripped = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                return stripped
            }
        }
        return trimmed
    }

    nonisolated static func subjectLabel(for status: AgentWorkflowPaneStatus, roomName: String? = nil) -> String? {
        if let activeAgents = status.activeAgentNames {
            var seen: Set<String> = []
            var formatted: [String] = []
            for name in activeAgents {
                let display = formattedAgentName(name, inRoom: roomName)
                guard !display.isEmpty, seen.insert(display).inserted else { continue }
                formatted.append(display)
            }
            return formatted.isEmpty ? nil : formatted.joined(separator: ", ")
        }
        return status.name.isEmpty ? nil : status.name
    }

    nonisolated static func displayText(for status: AgentWorkflowPaneStatus, roomName: String? = nil) -> String {
        var parts: [String] = []
        if let attention = attentionLabel(for: status) {
            parts.append(attention)
        } else if status.status == .paused, status.isRestartRecovering == true {
            parts.append("Recovering")
        } else if [.running, .finishing].contains(status.status), status.waitingForBackgroundWork == true {
            parts.append("Waiting on background")
        }
        if let subject = subjectLabel(for: status, roomName: roomName) {
            parts.append(subject)
        }
        parts.append("R\(status.round)")
        if let nodeName = status.nodeName, !nodeName.isEmpty {
            parts.append(nodeName)
        }
        return parts.joined(separator: " · ")
    }

    nonisolated static func accessibilityText(for status: AgentWorkflowPaneStatus, roomName: String? = nil) -> String {
        let statusTitle = attentionLabel(for: status) ?? status.title
        var parts = ["Workflow", statusTitle]
        if let subject = subjectLabel(for: status, roomName: roomName) {
            parts.append(subject)
        }
        parts.append("Round \(status.round)")
        if let nodeName = status.nodeName, !nodeName.isEmpty {
            parts.append(nodeName)
        }
        return parts.joined(separator: " · ")
    }

    nonisolated static func foregroundColor(for status: AgentWorkflowPaneStatus) -> Color {
        switch badge(for: status) {
        case .completed:
            .green
        case .attention:
            .orange
        case .running,
             .paused,
             .ended:
            .secondary
        }
    }

    public var body: some View {
        Label {
            Text(Self.displayText(for: status, roomName: roomName))
        } icon: {
            WorkflowStatusBadgeIcon(badge: Self.badge(for: status), scale: .compact)
                .accessibilityHidden(true)
        }
        .font(.caption)
        .foregroundStyle(Self.foregroundColor(for: status))
        .lineLimit(2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityText(for: status, roomName: roomName))
        .accessibilityIdentifier("workflow-pane-status")
    }
}

/// One stable entry point for this Agent's workflows on both platforms.
@MainActor
public struct AgentWorkflowControlButton: View {
    let endpoint: AgentWorkflowEndpoint
    let pane: WorkspacePaneIdentity
    private let openWorkflows: (() -> Void)?
    @Environment(\.agentWorkflowNavigation) private var navigation
    @Environment(\.scenePhase) private var scenePhase
    @State private var run: AgentWorkflowRunState?
    @State private var hostID: UUID?
    @State private var loadedKey: String?
    @State private var error: String?
    @Dependency(\.continuousClock) private var clock

    public init(endpoint: AgentWorkflowEndpoint, pane: WorkspacePaneIdentity, openWorkflows: (() -> Void)? = nil) {
        self.endpoint = endpoint
        self.pane = pane
        self.openWorkflows = openWorkflows
    }

    public var body: some View {
        Button {
            if let openWorkflows {
                openWorkflows()
            } else {
                navigation?.open(for: pane, route: endpoint.id, autoOpenActiveRun: true)
            }
        } label: {
            if let run, let hostID, endpoint.isConnected, error == nil {
                WorkflowToolbarIcon(run: run, hostID: hostID)
            } else {
                Symbols.flowchart.image
            }
        }
        .disabled(!endpoint.isConnected || !endpoint.isSupported || (navigation == nil && openWorkflows == nil))
        .help(error ?? run.map { "\($0.summary.name) · \($0.progressDetail)" } ?? "This Agent's workflows")
        .accessibilityLabel("View Workflows")
        .accessibilityValue(!endpoint.isConnected ? "Offline" : error ?? run?.progressTitle ?? "No active workflow")
        .accessibilityIdentifier("workflow-terminal-list")
        .task(id: "\(endpoint.id):\(pane.serverID):\(pane.paneID):\(scenePhase):\(endpoint.isConnected)") {
            let key = "\(endpoint.id):\(pane.serverID):\(pane.paneID)"
            if loadedKey != key {
                run = nil
                hostID = nil
                error = nil
                loadedKey = key
            }
            guard scenePhase == .active, endpoint.isSupported, endpoint.isConnected else { return }
            while !Task.isCancelled {
                do {
                    let response = try await endpoint.request(.terminal(pane), hostID: hostID)
                    try Task.checkCancellation()
                    hostID = response.hostID
                    run = response.run
                    error = nil
                } catch {
                    if Task.isCancelled {
                        return
                    }
                    self.error = error.localizedDescription
                }
                do { try await clock.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }
}

@MainActor
private struct WorkflowToolbarIcon: View {
    let run: AgentWorkflowRunState
    @AppStorage private var viewedCompletion: Bool

    init(run: AgentWorkflowRunState, hostID: UUID) {
        self.run = run
        self._viewedCompletion = AppStorage(wrappedValue: false, "workflow-viewed-\(hostID)-\(run.summary.id)")
    }

    var body: some View {
        WorkflowStatusBadgeIcon(
            badge: WorkflowToolbarBadge(run: run, viewedCompletion: viewedCompletion)?.iconBadge,
            scale: .toolbar
        )
    }
}

enum WorkflowToolbarBadge: Equatable {
    case running
    case paused
    case attention
    case completed

    var iconBadge: WorkflowStatusIconBadge {
        switch self {
        case .running: .running
        case .paused: .paused
        case .attention: .attention
        case .completed: .completed
        }
    }

    init?(run: AgentWorkflowRunState, viewedCompletion: Bool) {
        switch run.summary.status {
        case .running,
             .finishing:
            self = (run.summary.awaitingStepCompletion == true || run.notification?.needsAttention == true) ? .attention : .running
        case .paused:
            if run.summary.isRestartRecovering == true {
                self = .running
            } else {
                self = run.notification?.needsAttention == true ? .attention : .paused
            }
        case .completed:
            guard !viewedCompletion, run.notification?.viewedAt == nil else { return nil }
            self = .completed
        case .ended: return nil
        }
    }
}

public extension AgentWorkflowRunState {
    var hasPendingApprovalNotification: Bool {
        !summary.status.isTerminal && notification?.approvalRequestID != nil && notification?.needsAttention == true
    }

    var pendingApprovalSummary: String? {
        guard hasPendingApprovalNotification, let notification else { return nil }
        if let nodeName = notification.nodeName, !nodeName.isEmpty {
            return "\(nodeName): approval required. \(notification.body)"
        }
        return "Approval required. \(notification.body)"
    }

    var progressTitle: String {
        if summary.isRestartRecovering == true {
            return "Recovering"
        }
        if hasPendingApprovalNotification {
            return "Needs approval"
        }
        if summary.status == .paused, let notification, notification.needsAttention {
            return "Needs attention"
        }
        if summary.status == .running, summary.awaitingStepCompletion == true {
            return "Waiting for reply"
        }
        if [.running, .finishing].contains(summary.status), summary.stalledStep == true {
            return "May be stuck"
        }
        if [.running, .finishing].contains(summary.status), summary.waitingForBackgroundWork == true {
            return "Waiting on background"
        }
        if
            !summary.status.isTerminal, summary.status != .paused,
            nodes.contains(where: { [.uncertain, .awaitingAcceptance].contains($0.invocation?.status) }) {
            return "Verifying"
        }
        return summary.status.title
    }

    var progressDetail: String {
        let steps = nodes.filter { $0.invocation?.status == .running || $0.invocation?.status == .uncertain || $0.invocation?.status == .awaitingAcceptance }.map(\.name)
        return ([progressTitle, "Round \(summary.round)/\(summary.roundLimit)"] + steps).joined(separator: " · ")
    }
}
