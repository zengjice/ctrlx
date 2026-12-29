#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    @MainActor
    struct IOSWorkflowsView: View {
        let openSession: (RoomNavigation) -> Void
        let navigation: AgentWorkflowNavigation
        var isEmbeddedTab = false
        var openAllWorkflows: ((String) -> Void)?
        @Environment(RoomStore.self) private var roomStore
        @Environment(ViewerConnectionManager.self) private var connections
        @Environment(IOSFileBrowserWorkspaceStore.self) private var workspaces
        @Environment(IOSSettings.self) private var settings
        @Environment(\.dismiss) private var dismiss
        @State private var error: String?
        @State private var opening = false

        var body: some View {
            AgentWorkflowsView(
                endpoints: endpoints,
                openAgent: openAgent,
                createAgent: createAgent,
                close: isEmbeddedTab ? nil : { dismiss() },
                navigation: navigation,
                isEmbeddedTab: isEmbeddedTab,
                openAllWorkflows: openAllWorkflows
            )
            .environment(\.agentChatVoiceCorrection, settings.voiceCorrection)
            .preferredColorScheme(settings.appearanceMode.colorScheme)
            .alert("Could not open Agent", isPresented: Binding(get: { error != nil }, set: {
                if !$0 {
                    error = nil
                }
            })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }

        private func endpoints() -> [AgentWorkflowEndpoint] {
            settings.pairedHosts.map { .remote($0, manager: connections) }
        }

        private func createAgent(route: String, hostID: UUID) async throws -> AgentWorkflowAgentCreation {
            try .remote(hostID: hostID, pairID: route, connection: connections.connection(for: route), store: roomStore)
        }

        private func openAgent(host: String, instance: AgentWorkflowInstance) {
            guard !opening, let endpoint = endpoints().first(where: { $0.id == host }) else { return }
            opening = true
            Task {
                defer { opening = false }
                do {
                    let targetHostRoute: String
                    if let matched = settings.pairedHosts.first(where: { workspaces.catalogs[$0.id]?.scope.hostID == instance.hostID }) {
                        targetHostRoute = matched.id
                    } else if workspaces.catalogs[host]?.scope.hostID == instance.hostID {
                        targetHostRoute = host
                    } else {
                        throw AgentWorkflowError("This Agent runs on another Host that is not paired with this device. Pair directly with that Host to open its terminal, or view its outputs in this workflow run.")
                    }

                    let current: AgentWorkflowInstance = if targetHostRoute == host {
                        try await endpoint.currentInstance(instance)
                    } else if let targetEndpoint = endpoints().first(where: { $0.id == targetHostRoute }), targetEndpoint.isReady {
                        (try? await targetEndpoint.currentInstance(instance)) ?? instance
                    } else {
                        instance
                    }

                    guard
                        let destination = RoomNavigation.workflow(instance: current, hostID: targetHostRoute, catalog: workspaces.catalogs[targetHostRoute]),
                        roomStore.windows(for: targetHostRoute).contains(where: { $0.panes.contains(where: { $0.paneId == current.paneID }) }),
                        workspaces.workspace(hostID: targetHostRoute, sessionName: destination.sessionName) != nil else {
                        throw AgentWorkflowError("Waiting for the Host’s current terminal layout. Try again.")
                    }
                    openSession(destination)
                    if !isEmbeddedTab {
                        dismiss()
                    }
                } catch { self.error = error.localizedDescription }
            }
        }
    }
#endif
