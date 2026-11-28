#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    @MainActor
    struct IOSOrbieOrbitersView: View {
        let host: PairedHost
        let endpoint: OrbieChatEndpoint
        let workflowEndpoint: AgentWorkflowEndpoint
        let snapshot: OrbieChatSnapshot
        let options: AgentWorkflowAgentCreation
        let created: (OrbieChatResponse, String?) -> Void
        @Environment(\.dismiss) private var dismiss
        @State private var draft = OrbieChatOrbiterDraft()
        @State private var forksConversation = false
        @State private var choosesExisting = false
        @State private var instances: [AgentWorkflowInstance] = []
        @State private var loading = false
        @State private var associating = false
        @State private var error: String?

        var body: some View {
            NavigationStack {
                VStack(spacing: 0) {
                    if choosesExisting {
                        List {
                            ForEach(instances.filter { !isAssociated($0) }) { instance in
                                Button {
                                    associate(instance)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(instance.displayName)
                                        Text(instance.workingDirectory).font(.caption).foregroundStyle(.secondary)
                                    }
                                }.disabled(associating)
                            }
                            if loading {
                                ProgressView("Loading Agents…")
                            }
                            if let error {
                                Text(error).foregroundStyle(.red)
                            }
                        }
                        .task { await refreshInstances() }
                        .refreshable { await refreshInstances() }
                    } else {
                        Form {
                            TextField("Orbiter name", text: $draft.title)
                            TextField("Initial message", text: $draft.goal, axis: .vertical).lineLimit(2...4)
                            TextField("Source context (optional)", text: $draft.source, axis: .vertical).lineLimit(1...3)
                            TextField("Materials (optional)", text: $draft.materials, axis: .vertical).lineLimit(1...3)
                            if snapshot.conversationID != OrbieChatWire.mainConversation, snapshot.instance != nil {
                                Toggle("Fork \(snapshot.title)’s conversation", isOn: $forksConversation)
                            }
                            Text("Creates an Agent with this message kept as a draft. Send it when ready.").font(.caption).foregroundStyle(.secondary)
                        }.frame(maxHeight: 300)
                        NewAgentTabPanel(configuration: configuration, destinationDescription: "Create an Orbiter on \(host.displayName).", showsHeader: false, title: "New Orbiter")
                    }
                }
                .navigationTitle(choosesExisting ? "Add Existing Agent" : "New Orbiter")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Close") { dismiss() } }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(choosesExisting ? "Create New" : "Add Existing") { choosesExisting.toggle() }.disabled(associating)
                    }
                }
            }
            .interactiveDismissDisabled(associating)
        }

        private var configuration: NewAgentTabConfiguration {
            .init(
                id: .init(hostID: host.id, sessionName: "Orbiters"),
                initialDirectory: snapshot.conversationID == OrbieChatWire.mainConversation ? "~/" : snapshot.directory,
                agents: forksConversation ? options.agents.filter { $0.id == snapshot.instance?.pluginID } : options.agents,
                directorySource: options.directorySource,
                unavailableReason: nil
            ) { request in
                guard let plugin = request.pluginID else { throw AgentWorkflowError("Choose an engine for this Orbiter.") }
                var submitted = draft
                submitted.directory = request.workingDirectory ?? "~/"
                let response = try await endpoint.request(.createOrbiter(submitted, pluginID: plugin, providerID: request.providerID, forkSource: forksConversation ? snapshot.instance : nil), hostID: snapshot.hostID)
                created(response, submitted.text)
            }
        }

        private func isAssociated(_ instance: AgentWorkflowInstance) -> Bool {
            snapshot.conversations.contains { $0.id == "\(instance.agentID.hostID.uuidString)/\(instance.agentID.paneID.uuidString)" }
        }

        private func refreshInstances() async {
            guard !loading else { return }
            loading = true
            defer { loading = false }
            do {
                instances = try await workflowEndpoint.instances(hostID: snapshot.hostID)
                error = nil
            } catch { self.error = error.localizedDescription }
        }

        private func associate(_ instance: AgentWorkflowInstance) {
            guard !associating else { return }
            associating = true
            Task {
                defer { associating = false }
                do {
                    let response = try await endpoint.request(.associate(instance), hostID: snapshot.hostID)
                    created(response, nil)
                    dismiss()
                } catch { self.error = error.localizedDescription }
            }
        }
    }
#endif
