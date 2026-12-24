import CtrlxNetworking
import Dependencies
import SwiftUI

public struct WorkflowPaneStatusLabel: View {
    public let status: AgentWorkflowPaneStatus

    public init(status: AgentWorkflowPaneStatus) {
        self.status = status
    }

    private var symbol: Symbols {
        switch status.status {
        case .completed: .checkmarkCircleFill
        case .ended: .stopCircleFill
        case .paused: status.needsAttention ? .exclamationmarkTriangle : .pause
        case .running where status.awaitingStepCompletion == true: .bubbleLeftAndExclamationmarkBubbleRight
        case .running,
             .finishing: status.needsAttention ? .exclamationmarkTriangle : .flowchart
        }
    }

    public var body: some View {
        Label("Workflow · \(status.title) · \(status.detail)", symbol: symbol)
            .font(.caption)
            .foregroundStyle(status.status == .completed ? Color.green : (status.needsAttention ? Color.orange : .secondary))
            .lineLimit(2)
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
                navigation?.open(for: pane, route: endpoint.id)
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
        Symbols.flowchart.image
            .padding([.trailing, .bottom], 3)
            .overlay(alignment: .bottomTrailing) {
                if let badge = WorkflowToolbarBadge(run: run, viewedCompletion: viewedCompletion) {
                    Group {
                        switch badge {
                        case .running: Circle().fill(.blue).frame(width: 7, height: 7)
                        case .paused: Symbols.pauseCircleFill.image.foregroundStyle(.orange)
                        case .attention: Symbols.exclamationmarkCircleFill.image.foregroundStyle(.orange)
                        case .completed: Symbols.checkmarkCircleFill.image.foregroundStyle(.green)
                        }
                    }
                    .font(.system(size: 10))
                    .padding(1)
                    .background(.background, in: .circle)
                    .accessibilityHidden(true)
                }
            }
    }
}

enum WorkflowToolbarBadge: Equatable {
    case running
    case paused
    case attention
    case completed

    init?(run: AgentWorkflowRunState, viewedCompletion: Bool) {
        switch run.summary.status {
        case .running,
             .finishing:
            self = (run.summary.awaitingStepCompletion == true || run.notification?.needsAttention == true) ? .attention : .running
        case .paused: self = run.notification?.needsAttention == true ? .attention : .paused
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
        if hasPendingApprovalNotification {
            return "Needs approval"
        }
        if summary.status == .paused, let notification, notification.needsAttention {
            return "Needs attention"
        }
        if summary.status == .running, summary.awaitingStepCompletion == true {
            return "Waiting for reply"
        }
        if summary.status == .running, summary.stalledStep == true {
            return "May be stuck"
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
