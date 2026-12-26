import CtrlxCommon
import CtrlxNetworking
import SwiftUI

@MainActor
struct MacPendingAttentionButton: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(MirrorWindowManager.self) private var windowManager
    @Environment(\.openWindow) private var openWindow
    @State private var showingList = false

    private var summary: PendingAttentionSummary {
        let local = windowManager.pendingAttentionSummary
        let remote = coordinator.remoteRoomStore?.pendingAttentionSummary(for: settings.pairedHosts.map(\.id)) ?? PendingAttentionSummary()
        return local + remote
    }

    private func currentItems() -> [PendingAttentionItem] {
        let local = PendingAttentionItem.items(
            pairID: "local",
            hostName: "This Mac",
            panes: Array(windowManager.presentedPaneStates.values),
            completedWorkflows: windowManager.unreadCompletedWorkflows
        ) {
            coordinator.agentID(forPane: $0.paneId)
        }
        let remote = coordinator.remoteRoomStore.map {
            PendingAttentionItem.items(
                hosts: settings.pairedHosts,
                paneStates: $0.paneStates,
                catalogs: $0.workspaceCatalogsByHost,
                completedWorkflows: $0.unreadCompletedWorkflowsByHost,
                completedWorkflowCounts: $0.unreadCompletedWorkflowCountByHost
            )
        } ?? []
        return local + remote
    }

    private var connectedHosts: Set<String> {
        Set(["local"] + (coordinator.viewerConnectionManager?.activeConnections.filter(\.isHostConnected).map(\.id) ?? []))
    }

    var body: some View {
        let summary = summary
        PendingAttentionButton(count: summary.count, hasQuestions: summary.hasQuestions) {
            let items = currentItems()
            if let item = PendingAttentionItem.directTarget(in: items, connectedHostIDs: connectedHosts) {
                open(item)
            } else {
                showingList = true
            }
        }
        .help("Needs Attention")
        .popover(isPresented: $showingList) {
            let items = currentItems()
            VStack(alignment: .leading, spacing: 0) {
                Text("Needs Attention").font(.headline).padding()
                Divider()
                if items.isEmpty {
                    ContentUnavailableView { Label("Nothing needs attention", symbol: .bellFill) }
                } else {
                    List {
                        section("Waiting for You", items: items.filter { $0.status != .completed })
                        section("Completed", items: items.filter { $0.status == .completed })
                    }
                    .listStyle(.inset)
                }
            }
            .frame(width: 380, height: 400)
        }
    }

    @ViewBuilder
    private func section(_ title: String, items: [PendingAttentionItem]) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { item in
                    Button { open(item) } label: {
                        HStack {
                            if item.status == .reply {
                                Symbols.questionmarkCircle.image.foregroundStyle(.orange)
                            } else if item.status == .stalled {
                                Symbols.exclamationmarkTriangle.image.foregroundStyle(.orange)
                            } else if item.workflow != nil || item.opensWorkflowHost, item.status == .completed {
                                Symbols.flowchart.image.foregroundStyle(.green)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.tabName).font(.headline).lineLimit(2)
                                Text(item.sessionName.isEmpty ? item.hostName : "\(item.hostName) · \(item.sessionName)")
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Text(item.canOpen ? item.status.rawValue : "Tab location unavailable")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Symbols.chevronRight.image.foregroundStyle(.tertiary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(!item.canOpen || !connectedHosts.contains(item.id.pairId))
                }
            }
        }
    }

    private func open(_ item: PendingAttentionItem) {
        showingList = false
        if let workflow = item.workflow {
            coordinator.openMainWorkflows(
                path: [.host(item.id.pairId), .run(route: item.id.pairId, hostID: workflow.hostID, id: workflow.runID)],
                source: .externalNotification,
                openWindow: openWindow
            )
        } else if item.opensWorkflowHost {
            coordinator.openMainWorkflows(route: item.id.pairId, source: .userSelection, openWindow: openWindow)
        } else {
            coordinator.openAgentNotification(item.agentID, pairID: item.id.pairId == "local" ? nil : item.id.pairId)
        }
    }
}
