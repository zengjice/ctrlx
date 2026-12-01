import CtrlxNetworking
import os
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
    import PhotosUI
#endif

@MainActor
struct AgentWorkflowEditor: View {
    let endpoint: AgentWorkflowEndpoint
    let isNew: Bool
    let createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?
    private let expectedRevision: Int?
    private let readInstances: ((Bool) async throws -> [AgentWorkflowInstance])?
    private let readAttachments: (() async throws -> [UUID: AgentWorkflowAttachment])?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft: AgentWorkflowDefinition
    @State private var instances: [AgentWorkflowInstance] = []
    @State private var loadedInstances: Bool
    @State private var agentError: String?
    @State private var error: String?
    @State private var saving = false
    @State private var refreshing = false
    @State private var creation: AgentWorkflowAgentCreation?
    @State private var showingCreation = false
    @State private var loadingCreation = false
    @State private var createdAgent: AgentWorkflowCreatedAgent?
    @State private var attachments: [UUID: AgentWorkflowAttachment] = [:]
    @State private var importedIDs: Set<UUID> = []
    @State private var importing = false
    @State private var activeImport: AgentWorkflowImageImport?
    @State private var showingReviewTemplate = false
    @State private var showingAgentPicker = false
    @State private var showingParticipantPicker = false
    @State private var choosingAgentFor: UUID?
    @State private var addingAfterLoopFrom: UUID?
    @State private var showingInitialTask = false
    @State private var showingAgents = false
    @State private var showingExecution = false
    @State private var expandedStepID: UUID?
    @State private var moveIssue: String?

    init(
        endpoint: AgentWorkflowEndpoint, definition: AgentWorkflowDefinition, isNew: Bool,
        createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?,
        initialInstances: [AgentWorkflowInstance]? = nil,
        readInstances: ((Bool) async throws -> [AgentWorkflowInstance])? = nil,
        readAttachments: (() async throws -> [UUID: AgentWorkflowAttachment])? = nil
    ) {
        self.endpoint = endpoint
        self.isNew = isNew
        self.createAgent = createAgent
        self.expectedRevision = isNew ? nil : definition.revision
        self.readInstances = readInstances
        self.readAttachments = readAttachments
        self._instances = State(initialValue: initialInstances ?? [])
        self._loadedInstances = State(initialValue: initialInstances != nil)
        var editable = definition.resolvingAgents(in: initialInstances ?? [])
        editable.participants = definition.agents
        if let initialInstances {
            editable.updateAgentNames(from: initialInstances)
        }
        for index in editable.nodes.indices {
            editable.nodes[index].initialTask = definition.initialTask(for: definition.nodes[index])
        }
        self._draft = State(initialValue: editable)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Workflow") {
                    TextField("Workflow name", text: $draft.name)
                    TextField("Tags (comma separated)", text: Binding(get: { (draft.tags ?? []).joined(separator: ", ") }, set: { text in
                        let tags = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                        draft.tags = tags.isEmpty ? nil : tags
                    }))
                    Toggle("Notify when individual Agents finish", isOn: Binding(
                        get: { draft.notifyOnAgentCompletion == true },
                        set: { draft.notifyOnAgentCompletion = $0 ? true : nil }
                    ))
                    DisclosureGroup(isExpanded: expansion($showingInitialTask)) {
                        taskInput("Initial task", input: $draft.initialInput)
                        Text("Optional default task and attachments. You can also set the task when starting a run.")
                            .font(.caption).foregroundStyle(.secondary)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Saved initial task")
                                Spacer()
                                if !draft.initialInput.attachmentIDs.isEmpty {
                                    Text(draft.initialInput.attachmentIDs.count == 1 ? "1 image" : "\(draft.initialInput.attachmentIDs.count) images")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Text(inputSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.disclosureGroupStyle(AgentWorkflowEditorDisclosureStyle(id: "workflow-initial-task-toggle", disabled: importing))
                }
                if draft.nodes.isEmpty {
                    Section("Quick start") {
                        Button("Develop, review and repair…") { showingReviewTemplate = true }
                            .disabled(instances.count < 2)
                            .accessibilityIdentifier("workflow-review-template")
                        Text("Choose a Developer and a Reviewer. Repeat review, judgment and repair, then commit and merge after approval.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    DisclosureGroup(isExpanded: expansion($showingAgents)) {
                        ForEach(draft.agents) { participant in
                            VStack(alignment: .leading, spacing: 8) {
                                Picker("Agent", selection: participantBinding(participant.id)) {
                                    ForEach(instances.filter { draft.participantID(for: $0, in: instances) == participant.id || draft.participantID(for: $0, in: instances) == nil }) { instance in
                                        Text(instance.displayName).tag(instance.id)
                                    }
                                    if draft.instance(for: participant.id, in: instances) == nil {
                                        Text(loadedInstances || agentError != nil ? "Agent unavailable · choose a replacement" : "Checking Agent…").tag(participant.id)
                                    }
                                }
                                .pickerStyle(.menu)
                                .accessibilityIdentifier("workflow-participant-agent-\(participant.id)")
                                Button("Remove Agent", role: .destructive) {
                                    draft.participants?.removeAll { $0.id == participant.id }
                                }.disabled(draft.nodes.contains { $0.agentInstanceID == participant.id })
                            }
                        }
                        Button { showingParticipantPicker = true } label: { Label("Add existing Agent", symbol: .plus) }
                            .accessibilityIdentifier("workflow-add-existing-agent")
                        if createAgent != nil {
                            Button("New Agent tab") { showingCreation = true }.disabled(createdAgent != nil || importing)
                                .accessibilityIdentifier("workflow-new-agent-tab")
                        }
                        if createdAgent != nil {
                            Text("Agent created. Complete any setup in its terminal, then refresh Agents.")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Choose another Agent") { createdAgent = nil }.disabled(importing)
                        }
                        Text("Each selection binds a specific Agent and conversation. Multiple steps can use the same Agent.")
                            .font(.caption).foregroundStyle(.secondary)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Participating Agents")
                            Text(draft.agents.isEmpty ? "Add Agents here, then choose them in your steps." : draft.agents.map { agentName($0.id) }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            if loadedInstances, !refreshing, draft.agents.contains(where: { draft.instance(for: $0.id, in: instances) == nil }) {
                                Text("Some Agents are unavailable. Choose a replacement.").font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }.disclosureGroupStyle(AgentWorkflowEditorDisclosureStyle(id: "workflow-agents-toggle", disabled: importing))
                }
                if !draft.nodes.isEmpty {
                    Section("Workflow map") { AgentWorkflowDiagram(definition: draft) }
                }
                Section("Steps") {
                    if draft.nodes.isEmpty {
                        Text("Add a step below, or use the review template.").foregroundStyle(.secondary)
                    }
                    ForEach($draft.nodes) { $node in
                        DisclosureGroup(isExpanded: stepExpansion(node.id)) {
                            TextField("Step name", text: $node.name)
                                .accessibilityIdentifier("workflow-step-name-\(node.id)")
                            if node.kind == .agent {
                                if node.agentInstanceID == nil {
                                    Button("Choose Agent…") {
                                        choosingAgentFor = node.id
                                        showingAgentPicker = true
                                    }
                                    .accessibilityIdentifier("workflow-step-agent-\(node.id)")
                                } else {
                                    Picker("Agent", selection: Binding(get: { node.agentInstanceID }, set: { replacement in
                                        guard node.agentInstanceID != replacement else { return }
                                        node.agentInstanceID = replacement
                                        node.modelSelection = nil
                                    })) {
                                        ForEach(draft.agents) { participant in
                                            Text(agentName(participant.id)).tag(Optional(participant.id))
                                        }
                                        if !draft.agents.contains(where: { $0.id == node.agentInstanceID }) {
                                            Text("Choose a participating Agent").tag(node.agentInstanceID)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .accessibilityIdentifier("workflow-step-agent-\(node.id)")
                                }
                                if let instance = draft.instance(for: node.agentInstanceID, in: instances) {
                                    if let issue = instance.capabilityIssue {
                                        Text(issue).font(.caption).foregroundStyle(.orange)
                                    } else if instance.readiness != .ready {
                                        Text(instance.readiness.title).font(.caption).foregroundStyle(.orange)
                                    }
                                }
                            } else {
                                Label("Content step", symbol: .docTextFill).font(.caption).foregroundStyle(.secondary)
                                Text("Prepares text and attachments without calling an Agent. Connect an Agent step to send this material.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            taskInput("Instructions or skill for this step", input: $node.input)
                            Toggle("Include initial task", isOn: Binding(get: {
                                node.initialTask != .omit
                            }, set: { node.initialTask = $0 ? .textAndAttachments : .omit }))
                                .accessibilityIdentifier("workflow-step-initial-task-\(node.id)")
                            Text(node.initialTask == .text
                                ? "Currently includes text only. Turn off and on to also include attachments."
                                : "When enabled, includes all task text and attachments.")
                                .font(.caption).foregroundStyle(.secondary)
                            DisclosureGroup("More options") {
                                if node.kind == .agent {
                                    if let instance = draft.instance(for: node.agentInstanceID, in: instances) {
                                        Text(instance.displayName).font(.caption).foregroundStyle(.secondary)
                                        Text(instance.workingDirectory).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                    }
                                    AgentWorkflowModelSettings(endpoint: endpoint, hostID: draft.hostID, instance: draft.instance(for: node.agentInstanceID, in: instances), selection: $node.modelSelection)
                                        .accessibilityIdentifier("workflow-model-\(node.id)")
                                }
                                NavigationLink(node.kind == .content ? "Preview output" : "Preview task input") {
                                    AgentWorkflowInputPreview(definition: draft, node: node, attachments: attachments)
                                }
                                if node.kind == .agent {
                                    Picker("Complete step", selection: $node.completion) {
                                        ForEach(AgentWorkflowNode.Completion.allCases, id: \.self) { Text($0.title).tag($0) }
                                    }
                                    if node.completion == .explicit {
                                        Text("Discussion can continue across replies. Downstream steps wait until the Agent explicitly completes this task.")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    if
                                        let exit = draft.loopExit, exit.source == node.id,
                                        let target = draft.nodes.first(where: { $0.id == exit.target }) {
                                        LabeledContent("On approval", value: "Exit loop → \(stepTitle(target))")
                                        Text("Put the approval condition in this step's instructions. The Agent's final result is sent to the after-loop step.")
                                            .font(.caption).foregroundStyle(.secondary)
                                        Button("Remove loop exit") { draft.removeLoopExit() }
                                            .disabled(!draft.canRemoveLoopExit)
                                        if !draft.canRemoveLoopExit {
                                            Text("Join the after-loop branches into one final step before removing this exit.")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    } else {
                                        Toggle("Allow this step to end the workflow", isOn: $node.allowsFinish)
                                        if node.allowsFinish {
                                            Text("Define when to finish in this step's instructions. This switch grants permission; it does not define the completion condition.")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        if draft.loop != nil, draft.loop?.exitNodeID == nil, draft.activeNodeIDs(round: 2).contains(node.id) {
                                            Menu("Add step on loop approval") {
                                                Button("Agent step…") {
                                                    addingAfterLoopFrom = node.id
                                                    showingAgentPicker = true
                                                }
                                                Button("Content step") {
                                                    addNode(.init(name: "After loop", content: .init(), initialTask: .omit), afterLoopFrom: node.id)
                                                }
                                            }
                                            .accessibilityIdentifier("workflow-add-loop-exit-\(node.id)")
                                        }
                                    }
                                }
                                DisclosureGroup("Wait for upstream steps") {
                                    if draft.loopExit?.target == node.id, let source = draft.upstream(of: node.id).first {
                                        LabeledContent(stepTitle(source), value: "Output on loop approval")
                                    }
                                    ForEach(draft.upstreamCandidates(for: node.id)) { source in
                                        Picker(stepTitle(source), selection: connection(from: source.id, to: node.id)) {
                                            ForEach(AgentWorkflowConnectionMode.allCases, id: \.self) { mode in
                                                Text(mode.rawValue).tag(mode)
                                            }
                                        }
                                    }
                                    Text("Always waits for all selected steps. Completion only sends no upstream text or attachments.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }.disclosureGroupStyle(AgentWorkflowEditorDisclosureStyle(id: "workflow-step-upstream-\(node.id)", disabled: importing))
                                let targets = draft.nodes.filter { target in
                                    draft.edges.contains { $0.source == node.id && $0.target == target.id }
                                }
                                let regular = targets.filter { draft.loopExit?.target != $0.id }
                                Text(regular.isEmpty ? "No downstream steps in this phase." : "Then: " + regular.map { stepTitle($0) }.joined(separator: ", "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }.disclosureGroupStyle(AgentWorkflowEditorDisclosureStyle(id: "workflow-step-options-\(node.id)", disabled: importing))
                        } label: {
                            stepSummary(node)
                        }
                        .disclosureGroupStyle(AgentWorkflowEditorDisclosureStyle(
                            id: "workflow-step-toggle-\(node.id)", disabled: importing, remove: { remove(node.id) },
                            steps: draft.nodes, stepID: node.id, move: { moveNode(node.id, to: $0) }
                        ))
                    }
                    if draft.nodes.count > 1 {
                        Text("Use the reorder menu on a step to insert it at another position. Its upstream and downstream connections update together.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button { showingAgentPicker = true } label: { Label("Add Agent step", symbol: .plus) }
                        .accessibilityIdentifier("workflow-add-agent-step")
                    Button {
                        addNode(.init(name: "Content", content: .init(), initialTask: draft.nodes.isEmpty ? .textAndAttachments : .omit))
                    } label: { Label("Add content step", symbol: .docTextFill) }
                        .accessibilityIdentifier("workflow-add-content-step")
                    Text(draft.nodes.isEmpty ? "The first step receives the original task." : "Added after: " + draft.appendAfterSteps.map { stepTitle($0) }.joined(separator: ", ") + ". Receives their output; change upstream connections to branch.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .disabled(importing)
                if !draft.nodes.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $showingExecution) {
                            Picker("First step", selection: $draft.entryNodeID) {
                                ForEach(draft.nodes.filter { !draft.afterLoopNodeIDs.contains($0.id) }) { Text(stepTitle($0)).tag($0.id) }
                            }
                            Toggle("Repeat rounds", isOn: Binding(get: { draft.loop != nil }, set: { enabled in
                                if !enabled {
                                    draft.removeLoopExit(keepingLoop: false)
                                }
                                draft.loop = enabled ? .init(finalNodeID: draft.nodes.last?.id ?? draft.entryNodeID) : nil
                            })).accessibilityIdentifier("workflow-repeat-rounds")
                            Picker("Repeat from", selection: Binding(get: { draft.loop?.entryNodeID ?? draft.entryNodeID }, set: { value in
                                guard var loop = draft.loop else { return }
                                loop.entryNodeID = value
                                draft.loop = loop
                            })) {
                                ForEach(draft.nodes.filter { !draft.afterLoopNodeIDs.contains($0.id) }) { Text(stepTitle($0)).tag($0.id) }
                            }
                            .pickerStyle(.menu)
                            .disabled(draft.loop == nil)
                            .accessibilityIdentifier("workflow-repeat-from")
                            if draft.loop == nil {
                                Text("Enable Repeat rounds to choose where later rounds start.").font(.caption).foregroundStyle(.secondary)
                            }
                            if draft.loop != nil {
                                Picker("Final step", selection: Binding(get: { draft.loop?.finalNodeID ?? draft.entryNodeID }, set: { draft.loop?.finalNodeID = $0 })) {
                                    ForEach(draft.nodes.filter { !draft.afterLoopNodeIDs.contains($0.id) }) { Text(stepTitle($0)).tag($0.id) }
                                }
                                Toggle("Include final output on repeat", isOn: Binding(get: { draft.loop?.includesResult ?? true }, set: { draft.loop?.includesResult = $0 }))
                                TextField("Maximum rounds", value: Binding(get: { draft.loop?.maximumRounds ?? 5 }, set: { draft.loop?.maximumRounds = $0 }), format: .number)
                                Text("Later rounds start at Repeat from. Final step ends a round. An after-loop step waits for approval. The round limit pauses the workflow.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Execution")
                                Text(executionSummary).font(.caption).foregroundStyle(.secondary)
                            }
                        }.disclosureGroupStyle(AgentWorkflowEditorDisclosureStyle(id: "workflow-execution-toggle", disabled: false))
                    }
                }
                if let validationIssue {
                    Section { Text(validationIssue).font(.callout).foregroundStyle(.secondary) }
                }
                if let error = error ?? agentError {
                    Section { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                }
            }
            .formStyle(.grouped)
            .disabled(saving)
            .navigationTitle(isNew ? "New workflow" : "Edit workflow")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(!importing ? "Cancel" : "Stop import") {
                        if importing {
                            if activeImport == nil {
                                importing = false
                            }
                            activeImport = nil
                        } else {
                            cancel()
                        }
                    }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(saving || importing || validationIssue != nil || !endpoint.isConnected)
                        .accessibilityIdentifier("workflow-editor-save")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 640, minHeight: 500, idealHeight: 700)
        #endif
        .interactiveDismissDisabled(saving || importing || !importedIDs.isEmpty)
        .alert("Cannot move step", isPresented: Binding(get: { moveIssue != nil }, set: {
            if !$0 {
                moveIssue = nil
            }
        })) {
            Button("OK", role: .cancel) { moveIssue = nil }
        } message: { Text(moveIssue ?? "") }
        .task(id: activeImport?.id) {
            guard let activeImport else { return }
            await activeImport.perform()
        }
        .sheet(isPresented: $showingCreation, onDismiss: { creation = nil }) {
            VStack {
                if let creation {
                    AgentWorkflowNewAgentView(creation: creation, preferredSession: draft.creationSession, workflowName: draft.name) {
                        createdAgent = $0
                        showingCreation = false
                    }
                } else if let error {
                    VStack {
                        Text(error).textSelection(.enabled)
                        Button("Close") { showingCreation = false }
                    }.padding()
                } else {
                    ProgressView("Loading Agent launch options…").padding()
                }
            }
            #if os(macOS)
            .frame(minWidth: 480, idealWidth: 480, minHeight: 600, idealHeight: 620)
            #endif
            .task {
                guard let createAgent, !loadingCreation else { return }
                loadingCreation = true
                error = nil
                defer { loadingCreation = false }
                do {
                    let options = try await createAgent(draft.hostID)
                    try Task.checkCancellation()
                    creation = options
                } catch {
                    if !Task.isCancelled {
                        self.error = error.localizedDescription
                    }
                }
            }
        }
        .sheet(isPresented: $showingReviewTemplate) {
            AgentWorkflowReviewTemplatePicker(instances: instances) { developer, reviewer in
                AgentWorkflowReviewTemplate.apply(to: &draft, developerID: developer, reviewerID: reviewer)
                draft.updateAgentNames(from: instances)
            }
        }
        .sheet(isPresented: $showingAgentPicker, onDismiss: {
            choosingAgentFor = nil
            addingAfterLoopFrom = nil
        }) {
            AgentWorkflowAgentPicker(instances: instances, definition: draft, purpose: .step, refreshing: refreshing, error: agentError, refresh: { await refreshInstances() }) { instance in
                guard !importing, let participantID = draft.participantID(for: instance, in: instances) else { return }
                if let choosingAgentFor {
                    guard let index = draft.nodes.firstIndex(where: { $0.id == choosingAgentFor }) else { return }
                    draft.nodes[index].agentInstanceID = participantID
                } else {
                    addNode(.init(name: AgentWorkflowWire.boundedName("\(instance.displayName) task"), agentInstanceID: participantID, initialTask: draft.nodes.isEmpty ? .textAndAttachments : .omit), afterLoopFrom: addingAfterLoopFrom)
                }
            }
        }
        .sheet(isPresented: $showingParticipantPicker) {
            AgentWorkflowAgentPicker(instances: instances, definition: draft, purpose: .addParticipant, refreshing: refreshing, error: agentError, refresh: { await refreshInstances() }) { instance in
                guard !importing else { return }
                draft.addAgent(instance, in: instances)
            }
        }
        .task {
            if !loadedInstances {
                await refreshInstances(useCached: true)
            }
        }
        .task { await refreshAttachments() }
        .onDisappear {
            let unused = importedIDs
            Task { await discardImports(unused) }
        }
        .task(id: createdAgent) {
            guard createdAgent != nil else { return }
            for _ in 0..<10 {
                await refreshInstances()
                guard createdAgent != nil, !Task.isCancelled else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .accessibilityIdentifier("workflow-editor")
    }

    private var validationIssue: String? {
        if draft.nodes.contains(where: { $0.kind == .agent && $0.agentInstanceID == nil }) {
            return "Choose an Agent for each Agent step before saving."
        }
        do { try AgentWorkflowWire.validate(draft)
            return nil
        } catch { return error.localizedDescription }
    }

    private var inputSummary: String {
        let text = draft.initialInput.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = draft.initialInput.attachmentIDs.count
        if text.isEmpty, images == 0 {
            return "Optional · set the task when starting a run."
        }
        return text.isEmpty ? "Images attached." : text
    }

    private var executionSummary: String {
        let start = draft.nodes.first { $0.id == draft.entryNodeID }.map { stepTitle($0) } ?? "Choose a first step"
        guard let loop = draft.loop else { return "Starts at \(start) · runs once" }
        let repeated = draft.nodes.first { $0.id == (loop.entryNodeID ?? draft.entryNodeID) }.map { stepTitle($0) } ?? "Choose a repeat step"
        return "Starts at \(start) · repeats from \(repeated) · up to \(loop.maximumRounds) rounds"
    }

    private func stepTitle(_ node: AgentWorkflowNode) -> String {
        "\((draft.nodes.firstIndex { $0.id == node.id } ?? 0) + 1). \(node.name)"
    }

    private func stepSummary(_ node: AgentWorkflowNode) -> some View {
        let agent = node.agentInstanceID.map(agentName) ?? (node.kind == .content ? "Content" : "Choose an Agent")
        let upstream = draft.upstream(of: node.id).map { stepTitle($0) }
        return VStack(alignment: .leading, spacing: 4) {
            Text(stepTitle(node)).font(.headline)
            Text(agent + " · " + (node.id == draft.entryNodeID ? "Starts here" : upstream.isEmpty ? "No upstream steps" : "After " + upstream.joined(separator: ", ")))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            if let selection = node.modelSelection {
                Text(selection.model + (selection.effort.map { " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }

    private func expansion(_ binding: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue }, set: {
            if !importing {
                binding.wrappedValue = $0
            }
        })
    }

    private func stepExpansion(_ id: UUID) -> Binding<Bool> {
        Binding(get: { expandedStepID == id }, set: { expanded in
            guard !importing else { return }
            expandedStepID = expanded ? id : nil
        })
    }

    private func connection(from source: UUID, to target: UUID) -> Binding<AgentWorkflowConnectionMode> {
        Binding(get: { draft.connectionMode(from: source, to: target) }, set: { draft.setConnectionMode($0, from: source, to: target) })
    }

    private func agentName(_ id: UUID) -> String {
        draft.instance(for: id, in: instances)?.displayName
            ?? (loadedInstances || agentError != nil ? "Agent unavailable · \(id.uuidString.prefix(8))" : "Checking Agent…")
    }

    private func participantBinding(_ id: UUID) -> Binding<UUID> {
        Binding(get: { draft.instance(for: id, in: instances)?.id ?? id }, set: { replacement in
            guard
                let target = instances.first(where: { $0.id == replacement })?.target,
                draft.agentTargets?[id]?.agentID != target.agentID,
                let index = draft.participants?.firstIndex(where: { $0.id == id }) else { return }
            draft.agentTargets = draft.agentTargets ?? [:]
            draft.agentTargets?[id] = target
            draft.participants?[index].name = AgentWorkflowWire.boundedName(agentName(id))
            for step in draft.nodes.indices where draft.nodes[step].agentInstanceID == id {
                draft.nodes[step].modelSelection = nil
            }
        })
    }

    private func addNode(_ node: AgentWorkflowNode, afterLoopFrom source: UUID? = nil) {
        guard !importing else { return }
        draft.appendStep(node, afterLoopFrom: source)
        expandedStepID = node.id
    }

    private func moveNode(_ id: UUID, to index: Int) {
        guard !importing, !saving else { return }
        do {
            try withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                try draft.moveStep(id, to: index)
            }
        } catch { moveIssue = error.localizedDescription }
    }

    private func remove(_ nodeID: UUID) {
        guard !importing else { return }
        if expandedStepID == nodeID {
            expandedStepID = nil
        }
        if let exit = draft.loopExit, exit.source == nodeID || exit.target == nodeID {
            draft.loop?.exitNodeID = nil
        }
        draft.nodes.removeAll { $0.id == nodeID }
        draft.edges.removeAll { $0.source == nodeID || $0.target == nodeID }
        if draft.entryNodeID == nodeID {
            draft.entryNodeID = draft.nodes.first?.id ?? UUID()
        }
        if draft.nodes.isEmpty {
            draft.loop = nil
        }
        if draft.loop?.entryNodeID == nodeID {
            draft.loop?.entryNodeID = draft.entryNodeID
        }
        if draft.loop?.finalNodeID == nodeID {
            draft.loop?.finalNodeID = draft.nodes.last { !draft.afterLoopNodeIDs.contains($0.id) }?.id ?? draft.entryNodeID
        }
    }

    private func refreshInstances(useCached: Bool = false) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let values = if let readInstances {
                try await readInstances(useCached)
            } else {
                try await endpoint.instances(hostID: draft.hostID)
            }
            try Task.checkCancellation()
            instances = values
            loadedInstances = true
            draft = draft.resolvingAgents(in: values)
            draft.updateAgentNames(from: values)
            if let target = createdAgent, let instance = values.first(where: { target.matches($0) }) {
                draft.creationSession = AgentWorkflowSessionReference(instance.workspacePane)
                draft.addAgent(instance, in: instances)
                createdAgent = nil
            }
            agentError = nil
        } catch {
            guard !Task.isCancelled else { return }
            agentError = error.localizedDescription
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                _ = try await endpoint.request(.save(draft, expectedRevision: expectedRevision), hostID: draft.hostID)
                let originals = draft.attachmentIDs.compactMap { attachments[$0]?.conversion?.sourceID }
                let unused = importedIDs.subtracting(draft.attachmentIDs.union(originals))
                importedIDs.removeAll()
                await discardImports(unused)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func taskInput(_ title: String, input: Binding<AgentWorkflowInput>) -> some View {
        AgentWorkflowImageInput(
            endpoint: endpoint,
            hostID: draft.hostID,
            title: title,
            text: input.text,
            ids: input.attachmentIDs,
            attachments: $attachments,
            importedIDs: $importedIDs,
            importing: $importing, activeImport: $activeImport, totalImageCount: draft.attachmentIDs.count
        )
    }

    private func refreshAttachments() async {
        do {
            let values: [UUID: AgentWorkflowAttachment]
            if let readAttachments {
                values = try await readAttachments()
            } else {
                let metadata = try await endpoint.attachments(Array(draft.attachmentIDs), hostID: draft.hostID)
                values = Dictionary(uniqueKeysWithValues: metadata.map { ($0.id, $0) })
            }
            try Task.checkCancellation()
            attachments.merge(values) { _, loaded in loaded }
        } catch {
            if !Task.isCancelled {
                self.error = error.localizedDescription
            }
        }
    }

    private func cancel() {
        saving = true
        Task {
            await discardImports(importedIDs)
            importedIDs.removeAll()
            saving = false
            dismiss()
        }
    }

    private func discardImports(_ ids: Set<UUID>) async {
        guard !ids.isEmpty else { return }
        // Remove outputs before originals, including across batches. A retained
        // output deliberately prevents its original from being discarded.
        let values = ids.sorted { (attachments[$0]?.conversion == nil ? 1 : 0) < (attachments[$1]?.conversion == nil ? 1 : 0) }
        for offset in stride(from: 0, to: values.count, by: AgentWorkflowWire.maximumAttachments) {
            let end = min(values.count, offset + AgentWorkflowWire.maximumAttachments)
            do { _ = try await endpoint.request(.discardAttachments(Array(values[offset..<end])), hostID: draft.hostID) }
            catch {
                Logger(subsystem: "com.jicezeng.ctrlx", category: "WorkflowUploads")
                    .error("Could not remove unused workflow imports: \(error.localizedDescription)")
            }
        }
    }
}

private struct AgentWorkflowEditorDisclosureStyle: DisclosureGroupStyle {
    let id: String
    let disabled: Bool
    var remove: (() -> Void)? = nil
    var steps: [AgentWorkflowNode] = []
    var stepID: UUID?
    var move: ((Int) -> Void)?

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button { configuration.isExpanded.toggle() } label: {
                    HStack(spacing: 8) {
                        Symbols.chevronRight.image
                            .font(.caption).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                        configuration.label
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier(id)
                if let move, let index = steps.firstIndex(where: { $0.id == stepID }) {
                    Menu {
                        Button { move(index - 1) } label: { Label("Move earlier", symbol: .arrowUp) }.disabled(index == 0)
                        Button { move(index + 1) } label: { Label("Move later", symbol: .arrowDown) }.disabled(index + 1 == steps.count)
                        Divider()
                        Menu("Move before…") {
                            ForEach(Array(steps.enumerated()), id: \.element.id) { position, step in
                                if step.id != stepID {
                                    Button("\(position + 1). \(step.name)") { move(position - (position > index ? 1 : 0)) }
                                        .disabled(position == index + 1)
                                }
                            }
                        }
                        Button("Move to end") { move(steps.count - 1) }.disabled(index + 1 == steps.count)
                    } label: {
                        Label("Reorder step", symbol: .arrowUpArrowDown).labelStyle(.iconOnly)
                        #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44)
                        #endif
                    }
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    #endif
                    .buttonStyle(.borderless)
                    .help("Move step and reconnect its neighbors")
                    .disabled(disabled || steps.count < 2)
                    .accessibilityIdentifier("\(id)-reorder")
                }
                if let remove {
                    Button(role: .destructive, action: remove) { Label("Remove step", symbol: .trash) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Remove step")
                        .disabled(disabled)
                        .accessibilityIdentifier("\(id)-remove")
                }
            }
            if configuration.isExpanded {
                // Expanded controls share one Form row; keep each button independently tappable.
                configuration.content
                    .buttonStyle(.borderless)
                    .padding(.leading, 20)
            }
        }
    }
}

extension AgentWorkflowReadiness {
    var title: String {
        switch self {
        case .ready: "Ready"
        case .busy: "Agent is working; wait before starting."
        case .draft: "The Agent has an unsent draft."
        case .awaitingHuman: "Resolve the Agent’s question or permission request first."
        case .unavailable: "Agent identity or input cannot be verified."
        }
    }
}
