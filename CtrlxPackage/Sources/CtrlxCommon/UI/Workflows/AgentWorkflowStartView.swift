import CtrlxNetworking
import os
import SwiftUI

@MainActor
struct AgentWorkflowStartView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let definitionID: UUID
    var expectedRevision: Int?
    let navigation: AgentWorkflowNavigation
    let openAgent: (AgentWorkflowInstance) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var definition: AgentWorkflowDefinition?
    @State private var instances: [AgentWorkflowInstance] = []
    @State private var refreshingAgents = false
    @State private var agentError: String?
    @State private var choosingRoleAgent: AgentWorkflowParticipant?
    @State private var input = AgentWorkflowInput()
    @State private var attachments: [UUID: AgentWorkflowAttachment] = [:]
    @State private var importedIDs: Set<UUID> = []
    @State private var importing = false
    @State private var activeImport: AgentWorkflowImageImport?
    @State private var busy = false
    @State private var expiresAt = Date().addingTimeInterval(86_400)
    @State private var pendingStart: ManageAgentWorkflows.Operation?
    @State private var startRejection: AgentWorkflowStartRejection?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if let definition {
                    if !definition.agents.isEmpty {
                        Section("Roles for this run") {
                            AgentWorkflowRoles(definition: Binding(get: { self.definition ?? definition }, set: { self.definition = $0 }), instances: instances, chooseAgent: { choosingRoleAgent = $0 })
                                .disabled(busy || pendingStart != nil)
                            Text("Changes apply only to this run. The saved role assignments stay unchanged.")
                                .font(.caption).foregroundStyle(.secondary)
                            if let agentError {
                                Text(agentError).foregroundStyle(.red)
                            }
                        }
                    }
                    Section {
                        if let hint = definition.template?.taskHint, !hint.isEmpty {
                            Text(hint).font(.callout).foregroundStyle(.secondary)
                        }
                        AgentWorkflowImageInput(
                            endpoint: endpoint,
                            hostID: hostID,
                            title: "Task for this run",
                            text: $input.text,
                            ids: $input.attachmentIDs,
                            attachments: $attachments,
                            importedIDs: $importedIDs,
                            importing: $importing, activeImport: $activeImport,
                            totalImageCount: Set(definition.nodes.flatMap { $0.input.attachmentIDs }).union(input.attachmentIDs).count
                        )
                        .disabled(busy || pendingStart != nil)
                        if !input.text.isEmpty || !input.attachmentIDs.isEmpty {
                            Button("Clear task") {
                                input = .init()
                            }
                            .buttonStyle(.borderless)
                            .disabled(busy || importing || pendingStart != nil)
                            .accessibilityIdentifier("workflow-start-clear-task")
                        }
                    } header: { Text("Initial task") } footer: { Text("Used for this run. The saved configuration stays available for the next task.") }
                    Section {
                        Text("\(definition.name) · \(definition.nodes.count) steps")
                        LabeledContent("Host", value: endpoint.name)
                        DisclosureGroup("Workflow map and actions") {
                            AgentWorkflowDiagram(definition: definition)
                            ForEach(Array(definition.nodes.enumerated()), id: \.element.id) { index, node in
                                DisclosureGroup {
                                    Text(verbatim: node.input.text).textSelection(.enabled)
                                } label: {
                                    AgentWorkflowStepPreviewHeader(index: index, node: node, definition: definition)
                                }
                            }
                        }
                        ForEach(definition.agents) { role in
                            if let agent = definition.instance(for: role.id, in: instances) {
                                LabeledContent(role.name, value: agent.workingDirectory).textSelection(.enabled)
                            }
                        }
                        DisclosureGroup("Run options") {
                            DatePicker("Authorization expires", selection: $expiresAt, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                                .disabled(busy || pendingStart != nil)
                        }
                        if pendingStart != nil {
                            Text("The start has not been confirmed. Retry checks the same task and request; you can also check Runs.")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("workflow-start-unconfirmed")
                        }
                    }
                } else if error == nil {
                    ProgressView("Loading task…")
                }
                if let startRejection {
                    Section {
                        Text(startRejection.message).foregroundStyle(.red).textSelection(.enabled)
                            .accessibilityIdentifier("workflow-start-rejection")
                        ForEach(startRejection.conflicts) { conflict in
                            NavigationLink {
                                AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: conflict.id, openAgent: openAgent)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(conflict.run.name)
                                    Text(conflict.agentNames.joined(separator: ", "))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text("\(conflict.run.status.title) · View workflow")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("workflow-start-conflict-\(conflict.id)")
                        }
                    } header: { Text("Workflow not started") } footer: {
                        if !startRejection.conflicts.isEmpty {
                            Text("Paused workflows still reserve their Agents. Open the workflow to continue or end it, or choose other Agents in your configuration.")
                        }
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Start workflow")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(pendingStart == nil ? "Start" : "Retry") {
                        if let definition {
                            start(definition)
                        }
                    }
                    .disabled(definition == nil || busy || importing || !endpoint.isConnected)
                    .accessibilityIdentifier("workflow-start-confirm")
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(importing ? "Stop upload" : "Close") {
                        if importing {
                            if activeImport == nil {
                                importing = false
                            }
                            activeImport = nil
                        } else {
                            close()
                        }
                    }.disabled(busy)
                        .accessibilityIdentifier("workflow-start-close")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 600, minHeight: 400, idealHeight: 560)
        #endif
        .interactiveDismissDisabled(busy || importing || !importedIDs.isEmpty || pendingStart != nil)
        .sheet(item: $choosingRoleAgent) { role in
            if let definition {
                AgentWorkflowAgentPicker(instances: instances, definition: definition, purpose: .role(role.id), refreshing: refreshingAgents, error: agentError, refresh: refreshInstances) { instance in
                    self.definition?.bind(instance.target, to: role.id)
                }
            }
        }
        .task(id: activeImport?.id) {
            guard let activeImport else { return }
            await activeImport.perform()
        }
        .task {
            do {
                let response = try await endpoint.request(.definition(definitionID), hostID: hostID)
                guard let value = response.definition else { throw AgentWorkflowError("The configuration is unavailable.") }
                guard expectedRevision == nil || expectedRevision == value.revision else {
                    throw AgentWorkflowError("The configuration changed. Reopen it to review the latest revision before starting.")
                }
                let metadata = try await endpoint.attachments(Array(value.attachmentIDs), hostID: hostID)
                try Task.checkCancellation()
                definition = value
                input = value.initialInput
                attachments = Dictionary(uniqueKeysWithValues: metadata.map { ($0.id, $0) })
                if !value.agents.isEmpty {
                    await refreshInstances()
                }
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func refreshInstances() async {
        guard !refreshingAgents else { return }
        refreshingAgents = true
        defer { refreshingAgents = false }
        do {
            let values = try await endpoint.instances(hostID: hostID)
            try Task.checkCancellation()
            instances = values
            agentError = nil
        } catch {
            if !Task.isCancelled {
                agentError = error.localizedDescription
            }
        }
    }

    private func start(_ definition: AgentWorkflowDefinition) {
        guard !busy, !importing else { return }
        let attempt = pendingStart ?? .start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            authorizationExpiresAt: expiresAt,
            initialInput: input,
            roleBindings: definition.agentTargets
        )
        pendingStart = attempt
        startRejection = nil
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await navigation.startRun(attempt, endpoint: endpoint, hostID: hostID, configurationID: definition.id)
                pendingStart = nil
                // Run-owned images are retained; remove only discarded draft images.
                await discard(importedIDs.subtracting(Set(input.attachmentIDs)))
                importedIDs.removeAll()
                dismiss()
            } catch let rejection as AgentWorkflowStartRejection {
                pendingStart = nil
                startRejection = rejection
            } catch { self.error = error.localizedDescription }
        }
    }

    private func close() {
        busy = true
        Task {
            // An unconfirmed start may already own the images on the Host.
            if pendingStart == nil {
                await discard(importedIDs)
            }
            importedIDs.removeAll()
            busy = false
            dismiss()
        }
    }

    private func discard(_ ids: Set<UUID>) async {
        let values = Array(ids)
        for offset in stride(from: 0, to: values.count, by: AgentWorkflowWire.maximumAttachments) {
            let end = min(values.count, offset + AgentWorkflowWire.maximumAttachments)
            do { _ = try await endpoint.request(.discardAttachments(Array(values[offset..<end])), hostID: hostID) }
            catch { Logger(subsystem: "com.jicezeng.ctrlx", category: "WorkflowUploads").debug("Could not discard draft images: \(error.localizedDescription)") }
        }
    }
}
